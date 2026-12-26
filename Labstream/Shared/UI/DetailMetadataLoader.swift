import Foundation
import PMSKit

/// Backend-specific metadata refresh seam for `DetailView`.
///
/// `DetailView` owns presentation state (selection clamping, watched overrides, task cancellation),
/// but the backend fetch shape is not view state. Keeping the request fan-out here makes future
/// metadata/detail decomposition smaller without touching downloads or offline playback wiring.
@MainActor
enum DetailMetadataLoader {
    struct Result {
        let item: MediaItem?
        let errorLabel: String?
        let snapshot: MetadataSnapshot?
        var error: (any Error)?

        static func success(_ item: MediaItem, snapshot: MetadataSnapshot? = nil) -> Result {
            Result(item: item, errorLabel: nil, snapshot: snapshot)
        }

        static func failure(_ errorLabel: String, error: (any Error)? = nil) -> Result {
            Result(item: nil, errorLabel: errorLabel, snapshot: nil, error: error)
        }
    }

    /// What reading an item's details means for the action that asked for them.
    enum ActionResult {
        case ready(item: MediaItem, snapshot: MetadataSnapshot?)
        /// The page still wants this item, but has no usable details. Tell the viewer.
        case failed(PlaybackFailure)
        /// The request was cancelled or belongs to an earlier item or sign-in. Stay silent.
        case superseded
    }

    /// Read an item's details from the server for an action such as Play or Mark Watched.
    /// `isCurrent` reports whether the page still shows what the action was started for.
    /// Tests can replace the server read with `read`.
    static func loadForAction(ratingKey: String,
                              backend: MediaBackendKind,
                              appModel: AppModel,
                              repository: MetadataRepository?,
                              isCurrent: () -> Bool,
                              read: (@MainActor () async throws -> MetadataSnapshot)? = nil) async -> ActionResult {
        let authority = appModel.authenticatedBrowseSession(for: backend)?.authority
        let result: Result
        if let read {
            result = await Self.result(backend: backend, read: read)
        } else {
            result = await load(ratingKey: ratingKey,
                                backend: backend,
                                appModel: appModel,
                                repository: repository,
                                policy: .authoritative)
        }
        guard !Task.isCancelled,
              isCurrent(),
              appModel.authenticatedBrowseSession(for: backend)?.authority == authority else { return .superseded }
        guard let item = result.item else {
            return isOutdated(result.error) ? .superseded : .failed(PlaybackFailure.classify(result.error))
        }
        // Shipping RootView always injects the repository, so this is a native provenance value.
        // The nil-snapshot path is retained only for isolated previews/fixtures and is still fenced
        // by the exact authority captured above.
        if let snapshot = result.snapshot {
            guard repository?.mayAuthorizeAction(snapshot,
                                                 appModel: appModel,
                                                 backend: backend,
                                                 itemID: ratingKey)
                ?? snapshot.mayAuthorizeAction(in: appModel,
                                               backend: backend,
                                               itemID: ratingKey) else {
                return .failed(PlaybackFailure.classify(nil))
            }
        }
        return .ready(item: item, snapshot: result.snapshot)
    }

    private static func isOutdated(_ error: (any Error)?) -> Bool {
        error is CancellationError
            || (error as? URLError)?.code == .cancelled
            || (error as? MetadataRepositoryError) == .authorityExpired
    }

    static func load(ratingKey: String,
                     backend: MediaBackendKind,
                     appModel: AppModel,
                     repository: MetadataRepository? = nil,
                     policy: MetadataReadPolicy = .display) async -> Result {
        if let repository {
            return await result(backend: backend) {
                try await repository.metadata(appModel: appModel,
                                              backend: backend,
                                              itemID: ratingKey,
                                              policy: policy)
            }
        }

        switch backend {
        case .jellyfin, .emby:
            if let full = try? await MediaBrowserBrowseService(backend: backend, appModel: appModel).metadata(itemId: ratingKey) {
                return .success(full)
            }
            return .failure("metadata_unavailable")

        case .plex:
            guard let service = try? PlexBrowseService(appModel: appModel) else {
                return .failure("missing_plex_server")
            }
            if let full = try? await service.metadata(ratingKey: ratingKey) {
                return .success(full)
            }
            return .failure("metadata_unavailable")
        }
    }

    private static func result(backend: MediaBackendKind,
                               read: @MainActor () async throws -> MetadataSnapshot) async -> Result {
        do {
            let snapshot = try await read()
            return .success(snapshot.item, snapshot: snapshot)
        } catch {
            return .failure(errorLabel(for: error, backend: backend), error: error)
        }
    }

    private static func errorLabel(for error: Error, backend: MediaBackendKind) -> String {
        if error is CancellationError { return "cancelled" }
        if let repositoryError = error as? MetadataRepositoryError {
            switch repositoryError {
            case .noAuthenticatedSession:
                return backend == .plex ? "missing_plex_server" : "metadata_unavailable"
            case .backendMismatch: return "metadata_backend_mismatch"
            case .authorityMismatch: return "metadata_authority_mismatch"
            case .authorityExpired: return "metadata_authority_expired"
            }
        }
        return "metadata_unavailable"
    }
}
