import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Finds out whether the user's server can be reached at an `http` address on the current network.
///
/// The app asks the address for its server ID once per network. Requests made in the meantime share
/// that one question and wait for its answer. With `https` the certificate already settles it.
///
/// Addresses the app has no server ID for, and all `https` addresses, are always ready.
public final class ServerAddressGate: @unchecked Sendable {
    public typealias Load = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    /// The app's gate. It does nothing until `activate()`, so tests and previews are unaffected.
    public static let shared = ServerAddressGate(isActive: false)

    /// One address, and how a server there says who it is. Jellyfin and Emby answer the same question.
    private struct Place: Hashable {
        let isPlex: Bool
        let origin: String
        let path: String
        let address: URL

        init?(_ address: URL, backend: MediaBackendID) {
            guard ServerAddressGate.needsCheck(address), let origin = ServerAddressGate.origin(address) else { return nil }
            isPlex = backend == .plex
            self.origin = origin
            path = address.path.hasSuffix("/") ? String(address.path.dropLast()) : address.path
            self.address = address
        }

        static func == (a: Self, b: Self) -> Bool {
            a.isPlex == b.isPlex && a.origin == b.origin && a.path == b.path
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(isPlex)
            hasher.combine(origin)
            hasher.combine(path)
        }
    }

    private struct Question {
        let network: Int
        let serverIDs: Set<String>
        let answer: Task<Bool, Never>
    }

    private let load: Load
    private let lock = NSLock()
    private var isActive: Bool
    /// Servers stay known while the app runs. A download can belong to one that is no longer selected, and
    /// a last request can follow a sign-out.
    private var known: [MediaBackendID: [Place: Set<String>]] = [:]
    /// Goes up when the device may have joined another network. Earlier answers no longer count.
    private var network = 0
    private var confirmedOn: [Place: Int] = [:]
    private var questions: [Place: Question] = [:]

    public init(isActive: Bool = true, load: Load? = nil) {
        self.isActive = isActive
        self.load = load ?? Self.liveLoad
    }

    public func activate() {
        lock.withLock { isActive = true }
    }

    /// Remember a server the user is signed in to, and where it can be reached.
    public func addServer(_ serverID: String?, backend: MediaBackendID, addresses: [URL]) {
        guard let serverID, !serverID.isEmpty else { return }
        lock.withLock {
            for place in addresses.compactMap({ Place($0, backend: backend) }) {
                known[backend, default: [:]][place, default: []].insert(serverID)
            }
        }
    }

    /// The device changed networks, or was asleep or in the background and may have.
    public func networkMayHaveChanged() {
        lock.withLock { network += 1 }
    }

    public func isReady(_ url: URL?) -> Bool {
        lock.withLock { placesToAsk(for: url).isEmpty }
    }

    /// Returns once `url` is ready. Throws the error of an unreachable server when another server
    /// answers, or none does, so callers treat both the same way.
    ///
    /// A network change during a question asks again. `rounds` stops an unstable network from holding a
    /// request forever.
    public func check(_ url: URL?, rounds: Int = 3) async throws {
        for _ in 0..<rounds {
            let asked = lock.withLock { placesToAsk(for: url).map(question) }
            guard let first = asked.first else { return }
            for question in asked where await question.answer.value { break }
            try Task.checkCancellation()
            guard lock.withLock({ network != first.network }) else { break }
        }
        guard isReady(url) else { throw URLError(.cannotConnectToHost) }
    }

    /// One question about an address outside the known ones, for example while signing out.
    public func confirms(serverID: String?, backend: MediaBackendID, at address: URL) async -> Bool {
        guard lock.withLock({ isActive }), let serverID, !serverID.isEmpty,
              let place = Place(address, backend: backend) else { return true }
        return await ask(place, for: [serverID])
    }

    // MARK: - Private

    /// The running question about `place`, or a new one. Call with the lock held.
    private func question(_ place: Place) -> Question {
        let serverIDs = known.values.reduce(into: Set<String>()) { $0.formUnion($1[place] ?? []) }
        if let running = questions[place], running.network == network, running.serverIDs == serverIDs { return running }
        let asked = network
        let question = Question(network: asked, serverIDs: serverIDs, answer: Task { [self] in
            let confirmed = await ask(place, for: serverIDs)
            lock.withLock {
                if confirmed { confirmedOn[place] = asked }
                if let current = questions[place], current.network == asked, current.serverIDs == serverIDs {
                    questions[place] = nil
                }
            }
            return confirmed
        })
        questions[place] = question
        return question
    }

    /// Empty when `url` is ready. Servers can share an origin under different paths, so the longest
    /// matching path decides. One of the user's servers can also have replaced another at the same
    /// address, and then either is fine. Call with the lock held.
    private func placesToAsk(for url: URL?) -> [Place] {
        guard isActive, let url, Self.needsCheck(url), let origin = Self.origin(url) else { return [] }
        let sameOrigin = Set(known.values.flatMap(\.keys)).filter { $0.origin == origin }
        let matching = sameOrigin.filter { (url.path + "/").hasPrefix($0.path + "/") }
        let candidates = matching.isEmpty ? sameOrigin : matching
        let longest = candidates.map(\.path.count).max()
        let places = candidates.filter { matching.isEmpty || $0.path.count == longest }
        return places.contains { confirmedOn[$0] == network } ? [] : Array(places)
    }

    private func ask(_ place: Place, for serverIDs: Set<String>) async -> Bool {
        do {
            let request = place.isPlex ? PlexIdentityCheck.request(at: place.address)
                : try MediaBrowserIdentityCheck.request(at: place.address)
            let (data, response) = try await load(request)
            return serverIDs.contains {
                place.isPlex
                    ? PlexIdentityCheck.confirms(serverID: $0, at: place.address, data: data, response: response)
                    : MediaBrowserIdentityCheck.confirms(serverID: $0, at: place.address, data: data, response: response)
            }
        } catch {
            return false
        }
    }

    private static func needsCheck(_ url: URL) -> Bool { url.scheme?.lowercased() == "http" }

    private static func origin(_ url: URL) -> String? {
        url.host.map { "\($0.lowercased()):\(url.port ?? 80)" }
    }

    private static let liveLoad: Load = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 5
        let session = URLSession(configuration: configuration)
        return { try await session.data(for: $0) }
    }()
}

/// Asks an address which Jellyfin or Emby server it is. The request needs no sign-in and carries no
/// account detail.
public enum MediaBrowserIdentityCheck {
    public static func request(at address: URL) throws -> URLRequest {
        try EmbyAuth.serverInfoRequest(server: address)
    }

    /// Whether the answer is a success from exactly the expected server and the host that was asked.
    public static func confirms(serverID expected: String, at address: URL, data: Data, response: URLResponse) -> Bool {
        guard !expected.isEmpty,
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let host = address.host?.lowercased(), http.url?.host?.lowercased() == host,
              let id = try? JSONDecoder().decode(EmbyServerInfo.self, from: data).id else { return false }
        return isSameServer(id, expected)
    }

    /// The same ID can be written with or without dashes.
    public static func isSameServer(_ a: String, _ b: String) -> Bool {
        func normalized(_ id: String) -> String { id.replacingOccurrences(of: "-", with: "").lowercased() }
        return !a.isEmpty && normalized(a) == normalized(b)
    }
}
