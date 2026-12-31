import Foundation

/// A parsed HTTP/1.1 request head (everything up to and including the blank line).
/// Pure and allocation-light: parsing is just a scan for the CRLFCRLF terminator and a
/// split of the lines above it. We only ever receive GET requests from AVKit (HLS), so
/// there is no request body to read.
struct HTTPRequestHead: Equatable {
    var method: String
    /// The request-target as sent, e.g. `/video/:/transcode/universal/index.m3u8?session=…`.
    var target: String
    var headers: [(name: String, value: String)]

    static func == (lhs: HTTPRequestHead, rhs: HTTPRequestHead) -> Bool {
        lhs.method == rhs.method && lhs.target == rhs.target
            && lhs.headers.map { [$0.name, $0.value] } == rhs.headers.map { [$0.name, $0.value] }
    }

    /// Case-insensitive header lookup (first match).
    func value(for name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// Parse a request head from `data`. Returns nil if the terminating blank line
    /// (`\r\n\r\n`) has not arrived yet, so the caller knows to read more.
    /// `headByteCount` is the number of bytes consumed by the head, so any trailing
    /// bytes already read can be split off.
    static func parse(_ data: Data) -> (head: HTTPRequestHead, headByteCount: Int)? {
        let terminator = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: terminator) else { return nil }
        let headBytes = data[data.startIndex..<range.lowerBound]
        guard let headText = String(data: headBytes, encoding: .utf8) else { return nil }
        let lines = headText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else { return nil }
        var headers: [(name: String, value: String)] = []
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[line.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers.append((name, value))
        }
        let head = HTTPRequestHead(method: parts[0], target: parts[1], headers: headers)
        return (head, range.upperBound - data.startIndex)
    }
}

/// A response to serialize back to AVKit. We always close the connection after one
/// response (`Connection: close`) — one request per connection keeps the loopback origin
/// trivial. Keep-alive is a later refinement, not needed for correctness.
struct HTTPResponse {
    var status: Int
    var reason: String
    var headers: [(name: String, value: String)]
    /// The whole body, or its first bytes when `rest` is set.
    var body: Data
    /// The part of the body that has not arrived yet.
    var rest: HTTPBodyRest?

    init(status: Int, reason: String, headers: [(name: String, value: String)], body: Data,
         rest: HTTPBodyRest? = nil) {
        self.status = status
        self.reason = reason
        self.headers = headers
        self.body = body
        self.rest = rest
    }

    /// Send the response through `send`, which returns once it can take more. At most one piece of
    /// the body is held here. Throws if the body fails or does not have the promised length. The
    /// caller must then break the connection, so that the client cannot take the part for the whole.
    func write(_ send: (Data) async throws -> Void) async throws {
        guard let rest else { return try await send(serialized()) }
        defer { rest.cancel() }
        var missing = rest.length
        var out = serializedHead(framing: rest.length.map { "Content-Length: \($0)" } ?? "Transfer-Encoding: chunked")
        var next: Data? = body
        while let piece = next {
            if let left = missing {
                guard piece.count <= left else { throw HTTPBodyRest.WrongLength() }
                missing = left - piece.count
                out.append(piece)
            } else if !piece.isEmpty { // An empty chunk would end the body.
                out.append(Data("\(String(piece.count, radix: 16))\r\n".utf8))
                out.append(piece)
                out.append(Data("\r\n".utf8))
            }
            if !out.isEmpty { try await send(out) }
            out = Data()
            next = try await rest.next()
            try Task.checkCancellation()
        }
        guard let missing else { return try await send(Data("0\r\n\r\n".utf8)) }
        guard missing == 0 else { throw HTTPBodyRest.WrongLength() }
    }

    func serialized() -> Data {
        var out = serializedHead(framing: "Content-Length: \(body.count)")
        out.append(body)
        return out
    }

    private func serializedHead(framing: String) -> Data {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        // Drop any upstream framing headers we are about to set ourselves.
        for (name, value) in headers
        where !["content-length", "connection", "transfer-encoding"].contains(name.lowercased()) {
            head += "\(name): \(value)\r\n"
        }
        head += "\(framing)\r\n"
        head += "Connection: close\r\n"
        head += "\r\n"
        return Data(head.utf8)
    }
}

/// The part of a response body that is still arriving.
struct HTTPBodyRest: Sendable {
    struct WrongLength: Error {}

    /// Length of the whole body, including the bytes already in `HTTPResponse.body`. Nil when the
    /// server did not say. The body is then sent in chunks, whose end marker follows once `next`
    /// reports the end. `URLSession` also reports that for a chunked answer the server cut short by
    /// closing the connection, so that one case cannot be told apart.
    let length: Int?
    /// The next bytes, or nil after the last.
    let next: @Sendable () async throws -> Data?
    /// Stop fetching. Harmless once the body has ended.
    let cancel: @Sendable () -> Void
}
