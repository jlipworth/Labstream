import Foundation
import PMSKit

/// Follows everything this app sends that can change a watched mark or a resume point on a server.
/// A kept episode list is only usable while `value` is the one it was requested under.
@MainActor
final class WatchStateRevision {
    static let shared = WatchStateRevision()

    private(set) var value: UInt64 = 0
    private var unfinished = 0
    var isChanging: Bool { unfinished > 0 }

    func beginChange() {
        unfinished += 1
        value &+= 1
    }

    /// Also after a failure: the server may have applied a request that timed out.
    func endChange() {
        unfinished -= 1
        value &+= 1
    }
}

/// Keeps the episode lists of the last few shows, for Resume on the show page and Previous/Next on
/// Apple TV episode pages (#690).
///
/// A list carries watched marks and resume points. `MetadataRepository` patches the one item that
/// changed, but marking a season or show changes many episodes, and the server also moves resume
/// points and view dates. So any change drops every list, and the next page asks the server again.
/// Changes made by another app are picked up once `maximumAge` has passed.
@MainActor
final class ShowEpisodeRepository {
    typealias Load = @MainActor @Sendable () async throws -> [MediaItem]

    static let maximumAge: Duration = .seconds(300)
    static let maximumShows = 8
    /// Across all kept shows. A longer list is still returned, but not kept.
    static let maximumEpisodes = 5_000
    /// Two seconds.
    private static let changeWaitSteps = 40

    private struct Key: Hashable {
        let backend: MediaBackendKind
        let authority: BrowseSessionAuthority
        let showID: String
    }

    private struct Kept {
        let key: Key
        let episodes: [MediaItem]
        let requestedAt: ContinuousClock.Instant
        let revision: UInt64
    }

    private struct Flight {
        let id: UInt64
        let address: URL
        let revision: UInt64
        let task: Task<[MediaItem], Error>
    }

    let watchState: WatchStateRevision
    private let now: @MainActor () -> ContinuousClock.Instant
    /// Least recently used first.
    private var kept: [Kept] = []
    private var flights: [Key: Flight] = [:]
    private var nextFlightID: UInt64 = 0

    /// The clock keeps running while the device sleeps, so an old list can't outlive a night's sleep.
    init(watchState: WatchStateRevision = .shared,
         now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.watchState = watchState
        self.now = now
    }

    var keptEpisodeCounts: [Int] { kept.map(\.episodes.count) }

    /// The show's episodes, from the kept list or from one request shared by every caller. Leaving
    /// the page doesn't stop that request, so coming back can use its result.
    func episodes(ofShow showID: String,
                  context: AuthenticatedBrowseSessionContext,
                  isCurrent: @escaping @MainActor @Sendable () -> Bool,
                  load: @escaping Load) async throws -> [MediaItem] {
        let key = Key(backend: context.backend, authority: context.authority, showID: showID)
        var episodes: [MediaItem] = []
        // Ask once more if something changed during the request. Not in a loop: a video playing in
        // another window reports every few seconds.
        for _ in 0..<2 {
            try await waitForChanges()
            guard isCurrent() else { throw CancellationError() }
            if let list = keptEpisodes(for: key) { return list }
            let revision = watchState.value
            do {
                episodes = try await SharedTaskWaiter.awaitWithoutCancelling(
                    flight(for: key, address: context.session.baseURL, revision: revision, isCurrent: isCurrent, load: load))
            } catch where !episodes.isEmpty && !(error is CancellationError) {
                break // The first answer is better than none.
            }
            if watchState.value == revision { break }
        }
        guard isCurrent() else { throw CancellationError() }
        return episodes
    }

    /// Sign-out, or a server or account change.
    func removeAll(for backend: MediaBackendKind) {
        kept.removeAll { $0.key.backend == backend }
        for (key, flight) in flights where key.backend == backend {
            flight.task.cancel()
            flights[key] = nil
        }
    }

    /// Closing the player sends the position and then the watched mark, while the page behind it is
    /// already loading. Give them time to arrive, but don't hold the page for a server that hangs.
    private func waitForChanges() async throws {
        for _ in 0..<Self.changeWaitSteps where watchState.isChanging {
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func keptEpisodes(for key: Key) -> [MediaItem]? {
        let instant = now()
        kept.removeAll {
            $0.revision != watchState.value || $0.requestedAt.duration(to: instant) >= Self.maximumAge
        }
        guard let index = kept.firstIndex(where: { $0.key == key }) else { return nil }
        let list = kept.remove(at: index)
        kept.append(list)
        return list.episodes
    }

    private func flight(for key: Key, address: URL, revision: UInt64,
                        isCurrent: @escaping @MainActor @Sendable () -> Bool,
                        load: @escaping Load) -> Task<[MediaItem], Error> {
        // A Plex server can move (#687) while a request hangs at its old address. Ask the new one then.
        if let flight = flights[key], flight.revision == revision, flight.address == address { return flight.task }
        nextFlightID &+= 1
        let id = nextFlightID
        let requestedAt = now()
        let task = Task { @MainActor [weak self] in
            defer { if self?.flights[key]?.id == id { self?.flights[key] = nil } }
            let episodes = try await load()
            try Task.checkCancellation()
            if let self, self.flights[key]?.id == id, isCurrent() {
                self.keep(Kept(key: key, episodes: episodes, requestedAt: requestedAt, revision: revision))
            }
            return episodes
        }
        flights[key] = Flight(id: id, address: address, revision: revision, task: task)
        return task
    }

    private func keep(_ list: Kept) {
        kept.removeAll { $0.key == list.key }
        // An empty answer may come from a library that is still being scanned.
        guard list.revision == watchState.value, !watchState.isChanging, !list.episodes.isEmpty,
              list.episodes.count <= Self.maximumEpisodes else { return }
        kept.append(list)
        while kept.count > Self.maximumShows
                || kept.reduce(0, { $0 + $1.episodes.count }) > Self.maximumEpisodes {
            kept.removeFirst()
        }
    }
}
