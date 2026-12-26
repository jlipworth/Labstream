import Foundation
import PMSKit

/// Loads what Siri and Shortcuts offer before the user types: the On Deck list on Plex, and
/// in-progress items (or Next Up when there are none) on Jellyfin and Emby.
@MainActor
final class SystemSuggestionRepository {
    typealias Now = @MainActor () -> ContinuousClock.Instant

    private let urlSession: URLSession
    private let isEnabled: @MainActor () -> Bool

    init(urlSession: URLSession = .shared,
         notificationCenter: NotificationCenter = .default,
         isEnabled: @escaping @MainActor () -> Bool = { PlaybackPreferences.systemMediaSuggestionsEnabled() },
         now: @escaping Now = { ContinuousClock.now }) {
        self.urlSession = urlSession
        self.isEnabled = isEnabled
    }

    func suggestions(appModel: AppModel) async throws -> [MediaItemEntity] {
        guard isEnabled(), let context = appModel.activeAuthenticatedBrowseSession else { return [] }
        let items: [MediaItem]
        switch context.backend {
        case .plex:
            let service = try PlexBrowseService(session: context.session,
                                                identity: context.clientIdentity,
                                                client: appModel.client)
            items = (try? await service.onDeck()) ?? []
        case .jellyfin, .emby:
            let service = MediaBrowserBrowseService(backend: context.backend, appModel: appModel,
                                                    session: urlSession)
            let resume = (try? await service.resumeItems(limit: 10)) ?? []
            items = resume.isEmpty ? ((try? await service.nextUp(limit: 10)) ?? []) : resume
        }
        return items
            .filter { !$0.isMusic }
            .prefix(10)
            .map { MediaItemEntity(item: $0, backend: context.backend, server: context.session.baseURL) }
    }
}
