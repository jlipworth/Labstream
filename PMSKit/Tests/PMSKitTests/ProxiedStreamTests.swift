import Foundation
import Testing
@testable import PMSKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The parts of proxy streaming that need no socket: how a response is framed, what may be answered
/// early, and what a failure does (#822). The whole path is in `MediaSessionProxyStreamingTests`.
@Suite("Proxied streams", .timeLimit(.minutes(1)))
struct ProxiedStreamTests {
    private struct Broken: Error {}

    /// A response whose body arrives as `pieces` and then ends, or fails with `error`.
    private static func stream(_ pieces: [String], headers: [String: String] = [:],
                               failing error: (any Error)? = nil, cancelled: TestLockedBox<Int> = .init(0)) -> UpstreamStream {
        let queue = TestLockedBox(pieces.map { Data($0.utf8) })
        return UpstreamStream(
            response: HTTPURLResponse(url: URL(string: "https://x/")!, statusCode: 200, httpVersion: nil,
                                      headerFields: headers)!,
            next: {
                if let piece = queue.withValue({ $0.isEmpty ? nil : $0.removeFirst() }) { return piece }
                if let error { throw error }
                return nil
            },
            cancel: { cancelled.withValue { $0 += 1 } })
    }

    private static func written(length: Int?, first: String, _ pieces: [String],
                                failing error: (any Error)? = nil) async -> (text: String, failed: Bool, cancelled: Bool) {
        let cancelled = TestLockedBox(0)
        let rest = stream(pieces, failing: error, cancelled: cancelled)
        let response = HTTPResponse(status: 200, reason: "OK", headers: [("Content-Length", "999")], body: Data(first.utf8),
                                    rest: HTTPBodyRest(length: length, next: rest.next, cancel: rest.cancel))
        let out = TestLockedBox(Data())
        var failed = false
        do { try await response.write { data in out.withValue { $0.append(data) } } } catch { failed = true }
        return (String(decoding: out.value, as: UTF8.self), failed, cancelled.value > 0)
    }

    @Test("A known length is promised, and an unknown one is sent in chunks with an end marker")
    func framing() async {
        let known = await Self.written(length: 6, first: "ab", ["cd", "ef"])
        #expect(known.text == "HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: close\r\n\r\nabcdef")
        #expect(!known.failed)
        let unknown = await Self.written(length: nil, first: "ab", ["", "0123456789abcdef"])
        #expect(unknown.text == "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
                + "2\r\nab\r\n10\r\n0123456789abcdef\r\n0\r\n\r\n")
        #expect(!unknown.failed)
        #expect(known.cancelled && unknown.cancelled)
    }

    @Test("A body that fails or has the wrong length is never finished off")
    func brokenBodies() async {
        let cut = await Self.written(length: nil, first: "ab", ["cd"], failing: Broken())
        #expect(cut.failed && cut.cancelled)
        #expect(!cut.text.contains("0\r\n\r\n"))
        let short = await Self.written(length: 9, first: "ab", ["cd"])
        #expect(short.failed && short.cancelled)
        let long = await Self.written(length: 3, first: "ab", ["cd"])
        #expect(long.failed && long.cancelled)
        #expect(long.text.hasSuffix("\r\n\r\nab"))
    }

    @Test("Playlists are read whole, by label or by first tag, and media only to its first bytes")
    func whatIsReadFirst() async throws {
        let labelled = try await ProxiedBody.read(Self.stream(["abcdefgh", "ij"], headers: ["Content-Type": "application/x-mpegURL"]),
                                                  method: "GET")
        #expect(labelled.data == Data("abcdefghij".utf8) && labelled.rest == nil)
        let sniffed = try await ProxiedBody.read(Self.stream(["#EXT", "M3U", "\nx"]), method: "GET")
        #expect(sniffed.data == Data("#EXTM3U\nx".utf8) && sniffed.rest == nil)
        let media = try await ProxiedBody.read(Self.stream(["#EXT", "G", "more"]), method: "GET")
        #expect(media.data == Data("#EXTG".utf8) && media.rest != nil)
        let empty = try await ProxiedBody.read(Self.stream([]), method: "GET")
        #expect(empty.data.isEmpty && empty.rest == nil)
    }

    @Test("Only a usable length of an unpacked body is promised")
    func promisedLength() async throws {
        for (headers, length) in [(["Content-Length": "5"], 5), (["Content-Length": "5", "Content-Encoding": "gzip"], nil),
                                  (["Content-Length": "5", "Content-Encoding": "identity"], 5),
                                  (["Content-Length": "x"], nil), ([:], nil)] as [([String: String], Int?)] {
            let body = try await ProxiedBody.read(Self.stream(["media"], headers: headers), method: "GET")
            #expect(body.length == length, "\(headers)")
        }
    }

    @Test("A wedge before the first bytes is retried; one after them only replaces the socket")
    func retryEndsWithTheFirstByte() async throws {
        let starts = TestLockedBox(0), generation = TestLockedBox(0), cancelled = TestLockedBox(0)
        let connection = UpstreamConnection(
            budget: SeekRestartBudget(cooldownSeconds: 0, burstLimit: 3, burstWindowSeconds: 60),
            now: { 0 },
            makeAttempt: {
                UpstreamFetchAttempt(generation: generation.value) { _, _ in
                    let number = starts.withValue { $0 += 1; return $0 }
                    return Self.stream(number == 1 ? [] : ["first bytes"], failing: URLError(.networkConnectionLost),
                                       cancelled: cancelled)
                }
            },
            rotate: { expected in generation.withValue { current in
                guard current == expected else { return false }
                current += 1
                return true
            } })
        let opened = try await connection.open(URLRequest(url: URL(string: "https://x/")!)) {
            try await ProxiedBody.read($0, method: "GET")
        }
        #expect(opened.value.data == Data("first bytes".utf8))
        #expect(opened.generation == 1)
        #expect(starts.value == 2)
        #expect(cancelled.value == 1)
        #expect(await connection.rotateCount == 1)

        // The server closed this socket, so there is nothing to replace.
        await connection.bodyFailed(URLError(.networkConnectionLost), generation: opened.generation)
        #expect(await connection.rotateCount == 1)
        await connection.bodyFailed(URLError(.timedOut), generation: opened.generation)
        #expect(await connection.rotateCount == 2)
        // The same failure seen by another request changes nothing.
        await connection.bodyFailed(URLError(.timedOut), generation: opened.generation)
        #expect(await connection.rotateCount == 2)
        #expect(starts.value == 2)
    }
}

#if canImport(Network)
/// How long a player may pause in the middle of a segment.
@Suite("Proxied stream pauses", .timeLimit(.minutes(1)))
struct ProxiedStreamPauseTests {
    @Test("A player may pause for longer than the server may stay silent")
    func pausedReader() async throws {
        let size = 24 << 20
        let origin = LoopbackOrigin()
        let port = try await origin.start { _ in
            HTTPResponse(status: 200, reason: "OK", headers: [("Content-Type", "video/mp2t")], body: Data(repeating: 7, count: size))
        }
        defer { origin.stop() }
        let box = SessionBox(config: PlexSessionConfiguration.mediaUpstream(timeout: 2), delegate: nil)
        defer { box.close() }
        let stream = try await box.makeAttempt().start(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/0.ts")!), true)
        var count = try #require(try await stream.next()).count
        try await Task.sleep(for: .seconds(5))
        while let piece = try await stream.next() { count += piece.count }
        #expect(count == size)
    }

    /// `URLSession` ignores a suspend about once in 1500 stalls. Here it ignores every one.
    @Test("A paused player stays within the hard limit when suspending has no effect", arguments: [true, false])
    func hardLimit(playerReturns: Bool) async throws {
        let piece = Data(repeating: 7, count: 1 << 20), pieces = 64
        let sent = TestLockedBox(0)
        let origin = LoopbackOrigin()
        let port = try await origin.start { head in
            guard head.target == "/0.ts" else {
                return HTTPResponse(status: 200, reason: "OK", headers: [], body: Data("other".utf8))
            }
            return HTTPResponse(status: 200, reason: "OK", headers: [("Content-Type", "video/mp2t")], body: Data(),
                                rest: HTTPBodyRest(length: pieces * piece.count, next: {
                                    sent.withValue { count in
                                        guard count < pieces else { return nil }
                                        count += 1
                                        return piece
                                    }
                                }, cancel: {}))
        }
        defer { origin.stop() }
        let observer = InvalidationObserver()
        let box = SessionBox(config: PlexSessionConfiguration.mediaUpstream(), delegate: observer, canSuspend: false)
        let base = URL(string: "http://127.0.0.1:\(port)")!
        let first = box.makeAttempt()
        let stream = try await first.start(URLRequest(url: base.appendingPathComponent("0.ts")), true)
        var count = try #require(try await stream.next()).count

        // Blocking moves new requests to another session, so this one is not held up.
        #expect(await eventually(timeout: .seconds(15)) { box.makeAttempt().generation > first.generation })
        let (other, _) = try await box.makeAttempt().fetch(URLRequest(url: base.appendingPathComponent("1.ts")))
        #expect(other == Data("other".utf8))
        try await Task.sleep(for: .seconds(1))
        #expect(sent.value < pieces / 2, "\(sent.value) of \(pieces) MB left the server")

        if playerReturns {
            while let piece = try await stream.next() { count += piece.count }
            #expect(count == pieces * piece.count)
        } else {
            stream.cancel()
        }
        #expect(await eventually { origin.openConnectionCount == 0 })
        box.close()
        #expect(await eventually { observer.count == 2 && observer.distinctSessions == 2 })
    }

    @Test("A server that goes silent times out, before the answer or in the middle", arguments: [true, false])
    func silentServer(afterFirstBytes: Bool) async throws {
        let gate = ControlledAsyncCall<Int, Void>()
        let origin = LoopbackOrigin()
        let port = try await origin.start { _ in
            if !afterFirstBytes { try? await gate.call(0) }
            return HTTPResponse(status: 200, reason: "OK", headers: [("Content-Type", "video/mp2t")], body: Data([7]),
                                rest: HTTPBodyRest(length: 2, next: { try await gate.call(0); return nil }, cancel: {}))
        }
        defer { origin.stop() }
        let box = SessionBox(config: PlexSessionConfiguration.mediaUpstream(timeout: 0.5), delegate: nil)
        defer { box.close() }
        let received = TestLockedBox(0)
        let error = await #expect(throws: URLError.self) {
            let stream = try await box.makeAttempt().start(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/0.ts")!), true)
            while let piece = try await stream.next() { received.withValue { $0 += piece.count } }
        }
        #expect(error?.code == .timedOut)
        #expect(received.value == (afterFirstBytes ? 1 : 0))
        // The request itself has ended too, so the server sees the connection close.
        #expect(await eventually { origin.openConnectionCount == 0 })
        for index in 0..<(await gate.startedCount) { await gate.succeed(at: index, with: ()) }
    }
}
#endif
