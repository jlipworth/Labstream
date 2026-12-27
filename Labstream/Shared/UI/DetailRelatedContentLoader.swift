import Foundation
import PMSKit

/// One answer for the iPhone/iPad show page.
enum ShowPageUpdate: Sendable {
    case seasons(Result<[MediaItem], any Error>)
    case details(MediaItem?)
    case episodes([MediaItem])
}

/// Backend dispatch for the extra reads the iPhone/iPad detail pages make beyond the item's own
/// metadata: the "More Like This" rail and a show's episodes for its resume action. Every read
/// degrades to an empty result so a failed or unsupported call only removes that section.
@MainActor
enum DetailRelatedContentLoader {
    static let similarLimit = 20

    /// "More Like This" for a movie or show.
    static func similar(to item: MediaItem,
                        backend: MediaBackendKind,
                        appModel: AppModel) async -> [MediaItem] {
        switch backend {
        case .plex:
            guard let service = try? PlexBrowseService(appModel: appModel) else { return [] }
            return (try? await service.similar(ratingKey: item.ratingKey, count: similarLimit)) ?? []
        case .jellyfin, .emby:
            return await MediaBrowserBrowseService(backend: backend, appModel: appModel)
                .similarItems(itemId: item.ratingKey, limit: similarLimit)
        }
    }

    /// Runs the show page's three requests together and hands over each answer as it arrives, so
    /// none waits for another or is lost when another fails (#690).
    static func loadShowPage(
        seasons: @escaping @MainActor @Sendable () async throws -> [MediaItem],
        details: @escaping @MainActor @Sendable () async -> MediaItem?,
        episodes: @escaping @MainActor @Sendable () async -> [MediaItem],
        apply: @MainActor (ShowPageUpdate) -> Void
    ) async {
        await withTaskGroup(of: ShowPageUpdate.self) { group in
            group.addTask {
                do { return .seasons(.success(try await seasons())) } catch { return .seasons(.failure(error)) }
            }
            group.addTask { .details(await details()) }
            group.addTask { .episodes(await episodes()) }
            for await update in group {
                guard !Task.isCancelled else { return }
                apply(update)
            }
        }
    }

    /// Every episode of a show with its view state, in season/episode order. `AppModel` keeps the
    /// list for a while, so returning to a show or stepping through episodes doesn't repeat it.
    static func episodes(ofShow show: MediaItem,
                         backend: MediaBackendKind,
                         appModel: AppModel) async -> [MediaItem] {
        guard let context = appModel.authenticatedBrowseSession(for: backend) else { return [] }
        let showID = show.ratingKey
        return (try? await appModel.showEpisodes.episodes(
            ofShow: showID, context: context,
            isCurrent: { [weak appModel] in
                appModel?.authenticatedBrowseSession(for: backend)?.authority == context.authority
            },
            load: {
                switch backend {
                case .plex:
                    try await PlexBrowseService(appModel: appModel).showEpisodes(ratingKey: showID)
                case .jellyfin, .emby:
                    try await MediaBrowserBrowseService(backend: backend, appModel: appModel)
                        .showEpisodes(seriesId: showID)
                }
            })) ?? []
    }
}
