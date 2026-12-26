// Apple-only with the proxy itself (Network framework); see LoopbackOrigin / #115.
#if canImport(Network)
import Foundation
import Testing
@testable import PMSKit

/// Counts how many upstream `URLSession`s have become invalid. One observer is shared by every
/// session its proxy makes, so the count shows both a leak and a double release.
final class InvalidationObserver: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var invalidated: [ObjectIdentifier: Int] = [:]
    /// Kept alive so that a later session cannot reuse an earlier one's address.
    private var sessions: [URLSession] = []
    var count: Int { lock.withLock { invalidated.values.reduce(0, +) } }
    var distinctSessions: Int { lock.withLock { invalidated.count } }
    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        lock.withLock {
            sessions.append(session)
            invalidated[ObjectIdentifier(session), default: 0] += 1
        }
    }
}

/// A loopback server that records each request and answers only when released.
private final class HeldServer: @unchecked Sendable {
    let requests = ControlledAsyncCall<String, Void>()
    private let origin = LoopbackOrigin()
    private(set) var streamURL = URL(string: "http://127.0.0.1/")!

    static func start() async throws -> HeldServer {
        let server = HeldServer()
        let requests = server.requests
        let port = try await server.origin.start { head in
            try? await requests.call(head.target)
            return HTTPResponse(status: 200, reason: "OK", headers: [("Content-Type", "video/mp2t")],
                                body: Data("ok".utf8))
        }
        server.streamURL = URL(string: "http://127.0.0.1:\(port)/start.m3u8")!
        return server
    }

    /// Answer every request for `path` as it arrives.
    func answer(_ path: String) async {
        await requests.waitUntilStarted(path)
        // `started` is recorded just before the continuation is stored.
        _ = await eventually {
            await requests.succeed(path, with: ())
            return await requests.activeCount == 0
        }
    }

    func stop() { origin.stop() }
}

@Suite("Media session proxy lifecycle", .serialized, .timeLimit(.minutes(1)))
struct MediaSessionProxyLifecycleTests {
    private static let upstream = URL(string: "https://upstream.example.invalid/start.m3u8")!

    private static func get(_ url: URL) async throws -> Int {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (_, response) = try await session.data(from: url)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    @Test("Stop ends a request the server is still holding, without waiting for the server")
    func stopCancelsRunningHandler() async throws {
        let server = try await HeldServer.start()
        defer { server.stop() }
        let observer = InvalidationObserver()
        let proxy = MediaSessionProxy(trustDelegate: observer)
        let handle = try await proxy.standUpLoopback(forStream: server.streamURL)
        let client = Task { try await Self.get(handle.localURL) }
        await server.requests.waitUntilStarted(count: 1)

        let clock = ContinuousClock()
        let elapsed = await clock.measure { await proxy.stop(generation: handle.generation) }

        // The server never answers and the upstream timeout is 20 s, so these finish early only
        // because stop ended them.
        #expect(elapsed < .seconds(5))
        await #expect(throws: (any Error).self) { try await client.value }
        #expect(await eventually { observer.count == 1 })
        #expect(await server.requests.startedCount == 1)
    }

    /// That a cancelled handler does not retry is `testCancelledRequestNeitherRotatesNorRetries`.
    @Test("Stop cancels the task of a running handler")
    func stopCancelsHandlerTask() async throws {
        let calls = ControlledAsyncCall<Int, Void>()
        let proxy = MediaSessionProxy(upstreamFetch: { _ in
            try? await calls.call()
            throw URLError(.timedOut)
        })
        let handle = try await proxy.standUpLoopback(forStream: Self.upstream)
        let client = Task { try await Self.get(handle.localURL) }
        await calls.waitUntilStarted(count: 1)
        await proxy.stop(generation: handle.generation)
        #expect(await eventually { await calls.cancelledCount == 1 })
        await calls.succeed(at: 0, with: ())
        await #expect(throws: (any Error).self) { try await client.value }
    }

    @Test("Dropping an open proxy without stopping it still releases its session")
    func droppedProxyReleasesItsSession() async throws {
        let observer = InvalidationObserver()
        var proxy: MediaSessionProxy? = MediaSessionProxy(trustDelegate: observer)
        _ = try await proxy?.standUpLoopback(forStream: Self.upstream)
        #expect(observer.count == 0)
        proxy = nil
        #expect(await eventually { observer.count == 1 })
    }

    @Test("A stopped proxy serves no new connection")
    func stoppedProxyRefusesNewConnections() async throws {
        let calls = ControlledAsyncCall<Int, Void>(cancellationBehavior: .throwCancellation)
        let proxy = MediaSessionProxy(upstreamFetch: { _ in
            try await calls.call()
            throw URLError(.badServerResponse)
        })
        let handle = try await proxy.standUpLoopback(forStream: Self.upstream)
        await proxy.stop(generation: handle.generation)
        await #expect(throws: (any Error).self) { try await Self.get(handle.localURL) }
        #expect(await calls.startedCount == 0)
    }

    @Test("Stopping twice releases the session once")
    func stoppingTwice() async throws {
        let observer = InvalidationObserver()
        let proxy = MediaSessionProxy(trustDelegate: observer)
        let first = try await proxy.standUpLoopback(forStream: Self.upstream)
        await proxy.stop(generation: first.generation)
        await proxy.stop(generation: first.generation)
        // A second open and stop gives a duplicate report time to show up.
        let second = try await proxy.standUpLoopback(forStream: Self.upstream)
        await proxy.stop(generation: second.generation)
        #expect(await eventually { observer.distinctSessions == 2 })
        #expect(observer.count == 2)
    }

    @Test("Re-opening releases the old session, and a late stop for it leaves the new one serving")
    func reopenReleasesOnlyThePriorSession() async throws {
        let server = try await HeldServer.start()
        defer { server.stop() }
        let observer = InvalidationObserver()
        let proxy = MediaSessionProxy(trustDelegate: observer)
        let first = try await proxy.standUpLoopback(forStream: server.streamURL)
        let abandoned = Task { try await Self.get(first.localURL) }
        await server.requests.waitUntilStarted(count: 1)

        let second = try await proxy.standUpLoopback(
            forStream: server.streamURL.deletingLastPathComponent().appendingPathComponent("second.m3u8"))
        #expect(second.generation > first.generation)
        await #expect(throws: (any Error).self) { try await abandoned.value }
        #expect(await eventually { observer.count == 1 })

        await proxy.stop(generation: first.generation)
        #expect(await proxy.status().isOpen)
        async let status = Self.get(second.localURL)
        await server.requests.waitUntilStarted("/second.m3u8")
        #expect(await eventually {
            await server.requests.succeed("/second.m3u8", with: ())
            return await proxy.status().openConnections == 0
        })
        #expect(try await status == 200)
        #expect(observer.count == 1)

        await proxy.stop(generation: second.generation)
        #expect(await eventually { observer.count == 2 })
        #expect(observer.distinctSessions == 2)
    }

    @Test("A start cancelled at any point releases its session, and the proxy can start again")
    func cancelledStartReleasesItsSession() async throws {
        let observer = InvalidationObserver()
        let proxy = MediaSessionProxy(trustDelegate: observer)
        for round in 1...20 {
            let start = Task { try await proxy.standUpLoopback(forStream: Self.upstream) }
            if round.isMultiple(of: 2) { await Task.yield() }
            start.cancel()
            // Cancelled after the listener was ready, the start still returns a handle, which its
            // caller stops (PlaybackController re-checks cancellation).
            if let handle = try? await start.value { await proxy.stop(generation: handle.generation) }
            #expect(await proxy.status().isOpen == false)
            #expect(await eventually { observer.count == round })
        }
        let handle = try await proxy.standUpLoopback(forStream: Self.upstream)
        await proxy.stop(generation: handle.generation)
        #expect(await eventually { observer.count == 21 })
        #expect(observer.distinctSessions == 21)
    }

    @Test("An unusable stream URL fails the start and leaves nothing open")
    func unusableURLFailsTheStart() async throws {
        let observer = InvalidationObserver()
        let proxy = MediaSessionProxy(trustDelegate: observer)
        let first = try await proxy.standUpLoopback(forStream: Self.upstream)
        await #expect(throws: URLError.self) {
            try await proxy.standUpLoopback(forStream: try #require(URL(string: "no-host.m3u8")))
        }
        #expect(await proxy.status().isOpen == false)
        #expect(await eventually { observer.count == 1 })
        await proxy.stop(generation: first.generation)
        #expect(observer.count == 1)
    }

    @Test("Overlapping starts leave one session open and release the other")
    func overlappingStarts() async throws {
        let observer = InvalidationObserver()
        let proxy = MediaSessionProxy(trustDelegate: observer)
        async let one = proxy.standUpLoopback(forStream: Self.upstream)
        async let two = proxy.standUpLoopback(forStream: Self.upstream)
        let handles = try await [one, two]
        #expect(await eventually { observer.count == 1 })
        for handle in handles { await proxy.stop(generation: handle.generation) }
        #expect(await proxy.status().isOpen == false)
        #expect(await eventually { observer.count == 2 })
        #expect(observer.distinctSessions == 2)
    }

    @Test("A stop during the origin's start fails that start instead of leaving it waiting")
    func originStoppedWhileStarting() async throws {
        for _ in 1...20 {
            let origin = LoopbackOrigin()
            let start = Task {
                try await origin.start { _ in
                    HTTPResponse(status: 200, reason: "OK", headers: [], body: Data())
                }
            }
            await Task.yield()
            origin.stop()
            // Either order ends: ready just before the stop, or failed by it.
            _ = try? await start.value
            #expect(origin.openConnectionCount == 0)
        }
    }

    @Test("A replaced session finishes its request before it is released; close releases the current one")
    func rotatedSessionDrainsThenInvalidates() async throws {
        let server = try await HeldServer.start()
        defer { server.stop() }
        let observer = InvalidationObserver()
        let box = SessionBox(config: PlexSessionConfiguration.mediaUpstream(), delegate: observer)
        let old = box.makeAttempt()
        let request = URLRequest(url: server.streamURL)
        let draining = Task { try await old.fetch(request) }
        await server.requests.waitUntilStarted(count: 1)

        #expect(box.rotate(ifCurrent: old.generation))
        // The replaced generation takes no new request, and still owns the running one.
        await #expect(throws: URLError.self) { try await old.fetch(request) }
        #expect(observer.count == 0)

        await server.answer("/start.m3u8")
        let (data, _) = try await draining.value
        #expect(data == Data("ok".utf8))
        #expect(await eventually { observer.count == 1 })

        box.close()
        box.close()
        #expect(await eventually { observer.count == 2 })
        #expect(observer.distinctSessions == 2)
        #expect(!box.rotate(ifCurrent: old.generation + 1))
        await #expect(throws: URLError.self) { try await box.makeAttempt().fetch(request) }
        #expect(await server.requests.startedCount == 1)
    }

    @Test("Stop also ends a request still draining on a replaced session")
    func stopEndsDrainingSession() async throws {
        let server = try await HeldServer.start()
        defer { server.stop() }
        let observer = InvalidationObserver()
        let box = SessionBox(config: PlexSessionConfiguration.mediaUpstream(), delegate: observer)
        let attempt = box.makeAttempt()
        let handler = Task { try await attempt.fetch(URLRequest(url: server.streamURL)) }
        await server.requests.waitUntilStarted(count: 1)
        box.rotate(ifCurrent: attempt.generation)
        handler.cancel()
        box.close()
        await #expect(throws: (any Error).self) { try await handler.value }
        #expect(await eventually { observer.count == 2 })
        #expect(observer.distinctSessions == 2)
    }
}
#endif
