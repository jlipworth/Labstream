// The loopback media proxy (#33 experiment) is an Apple-only path: it relies on the Network
// framework's NWListener/NWConnection. Gating it here keeps PMSKit compiling on Linux so the
// Woodpecker fleet can run `swift test` (incl. the DiagnosticRedactor privacy tests). See #115.
#if canImport(Network)
import Foundation
import Network

/// A minimal loopback HTTP/1.1 origin. Binds `127.0.0.1:0`, and for each inbound connection
/// reads exactly one request head (GET, no body — HLS), hands it to `handler`, writes the
/// response as fast as the client takes it, and closes. One request per connection keeps this trivial and is
/// correct for HLS; keep-alive is a deferred refinement.
///
/// Single use: one `start`, then `stop`. Everything the origin has running (the listener, the
/// accepted connections and their handler tasks) is recorded under `lock`, and each is recorded in
/// the same critical section that checks `isStopped`. So once `stop()` returns, no connection is
/// served, no handler starts, and every handler that was running has been cancelled (#533).
final class LoopbackOrigin: @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequestHead) async -> HTTPResponse

    private struct ActiveConnection {
        let connection: NWConnection
        var handler: Task<Void, Never>?
    }

    private let queue = DispatchQueue(label: "media-session-proxy.loopback")
    private let startState = ListenerStartState()

    private let lock = NSLock()
    private var isStopped = false
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: ActiveConnection] = [:]

    /// Accepted connections that have not finished yet.
    var openConnectionCount: Int { lock.withLock { connections.count } }

    /// Start listening and resume with the bound port once ready. Cancelling the caller, or
    /// calling `stop()` first, fails the start with `CancellationError`.
    func start(handler: @escaping Handler) async throws -> Int {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                if let completed = startState.install(cont) {
                    cont.resume(with: completed)
                    return
                }
                queue.async { self.listen(handler: handler) }
            }
        } onCancel: {
            stop()
        }
    }

    /// Stop serving. Never waits: cancellation is signalled to the handlers, not joined, so a slow
    /// server cannot hold up the caller. Safe to call more than once and at any point of a start.
    func stop() {
        lock.lock()
        isStopped = true
        let listener = listener
        let connections = connections
        self.listener = nil
        self.connections = [:]
        lock.unlock()

        startState.complete(.failure(CancellationError()))
        listener?.cancel()
        for active in connections.values {
            active.handler?.cancel()
            // Not `cancel()`: that first flushes bytes a stalled client may never read.
            active.connection.forceCancel()
        }
    }

    private func listen(handler: @escaping Handler) {
        guard !startState.isCompleted else { return }
        do {
            let params = NWParameters.tcp
            params.requiredInterfaceType = .loopback
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            let listener = try NWListener(using: params, on: .any)
            listener.newConnectionHandler = { [weak self] conn in
                guard let self else { conn.cancel(); return }
                self.handle(conn, handler: handler)
            }
            listener.stateUpdateHandler = { [startState, weak listener] stateUpdate in
                switch stateUpdate {
                case .ready:
                    if let port = listener?.port?.rawValue {
                        startState.complete(.success(Int(port)))
                    } else {
                        startState.complete(.failure(URLError(.cannotConnectToHost)))
                    }
                case .failed(let err):
                    startState.complete(.failure(err))
                default:
                    break
                }
            }
            let started = lock.withLock { () -> Bool in
                guard !isStopped else { return false }
                self.listener = listener
                // Started inside the lock so `stop()` cannot cancel it before it starts. Its
                // callbacks arrive on `queue`, which this method occupies.
                listener.start(queue: queue)
                return true
            }
            if !started { listener.cancel() }
        } catch {
            startState.complete(.failure(error))
        }
    }

    private func handle(_ conn: NWConnection, handler: @escaping Handler) {
        let accepted = lock.withLock { () -> Bool in
            guard !isStopped else { return false }
            connections[ObjectIdentifier(conn)] = ActiveConnection(connection: conn)
            conn.start(queue: queue)
            return true
        }
        guard accepted else { conn.cancel(); return }
        readHead(conn, buffer: Data()) { head in
            guard let head else { self.finish(conn); return }
            self.lock.withLock {
                // A stop that got here first has already closed the connection.
                guard !self.isStopped else { return }
                self.connections[ObjectIdentifier(conn)]?.handler = Task {
                    let response = await handler(head)
                    do {
                        try await response.write { try await Self.send($0, on: conn) }
                        self.finish(conn)
                    } catch {
                        self.abort(conn)
                    }
                }
                self.watchForHangUp(conn)
            }
        }
    }

    /// Returns once the connection has room for more, so a slow client slows the sender down.
    private static func send(_ data: Data, on conn: NWConnection) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    /// The client has nothing more to send, so the only thing to read is that it left.
    private func watchForHangUp(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [self] _, _, isComplete, error in
            if isComplete || error != nil { abort(conn) } else { watchForHangUp(conn) }
        }
    }

    /// Cut the connection without a proper end and stop its handler. Does nothing once the response
    /// was sent in full: cutting then could take bytes the client has not read yet.
    private func abort(_ conn: NWConnection) {
        guard let active = lock.withLock({ connections.removeValue(forKey: ObjectIdentifier(conn)) }) else { return }
        active.handler?.cancel()
        conn.forceCancel()
    }

    private func finish(_ conn: NWConnection) {
        _ = lock.withLock { connections.removeValue(forKey: ObjectIdentifier(conn)) }
        conn.cancel()
    }

    /// Accumulate bytes until the request head is complete (`\r\n\r\n`), then deliver it.
    private func readHead(_ conn: NWConnection, buffer: Data, done: @escaping @Sendable (HTTPRequestHead?) -> Void) {
        if let parsed = HTTPRequestHead.parse(buffer) {
            done(parsed.head)
            return
        }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
            var next = buffer
            if let data { next.append(data) }
            if let parsed = HTTPRequestHead.parse(next) {
                done(parsed.head)
            } else if isComplete || error != nil {
                done(nil)
            } else {
                self.readHead(conn, buffer: next, done: done)
            }
        }
    }
}

/// Thread-safe state for a listener-start continuation. Cancellation can happen before
/// the continuation is installed, while the listener is being constructed on its queue, or
/// after the listener has been assigned but before `.ready`; this stores the winning
/// result and resumes exactly once in every ordering.
private final class ListenerStartState: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int, Error>?
    private var completedResult: Result<Int, Error>?

    var isCompleted: Bool {
        lock.lock(); defer { lock.unlock() }
        return completedResult != nil
    }

    /// Install the checked continuation. If cancellation/failure already won, return
    /// that result so the caller can resume the just-created continuation immediately.
    func install(_ continuation: CheckedContinuation<Int, Error>) -> Result<Int, Error>? {
        lock.lock()
        if let completedResult {
            lock.unlock()
            return completedResult
        }
        self.continuation = continuation
        lock.unlock()
        return nil
    }

    /// Complete the start attempt exactly once. Later listener callbacks/cancellations no-op.
    func complete(_ result: Result<Int, Error>) {
        let continuation: CheckedContinuation<Int, Error>?
        lock.lock()
        if completedResult != nil {
            lock.unlock()
            return
        }
        completedResult = result
        continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}
#endif
