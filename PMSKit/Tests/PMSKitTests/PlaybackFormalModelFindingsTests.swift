// The proxy findings exercise the Apple-only loopback proxy (Network framework); Linux CI skips
// them with the subsystem (see LoopbackOrigin / #115).
#if canImport(Network)
import Foundation
import Network
import Testing
@testable import PMSKit

/// Orderings the TLA+ model of the playback proxy found (`specs/playback/proxy/`,
/// `docs/plans/2026-11-25-playback-tla-model.md`). Both are fixed; each test holds the behaviour the
/// matching `Faithful-*-off.cfg` shows failing with its fix turned off.
///
/// They drive the real `MediaSessionProxy` and `LoopbackOrigin`. The controller findings
/// (#524-#532, #535) are in `LabstreamTests/PlaybackFormalModelFindingsTests.swift`.
@Suite("Playback formal-model findings (proxy)", .serialized)
struct PlaybackFormalModelFindingsTests {
    /// Proxy-HandlerOutlivesListener (#533, fixed). AVPlayer opens a connection to the proxy; Close
    /// stops the proxy; the connection's request head then completes. Stop used to cancel only the
    /// listener, so the head was still served and fetched upstream
    /// (`proxy/Faithful-HandlerOutlivesListener-off.cfg`, `NoFetchAfterStop`).
    @Test("#533: a stopped proxy never fetches upstream for a connection accepted before stop")
    func stoppedProxyDoesNotFetchUpstream() async throws {
        let fetches = LockedCount()
        let proxy = MediaSessionProxy(upstreamFetch: { request in
            fetches.increment()
            let response = HTTPURLResponse(url: request.url!, statusCode: 200,
                                           httpVersion: "HTTP/1.1", headerFields: nil)!
            return (Data("#EXTM3U\n".utf8), response)
        })
        let handle = try await proxy.standUpLoopback(
            forStream: try #require(URL(string: "https://upstream.example.invalid/start.m3u8")))
        let port = try #require(handle.localURL.port)

        // The connection is accepted while the proxy is open; its head arrives after stop.
        let client = NWConnection(host: .ipv4(.loopback), port: try #require(NWEndpoint.Port(rawValue: UInt16(port))),
                                  using: .tcp)
        let queue = DispatchQueue(label: "playback-formal-model.client")
        try await Self.waitUntilReady(client, queue: queue)
        defer { client.cancel() }
        try #require(await eventually { await proxy.status().openConnections == 1 },
                     "the proxy never accepted the connection")
        await proxy.stop(generation: handle.generation)
        #expect(await proxy.status().isOpen == false)

        let closed = LockedCount()
        client.receive(minimumIncompleteLength: 1, maximumLength: 1024) { data, _, _, _ in
            if data == nil { closed.increment() }
        }
        let head = "GET /start.m3u8 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        client.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        // The client seeing its connection close, without a byte of response, is the end of this
        // exchange: nothing is left that could still fetch.
        #expect(await eventually { closed.value == 1 }, "the accepted connection stayed open after stop")
        #expect(fetches.value == 0, "the proxy fetched upstream \(fetches.value) time(s) after stop(generation:) returned")
    }

    /// Proxy-UpstreamSessionNeverInvalidated (#534, fixed). Only a rotated-out upstream
    /// `URLSession` was ever invalidated, so every proxied playback left one retained until process
    /// exit (`proxy/Faithful-UpstreamSessionNeverInvalidated-off.cfg`, `UpstreamSessionReleased`).
    /// Observed through the production initializer's trust delegate, which URLSession tells
    /// when its session becomes invalid.
    @Test("#534: stopping the proxy invalidates its upstream URLSession")
    func stopInvalidatesUpstreamSession() async throws {
        let delegate = InvalidationObserver()
        let proxy = MediaSessionProxy(trustDelegate: delegate)
        let handle = try await proxy.standUpLoopback(
            forStream: try #require(URL(string: "https://upstream.example.invalid/start.m3u8")))
        #expect(delegate.count == 0)
        await proxy.stop(generation: handle.generation)
        #expect(await eventually { delegate.count == 1 },
                "the upstream URLSession was not invalidated by stop(generation:)")
    }

    private static func waitUntilReady(_ connection: NWConnection, queue: DispatchQueue) async throws {
        let once = LockedCount()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.increment() == 1 { continuation.resume() }
                case .failed(let error):
                    if once.increment() == 1 { continuation.resume(throwing: error) }
                case .cancelled:
                    if once.increment() == 1 { continuation.resume(throwing: CancellationError()) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }
}

private final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    @discardableResult
    func increment() -> Int { lock.withLock { count += 1; return count } }
}
#endif
