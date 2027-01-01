import Foundation
import Network
import Testing

/// A real HTTP/1.1 server on loopback with keep-alive. Use it when a test is about what URLSession
/// itself does, such as storing responses or reusing connections, or when the code under test owns
/// its session. A `URLProtocol` stub replaces exactly those parts.
final class TestHTTPServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        /// Path and query, as sent.
        let target: String
        let headers: [String: String]
        /// Which TCP connection carried it. Requests with the same value reused one connection.
        let connection: ObjectIdentifier

        var path: String { String(target.prefix { $0 != "?" }) }
        var name: String { path.split(separator: "/").last.map(String.init) ?? "" }
    }

    struct Response: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        /// False announces more bytes than it sends, so the client keeps waiting for the rest.
        var finishes = true
        /// Closes the connection without an answer.
        var dropsConnection = false

        init(_ text: String = "", headers: [String: String] = [:], finishes: Bool = true) {
            self.init(body: Data(text.utf8), headers: headers, finishes: finishes)
        }

        init(body: Data, headers: [String: String] = [:], finishes: Bool = true) {
            self.body = body
            self.headers = headers
            self.finishes = finishes
        }
    }

    typealias Handler = @Sendable (Request) async -> Response

    private let listener: NWListener
    private let queue = DispatchQueue(label: "test-http-server")
    private let handler: Handler
    private let lock = NSLock()
    private var received: [Request] = []
    private var connections: [NWConnection] = []
    private(set) var baseURL = URL(string: "http://127.0.0.1")!

    /// Every request so far, in the order it arrived.
    var requests: [Request] { lock.withLock { received } }
    /// How many TCP connections clients have opened.
    var connectionCount: Int { lock.withLock { connections.count } }

    init(handler: @escaping Handler) async throws {
        self.handler = handler
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        let states = AsyncStream<NWListener.State>.makeStream()
        listener.stateUpdateHandler = { states.continuation.yield($0) }
        listener.start(queue: queue)
        let limit = endAtLimit(states.continuation, waitingFor: "the test server to start")
        defer { limit.cancel() }
        for await state in states.stream {
            if case .ready = state { break }
            if case .failed(let error) = state { throw error }
            if case .waiting(let error) = state { throw error }
        }
        guard let port = listener.port?.rawValue, let url = URL(string: "http://127.0.0.1:\(port)") else {
            throw URLError(.cannotConnectToHost)
        }
        baseURL = url
    }

    func url(_ target: String) -> URL { URL(string: baseURL.absoluteString + target)! }

    func stop() {
        listener.cancel()
        lock.withLock { connections }.forEach { $0.cancel() }
    }

    deinit { stop() }

    private func accept(_ connection: NWConnection) {
        lock.withLock { connections.append(connection) }
        connection.start(queue: queue)
        read(connection, buffer: Data())
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        let end = Data("\r\n\r\n".utf8)
        if let range = buffer.range(of: end) {
            let request = Self.parse(buffer[..<range.lowerBound], connection: ObjectIdentifier(connection))
            let bodyLength = request.headers["content-length"].flatMap(Int.init) ?? 0
            let rest = buffer[range.upperBound...]
            if rest.count >= bodyLength {
                lock.withLock { received.append(request) }
                let next = Data(rest.dropFirst(bodyLength))
                Task { [weak self, handler] in
                    let response = await handler(request)
                    self?.send(response, on: connection, next: next)
                }
                return
            }
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let data, !data.isEmpty, error == nil else {
                if complete || error != nil { connection.cancel() }
                return
            }
            self?.read(connection, buffer: buffer + data)
        }
    }

    private func send(_ response: Response, on connection: NWConnection, next: Data) {
        guard !response.dropsConnection else { return connection.cancel() }
        let length = response.body.count + (response.finishes ? 0 : 1_000_000)
        var head = "HTTP/1.1 \(response.status) Test\r\nContent-Length: \(length)\r\n"
        for (name, value) in response.headers { head += "\(name): \(value)\r\n" }
        connection.send(content: Data((head + "\r\n").utf8) + response.body, completion: .contentProcessed { [weak self] error in
            guard error == nil else { return connection.cancel() }
            self?.read(connection, buffer: next)
        })
    }

    private static func parse(_ head: Data, connection: ObjectIdentifier) -> Request {
        let lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ")
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return Request(method: start.first.map(String.init) ?? "", target: start.count > 1 ? String(start[1]) : "",
                       headers: headers, connection: connection)
    }
}
