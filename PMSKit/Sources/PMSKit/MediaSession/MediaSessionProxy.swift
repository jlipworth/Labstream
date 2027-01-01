// Apple-only: depends on LoopbackOrigin (Network framework). Gated so PMSKit builds on Linux
// for CI. The app (Apple-only) always has canImport(Network) == true. See LoopbackOrigin / #115.
#if canImport(Network)
import Foundation

/// Player-agnostic loopback media forwarder. It interposes an app-owned HTTP origin between
/// a renderer and an already-resolved HLS stream so the media plane can rotate a wedged
/// upstream socket and rewrite playlists. Plex playback decisions and stream starts are owned
/// by `PlaybackController`, not this proxy; keep this type stream-only.
public actor MediaSessionProxy {
    /// Everything one `standUpLoopback` owns. Nothing here is shared between opens, so a late
    /// handler or stop of an old open cannot reach a newer one.
    private struct Session {
        let origin = LoopbackOrigin()
        let transport: any UpstreamTransport
        let connection: UpstreamConnection

        /// Stop serving, then release the upstream. Neither step waits. The origin goes first so
        /// that a handler whose fetch this ends does not answer the player with a 502.
        func end() {
            origin.stop()
            transport.close()
        }
    }

    private let makeTransport: @Sendable () -> any UpstreamTransport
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
    private var current: (handle: MediaSessionHandle, session: Session)?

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
        // A box so a rotate can swap the session that fetches read (the one thing
        // AVFoundation's own media-plane pool won't do — guarantee a fresh socket).
        self.init(makeTransport: {
                      SessionBox(config: PlexSessionConfiguration.mediaUpstream(timeout: timeout),
                                 delegate: trustDelegate, rejectRedirects: p7HDR10Fallback)
                  },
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
        self.init(makeTransport: { ClosureUpstreamTransport(rebuild: {}, fetch: upstreamFetch) },
                  strippedPlaylistQueryItemNames: strippedPlaylistQueryItemNames,
                  injectedPlaylistStartTimeOffsetSeconds: injectedPlaylistStartTimeOffsetSeconds,
                  dolbyVisionInjection: dolbyVisionInjection,
                  p7HDR10Fallback: p7HDR10Fallback,
                  extraUpstreamHeaders: extraUpstreamHeaders,
                  now: now)
    }

    private init(makeTransport: @escaping @Sendable () -> any UpstreamTransport,
                 strippedPlaylistQueryItemNames: Set<String>,
                 injectedPlaylistStartTimeOffsetSeconds: Double?,
                 dolbyVisionInjection: MediaSessionDolbyVisionInjection?,
                 p7HDR10Fallback: Bool,
                 extraUpstreamHeaders: [String: String],
                 now: @escaping @Sendable () -> TimeInterval) {
        self.makeTransport = makeTransport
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
        self.makeTransport = {
            SessionBox(config: PlexSessionConfiguration.mediaUpstream(timeout: timeout),
                       delegate: trustDelegate)
        }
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
        // Re-open reuses this proxy: end any prior session before binding a fresh one.
        endCurrent()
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
        let transport = makeTransport()
        let conn = UpstreamConnection(
            budget: SeekRestartBudget(cooldownSeconds: 5, burstLimit: 3, burstWindowSeconds: 60),
            now: now,
            makeAttempt: { transport.makeAttempt() },
            rotate: { transport.rotate(ifCurrent: $0) })
        let session = Session(transport: transport, connection: conn)

        let rewriterBox = RewriterBox()
        #if DEBUG
        let p7Session = p7HDR10Fallback ? P7HDR10Session(playlist: streamURL) : nil
        #endif
        let port: Int
        do {
            port = try await session.origin.start { [mapper, conn, rewriterBox, extraUpstreamHeaders] head in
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
            session.end()
            throw error
        }

        guard let loopbackBase = URL(string: "http://127.0.0.1:\(port)"),
              let localURL = Self.loopbackURL(forStream: streamURL, base: loopbackBase) else {
            session.end()
            throw URLError(.badURL)
        }
        rewriterBox.set(PlaylistRewriter(upstreamBase: upstreamBase,
                                         loopbackBase: loopbackBase,
                                         strippedQueryItemNames: strippedPlaylistQueryItemNames,
                                         injectedStartTimeOffsetSeconds: injectedPlaylistStartTimeOffsetSeconds,
                                         dolbyVisionInjection: dolbyVisionInjection))

        // Another open may have completed during the await. This one replaces it.
        endCurrent()
        generationCounter += 1
        let handle = MediaSessionHandle(localURL: localURL, generation: generationCounter)
        current = (handle, session)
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

    /// End the session `generation` names. When this returns no connection is served, no request
    /// goes upstream, running handlers are cancelled and the upstream `URLSession` is invalidated.
    /// It does not wait for the server. A stale or repeated generation is ignored.
    public func stop(generation: Int) async {
        guard current?.handle.generation == generation else { return }
        endCurrent()
    }

    /// An owner that drops the proxy without stopping it must not leak the session either.
    deinit { current?.session.end() }

    private func endCurrent() {
        current?.session.end()
        current = nil
    }

    #if DEBUG
    func status() async -> MediaSessionStatus {
        let open = current
        return MediaSessionStatus(generation: open?.handle.generation ?? 0,
                                  isOpen: open != nil,
                                  rotateCount: await open?.session.connection.rotateCount ?? 0,
                                  openConnections: open?.session.origin.openConnectionCount ?? 0)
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

    private static func forwardResponse(_ resp: HTTPURLResponse, body: Data, rest: HTTPBodyRest? = nil) -> HTTPResponse {
        // Forward upstream response headers except framing/encoding ones we (re)compute.
        // Notably preserves Content-Range/Accept-Ranges so 206 range responses stay valid;
        // body length is set again by `HTTPResponse`.
        let drop: Set<String> = ["content-length", "connection", "transfer-encoding", "content-encoding"]
        var headers: [(name: String, value: String)] = []
        for (k, v) in resp.allHeaderFields {
            guard let name = k as? String, let value = v as? String,
                  !drop.contains(name.lowercased()) else { continue }
            headers.append((name, value))
        }
        return HTTPResponse(status: resp.statusCode, reason: Self.reason(resp.statusCode),
                            headers: headers, body: body, rest: rest)
    }

    /// Pass media on as it arrives: the player gives up on a segment after 3 silent seconds (#822).
    private static func forwardStream(_ body: ProxiedBody, rest: UpstreamStream, connection: UpstreamConnection,
                                      generation: Int) -> HTTPResponse {
        forwardResponse(body.response, body: body.data, rest: HTTPBodyRest(length: body.length, next: {
            do {
                return try await rest.next()
            } catch {
                await connection.bodyFailed(error, generation: generation)
                throw error
            }
        }, cancel: rest.cancel))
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
            let (body, generation) = try await connection.open(req) {
                try await ProxiedBody.read($0, method: head.method)
            }
            let resp = body.response
            // The redirect rule refused this one, and AVPlayer would follow it by itself.
            guard resp.value(forHTTPHeaderField: "Location") == nil || !(300..<400).contains(resp.statusCode) else {
                body.rest?.cancel()
                return HTTPResponse(status: 502, reason: "Bad Gateway", headers: [], body: Data())
            }
            if let rest = body.rest {
                return forwardStream(body, rest: rest, connection: connection, generation: generation)
            }
            let contentType = resp.value(forHTTPHeaderField: "Content-Type")
            return forwardResponse(resp, body: rewriter?.rewrite(body.data, contentType: contentType) ?? body.data)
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
            if resource == .segment {
                let (body, generation) = try await connection.open(req) {
                    try await ProxiedBody.read($0, method: head.method)
                }
                guard body.response.url == upstreamURL, [200, 206].contains(body.response.statusCode) else {
                    body.rest?.cancel()
                    throw P7HDR10Playlist.Rejection.unsupported
                }
                // Byte-identical media, including original RPU/EL NALs. Redirects
                // must not escape through a Location response to AVPlayer either.
                guard let rest = body.rest else { return forwardResponse(body.response, body: body.data) }
                return forwardStream(body, rest: rest, connection: connection, generation: generation)
            }
            let limit: Int? = resource == .initialization ? 1_048_576 : 262_144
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
                break // Answered above.
            }
            let contentType = resp.value(forHTTPHeaderField: "Content-Type")
            return forwardResponse(resp, body: rewriter?.rewrite(data, contentType: contentType) ?? data)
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

/// Owns the live upstream `URLSession` of one proxy session: a rotate swaps it without disturbing
/// callers, and `close` releases it. A `URLSession` lives until it is invalidated, so each one made
/// here is invalidated exactly once, by the rotate or the close that takes it out of `session`.
///
/// Request tasks are created and resumed under `lock`. A task therefore never starts on an
/// invalidated session (which `URLSession` treats as a programming error), and none starts after
/// `close()` returns.
final class SessionBox: UpstreamTransport, @unchecked Sendable {
    private let config: URLSessionConfiguration
    /// How long a request may wait for the server without receiving anything.
    private let silenceLimit: TimeInterval
    private let delegate: URLSessionDelegate?
    #if DEBUG
    private let rejectRedirects: Bool
    private let canSuspend: Bool
    #endif
    private let lock = NSLock()
    /// Nil once closed.
    private var session: URLSession?
    private var generation = 0

    #if DEBUG
    /// `canSuspend` is false only in tests, to act as a `URLSession` that ignores every suspend.
    init(config: URLSessionConfiguration, delegate: URLSessionDelegate?, rejectRedirects: Bool = false,
         canSuspend: Bool = true) {
        self.canSuspend = canSuspend
        (self.config, silenceLimit) = Self.untimed(config)
        self.delegate = delegate
        self.rejectRedirects = rejectRedirects
        self.session = URLSession(configuration: self.config, delegate: delegate, delegateQueue: nil)
    }
    #else
    init(config: URLSessionConfiguration, delegate: URLSessionDelegate?) {
        (self.config, silenceLimit) = Self.untimed(config)
        self.delegate = delegate
        self.session = URLSession(configuration: self.config, delegate: delegate, delegateQueue: nil)
    }
    #endif

    /// `URLSession` can time a request out while it is suspended for a player that has paused. So its
    /// own limits are lifted, and `StreamReceiver` applies the request limit while it waits for the server.
    private static func untimed(_ config: URLSessionConfiguration) -> (URLSessionConfiguration, TimeInterval) {
        let limit = config.timeoutIntervalForRequest
        let untimed = config.copy() as! URLSessionConfiguration
        untimed.timeoutIntervalForRequest = noLimit
        untimed.timeoutIntervalForResource = noLimit
        return (untimed, limit)
    }

    private static let noLimit: TimeInterval = 7 * 24 * 3600

    func makeAttempt() -> UpstreamFetchAttempt {
        let generation = lock.withLock { self.generation }
        return UpstreamFetchAttempt(generation: generation) { [self] request, followsRedirects in
            #if DEBUG
            let followsRedirects = followsRedirects && !rejectRedirects
            #endif
            return try await start(request, generation: generation, followsRedirects: followsRedirects)
        }
    }

    /// Start `request` on `generation`'s session and return once the response head has arrived. The
    /// request is cancelled with the caller. Throws `.cancelled` without making a task if that
    /// session was already replaced or closed.
    private func start(_ request: URLRequest, generation: Int, followsRedirects: Bool) async throws -> UpstreamStream {
        #if !DEBUG
        let canSuspend = true
        #endif
        // A blocked receiver holds up everything on its session, so new requests get another one.
        let receiver = StreamReceiver(followsRedirects: followsRedirects, silenceLimit: silenceLimit,
                                      canSuspend: canSuspend) { [weak self] in self?.rotate(ifCurrent: generation) }
        var request = request
        request.timeoutInterval = Self.noLimit
        let response = try await withTaskCancellationHandler {
            let started = lock.withLock { [request] () -> Bool in
                guard let session, generation == self.generation else { return false }
                return receiver.start(on: session.delegateQueue) { session.dataTask(with: request) }
            }
            guard started else { throw URLError(.cancelled) }
            return try await receiver.head()
        } onCancel: {
            receiver.cancel()
        }
        return UpstreamStream(response: response, next: { try await receiver.next() }, cancel: { receiver.cancel() })
    }

    /// Compare-and-swap the current generation. New requests immediately use the replacement;
    /// existing tasks keep the old session alive until they finish or hit their own deadline.
    @discardableResult
    func rotate(ifCurrent expectedGeneration: Int) -> Bool {
        lock.lock()
        guard let drainingSession = session, generation == expectedGeneration else {
            lock.unlock()
            return false
        }
        generation += 1
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        lock.unlock()

        drainingSession.finishTasksAndInvalidate()
        return true
    }

    /// Cancel the current session's requests and release it. A session a rotate replaced is
    /// already draining: it is released when its last request ends, which cancelling the proxy's
    /// handlers brings about.
    func close() {
        lock.lock()
        let closing = session
        session = nil
        lock.unlock()
        closing?.invalidateAndCancel()
    }
}

/// Receives one response and hands its body to one reader. When the reader falls behind, the request
/// is suspended, so a slow player slows the server down instead of filling memory.
///
/// `URLSession` sometimes ignores a suspend and downloads on to the end: in 34 of 1500 stalls when
/// suspending inside the callback and resuming from the reader, in 1 of 1500 when both go through the
/// delegate queue as here (#822). So there is a hard limit too, at which the callback blocks.
///
/// The session calls the delegate methods on its serial queue and always ends with
/// `didCompleteWithError`.
private final class StreamReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// Unread bytes that suspend the request. What the system has already read still arrives.
    private static let highWater = 1 << 20
    /// Unread bytes that block the delegate queue, far above what arrives after a suspend that worked.
    private static let hardLimit = 8 << 20

    private let followsRedirects: Bool
    private let silenceLimit: TimeInterval
    private let canSuspend: Bool
    private let onBlock: @Sendable () -> Void
    private let lock = NSLock()
    private let room = DispatchSemaphore(value: 0)
    private var queue: OperationQueue?
    private var task: URLSessionDataTask?
    private var isBlocked = false
    private var isCancelled = false
    private var isSuspended = false
    private var response: HTTPURLResponse?
    private var unread = Data()
    private var end: Result<Void, any Error>?
    private var headWaiter: CheckedContinuation<HTTPURLResponse, any Error>?
    private var bodyWaiter: CheckedContinuation<Data?, any Error>?

    /// When the current waiter began to wait. Time in which the player is not reading never counts.
    private var waitingSince = DispatchTime.now()
    private var isDeadlineArmed = false

    init(followsRedirects: Bool, silenceLimit: TimeInterval, canSuspend: Bool, onBlock: @escaping @Sendable () -> Void) {
        self.canSuspend = canSuspend
        self.onBlock = onBlock
        self.followsRedirects = followsRedirects
        self.silenceLimit = silenceLimit
    }

    /// Make and resume the task, unless already cancelled.
    func start(on queue: OperationQueue, _ make: () -> URLSessionDataTask) -> Bool {
        lock.withLock {
            guard !isCancelled else { return false }
            let task = make()
            self.queue = queue
            task.delegate = self
            self.task = task
            task.resume()
            return true
        }
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        unblock()
        let task = task
        lock.unlock()
        // The waiters are resumed by the completion this brings about.
        task?.cancel()
    }

    func head() async throws -> HTTPURLResponse {
        try await withCheckedThrowingContinuation { continuation in
            let ready = lock.withLock { () -> Result<HTTPURLResponse, any Error>? in
                if let response { return .success(response) }
                if let end { return .failure(Self.failure(end)) }
                headWaiter = continuation
                startWaiting()
                return nil
            }
            if let ready { continuation.resume(with: ready) }
        }
    }

    func next() async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ready = lock.withLock { () -> Result<Data?, any Error>? in
                    if !unread.isEmpty {
                        defer { unread = Data() }
                        unblock()
                        if isSuspended, let task { queue?.addOperation { task.resume() } }
                        isSuspended = false
                        return .success(unread)
                    }
                    if let end { return end.map { nil } }
                    bodyWaiter = continuation
                    startWaiting()
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            cancel()
        }
    }

    /// Call with the lock held.
    private func unblock() {
        if isBlocked { room.signal() }
        isBlocked = false
    }

    /// Call with the lock held.
    private func startWaiting() {
        waitingSince = .now()
        if !isDeadlineArmed { armDeadline() }
    }

    /// Call with the lock held. One check at a time is scheduled, however many pieces arrive.
    private func armDeadline() {
        isDeadlineArmed = true
        DispatchQueue.global().asyncAfter(deadline: waitingSince + silenceLimit) { [weak self] in self?.checkDeadline() }
    }

    private func checkDeadline() {
        lock.lock()
        isDeadlineArmed = false
        guard headWaiter != nil || bodyWaiter != nil else { return lock.unlock() }
        guard waitingSince + silenceLimit <= .now() else {
            armDeadline()
            return lock.unlock()
        }
        let task = task
        isCancelled = true // Nobody reads what may still arrive.
        finishAndUnlock(.failure(URLError(.timedOut)))
        task?.cancel()
    }

    /// Call with the lock held, so that nothing can arrive between a decision to end and the end. The
    /// first end counts: cancelling a timed-out request ends it a second time.
    private func finishAndUnlock(_ result: Result<Void, any Error>) {
        let end = end ?? result
        self.end = end
        let (head, body) = (headWaiter, bodyWaiter)
        (headWaiter, bodyWaiter) = (nil, nil)
        lock.unlock()
        head?.resume(throwing: Self.failure(end))
        body?.resume(with: end.map { nil })
    }

    private static func failure(_ end: Result<Void, any Error>) -> any Error {
        if case .failure(let error) = end { return error }
        return URLError(.badServerResponse)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard followsRedirects else { return completionHandler(nil) }
        ServerRedirectPolicy.shared.urlSession(session, task: task, willPerformHTTPRedirection: response,
                                               newRequest: request, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else { return completionHandler(.cancel) }
        let waiter = lock.withLock {
            self.response = http
            defer { headWaiter = nil }
            return headWaiter
        }
        waiter?.resume(returning: http)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if let waiter = bodyWaiter {
            bodyWaiter = nil
            lock.unlock()
            return waiter.resume(returning: data)
        }
        guard !isCancelled else { return lock.unlock() }
        unread.append(data)
        if canSuspend, unread.count >= Self.highWater, !isSuspended {
            isSuspended = true
            // Queued under the lock, so suspends and resumes keep their order.
            queue?.addOperation { dataTask.suspend() }
        }
        isBlocked = unread.count >= Self.hardLimit
        let blocks = isBlocked
        lock.unlock()
        guard blocks else { return }
        NSLog("MediaSessionProxy: suspend had no effect, holding the session at %d unread bytes (#822)", Self.hardLimit)
        onBlock()
        room.wait()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        self.task = nil
        finishAndUnlock(error.map { .failure($0) } ?? .success(()))
    }
}

/// Thread-safe holder for the playlist rewriter, populated immediately after the loopback
/// listener binds (its port — and thus the loopback base — is not known until then).
private final class RewriterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var rewriter: PlaylistRewriter?
    func set(_ r: PlaylistRewriter) { lock.lock(); rewriter = r; lock.unlock() }
    var value: PlaylistRewriter? { lock.lock(); defer { lock.unlock() }; return rewriter }
}
#endif
