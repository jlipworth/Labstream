// Apple-only with the proxy itself (Network framework); see LoopbackOrigin / #115.
#if canImport(Network)
import Foundation
import Network
import Testing
@testable import PMSKit

/// The proxy between a scripted server and a plain client, both on raw sockets: when do bytes reach
/// the player, and what does it see when something goes wrong halfway (#822)?
@Suite("Media session proxy streaming", .serialized, .timeLimit(.minutes(2)))
struct MediaSessionProxyStreamingTests {
    private static let media = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })

    /// Runs `body` with a proxy in front of a server that answers every request with `script`.
    private static func withProxy(_ script: @escaping ScriptedServer.Script,
                                  _ body: (MediaSessionProxy, ScriptedServer, URL) async throws -> Void) async throws {
        let server = try await ScriptedServer.start(script)
        defer { server.stop() }
        let proxy = MediaSessionProxy()
        let handle = try await proxy.standUpLoopback(forStream: server.url)
        do { try await body(proxy, server, handle.localURL) } catch {
            await proxy.stop(generation: handle.generation)
            throw error
        }
        await proxy.stop(generation: handle.generation)
    }

    private static func get(_ url: URL, headers: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.allHTTPHeaderFields = headers
        let (data, response) = try await session.data(for: request)
        return (data, try #require(response as? HTTPURLResponse))
    }

    /// Waits until `count` has started to rise and then not moved for a second.
    private static func waitUntilStill(_ count: TestLockedBox<Int>) async throws -> Int {
        var (last, quiet) = (0, 0)
        let deadline = ContinuousClock.now.advanced(by: testWaitLimit)
        while quiet < 10 {
            try #require(ContinuousClock.now < deadline, "the count was \(last) and still hadn't settled")
            try await Task.sleep(for: .milliseconds(100))
            let now = count.value
            quiet = now == last && now > 0 ? quiet + 1 : 0
            last = now
        }
        return last
    }

    /// The scripted server closes after each answer and must say so. Otherwise the next request can
    /// arrive on a connection that is about to close.
    private static func head(_ lines: String..., status: String = "200 OK") -> Data {
        Data((["HTTP/1.1 \(status)"] + lines + ["Connection: close"]).joined(separator: "\r\n").appending("\r\n\r\n").utf8)
    }

    @Test("A slow segment reaches the player while it is still downloading")
    func slowSegmentArrivesEarly() async throws {
        let (media, gate) = (Self.media, ControlledAsyncCall<Int, Void>())
        try await Self.withProxy({ _, wire in
            try await wire.send(Self.head("Content-Type: video/mp2t", "X-Kept: yes", "Content-Length: \(media.count)"))
            try await wire.send(media.prefix(65_536))
            try await gate.call(0)
            try await wire.send(media.dropFirst(65_536))
        }) { _, server, url in
            let client = try await RawClient.get(url)
            defer { client.close() }
            await gate.waitUntilStarted(count: 1)
            // The server holds the rest until told otherwise, so these bytes can only come early.
            let early = await eventually(timeout: .seconds(3)) { client.body.count == 65_536 }
            #expect(early, "\(client.received.count) bytes had arrived while the segment was still downloading")
            await gate.succeed(0, with: ())
            #expect(await eventually { client.isClosed })
            #expect(client.body == media)
            #expect(client.head.contains("HTTP/1.1 200 OK\r\n"))
            #expect(client.head.contains("X-Kept: yes\r\n"))
            #expect(client.head.contains("Content-Length: \(media.count)\r\n"))
            #expect(server.requestCount == 1)
        }
    }

    @Test("A playlist is sent only when complete, and rewritten", arguments: ["application/vnd.apple.mpegurl", "text/plain"])
    func playlistStaysWhole(contentType: String) async throws {
        let gate = ControlledAsyncCall<Int, Void>()
        // Split inside the first tag: the label alone must not decide.
        let parts = ["#EX", "TM3U\n#EXTINF:3,\n", "http://SERVER/0.ts\n"]
        try await Self.withProxy({ head, wire in
            let host = head.value(for: "Host") ?? ""
            let parts = parts.map { Data($0.replacingOccurrences(of: "SERVER", with: host).utf8) }
            try await wire.send(Self.head("Content-Type: \(contentType)",
                                          "Content-Length: \(parts.reduce(0) { $0 + $1.count })"))
            try await wire.send(parts[0])
            try await Task.sleep(for: .milliseconds(100))
            try await wire.send(parts[1])
            try await gate.call(0)
            try await wire.send(parts[2])
        }) { _, _, url in
            let client = try await RawClient.get(url)
            defer { client.close() }
            await gate.waitUntilStarted(count: 1)
            try await Task.sleep(for: .milliseconds(300))
            #expect(client.received.isEmpty)
            await gate.succeed(0, with: ())
            #expect(await eventually { client.isClosed })
            let expected = "#EXTM3U\n#EXTINF:3,\nhttp://127.0.0.1:\(url.port ?? 0)/0.ts\n"
            #expect(String(decoding: client.body, as: UTF8.self) == expected)
            #expect(client.head.contains("Content-Length: \(expected.utf8.count)\r\n"))
        }
    }

    @Test("A segment without a length arrives complete", arguments: [true, false])
    func bodyWithoutLength(chunked: Bool) async throws {
        let media = Self.media
        try await Self.withProxy({ _, wire in
            if chunked {
                try await wire.send(Self.head("Content-Type: video/mp2t", "Transfer-Encoding: chunked"))
                for start in stride(from: 0, to: media.count, by: 70_000) {
                    try await wire.sendChunk(media[start..<min(start + 70_000, media.count)])
                }
                try await wire.sendChunk(Data())
            } else {
                try await wire.send(Self.head("Content-Type: video/mp2t"))
                try await wire.send(media)
            }
        }) { _, _, url in
            let (data, response) = try await Self.get(url)
            #expect(response.statusCode == 200)
            #expect(data == media)
        }
    }

    /// Not here: a server that closes a chunked answer without its end marker. `URLSession` reports that
    /// as complete, so the proxy cannot tell. The probes print whether the real servers send a length.
    enum Cut: CaseIterable { case lengthThenClosed, lengthThenReset, chunkedThenReset }

    @Test("A server that fails halfway breaks the player's response, without a second request",
          arguments: Cut.allCases)
    func upstreamFailsHalfway(cut: Cut) async throws {
        let media = Self.media
        let chunked = cut == .chunkedThenReset
        try await Self.withProxy({ _, wire in
            try await wire.send(Self.head("Content-Type: video/mp2t",
                                          chunked ? "Transfer-Encoding: chunked" : "Content-Length: \(media.count)"))
            if chunked { try await wire.sendChunk(media.prefix(100_000)) } else { try await wire.send(media.prefix(100_000)) }
            guard cut != .lengthThenClosed else { return }
            try await Task.sleep(for: .milliseconds(200)) // A reset can drop bytes that were not read yet.
            wire.reset()
        }) { _, server, url in
            // On the wire: what the proxy itself did.
            let client = try await RawClient.get(url)
            defer { client.close() }
            #expect(await eventually { client.isClosed })
            let marked = client.received.suffix(5) == Data("0\r\n\r\n".utf8)
            print(">>> PROXY-CUT \(cut): \(client.bodyCount) body bytes, end marker \(marked), reset \(client.wasReset)")
            #expect(!marked, "the proxy finished off a segment the server had cut")
            #expect(server.requestCount == 1)
            // What Apple's HTTP client, which the player uses too, makes of that.
            await #expect(throws: (any Error).self) { try await Self.get(url) }
            #expect(server.requestCount == 2)
        }
    }

    @Test("A failure before the first media byte is retried, and the player notices nothing")
    func retriesBeforeTheFirstByte() async throws {
        let media = Self.media
        let requests = TestLockedBox(0)
        try await Self.withProxy({ _, wire in
            let attempt = requests.withValue { $0 += 1; return $0 }
            try await wire.send(Self.head("Content-Type: video/mp2t", "Content-Length: \(media.count)"))
            if attempt > 1 { try await wire.send(media) }
        }) { proxy, server, url in
            let (data, response) = try await Self.get(url)
            #expect(response.statusCode == 200)
            #expect(data == media)
            #expect(server.requestCount == 2)
            #expect(await proxy.status().rotateCount == 1)
        }
    }

    @Test("A byte range keeps its status, range and length")
    func byteRange() async throws {
        let media = Self.media
        try await Self.withProxy({ head, wire in
            #expect(head.value(for: "Range") == "bytes=1000-150999")
            try await wire.send(Self.head("Content-Type: video/mp4", "Accept-Ranges: bytes",
                                          "Content-Range: bytes 1000-150999/\(media.count)", "Content-Length: 150000",
                                          status: "206 Partial Content"))
            try await wire.send(media[1000..<151_000])
        }) { _, _, url in
            let (data, response) = try await Self.get(url, headers: ["Range": "bytes=1000-150999"])
            #expect(response.statusCode == 206)
            #expect(response.value(forHTTPHeaderField: "Content-Range") == "bytes 1000-150999/\(media.count)")
            #expect(response.value(forHTTPHeaderField: "Content-Length") == "150000")
            #expect(data == media[1000..<151_000])
        }
    }

    @Test("Error and empty answers keep their status", arguments: [("404 Not Found", 404, "gone"), ("200 OK", 200, "")])
    func otherAnswers(status: String, code: Int, text: String) async throws {
        try await Self.withProxy({ _, wire in
            try await wire.send(Self.head("Content-Type: text/plain", "Content-Length: \(text.utf8.count)", status: status))
            try await wire.send(Data(text.utf8))
        }) { _, _, url in
            let (data, response) = try await Self.get(url)
            #expect(response.statusCode == code)
            #expect(String(decoding: data, as: UTF8.self) == text)
        }
    }

    @Test("A compressed answer is unpacked and never promised at its compressed length")
    func compressedAnswer() async throws {
        // gzip of 1000 times "a".
        let gzip = try #require(Data(base64Encoded: "H4sIAAAAAAAC/0tMHAWjYBQMdwAAA9o4mugDAAA="))
        try await Self.withProxy({ _, wire in
            try await wire.send(Self.head("Content-Type: text/vtt", "Content-Encoding: gzip", "Content-Length: \(gzip.count)"))
            try await wire.send(gzip)
        }) { _, _, url in
            let (data, response) = try await Self.get(url)
            #expect(response.value(forHTTPHeaderField: "Content-Encoding") == nil)
            #expect(data == Data(repeating: 0x61, count: 1000))
        }
    }

    @Test("A player that leaves ends the request to the server", arguments: [true, false])
    func playerHangsUp(afterFirstBytes: Bool) async throws {
        let media = Self.media
        let gate = ControlledAsyncCall<Int, Void>()
        try await Self.withProxy({ _, wire in
            if afterFirstBytes {
                try await wire.send(Self.head("Content-Type: video/mp2t", "Content-Length: \(media.count)"))
                try await wire.send(media.prefix(65_536))
            }
            try await gate.call(0)
        }) { proxy, server, url in
            let client = try await RawClient.get(url)
            await gate.waitUntilStarted(count: 1)
            if afterFirstBytes { #expect(await eventually { !client.body.isEmpty }) }
            #expect(server.openCount == 1)
            client.close()
            #expect(await eventually(timeout: .seconds(3)) { server.openCount == 0 }, "the server is still being read")
            #expect(await eventually { await proxy.status().openConnections == 0 })
            #expect(await proxy.status().rotateCount == 0)
            #expect(server.requestCount == 1)
            await gate.succeed(0, with: ())
        }
    }

    @Test("A player that stops reading holds the server back, and can still finish")
    func slowPlayerDoesNotFillMemory() async throws {
        let block = Data(repeating: 7, count: 1 << 20)
        let (blocks, sent) = (96, TestLockedBox(0))
        try await Self.withProxy({ _, wire in
            try await wire.send(Self.head("Content-Type: video/mp2t", "Content-Length: \(blocks * block.count)"))
            for _ in 0..<blocks {
                try await wire.send(block)
                sent.withValue { $0 += 1 }
            }
        }) { _, _, url in
            let client = try await RawClient.get(url, reads: false)
            defer { client.close() }
            let last = try await Self.waitUntilStill(sent)
            print(">>> PROXY-MEMORY: the server could send \(last) of \(blocks) MB to a player that reads nothing")
            #expect(last < blocks / 2, "\(last) of \(blocks) MB left the server")
            client.startReading()
            #expect(await eventually(timeout: .seconds(20)) { client.isClosed })
            #expect(client.bodyCount == blocks * block.count)
        }
    }

    @Test("Stop ends a segment that a stalled player is not reading")
    func stopWithAStalledPlayer() async throws {
        let block = Data(repeating: 7, count: 1 << 20)
        let sent = TestLockedBox(0)
        try await Self.withProxy({ _, wire in
            try await wire.send(Self.head("Content-Type: video/mp2t", "Content-Length: \(96 * block.count)"))
            for _ in 0..<96 {
                try await wire.send(block)
                sent.withValue { $0 += 1 }
            }
        }) { proxy, server, url in
            let client = try await RawClient.get(url, reads: false)
            defer { client.close() }
            _ = try await Self.waitUntilStill(sent)
            #expect(server.openCount == 1)
            await proxy.stop(generation: 1)
            #expect(await eventually { server.openCount == 0 })
        }
    }

    /// Prints the numbers for a before and after comparison. It runs only when asked, because the
    /// totals depend on the machine.
    @Test("Benchmark", .enabled(if: ProcessInfo.processInfo.environment["PROXY_BENCHMARK"] != nil))
    func benchmark() async throws {
        for (name, size, mbps) in [("1.4 MB segment at 3.2 Mbps", 1_400_000, 3.2), ("40 MB segment, no limit", 40_000_000, nil)]
            as [(String, Int, Double?)] {
            let piece = Data(repeating: 7, count: mbps == nil ? 1 << 20 : 16_384)
            try await Self.withProxy({ _, wire in
                try await wire.send(Self.head("Content-Type: video/mp2t", "Content-Length: \(size)"))
                let clock = ContinuousClock(), start = clock.now
                var sent = 0
                while sent < size {
                    let count = min(piece.count, size - sent)
                    try await wire.send(piece.prefix(count))
                    sent += count
                    if let mbps { try await clock.sleep(until: start + .seconds(Double(sent) * 8 / mbps / 1e6)) }
                }
            }) { _, _, url in
                var first: [Double] = [], total: [Double] = []
                for _ in 0..<(mbps == nil ? 20 : 10) {
                    let client = try await RawClient.get(url)
                    #expect(await eventually(timeout: .seconds(15), interval: .milliseconds(1)) { client.isClosed })
                    #expect(client.bodyCount == size)
                    first.append(client.firstByteMs)
                    total.append(client.lastByteMs)
                    client.close()
                }
                func p(_ values: [Double], _ share: Double) -> String {
                    String(format: "%.1f", values.sorted()[Int((Double(values.count - 1) * share).rounded(.up))])
                }
                print(">>> PROXY-BENCHMARK \(name) N=\(first.count) first byte p50/p95 \(p(first, 0.5))/\(p(first, 0.95)) ms,",
                      "complete p50/p95 \(p(total, 0.5))/\(p(total, 0.95)) ms")
            }
        }
    }
}

/// A server on a raw socket. Its script writes the answer byte by byte. The connection closes when the
/// script ends, so a script that stops early is a server that fails halfway.
private final class ScriptedServer: @unchecked Sendable {
    typealias Script = @Sendable (HTTPRequestHead, Wire) async throws -> Void

    struct Wire: Sendable {
        fileprivate let connection: NWConnection
        func send(_ data: Data) async throws {
            guard !data.isEmpty else { return }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                })
            }
        }
        func reset() { connection.forceCancel() }
        func sendChunk(_ data: Data) async throws {
            try await send(Data("\(String(data.count, radix: 16))\r\n".utf8) + data + Data("\r\n".utf8))
        }
    }

    private let queue = DispatchQueue(label: "scripted-server")
    private let listener: NWListener
    private let script: Script
    private let lock = NSLock()
    private var requests = 0
    private var open: [ObjectIdentifier: NWConnection] = [:]

    var url: URL { URL(string: "http://127.0.0.1:\(listener.port?.rawValue ?? 0)/segment.ts")! }
    var requestCount: Int { lock.withLock { requests } }
    /// Connections neither side has closed.
    var openCount: Int { lock.withLock { open.count } }

    private init(_ script: @escaping Script) throws {
        self.script = script
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    static func start(_ script: @escaping Script) async throws -> ScriptedServer {
        let server = try ScriptedServer(script)
        server.listener.newConnectionHandler = { [weak server] in server?.accept($0) }
        server.listener.start(queue: server.queue)
        try #require(await eventually { server.listener.state == .ready })
        return server
    }

    func stop() {
        listener.cancel()
        lock.withLock { open.values.forEach { $0.forceCancel() } }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { open[ObjectIdentifier(connection)] = connection }
        connection.start(queue: queue)
        read(connection, Data())
    }

    private func read(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            var buffer = buffer + (data ?? Data())
            if let parsed = HTTPRequestHead.parse(buffer) {
                buffer = Data()
                lock.withLock { requests += 1 }
                Task {
                    try? await script(parsed.head, Wire(connection: connection))
                    close(connection)
                }
            }
            if isComplete || error != nil { close(connection) } else { read(connection, buffer) }
        }
    }

    private func close(_ connection: NWConnection) {
        _ = lock.withLock { open.removeValue(forKey: ObjectIdentifier(connection)) }
        connection.cancel()
    }
}

/// A client on a raw socket, which sees exactly what is on the wire and when.
private final class RawClient: @unchecked Sendable {
    private let connection: NWConnection
    private let lock = NSLock()
    private let start = ContinuousClock.now
    private var data = Data()
    private var closed = false
    private var failure: NWError?
    private var first: ContinuousClock.Instant?
    private var last: ContinuousClock.Instant?

    static func get(_ url: URL, reads: Bool = true) async throws -> RawClient {
        let port = try #require(url.port.flatMap { NWEndpoint.Port(rawValue: UInt16($0)) })
        let client = RawClient(NWConnection(host: .ipv4(.loopback), port: port, using: .tcp))
        client.connection.start(queue: DispatchQueue(label: "raw-client"))
        try #require(await eventually(interval: .milliseconds(1)) { client.connection.state == .ready })
        client.connection.send(content: Data("GET \(url.path) HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8),
                               completion: .contentProcessed { _ in })
        if reads { client.startReading() }
        return client
    }

    private init(_ connection: NWConnection) { self.connection = connection }

    func startReading() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] piece, _, isComplete, error in
            guard let self else { return }
            let ended = isComplete || error != nil
            lock.withLock {
                if let piece {
                    last = .now
                    first = first ?? last
                    data.append(piece)
                }
                closed = closed || ended
                failure = failure ?? error
            }
            if !ended { startReading() }
        }
    }

    func close() { connection.forceCancel() }

    var received: Data { lock.withLock { data } }
    var isClosed: Bool { lock.withLock { closed } }
    /// The connection was cut, not ended.
    var wasReset: Bool { lock.withLock { failure != nil } }
    var firstByteMs: Double { milliseconds(lock.withLock { first }) }
    var lastByteMs: Double { milliseconds(lock.withLock { last }) }
    var head: String { String(decoding: split.head, as: UTF8.self) }
    var body: Data { split.body }
    var bodyCount: Int { split.body.count }

    private var split: (head: Data, body: Data) {
        let data = received
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return (data, Data()) }
        return (data[..<end.upperBound], Data(data[end.upperBound...]))
    }

    private func milliseconds(_ instant: ContinuousClock.Instant?) -> Double {
        guard let instant else { return .nan }
        return (instant - start) / .milliseconds(1)
    }
}
#endif
