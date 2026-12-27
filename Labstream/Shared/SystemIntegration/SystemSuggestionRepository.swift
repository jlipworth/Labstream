import Foundation
import PMSKit

/// Loads what Siri and Shortcuts offer before the user types: the On Deck list on Plex, and
/// in-progress items (or Next Up when there are none) on Jellyfin and Emby.
///
/// The system asks several times during one launch, so calls that overlap or follow within
/// `lifetime` share one server request. The result belongs to one signed-in session: signing out,
/// changing account or changing server makes it unreachable, even for a request already running.
/// `ResumeContinueWatchingIntent` deliberately does not come through here, because someone asking
/// to resume needs the server's current answer.
@MainActor
final class SystemSuggestionRepository {
    typealias Now = @MainActor () -> ContinuousClock.Instant

    /// Long enough for one launch's burst, and the same as `MetadataRepository` allows a displayed
    /// item. Finishing a film in the app drops the result sooner; this limits how long progress
    /// made on another device can go unnoticed.
    static let lifetime: Duration = .seconds(10)

    /// The exact login a result belongs to. This is not the browse authority, because Plex replaces
    /// that when the account profile arrives a moment after launch, with the login unchanged. The
    /// revision tells a new login apart even when it carries the same credentials.
    private struct Login: Equatable {
        let session: BackendSession
        let clientIdentity: ClientIdentity
        let authRevision: Int

        @MainActor init?(appModel: AppModel) {
            guard let context = appModel.activeAuthenticatedBrowseSession else { return nil }
            session = context.session
            clientIdentity = context.clientIdentity
            authRevision = appModel.authSessionRevision(for: context.backend)
        }

        /// A Plex server at another of its addresses is still the same login (#687).
        static func == (a: Self, b: Self) -> Bool {
            guard a.clientIdentity == b.clientIdentity, a.authRevision == b.authRevision else { return false }
            if a.session == b.session { return true }
            return a.session.kind == .plex && b.session.kind == .plex
                && a.session.serverID != nil && a.session.serverID == b.session.serverID
                && a.session.token == b.session.token
        }
    }

    /// Finished tasks stay here as the shared result until `expiresAt`.
    private struct Entry {
        let id: UInt64
        let login: Login
        let startedAt: ContinuousClock.Instant
        let task: Task<[MediaItemEntity], Error>
        /// `nil` while the request is running.
        var expiresAt: ContinuousClock.Instant?
    }

    private let urlSession: URLSession
    private let isEnabled: @MainActor () -> Bool
    private let now: Now
    private var entry: Entry?
    private var lastID: UInt64 = 0
    /// When the server should have recorded the last playback's final position.
    private var playbackRecordedAt: ContinuousClock.Instant?

    init(urlSession: URLSession = .shared,
         notificationCenter: NotificationCenter = .default,
         isEnabled: @escaping @MainActor () -> Bool = { PlaybackPreferences.systemMediaSuggestionsEnabled() },
         now: @escaping Now = { ContinuousClock.now }) {
        self.urlSession = urlSession
        self.isEnabled = isEnabled
        self.now = now
        // Never removed: the app has one repository, and it lives as long as the process.
        _ = notificationCenter.addObserver(forName: .labstreamVideoPlaybackDidStop,
                                           object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.playbackDidStop() }
        }
    }

    /// Empty when suggestions are turned off or nobody is signed in. Throws when the request failed,
    /// was cancelled or belongs to a session that has ended, so none of those look like "no items".
    func suggestions(appModel: AppModel) async throws -> [MediaItemEntity] {
        guard isEnabled(), let login = Login(appModel: appModel) else {
            entry = nil
            return []
        }
        let task = try reusableTask(for: login) ?? start(login, appModel: appModel)
        let entities = try await SharedTaskWaiter.awaitWithoutCancelling(task)
        // Either can change while the request runs.
        guard isEnabled() else { return [] }
        guard Login(appModel: appModel) == login else { throw CancellationError() }
        return entities
    }

    private func reusableTask(for login: Login) -> Task<[MediaItemEntity], Error>? {
        guard let entry, entry.login == login else { return nil }
        let instant = now()
        if let expiresAt = entry.expiresAt, instant >= expiresAt { return nil }
        // Read before the server had the final position, and that wait is now over.
        if let playbackRecordedAt, entry.startedAt < playbackRecordedAt, instant >= playbackRecordedAt {
            return nil
        }
        return entry.task
    }

    private func start(_ login: Login, appModel: AppModel) throws -> Task<[MediaItemEntity], Error> {
        let load = try loader(for: login, appModel: appModel)
        lastID &+= 1
        let id = lastID
        let task = Task { @MainActor [weak self] in
            do {
                let entities = try await load()
                self?.finish(id)
                return entities
            } catch {
                self?.discard(id)
                throw error
            }
        }
        entry = Entry(id: id, login: login, startedAt: now(), task: task, expiresAt: nil)
        return task
    }

    private func finish(_ id: UInt64) {
        guard entry?.id == id else { return }
        entry?.expiresAt = now().advanced(by: Self.lifetime)
    }

    private func discard(_ id: UInt64) {
        guard entry?.id == id else { return }
        entry = nil
    }

    private func playbackDidStop() {
        entry = nil
        playbackRecordedAt = now().advanced(by: HomeInPlaceRefreshPolicy.afterPlaybackDelay)
    }

    /// Captures the session's credentials now, so a later account change cannot redirect the
    /// second Jellyfin or Emby request.
    private func loader(for login: Login, appModel: AppModel) throws
        -> @MainActor @Sendable () async throws -> [MediaItemEntity] {
        let backend = login.session.kind
        let server = login.session.baseURL
        let items: @MainActor @Sendable () async throws -> [MediaItem]
        switch backend {
        case .plex:
            let service = try PlexBrowseService(session: login.session,
                                                identity: login.clientIdentity,
                                                appModel: appModel)
            items = { try await service.onDeck() }
        case .jellyfin, .emby:
            let core = try MediaBrowserBrowseService(backend: backend, appModel: appModel,
                                                     session: urlSession).anyBrowseCore()
            items = {
                let resume = try await core.resumeItemsPage(parentID: nil, startIndex: 0, limit: 10).items
                guard resume.isEmpty else { return resume }
                return try await core.nextUpPage(parentID: nil, startIndex: 0, limit: 10).items
            }
        }
        return {
            try await items()
                .filter { !$0.isMusic }
                .prefix(10)
                .map { MediaItemEntity(item: $0, backend: backend, server: server) }
        }
    }
}
