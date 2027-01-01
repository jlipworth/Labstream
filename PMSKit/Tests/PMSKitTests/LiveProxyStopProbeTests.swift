// Apple-only with the proxy itself (Network framework); see LoopbackOrigin / #115.
#if canImport(Network)
import Foundation
import Network
import Testing
@testable import PMSKit

/// Runs the real `MediaSessionProxy` against a real Emby or Plex server with a plain HTTP client:
/// is the media passed through unchanged, does it arrive in time on a slow connection (#822), and does
/// `stop` end everything (#533, #534)?
///
/// OPT-IN, like every live probe: without the server variables it prints a skip line. Run it with
/// `scripts/live-probe.sh [--fixtures] proxy-emby` or `proxy-plex`. It starts conversions under its own
/// session ids and ends them. It sends no playback progress, so it changes no watch state.
///
/// Emby is opened partway through, converted, with the rewriting the app uses to resume. Plex is
/// opened converted, and once more as a copy with Dolby Vision signalling injected. That second one
/// uses `PLEX_LIVE_HDR_METADATA_KEY` (an HEVC HDR title) when set. The label is supplied by the probe,
/// so it covers the playlist rewriting and the proxy, not Dolby Vision media.
@Suite(.serialized, .timeLimit(.minutes(3)))
struct LiveProxyStopProbeTests {
    private static let transport = LiveProbeTransport()

    @Test func embyResumedConversion() async throws {
        guard let cfg = LiveMediaBrowserConfig.emby(defaultDeviceId: "labstream-proxy-stop-\(UUID().uuidString)") else {
            print(">>> PROXY-EMBY VERDICT: SKIP — set EMBY_LIVE_SERVER / _TOKEN / _USER_ID / _ITEM_ID to run.")
            return
        }
        let offset = 300
        let info = try await Self.transport.send(EmbyPlayback.playbackInfoRequest(
            server: cfg.server, token: cfg.token, identity: cfg.embyIdentity, userId: cfg.userId,
            itemId: cfg.itemId, startTimeTicks: offset * 10_000_000, maxStreamingBitrate: 2_000_000,
            forcePlaybackTranscode: true))
        let stream = try EmbyPlayback.resolveMediaBrowserStream(
            response: EmbyPlaybackInfoResponse.decode(from: info.data), server: cfg.server,
            identity: cfg.embyIdentity, token: cfg.token, userId: cfg.userId, itemId: cfg.itemId)
        try #require(stream.usesServerEncoding, "the server did not offer a conversion")
        var url = try #require(URLComponents(url: stream.url, resolvingAgainstBaseURL: false))
        url.queryItems = (url.queryItems ?? []).filter { $0.name.lowercased() != "starttimeticks" }
            + [URLQueryItem(name: "StartTimeTicks", value: String(offset * 10_000_000))]

        let result = await Self.capture {
            try await Self.check("PROXY-EMBY", stream: try #require(url.url), offset: offset, headers: [:]) { observer in
                MediaSessionProxy(trustDelegate: observer, strippedPlaylistQueryItemNames: ["starttimeticks"],
                                  injectedPlaylistStartTimeOffsetSeconds: Double(offset))
            }
        }
        let ended = try await Self.transport.send(EmbyLibrary.activeEncodingStopRequest(
            server: cfg.server, token: cfg.token, identity: cfg.embyIdentity, userId: cfg.userId,
            deviceId: cfg.embyIdentity.deviceId, playSessionId: stream.playSessionId))
        #expect(MediaBrowserActiveEncodingStopPolicy.isConfirmedStopped(httpStatus: ended.status))
        try result.get()
    }

    @Test func plexConversion() async throws {
        try await plex("PROXY-PLEX", key: \.metadataKey, kbps: 2_000, offset: 300, injection: nil)
    }

    @Test func plexCopyWithDolbyVisionSignalling() async throws {
        try await plex("PROXY-PLEX-DV", key: \.hdrMetadataKey, kbps: 200_000, offset: 60,
                       injection: MediaSessionDolbyVisionInjection(supplementalCodecs: "dvh1.08.06/db1p", videoRange: "PQ"))
    }

    private func plex(_ label: String, key: KeyPath<LiveProbeConfig, String?>, kbps: Int, offset: Int,
                      injection: MediaSessionDolbyVisionInjection?) async throws {
        guard let cfg = LiveProbeConfig(), let metadataKey = cfg[keyPath: key] else {
            print(">>> \(label) VERDICT: SKIP — set PLEX_LIVE_SERVER / _TOKEN / _METADATA_KEY to run.")
            return
        }
        let transcode = TranscodeRequest(
            server: cfg.server, token: cfg.token, identity: cfg.identity, metadataKey: metadataKey,
            maxVideoBitrateKbps: kbps, sessionID: "proxy-stop-\(UUID().uuidString)",
            mediaIndex: cfg.mediaIndex, partIndex: cfg.partIndex, startOffsetSeconds: offset)
        var decide = URLRequest(url: transcode.decisionURL())
        decide.allHTTPHeaderFields = PlexHeaders.standard(identity: cfg.identity, token: cfg.token)
        let decision = try await Self.transport.send(decide)
        try #require(decision.status == 200)
        let video = try JSONDecoder().decode(DecisionResponse.self, from: decision.data).videoDecision ?? "nil"
        print(">>> \(label) video=\(video)")

        let headers = PlexHeaders.media(identity: cfg.identity, token: cfg.token)
        let result = await Self.capture {
            try await Self.check(label, stream: transcode.startM3U8URL(), offset: offset, headers: headers,
                                 masterMustContain: injection.map { "SUPPLEMENTAL-CODECS=\"\($0.supplementalCodecs)\"" }) {
                MediaSessionProxy(trustDelegate: $0, dolbyVisionInjection: injection, extraUpstreamHeaders: headers)
            }
        }
        let ended = try await Self.transport.send(TranscodeRequest.stop(
            server: cfg.server, token: cfg.token, identity: cfg.identity, sessionID: transcode.sessionID).urlRequest())
        #expect(ended.status == 200)
        try result.get()
    }

    // MARK: - The check

    /// Lets the caller end its conversion before a failure is thrown.
    private static func capture(_ body: () async throws -> Void) async -> Result<Void, any Error> {
        do { return .success(try await body()) } catch { return .failure(error) }
    }

    private static func check(_ label: String, stream: URL, offset: Int, headers: [String: String],
                              masterMustContain: String? = nil,
                              makeProxy: (InvalidationObserver) -> MediaSessionProxy) async throws {
        let relay = try await CountingRelay.start(to: stream)
        defer { relay.stop() }
        let upstream = try #require(relay.route(stream))
        let observer = InvalidationObserver()
        let proxy = makeProxy(observer)

        // 1. The media is the server's, byte for byte.
        var handle = try await proxy.standUpLoopback(forStream: upstream)
        let proxied = try await Playlist.load(handle.localURL)
        let direct = try await Playlist.load(stream, headers: headers)
        if let masterMustContain { #expect(proxied.master.contains(masterMustContain)) }
        #expect(proxied.media.contains("#EXT-X-START:TIME-OFFSET=\(offset)"))
        #expect(proxied.segments.map(\.lastPathComponent) == direct.segments.map(\.lastPathComponent))
        let start = try #require(proxied.index(at: Double(offset)))
        try #require(start + 1 < proxied.segments.count && start > 2, "the title is too short for this offset")
        var bytes = 0
        for index in [start, start + 1] {
            let viaProxy = try await get(proxied.segments[index])
            let fromServer = try await get(direct.segments[index], headers: headers)
            #expect(viaProxy.count > 2_000)
            #expect(viaProxy == fromServer, "segment \(index) differs through the proxy")
            bytes += viaProxy.count
        }
        print(">>> \(label) media: \(bytes) bytes in 2 segments, identical through the proxy")

        // 2. Stop while a segment is being sent, and while one waits on the server. Each time the
        // proxy is opened again at once. Stopping it must leave the server with nothing to do.
        for (phase, target) in [("in flight", start), ("waiting on the server", 1)] {
            let segments = try await Playlist.load(handle.localURL).segments
            let old = segments[target]
            let late = try await LateClient.connect(to: old)
            defer { late.cancel() }
            relay.hold(afterBytes: phase == "in flight" ? 32_768 : nil)
            let before = relay.requests.count
            let client = Task { try await get(old) }
            try #require(await eventually(timeout: .seconds(20), interval: .milliseconds(1)) {
                guard let request = relay.requests.dropFirst(before).first else { return false }
                return phase == "in flight" ? request.isHeld : true
            }, "\(phase): the segment request never reached the server")
            let clock = ContinuousClock()
            let received = relay.requests[before].responseBytes
            let elapsed = await clock.measure { await proxy.stop(generation: handle.generation) }
            let atStop = relay.requests.count
            if phase == "in flight" {
                #expect(received > 0)
            } else {
                #expect(received == 0, "the server answered before the stop, so nothing was waiting")
            }

            #expect(elapsed < .seconds(1))
            await #expect(throws: (any Error).self) { try await client.value }
            #expect(await eventually { relay.requests[before].isClosed },
                    "\(phase): the proxy kept its connection to the server open")
            // A connection opened before the stop, and a new one after it.
            late.send(old)
            await #expect(throws: (any Error).self) { try await get(old) }
            // Long enough for a wedge retry or a late handler to show up.
            try await Task.sleep(for: .seconds(2))
            #expect(relay.requests.count == atStop, "\(phase): the server got a request after stop")
            #expect(await eventually { observer.count == observer.distinctSessions && observer.count >= 1 })
            print(">>> \(label) stop \(phase): \(received) bytes had arrived, returned in \(elapsed), \(relay.requests.count - atStop) later requests")

            relay.hold(afterBytes: nil)
            let released = observer.count
            handle = try await proxy.standUpLoopback(forStream: upstream)
            let again = try await Playlist.load(handle.localURL)
            // The abandoned request for an early segment makes Plex restart its conversion, which replaces
            // this segment a moment later. So the proxy's copy must be the one from before or after.
            let earlier = try await get(direct.segments[start], headers: headers)
            let viaProxy = try await get(again.segments[start])
            let later = try await get(direct.segments[start], headers: headers)
            #expect(viaProxy == earlier || viaProxy == later, "the segment differs after re-opening")
            #expect(observer.count == released, "re-opening after a stop released a session")
        }

        // 3. A segment that takes longer than the 3 seconds AVPlayer waits for a first byte.
        let whole = try await get(direct.segments[start], headers: headers)
        relay.limit(bytesPerSecond: Double(whole.count) / 4.5)
        let slowPlaylist = try await Playlist.load(handle.localURL)
        for (route, url, sent) in [("direct", try #require(relay.route(direct.segments[start])), headers),
                                   ("proxied", slowPlaylist.segments[start], [:])] {
            let slow = try await timedGet(url, headers: sent)
            print(">>> \(label) slow \(route): first byte after \(slow.first), complete after \(slow.total), \(slow.bytes) bytes")
            #expect(slow.total > .seconds(3), "the connection was not slow enough to show anything")
            #expect(slow.first < .seconds(3), "\(route): AVPlayer would have given up")
            #expect(slow.bytes > 2_000)
        }
        relay.limit(bytesPerSecond: nil)

        // 4. Stop with a request running and open again with no pause at all.
        let busy = handle.localURL
        let running = Task { try await get(busy) }
        await proxy.stop(generation: handle.generation)
        handle = try await proxy.standUpLoopback(forStream: upstream)
        let last = try await Playlist.load(handle.localURL)
        #expect(last.segments.count == direct.segments.count)
        _ = try? await running.value
        await proxy.stop(generation: handle.generation)
        #expect(await eventually { observer.count == 4 }, "\(observer.count) of 4 sessions were released")
        #expect(observer.distinctSessions == 4)
        print(">>> \(label) VERDICT: \(observer.count) opens, \(observer.count) sessions released")
    }

    private static func get(_ url: URL, headers: [String: String] = [:]) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.allHTTPHeaderFields = headers
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    private static func timedGet(_ url: URL, headers: [String: String]) async throws
        -> (first: Duration, total: Duration, bytes: Int) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.allHTTPHeaderFields = headers
        let clock = ContinuousClock(), start = clock.now
        let (stream, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw URLError(.badServerResponse) }
        print(">>> PROXY-FRAMING length \(http.value(forHTTPHeaderField: "Content-Length") ?? "none"),",
              "transfer encoding \(http.value(forHTTPHeaderField: "Transfer-Encoding") ?? "none")")
        var first: Duration?
        var bytes = 0
        for try await _ in stream {
            if first == nil { first = clock.now - start }
            bytes += 1
        }
        return (try #require(first), clock.now - start, bytes)
    }

    private struct Playlist {
        var master = "", media = ""
        var segments: [URL] = []
        private var starts: [Double] = []

        static func load(_ url: URL, headers: [String: String] = [:]) async throws -> Playlist {
            var playlist = Playlist()
            playlist.master = String(decoding: try await get(url, headers: headers), as: UTF8.self)
            let child = try #require(lines(playlist.master).first { !$0.hasPrefix("#") })
            let mediaURL = try #require(URL(string: child, relativeTo: url))
            playlist.media = String(decoding: try await get(mediaURL, headers: headers), as: UTF8.self)
            var clock = 0.0, duration = 0.0
            for line in lines(playlist.media) {
                if line.hasPrefix("#EXTINF:") {
                    duration = Double(line.dropFirst(8).prefix { $0.isNumber || $0 == "." }) ?? 0
                } else if !line.hasPrefix("#"), let segment = URL(string: line, relativeTo: mediaURL) {
                    playlist.segments.append(segment.absoluteURL)
                    playlist.starts.append(clock)
                    clock += duration
                }
            }
            return playlist
        }

        func index(at seconds: Double) -> Int? { starts.lastIndex { $0 <= seconds } }

        private static func lines(_ text: String) -> [String] {
            text.split(whereSeparator: \.isNewline).map(String.init)
        }
    }
}

private extension LiveProbeConfig {
    var hdrMetadataKey: String? { envString("PLEX_LIVE_HDR_METADATA_KEY") ?? metadataKey }
}

/// Connects before the proxy stops and sends its request afterwards, as in #533.
private final class LateClient: @unchecked Sendable {
    private let connection: NWConnection
    private init(_ connection: NWConnection) { self.connection = connection }

    static func connect(to url: URL) async throws -> LateClient {
        let port = try #require(url.port.flatMap { NWEndpoint.Port(rawValue: UInt16($0)) })
        let client = LateClient(NWConnection(host: .ipv4(.loopback), port: port, using: .tcp))
        client.connection.start(queue: DispatchQueue(label: "proxy-stop-probe.late-client"))
        try #require(await eventually { client.connection.state == .ready })
        return client
    }

    func send(_ url: URL) {
        let target = url.path + (url.query.map { "?\($0)" } ?? "")
        connection.send(content: Data("GET \(target) HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8),
                        completion: .contentProcessed { _ in })
    }

    func cancel() { connection.cancel() }
}

/// A plain byte relay in front of the server. It records every request the proxy sends, and can hold
/// a response partway so that a stop reliably lands in the middle of it.
private final class CountingRelay: @unchecked Sendable {
    struct Request {
        var responseBytes = 0
        var isHeld = false
        /// The proxy closed the connection this request was on.
        var isClosed = false
    }

    private let queue = DispatchQueue(label: "proxy-stop-probe.relay")
    private let lock = NSLock()
    private var log: [Request] = []
    private var holdAfter: Int?
    private var bytesPerSecond: Double?
    private let listener: NWListener
    private let server: NWEndpoint

    var requests: [Request] { lock.withLock { log } }
    func hold(afterBytes bytes: Int?) { lock.withLock { holdAfter = bytes } }
    /// Slow each connection down to this speed. Nil removes the limit.
    func limit(bytesPerSecond speed: Double?) { lock.withLock { bytesPerSecond = speed } }

    private init(server: NWEndpoint) throws {
        self.server = server
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    /// Only plain HTTP servers, such as the fixture servers. TLS could not be counted.
    static func start(to url: URL) async throws -> CountingRelay {
        try #require(url.scheme == "http", "this probe needs a plain http server address")
        let host = try #require(url.host)
        let port = try #require(NWEndpoint.Port(rawValue: UInt16(url.port ?? 80)))
        let relay = try CountingRelay(server: .hostPort(host: .init(host), port: port))
        relay.listener.newConnectionHandler = { [weak relay] in relay?.accept($0) }
        relay.listener.start(queue: relay.queue)
        try #require(await eventually { relay.listener.state == .ready })
        return relay
    }

    /// The same URL, by way of this relay.
    func route(_ url: URL) -> URL? {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.scheme = "http"
        parts?.host = "127.0.0.1"
        parts?.port = listener.port.map { Int($0.rawValue) }
        return parts?.url
    }

    func stop() { listener.cancel() }

    /// One client connection. Touched only on `queue`.
    private final class Link: @unchecked Sendable {
        let client: NWConnection, server: NWConnection
        var head = Data()
        var requests: [Int] = []
        init(client: NWConnection, server: NWConnection) { (self.client, self.server) = (client, server) }
    }

    private func accept(_ client: NWConnection) {
        let link = Link(client: client, server: NWConnection(to: server, using: .tcp))
        client.start(queue: queue)
        link.server.start(queue: queue)
        pumpRequests(link)
        pumpResponses(link)
    }

    private func pumpRequests(_ link: Link) {
        link.client.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            if let data {
                link.head.append(data)
                while let parsed = HTTPRequestHead.parse(link.head) {
                    link.head = Data(link.head.dropFirst(parsed.headByteCount))
                    lock.withLock { link.requests.append(log.count); log.append(Request()) }
                }
                link.server.send(content: data, completion: .contentProcessed { _ in })
            }
            if isComplete || error != nil {
                lock.withLock { for index in link.requests { log[index].isClosed = true } }
                link.client.cancel()
                link.server.cancel()
            } else {
                pumpRequests(link)
            }
        }
    }

    private func pumpResponses(_ link: Link) {
        link.server.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [self] data, _, isComplete, error in
            var held = false
            if let data {
                lock.withLock {
                    guard let index = link.requests.last else { return }
                    log[index].responseBytes += data.count
                    held = holdAfter.map { log[index].responseBytes > $0 } ?? false
                    log[index].isHeld = held
                }
                link.client.send(content: data, completion: .contentProcessed { _ in })
            }
            if isComplete || error != nil {
                link.client.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                 completion: .contentProcessed { _ in link.client.cancel() })
                link.server.cancel()
            } else if !held {
                let pause = lock.withLock { bytesPerSecond.map { Double(data?.count ?? 0) / $0 } ?? 0 }
                if pause > 0 { queue.asyncAfter(deadline: .now() + pause) { self.pumpResponses(link) } } else { pumpResponses(link) }
            }
        }
    }
}
#endif
