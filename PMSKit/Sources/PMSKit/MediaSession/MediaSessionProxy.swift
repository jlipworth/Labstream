// Apple-only: depends on LoopbackOrigin (Network framework). Gated so PMSKit builds on Linux
// for CI. The app (Apple-only) always has canImport(Network) == true. See LoopbackOrigin / #115.
#if canImport(Network)
import Foundation

/// Player-agnostic loopback media forwarder. It interposes an app-owned HTTP origin between
/// a renderer and an already-resolved HLS stream so the media plane can rotate a wedged
/// upstream socket and rewrite playlists. Plex playback decisions and stream starts are owned
/// by `PlaybackController`, not this proxy; keep this type stream-only.
public actor MediaSessionProxy {
    private let origin = LoopbackOrigin()
    private let makeUpstreamAttempt: @Sendable () -> UpstreamFetchAttempt
    private let rotateUpstream: @Sendable (_ expectedGeneration: Int) -> Bool
    private let now: @Sendable () -> TimeInterval
    private let strippedPlaylistQueryItemNames: Set<String>
    private let injectedPlaylistStartTimeOffsetSeconds: Double?
    /// GH #196 spike (b): DV attributes injected into master playlists (experimental gate).
    private let dolbyVisionInjection: MediaSessionDolbyVisionInjection?
    /// Extra headers applied to every upstream fetch (Plex media-plane requests can 400
    /// without the X-Plex identity header set — see PlaybackController's asset options).
    private let extraUpstreamHeaders: [String: String]
    #if DEBUG
    /// Candidate #316 transport, opt-in only. The caller must select one media playlist
    /// and establish source/copy authority. No generic DV or P8 transformation is performed.
    private let p7HDR10Fallback: Bool
    #endif
    private var connection: UpstreamConnection?
    private var current: MediaSessionHandle?

    /// The loopback base (`http://127.0.0.1:<port>`) for the current forwarding session.
    private var loopbackBase: URL?
    /// Strictly increasing handle generation across loopback opens.
    private var generationCounter = 0

    /// Production initializer: build the upstream `URLSession` from `mediaUpstream`, mirroring
    /// the app's trust posture (default trust works for `*.plex.direct`; pass a host-scoped
    /// insecure-LAN delegate only when the user enabled it).
    #if DEBUG
    public init(timeout: TimeInterval = 20,
                trustDelegate: URLSessionDelegate? = nil,
                strippedPlaylistQueryItemNames: Set<String> = [],
                injectedPlaylistStartTimeOffsetSeconds: Double? = nil,
                dolbyVisionInjection: MediaSessionDolbyVisionInjection? = nil,
                p7HDR10Fallback: Bool = false,
                extraUpstreamHeaders: [String: String] = [:],
                now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        // A box so `rebuild` can swap the session that `fetch` reads (the one thing
        // AVFoundation's own media-plane pool won't do — guarantee a fresh socket).
        let box = SessionBox(config: PlexSessionConfiguration.mediaUpstream(timeout: timeout),
                             delegate: trustDelegate, rejectRedirects: p7HDR10Fallback)
        self.init(makeUpstreamAttempt: { box.makeAttempt() },
                  rotateUpstream: { box.rotate(ifCurrent: $0) },
                  strippedPlaylistQueryItemNames: strippedPlaylistQueryItemNames,
                  injectedPlaylistStartTimeOffsetSeconds: injectedPlaylistStartTimeOffsetSeconds,
                  dolbyVisionInjection: dolbyVisionInjection,
                  p7HDR10Fallback: p7HDR10Fallback,
                  extraUpstreamHeaders: extraUpstreamHeaders,
                  now: now)
    }

    /// Test initializer: inject the upstream fetcher directly (no live session). `rebuild` is
    /// a no-op because there is no real socket to rotate; the rotate *count* still increments.
    init(upstreamFetch: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse),
         strippedPlaylistQueryItemNames: Set<String> = [],
         injectedPlaylistStartTimeOffsetSeconds: Double? = nil,
         dolbyVisionInjection: MediaSessionDolbyVisionInjection? = nil,
         p7HDR10Fallback: Bool = false,
         extraUpstreamHeaders: [String: String] = [:],
         now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        let box = ClosureUpstreamTransport(rebuild: {}, fetch: upstreamFetch)
        self.init(makeUpstreamAttempt: { box.makeAttempt() },
                  rotateUpstream: { box.rotate(ifCurrent: $0) },
                  strippedPlaylistQueryItemNames: strippedPlaylistQueryItemNames,
                  injectedPlaylistStartTimeOffsetSeconds: injectedPlaylistStartTimeOffsetSeconds,
                  dolbyVisionInjection: dolbyVisionInjection,
                  p7HDR10Fallback: p7HDR10Fallback,
                  extraUpstreamHeaders: extraUpstreamHeaders,
                  now: now)
    }

    private init(makeUpstreamAttempt: @escaping @Sendable () -> UpstreamFetchAttempt,
                 rotateUpstream: @escaping @Sendable (_ expectedGeneration: Int) -> Bool,
                 strippedPlaylistQueryItemNames: Set<String>,
                 injectedPlaylistStartTimeOffsetSeconds: Double?,
                 dolbyVisionInjection: MediaSessionDolbyVisionInjection?,
                 p7HDR10Fallback: Bool,
                 extraUpstreamHeaders: [String: String],
                 now: @escaping @Sendable () -> TimeInterval) {
        self.makeUpstreamAttempt = makeUpstreamAttempt
        self.rotateUpstream = rotateUpstream
        self.now = now
        self.strippedPlaylistQueryItemNames = Set(strippedPlaylistQueryItemNames.map { $0.lowercased() })
        self.injectedPlaylistStartTimeOffsetSeconds = injectedPlaylistStartTimeOffsetSeconds
        self.dolbyVisionInjection = dolbyVisionInjection
        self.p7HDR10Fallback = p7HDR10Fallback
        self.extraUpstreamHeaders = extraUpstreamHeaders
    }
    #else
    public init(timeout: TimeInterval = 20,
                trustDelegate: URLSessionDelegate? = nil,
                strippedPlaylistQueryItemNames: Set<String> = [],
                injectedPlaylistStartTimeOffsetSeconds: Double? = nil,
                dolbyVisionInjection: MediaSessionDolbyVisionInjection? = nil,
                extraUpstreamHeaders: [String: String] = [:],
                now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        let box = SessionBox(config: PlexSessionConfiguration.mediaUpstream(timeout: timeout),
                             delegate: trustDelegate)
        self.makeUpstreamAttempt = { box.makeAttempt() }
        self.rotateUpstream = { box.rotate(ifCurrent: $0) }
        self.now = now
        self.strippedPlaylistQueryItemNames = Set(strippedPlaylistQueryItemNames.map { $0.lowercased() })
        self.injectedPlaylistStartTimeOffsetSeconds = injectedPlaylistStartTimeOffsetSeconds
        self.dolbyVisionInjection = dolbyVisionInjection
        self.extraUpstreamHeaders = extraUpstreamHeaders
    }
    #endif

    /// Bind the app-owned loopback origin in front of `streamURL`'s PMS host and return a
    /// handle whose `localURL` mirrors `streamURL`'s path+query onto the loopback.
    public func standUpLoopback(forStream streamURL: URL) async throws -> MediaSessionHandle {
        #if DEBUG
        guard !p7HDR10Fallback || dolbyVisionInjection == nil else { throw URLError(.unsupportedURL) }
        #endif
        // Re-open reuses this proxy: tear down any prior listener before binding a fresh one.
        if current != nil {
            origin.stop()
            connection = nil
            current = nil
        }
        guard let comps = URLComponents(url: streamURL, resolvingAgainstBaseURL: false),
              let scheme = comps.scheme, let host = comps.host else {
            throw URLError(.badURL)
        }
        var baseComps = URLComponents()
        baseComps.scheme = scheme
        baseComps.host = host
        baseComps.port = comps.port
        guard let upstreamBase = baseComps.url else { throw URLError(.badURL) }

        let mapper = UpstreamURLMapper(upstreamBase: upstreamBase)
        let conn = UpstreamConnection(
            budget: SeekRestartBudget(cooldownSeconds: 5, burstLimit: 3, burstWindowSeconds: 60),
            now: now,
            makeAttempt: makeUpstreamAttempt,
            rotate: rotateUpstream)
        self.connection = conn

        let rewriterBox = RewriterBox()
        #if DEBUG
        let p7Session = p7HDR10Fallback ? P7HDR10Session(playlist: streamURL) : nil
        #endif
        let port: Int
        do {
            port = try await origin.start { [mapper, conn, rewriterBox, extraUpstreamHeaders] head in
                #if DEBUG
                if let p7Session {
                    return await Self.serveP7(head, mapper: mapper, connection: conn, rewriter: rewriterBox.value,
                                              extraHeaders: extraUpstreamHeaders, p7Session: p7Session)
                }
                #endif
                return await Self.serve(head, mapper: mapper, connection: conn, rewriter: rewriterBox.value,
                                        extraHeaders: extraUpstreamHeaders)
            }
        } catch {
            origin.stop()
            connection = nil
            current = nil
            loopbackBase = nil
            throw error
        }

        guard let loopbackBase = URL(string: "http://127.0.0.1:\(port)"),
              let localURL = Self.loopbackURL(forStream: streamURL, base: loopbackBase) else {
            origin.stop()
            connection = nil
            current = nil
            self.loopbackBase = nil
            throw URLError(.badURL)
        }
        self.loopbackBase = loopbackBase
        rewriterBox.set(PlaylistRewriter(upstreamBase: upstreamBase,
                                         loopbackBase: loopbackBase,
                                         strippedQueryItemNames: strippedPlaylistQueryItemNames,
                                         injectedStartTimeOffsetSeconds: injectedPlaylistStartTimeOffsetSeconds,
                                         dolbyVisionInjection: dolbyVisionInjection))

        generationCounter += 1
        let handle = MediaSessionHandle(localURL: localURL, generation: generationCounter)
        current = handle
        return handle
    }

    /// Map a PMS stream URL's path+query onto the loopback base (scheme/host/port from `base`).
    /// AVKit resolves the playlist's relative URIs against this, routing every hop back through
    /// the proxy.
    static func loopbackURL(forStream streamURL: URL, base loopbackBase: URL) -> URL? {
        guard let streamComps = URLComponents(url: streamURL, resolvingAgainstBaseURL: false),
              var baseComps = URLComponents(url: loopbackBase, resolvingAgainstBaseURL: false)
        else { return nil }
        baseComps.path = streamComps.path
        baseComps.percentEncodedQuery = streamComps.percentEncodedQuery
        return baseComps.url
    }

    public func stop(generation: Int) async {
        guard current?.generation == generation else { return }   // ignore stale teardown
        origin.stop()
        connection = nil
        current = nil
    }

    #if DEBUG
    func status() async -> MediaSessionStatus {
        let rotates = (await connection?.rotateCount) ?? 0
        return MediaSessionStatus(generation: current?.generation ?? 0,
                                  isOpen: current != nil,
                                  rotateCount: rotates)
    }
    #endif

    private static func makeUpstreamRequest(url: URL,
                                            head: HTTPRequestHead,
                                            extraHeaders: [String: String]) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = head.method
        // Forward the request headers AVKit relies on (Range drives HLS byte-range segments).
        for name in ["Range", "Accept", "Accept-Encoding", "User-Agent"] {
            if let v = head.value(for: name) { req.setValue(v, forHTTPHeaderField: name) }
        }
        // Identity headers for upstreams that require them (Plex media plane).
        for (name, value) in extraHeaders {
            req.setValue(value, forHTTPHeaderField: name)
        }
        return req
    }

    private static func forwardResponse(_ resp: HTTPURLResponse, body: Data) -> HTTPResponse {
        // Forward upstream response headers except framing/encoding ones we (re)compute.
        // Notably preserves Content-Range/Accept-Ranges so 206 range responses stay valid;
        // body length is reset by `HTTPResponse.serialized()`.
        let drop: Set<String> = ["content-length", "connection", "transfer-encoding", "content-encoding"]
        var headers: [(name: String, value: String)] = []
        for (k, v) in resp.allHeaderFields {
            guard let name = k as? String, let value = v as? String,
                  !drop.contains(name.lowercased()) else { continue }
            headers.append((name, value))
        }
        return HTTPResponse(status: resp.statusCode, reason: Self.reason(resp.statusCode),
                            headers: headers, body: body)
    }

    /// One inbound request → upstream fetch (with rotate) → playlist rewrite → response.
    private static func serve(_ head: HTTPRequestHead,
                              mapper: UpstreamURLMapper,
                              connection: UpstreamConnection,
                              rewriter: PlaylistRewriter?,
                              extraHeaders: [String: String] = [:]) async -> HTTPResponse {
        guard let upstreamURL = mapper.upstreamURL(forTarget: head.target) else {
            return HTTPResponse(status: 400, reason: "Bad Request", headers: [], body: Data())
        }
        let req = makeUpstreamRequest(url: upstreamURL, head: head, extraHeaders: extraHeaders)
        do {
            let (data, resp) = try await connection.send(req)
            let contentType = resp.value(forHTTPHeaderField: "Content-Type")
            let body = rewriter?.rewrite(data, contentType: contentType) ?? data
            return forwardResponse(resp, body: body)
        } catch {
            return HTTPResponse(status: 502, reason: "Bad Gateway", headers: [], body: Data())
        }
    }

    #if DEBUG
    private static func serveP7(_ head: HTTPRequestHead,
                                mapper: UpstreamURLMapper,
                                connection: UpstreamConnection,
                                rewriter: PlaylistRewriter?,
                                extraHeaders: [String: String],
                                p7Session: P7HDR10Session) async -> HTTPResponse {
        guard let upstreamURL = mapper.upstreamURL(forTarget: head.target) else {
            return HTTPResponse(status: 400, reason: "Bad Request", headers: [], body: Data())
        }
        let resource: P7HDR10Session.Resource
        do {
            guard head.method == "GET" else { throw P7HDR10Playlist.Rejection.unsupported }
            resource = try await p7Session.resource(upstreamURL)
        } catch {
            return HTTPResponse(status: 502, reason: "Bad Gateway", headers: [], body: Data())
        }
        var req = makeUpstreamRequest(url: upstreamURL, head: head, extraHeaders: extraHeaders)
        if resource == .initialization {
            // A range may split the atom header itself. Fetch and validate the full small
            // init first, then apply the client's range to the normalized representation.
            req.setValue(nil, forHTTPHeaderField: "Range")
            req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        do {
            let limit: Int? = resource == .initialization ? 1_048_576 : (resource == .playlist ? 262_144 : nil)
            let (data, resp) = try await connection.send(req, maximumBytes: limit)
            NSLog("P7HDR10 candidate resource=%@ status=%d bytes=%d same_url=%d",
                  String(describing: resource), resp.statusCode, data.count, resp.url == upstreamURL ? 1 : 0)
            if resource == .playlist {
                let known = Set(["#EXTM3U", "#EXT-X-VERSION", "#EXT-X-TARGETDURATION", "#EXT-X-MEDIA-SEQUENCE",
                    "#EXT-X-PLAYLIST-TYPE", "#EXT-X-ENDLIST", "#EXT-X-INDEPENDENT-SEGMENTS", "#EXT-X-MAP",
                    "#EXTINF", "#EXT-X-ALLOW-CACHE", "#EXT-X-START", "#EXT-X-KEY", "#EXT-X-DISCONTINUITY",
                    "#EXT-X-BYTERANGE", "#EXT-X-PROGRAM-DATE-TIME"])
                let tags = Set(String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
                    .filter { $0.hasPrefix("#") }.map { String($0.split(separator: ":", maxSplits: 1)[0]) })
                NSLog("P7HDR10 candidate playlist tags=%@ unknown=%d", tags.intersection(known).sorted().joined(separator: ","),
                      tags.subtracting(known).count)
            }
            guard resp.url == upstreamURL else { throw P7HDR10Playlist.Rejection.unsupported }
            switch resource {
            case .playlist:
                guard resp.statusCode == 200, head.value(for: "Range") == nil else {
                    throw P7HDR10Playlist.Rejection.unsupported
                }
                try await p7Session.admit(data)
            case .initialization:
                guard resp.statusCode == 200 else { throw P7HDR10Playlist.Rejection.unsupported }
                let normalized = try await p7Session.normalizeInitialization(data, at: upstreamURL)
                let range: Range<Int>
                do { range = try P7HDR10Playlist.range(head.value(for: "Range"), length: normalized.count) }
                catch {
                    return HTTPResponse(status: 416, reason: "Range Not Satisfiable",
                        headers: [("Content-Range", "bytes */\(normalized.count)")], body: Data())
                }
                var headers = [("Content-Type", "video/mp4"), ("Accept-Ranges", "bytes"),
                               ("Cache-Control", "no-store")]
                let partial = head.value(for: "Range") != nil
                if partial { headers.append(("Content-Range", "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(normalized.count)")) }
                return HTTPResponse(status: partial ? 206 : 200, reason: partial ? "Partial Content" : "OK",
                                    headers: headers, body: normalized.subdata(in: range))
            case .segment:
                guard [200, 206].contains(resp.statusCode) else { throw P7HDR10Playlist.Rejection.unsupported }
                // Byte-identical media, including original RPU/EL NALs. Redirects
                // must not escape through a Location response to AVPlayer either.
            }
            let contentType = resp.value(forHTTPHeaderField: "Content-Type")
            let body = resource == .segment ? data : (rewriter?.rewrite(data, contentType: contentType) ?? data)
            return forwardResponse(resp, body: body)
        } catch {
            return HTTPResponse(status: 502, reason: "Bad Gateway", headers: [], body: Data())
        }
    }
    #endif

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 404: return "Not Found"
        case 416: return "Range Not Satisfiable"
        case 500: return "Internal Server Error"
        default: return "OK"
        }
    }
}

/// Holds the live upstream `URLSession` so a rotate can swap it without disturbing callers.
final class SessionBox: @unchecked Sendable {
    private let config: URLSessionConfiguration
    private let delegate: URLSessionDelegate?
    #if DEBUG
    private let rejectRedirects: Bool
    #endif
    private let lock = NSLock()
    private var session: URLSession
    private var generation = 0

    #if DEBUG
    init(config: URLSessionConfiguration, delegate: URLSessionDelegate?, rejectRedirects: Bool = false) {
        self.config = config
        self.delegate = delegate
        self.rejectRedirects = rejectRedirects
        self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }
    #else
    init(config: URLSessionConfiguration, delegate: URLSessionDelegate?) {
        self.config = config
        self.delegate = delegate
        self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }
    #endif

    func makeAttempt() -> UpstreamFetchAttempt {
        lock.lock()
        let session = session
        let generation = generation
        lock.unlock()
        #if DEBUG
        let rejectRedirects = rejectRedirects
        var attempt = UpstreamFetchAttempt(generation: generation) { req in
            let (data, resp) = try await session.data(for: req,
                delegate: rejectRedirects ? NoMediaRedirect() : nil)
            guard let http = resp as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            return (data, http)
        }
        attempt.boundedFetch = { req, limit in
            let (bytes, response) = try await session.bytes(for: req, delegate: NoMediaRedirect())
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse,
                  http.expectedContentLength <= Int64(limit) else { throw URLError(.dataLengthExceedsMaximum) }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
                data.append(byte)
            }
            return (data, http)
        }
        return attempt
        #else
        return UpstreamFetchAttempt(generation: generation) { req in
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            return (data, http)
        }
        #endif
    }

    /// Compare-and-swap the current generation. New requests immediately use the replacement;
    /// existing tasks keep the old session alive until they finish or hit their own deadline.
    @discardableResult
    func rotate(ifCurrent expectedGeneration: Int) -> Bool {
        lock.lock()
        guard generation == expectedGeneration else {
            lock.unlock()
            return false
        }
        let drainingSession = session
        generation += 1
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        lock.unlock()

        drainingSession.finishTasksAndInvalidate()
        return true
    }
}

#if DEBUG
/// Candidate requests use this per-task redirect policy before credentials can follow a redirect. Existing
/// session trust configuration remains owned by SessionBox; redirects cannot change source.
private final class NoMediaRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
#endif

/// Thread-safe holder for the playlist rewriter, populated immediately after the loopback
/// listener binds (its port — and thus the loopback base — is not known until then).
private final class RewriterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var rewriter: PlaylistRewriter?
    func set(_ r: PlaylistRewriter) { lock.lock(); rewriter = r; lock.unlock() }
    var value: PlaylistRewriter? { lock.lock(); defer { lock.unlock() }; return rewriter }
}
#endif
