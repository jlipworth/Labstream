import Foundation

/// Emby errors keep their own messages and recovery rules.
@MainActor
enum EmbyBrowseService {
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
}
