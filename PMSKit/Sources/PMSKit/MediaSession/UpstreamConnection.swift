import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// App-owned upstream transport for the proxy (#33). The one thing app code *can* do that
/// AVFoundation's own media-plane pool will not: guarantee a fresh socket. On a wedge-class
/// error it rotates (rebuilds the session) once, budget-permitting, and retries — so the user
/// never has to tap Retry. A genuinely-down server exhausts the budget and the error surfaces
/// through the existing failure path instead of reconnecting forever.
///
/// `makeAttempt`/`rotate`/`now` are injected so the rotate logic is unit-testable without a live
/// `URLSession`. Every attempt carries the session generation it actually uses. Production wiring
/// (in `MediaSessionProxy`) swaps to a fresh session without cancelling healthy work on the old
/// generation; a late failure from that draining generation retries on the current session but
/// cannot rotate it again.
actor UpstreamConnection {
    private var budget: SeekRestartBudget
    private let now: @Sendable () -> TimeInterval
    private let makeAttempt: @Sendable () -> UpstreamFetchAttempt
    private let rotate: @Sendable (_ expectedGeneration: Int) -> Bool
    private(set) var rotateCount = 0

    init(budget: SeekRestartBudget,
         now: @escaping @Sendable () -> TimeInterval,
         makeAttempt: @escaping @Sendable () -> UpstreamFetchAttempt,
         rotate: @escaping @Sendable (_ expectedGeneration: Int) -> Bool) {
        self.budget = budget
        self.now = now
        self.makeAttempt = makeAttempt
        self.rotate = rotate
    }

    /// Convenience injection used by policy/proxy tests. The closure transport advances a real
    /// generation on each accepted rebuild even though it has no socket pool to replace.
    init(budget: SeekRestartBudget,
         now: @escaping @Sendable () -> TimeInterval,
         rebuild: @escaping @Sendable () -> Void,
         fetch: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        let transport = ClosureUpstreamTransport(rebuild: rebuild, fetch: fetch)
        self.init(budget: budget,
                  now: now,
                  makeAttempt: { transport.makeAttempt() },
                  rotate: { transport.rotate(ifCurrent: $0) })
    }

    /// The whole response. See `open`.
    func send(_ request: URLRequest, maximumBytes: Int? = nil) async throws -> (Data, HTTPURLResponse) {
        try await open(request, followsRedirects: maximumBytes == nil) { stream in
            try await stream.whole(upTo: maximumBytes)
        }.value
    }

    /// Start `request` and hand the response to `read`, which takes as much of the body as is needed
    /// before answering the player. Until `read` returns the player has received nothing, so a wedge
    /// can still be retried on a fresh socket. After that, report a failure to `bodyFailed`.
    ///
    /// Cancelling the calling task (the proxy stopped, or the player left) ends the request: no
    /// rotation, no retry.
    func open<Value: Sendable>(_ request: URLRequest, followsRedirects: Bool = true,
                               read: @Sendable (UpstreamStream) async throws -> Value) async throws
        -> (value: Value, generation: Int) {
        try Task.checkCancellation()
        let attempt = makeAttempt()
        do {
            return (try await attempt.open(request, followsRedirects, read), attempt.generation)
        } catch {
            // A cancelled fetch can still report a wedge-class error, so check this first.
            try Task.checkCancellation()
            let current = makeAttempt()
            if current.generation != attempt.generation {
                // Another request already rotated this failed generation. Give this request its
                // single retry on the current session without consuming budget or rotating again.
                // This applies to cancellation as well as wedge errors: a task captured just as
                // its generation began draining may observe URLSession cancellation before its
                // request was fully registered.
                return (try await current.open(request, followsRedirects, read), current.generation)
            }
            guard rotateIfWedged(error, generation: attempt.generation) else {
                throw error                        // surface; do not reconnect-storm
            }
            let retry = makeAttempt()              // one retry on the fresh socket
            return (try await retry.open(request, followsRedirects, read), retry.generation)
        }
    }

    /// A body failed after the player had received part of it. It cannot be retried here, but the
    /// player will ask again, and must not get the same silent socket. A socket the server closed is
    /// gone already, so it does not use up the budget: that happens when a player pauses for long.
    func bodyFailed(_ error: any Error, generation: Int) {
        guard !Task.isCancelled, (error as? URLError)?.code == .timedOut,
              makeAttempt().generation == generation else { return }
        _ = rotateIfWedged(error, generation: generation)
    }

    /// False if the error is not a wedge or the budget is used up.
    private func rotateIfWedged(_ error: any Error, generation: Int) -> Bool {
        guard Self.isWedge(error), case .allow = budget.requestRestart(now: now()) else { return false }
        if rotate(generation) { rotateCount += 1 }
        return true
    }

    /// Errors that indicate a poisoned/half-open socket rather than a clean HTTP error.
    private static func isWedge(_ error: Error) -> Bool {
        guard let e = error as? URLError else { return false }
        switch e.code {
        case .timedOut, .networkConnectionLost, .cannotConnectToHost,
             .notConnectedToInternet, .dnsLookupFailed, .cannotFindHost:
            return true
        default:
            return false
        }
    }
}

/// One response whose body is still arriving.
struct UpstreamStream: Sendable {
    let response: HTTPURLResponse
    /// The next bytes, or nil after the last. One caller at a time.
    let next: @Sendable () async throws -> Data?
    /// Stop the request. Harmless once it has ended.
    let cancel: @Sendable () -> Void

    func whole(upTo limit: Int?) async throws -> (Data, HTTPURLResponse) {
        (try await collect(upTo: limit), response)
    }

    /// The rest of the body, added to `start`.
    func collect(upTo limit: Int? = nil, after start: Data = Data()) async throws -> Data {
        var data = start
        if let limit, response.expectedContentLength > Int64(limit) { throw URLError(.dataLengthExceedsMaximum) }
        while let piece = try await next() {
            data.append(piece)
            if let limit, data.count > limit { throw URLError(.dataLengthExceedsMaximum) }
        }
        return data
    }
}

/// Opens requests on the exact transport generation that was current when the attempt was made.
/// Capturing the transport (rather than looking it up after an `await`) closes the race
/// between choosing a generation and creating its URLSession task.
struct UpstreamFetchAttempt: Sendable {
    let generation: Int
    /// The request, and whether it may follow a redirect on the same server.
    let start: @Sendable (URLRequest, Bool) async throws -> UpstreamStream

    /// Start the request and let `read` consume the response. The request ends if `read` throws.
    func open<Value: Sendable>(_ request: URLRequest, _ followsRedirects: Bool,
                               _ read: @Sendable (UpstreamStream) async throws -> Value) async throws -> Value {
        let stream = try await start(request, followsRedirects)
        do {
            return try await read(stream)
        } catch {
            stream.cancel()
            throw error
        }
    }

    func fetch(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await response(for: request, maximumBytes: nil)
    }

    /// The whole response. A bounded one is metadata, which must not follow a redirect.
    func response(for request: URLRequest, maximumBytes: Int?) async throws -> (Data, HTTPURLResponse) {
        try await open(request, maximumBytes == nil) { stream in
            try await stream.whole(upTo: maximumBytes)
        }
    }
}

/// A response the proxy may start to answer: a playlist or another small body in full, or the
/// first bytes of media with the rest still arriving.
struct ProxiedBody: Sendable {
    let response: HTTPURLResponse
    let data: Data
    /// Nil when `data` is the whole body.
    let rest: UpstreamStream?

    /// Playlists are read to the end, because the proxy rewrites them. Media waits for its first
    /// bytes only: they show that it is no mislabelled playlist and that the server is sending.
    static func read(_ stream: UpstreamStream, method: String) async throws -> ProxiedBody {
        let response = stream.response
        let contentType = response.value(forHTTPHeaderField: "Content-Type")
        var data = Data()
        while PlaylistRewriter.firstTag.starts(with: data), data.count < PlaylistRewriter.firstTag.count {
            guard let piece = try await stream.next() else {
                return ProxiedBody(response: response, data: data, rest: nil)
            }
            data.append(piece)
        }
        if method == "HEAD" || PlaylistRewriter.isPlaylist(contentType: contentType, body: data) {
            return ProxiedBody(response: response, data: try await stream.collect(after: data), rest: nil)
        }
        return ProxiedBody(response: response, data: data, rest: stream)
    }

    /// The length to promise the player. `URLSession` has already unpacked a compressed body, so
    /// the server's length does not apply to it.
    var length: Int? {
        if let encoding = response.value(forHTTPHeaderField: "Content-Encoding"),
           encoding.lowercased() != "identity" { return nil }
        guard let length = response.value(forHTTPHeaderField: "Content-Length").flatMap({ Int($0) }),
              length >= 0 else { return nil }
        return length
    }
}

/// The upstream side of one proxy session: hands out attempts bound to the current generation,
/// replaces a wedged generation, and is closed exactly once when its session ends.
protocol UpstreamTransport: Sendable {
    func makeAttempt() -> UpstreamFetchAttempt
    /// Replace the current generation if it is still `expectedGeneration`. Refused once closed.
    func rotate(ifCurrent expectedGeneration: Int) -> Bool
    /// End the transport. Attempts made before or after this start no new request.
    func close()
}

/// Generation source for injected transports that have no concrete URLSession to swap. Keeping
/// this behavior aligned with `SessionBox` makes stale-failure policy testable through the same
/// `UpstreamConnection` path used in production.
final class ClosureUpstreamTransport: UpstreamTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var generation = 0
    private var isClosed = false
    private let rebuild: @Sendable () -> Void
    private let fetch: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    init(rebuild: @escaping @Sendable () -> Void,
         fetch: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        self.rebuild = rebuild
        self.fetch = fetch
    }

    func makeAttempt() -> UpstreamFetchAttempt {
        lock.lock()
        let generation = generation
        lock.unlock()
        return UpstreamFetchAttempt(generation: generation) { [self] request, _ in
            guard !lock.withLock({ isClosed }) else { throw URLError(.cancelled) }
            let (data, response) = try await fetch(request)
            let pieces = PieceQueue(data)
            return UpstreamStream(response: response, next: { pieces.take() }, cancel: {})
        }
    }

    func close() {
        lock.withLock { isClosed = true }
    }

    func rotate(ifCurrent expectedGeneration: Int) -> Bool {
        lock.lock()
        guard !isClosed, generation == expectedGeneration else {
            lock.unlock()
            return false
        }
        generation += 1
        lock.unlock()
        rebuild()
        return true
    }
}

/// A body that is already complete, handed out once.
private final class PieceQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    init(_ data: Data) { self.data = data }
    func take() -> Data? { lock.withLock { defer { data = nil }; return data } }
}
