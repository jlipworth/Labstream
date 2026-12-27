import Foundation
import PMSKit

/// Thin Emby-typed compatibility facade over `MediaBrowserBrowseService`.
@MainActor
struct EmbyBrowseService {
    let appModel: AppModel
    var session: URLSession

    nonisolated init(appModel: AppModel, session: URLSession? = nil) {
        self.appModel = appModel
        self.session = session ?? appModel.mediaBrowserSession
    }

    private var service: MediaBrowserBrowseService {
        MediaBrowserBrowseService(backend: .emby, appModel: appModel, session: session)
    }

    struct UnconfirmedRejectedSession: LocalizedError {
        let retryStop: @MainActor @Sendable () async -> Bool
        var errorDescription: String? { PlaybackFailure(code: .priorSessionStopUnconfirmed).message }
    }

    enum ServiceError: Error, LocalizedError {
        case notAuthenticated
        case noPlayableItem
        case http(Int)

        var errorDescription: String? {
            switch self {
            case .notAuthenticated: return "No active Emby session."
            case .noPlayableItem: return "Emby did not return a playable item."
            case .http(let status): return "Emby server error (HTTP \(status))."
            }
        }
    }

    func items(parentId: String?,
               recursive: Bool = false,
               startIndex: Int? = nil,
               limit: Int? = nil,
               searchTerm: String? = nil,
               nameStartsWith: String? = nil,
               sortBy: String = "SortName",
               sortOrder: String = "Ascending",
               includeItemTypes: String = "Movie,Series,Season,Episode,Video",
               fields: String = EmbyLibrary.fullItemFields,
               filters: [String] = [],
               browseQuery: LibraryBrowseQuery = .default) async throws -> [MediaItem] {
        try await service.items(parentId: parentId, recursive: recursive, startIndex: startIndex,
                                limit: limit, searchTerm: searchTerm,
                                nameStartsWith: nameStartsWith, sortBy: sortBy,
                                sortOrder: sortOrder, includeItemTypes: includeItemTypes,
                                fields: fields, filters: filters, browseQuery: browseQuery)
    }

    func metadata(itemId: String) async throws -> MediaItem {
        try await service.metadata(itemId: itemId)
    }

    func playbackOpen(item: MediaItem,
                      session playbackSession: BackendSession,
                      identity: ClientIdentity,
                      maxVideoBitrateKbps: Int,
                      videoTranscodeApproved: Bool = false,
                      preferVideoCopyHLS: Bool = false,
                      resumeOffsetMs: Int? = nil,
                      mediaSourceId: String? = nil,
                      audioStreamIndex: Int? = nil,
                      subtitleStreamIndex: Int? = nil) async throws -> MediaBrowserPlaybackOpenResult {
        try await service.playbackOpen(item: item, session: playbackSession, identity: identity,
                                       maxVideoBitrateKbps: maxVideoBitrateKbps,
                                       videoTranscodeApproved: videoTranscodeApproved,
                                       preferVideoCopyHLS: preferVideoCopyHLS,
                                       resumeOffsetMs: resumeOffsetMs, mediaSourceId: mediaSourceId,
                                       audioStreamIndex: audioStreamIndex,
                                       subtitleStreamIndex: subtitleStreamIndex)
    }

    @discardableResult
    func stopActiveEncoding(playSessionId: String, session: BackendSession) async -> Bool {
        await service.stopActiveEncoding(playSessionId: playSessionId, session: session)
    }

    func browseCore() throws -> MediaBrowserBrowseCore<EmbyBrowseCoreAdapter> {
        try service.browseCore(as: EmbyFlavor.self)
    }
}
