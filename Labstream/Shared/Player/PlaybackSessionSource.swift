import Foundation
import PMSKit

/// Immutable Plex authority needed for one playback controller lifetime.
struct PlexPlaybackSession {
    let server: URL
    let token: String
    let machineIdentifier: String?
    let initialResumeMsOverride: Int?

    init(server: URL,
         token: String,
         machineIdentifier: String? = nil,
         initialResumeMsOverride: Int? = nil) {
        self.server = server
        self.token = token
        self.machineIdentifier = machineIdentifier
        self.initialResumeMsOverride = initialResumeMsOverride
    }
}

/// Immutable local-file authority and side assets for one offline playback controller.
struct OfflinePlaybackSession {
    let fileURL: URL
    let textSubtitles: [OfflineTextSubtitleTrack]
    let chapterImageURLs: [Int: URL]
    let onPlaybackProgress: ((Int, Int?) -> Void)?
    let onPlaybackObserved: (() -> Void)?
    let onPlaybackClose: ((Int, Int?) -> Void)?

    init(fileURL: URL,
         textSubtitles: [OfflineTextSubtitleTrack] = [],
         chapterImageURLs: [Int: URL] = [:],
         onPlaybackProgress: ((Int, Int?) -> Void)? = nil,
         onPlaybackObserved: (() -> Void)? = nil,
         onPlaybackClose: ((Int, Int?) -> Void)? = nil) {
        self.fileURL = fileURL
        self.textSubtitles = textSubtitles
        self.chapterImageURLs = chapterImageURLs
        self.onPlaybackProgress = onPlaybackProgress
        self.onPlaybackObserved = onPlaybackObserved
        self.onPlaybackClose = onPlaybackClose
    }

    var subtitleBaseURL: URL {
        fileURL.deletingLastPathComponent()
    }
}

/// Result of reopening an already-negotiated Jellyfin/Emby stream.
struct RemoteStreamOpenResult {
    let url: URL
    let headers: [String: String]
    let playSessionId: String?
    let mediaSourceId: String?
    let sourceMetadata: MediaBrowserPlaybackSourceMetadata?
    let playMethod: MediaBrowserPlayMethod?
    let transcodeReasons: [String]?
    let onStop: (() -> Void)?
    let onStopAndWait: (() async -> Void)?
    let onStopAcknowledged: (() async -> Bool)?

    /// A canceled preparation task must still deliver the exact-session server DELETE.
    @MainActor
    func stopAndWaitIgnoringCancellation() async {
        if let onStopAcknowledged {
            _ = await Task { await onStopAcknowledged() }.value
        } else if let onStopAndWait {
            await Task { await onStopAndWait() }.value
        } else {
            onStop?()
        }
    }

    init(url: URL,
         headers: [String: String],
         playSessionId: String? = nil,
         mediaSourceId: String? = nil,
         sourceMetadata: MediaBrowserPlaybackSourceMetadata? = nil,
         playMethod: MediaBrowserPlayMethod? = nil,
         transcodeReasons: [String]? = nil,
         onStop: (() -> Void)? = nil,
         onStopAndWait: (() async -> Void)? = nil,
         onStopAcknowledged: (() async -> Bool)? = nil) {
        self.url = url
        self.headers = headers
        self.playSessionId = playSessionId
        self.mediaSourceId = mediaSourceId
        self.sourceMetadata = sourceMetadata
        self.playMethod = playMethod
        self.transcodeReasons = transcodeReasons
        self.onStop = onStop
        self.onStopAndWait = onStopAndWait
        self.onStopAcknowledged = onStopAcknowledged
    }
}

struct RemoteStreamReopenRequest: Sendable {
    let offsetMs: Int
    let bitrateKbps: Int
    let videoTranscodeApproved: Bool
    let preferVideoCopyHLS: Bool
    let audioStreamIndex: Int?
    let subtitleStreamIndex: Int?

    init(offsetMs: Int,
         bitrateKbps: Int,
         videoTranscodeApproved: Bool = false,
         preferVideoCopyHLS: Bool = false,
         audioStreamIndex: Int? = nil,
         subtitleStreamIndex: Int? = nil) {
        self.offsetMs = offsetMs
        self.bitrateKbps = bitrateKbps
        self.videoTranscodeApproved = videoTranscodeApproved
        self.preferVideoCopyHLS = preferVideoCopyHLS
        self.audioStreamIndex = audioStreamIndex
        self.subtitleStreamIndex = subtitleStreamIndex
    }
}

typealias RemoteStreamReopener = (RemoteStreamReopenRequest) async throws -> RemoteStreamOpenResult

/// Cohesive current state for one negotiated Jellyfin/Emby playback session.
///
/// Reopens replace the mutable stream/progress facts in place. Keeping them under the typed
/// `.mediaBrowser` source prevents a controller from representing a remote URL without the
/// matching reopener, progress authority, and cleanup callback.
@MainActor
final class MediaBrowserPlaybackSession {
    let initialStreamURL: URL
    let backend: MediaBackendID
    let backendLabel: String
    let reopener: RemoteStreamReopener

    var httpHeaders: [String: String]
    var sourceMetadata: MediaBrowserPlaybackSourceMetadata?
    var playMethod: MediaBrowserPlayMethod?
    var transcodeReasons: [String]
    var playSessionID: String?
    var progressSession: MediaBrowserPlaybackProgressSession?
    var onStop: (() -> Void)?
    var onStopAndWait: (() async -> Void)?
    var onStopAcknowledged: (() async -> Bool)?
    var didStop = false
    /// The stop a consent request sent for this session, and whether it was confirmed. A request
    /// that replaces it waits for it, and a failure tracks it. Meaningful only while `didStop`.
    var consentStop: Task<Bool, Never>?

    init(streamURL: URL,
         backend: MediaBackendID? = nil,
         backendLabel: String,
         httpHeaders: [String: String],
         playSessionID: String,
         sourceMetadata: MediaBrowserPlaybackSourceMetadata,
         playMethod: MediaBrowserPlayMethod,
         transcodeReasons: [String],
         progressSession: MediaBrowserPlaybackProgressSession?,
         onStop: @escaping () -> Void,
         reopener: @escaping RemoteStreamReopener,
         onStopAndWait: (() async -> Void)? = nil,
         onStopAcknowledged: (() async -> Bool)? = nil) {
        self.initialStreamURL = streamURL
        self.backend = backend
            ?? MediaBackendID.allCases.first(where: {
                $0.displayName.caseInsensitiveCompare(backendLabel) == .orderedSame
            })
            ?? .jellyfin
        self.backendLabel = backendLabel
        self.httpHeaders = httpHeaders
        self.playSessionID = playSessionID
        self.sourceMetadata = sourceMetadata
        self.playMethod = playMethod
        self.transcodeReasons = transcodeReasons
        self.progressSession = progressSession
        self.onStop = onStop
        self.onStopAndWait = onStopAndWait
        self.onStopAcknowledged = onStopAcknowledged
        self.reopener = reopener
    }
}

/// The only three valid playback authorities. Associated carriers make illegal combinations such
/// as an offline file with a remote reopener or a MediaBrowser URL without cleanup unrepresentable.
enum PlaybackSessionSource {
    enum Kind: Equatable, Sendable {
        case plex
        case mediaBrowser
        case offline
    }

    case plex(PlexPlaybackSession)
    case mediaBrowser(MediaBrowserPlaybackSession)
    case offline(OfflinePlaybackSession)

    var kind: Kind {
        switch self {
        case .plex: .plex
        case .mediaBrowser: .mediaBrowser
        case .offline: .offline
        }
    }

    var pathMode: String {
        switch self {
        case .plex: "plex_stream"
        case .mediaBrowser: "remote_stream"
        case .offline: "local_file"
        }
    }

    var supportsStreamReopen: Bool {
        switch self {
        case .plex, .mediaBrowser: true
        case .offline: false
        }
    }
}
