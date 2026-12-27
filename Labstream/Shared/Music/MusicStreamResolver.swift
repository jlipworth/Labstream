import Foundation
import PMSKit

/// One start of one song on Jellyfin or Emby. The context is the server and account it
/// started on, so a stop still goes there after a sign-out or a switch.
struct MusicPlaySession: Equatable, Sendable {
    let id: String
    let context: MediaBrowserPlaybackContext
}

/// Resolves a track `MediaItem` to a playable audio stream for the active backend (#111).
/// This is the one place the music player asks "how do I stream this track", so the
/// player itself carries no backend knowledge.
///
/// Auth model mirrors the proven video path:
///   • Plex bakes `X-Plex-Token` into the stream URL (AVPlayer's loader can't carry our
///     API headers, and Plex authenticates images/streams that way).
///   • Jellyfin/Emby keep the token OUT of the URL and pass the MediaBrowser
///     `Authorization` header through `AVURLAssetHTTPHeaderFieldsKey` instead — exactly
///     how `PlaybackController.loadRemoteStream` authenticates video.
@MainActor
enum MusicStreamResolver {

    struct Stream: Equatable {
        let url: URL
        /// Headers to attach to the `AVURLAsset` (empty for Plex).
        let headers: [String: String]
        /// `nil` for Plex, which plays the original file.
        var playSession: MusicPlaySession?
        /// The address of the Plex server this streams from. `nil` for Jellyfin and Emby.
        var plexServer: URL?

        /// Every resolve names a new play session, so `==` never holds for two of them.
        /// This compares what they play: server, song, quality limit and authorization.
        func hasSameSource(as other: Stream) -> Bool {
            addressWithoutSession == other.addressWithoutSession && headers == other.headers
                && playSession?.context == other.playSession?.context && plexServer == other.plexServer
        }

        private var addressWithoutSession: String {
            guard let playSession else { return url.absoluteString }
            return url.absoluteString.replacingOccurrences(of: playSession.id, with: "")
        }
    }

    enum ResolveError: LocalizedError {
        case notConnected
        case noPlayableFile

        var errorDescription: String? {
            switch self {
            case .notConnected:   return "Not connected to a server."
            case .noPlayableFile: return "This track has no playable file."
            }
        }
    }

    /// A search hit can have the right ID while still missing its playable part.
    /// Queue construction and playback must agree on whether that track is usable.
    nonisolated static func plexPartKey(for track: MediaItem) -> String? {
        guard track.kind == .track, let key = track.media?.first?.part.first?.key,
              !key.isEmpty else { return nil }
        return key
    }

    static func stream(for track: MediaItem, appModel: AppModel) throws -> Stream {
        switch appModel.activeBackend {
        case .plex:
            guard let server = appModel.serverBaseURL, let token = appModel.serverToken else {
                throw ResolveError.notConnected
            }
            guard let partKey = plexPartKey(for: track) else {
                throw ResolveError.noPlayableFile
            }
            return Stream(url: MusicRequest.trackStreamURL(server: server, token: token, partKey: partKey),
                          headers: [:], plexServer: server)

        case .jellyfin:
            let playSession = try newPlaySession(.jellyfin, appModel)
            let session = playSession.context.session
            guard let userID = session.userID else { throw ResolveError.notConnected }
            let identity = appModel.identity.jellyfin
            let url = try JellyfinLibrary.audioStreamURL(server: session.baseURL,
                                                         identity: identity,
                                                         userId: userID,
                                                         itemId: track.ratingKey,
                                                         playSessionId: playSession.id,
                                                         maxStreamingBitrate: musicBitrate(appModel))
            let req = JellyfinLibrary.authenticatedRequest(url: url, token: session.token, identity: identity)
            return Stream(url: url, headers: req.allHTTPHeaderFields ?? [:],
                          playSession: playSession)

        case .emby:
            let playSession = try newPlaySession(.emby, appModel)
            let session = playSession.context.session
            guard let userID = session.userID else { throw ResolveError.notConnected }
            let identity = appModel.identity.emby
            let url = try EmbyLibrary.audioStreamURL(server: session.baseURL,
                                                     identity: identity,
                                                     userId: userID,
                                                     itemId: track.ratingKey,
                                                     playSessionId: playSession.id,
                                                     maxStreamingBitrate: musicBitrate(appModel))
            let req = EmbyLibrary.authenticatedRequest(url: url, token: session.token,
                                                       identity: identity, userId: userID)
            return Stream(url: url, headers: req.allHTTPHeaderFields ?? [:],
                          playSession: playSession)
        }
    }

    private static func newPlaySession(_ backend: MediaBackendKind, _ appModel: AppModel) throws -> MusicPlaySession {
        guard let context = try? DetailPlaybackLauncher.context(backend: backend, appModel: appModel) else {
            throw ResolveError.notConnected
        }
        return MusicPlaySession(id: UUID().uuidString, context: context)
    }

    /// End the conversion of one song start. The client cannot tell whether the server
    /// converted the song. Both servers accept a stop for a session that has no conversion.
    static func stopConversion(_ playSession: MusicPlaySession, appModel: AppModel,
                               urlSession: URLSession = .shared) async {
        let context = playSession.context
        let acknowledged = await MediaBrowserBrowseService(backend: context.backend, appModel: appModel,
                                                           session: urlSession)
            .stopActiveEncoding(playSessionId: playSession.id, session: context.session,
                                identity: context.identity)
        AppDiagnostics.record(.music, "music.conversion_stop_finished", fields: [
            "backend": .label(context.backend.rawValue),
            "play_session": .identifier(playSession.id),
            "request_acknowledged": .bool(acknowledged),
        ])
    }

    /// MediaBrowser `MaxStreamingBitrate` (bps). Honors the user's streaming-quality cap
    /// when one is set, otherwise keeps the generous direct-play default so lossless
    /// sources stream as-is. A cap below CD quality still transcodes via the universal
    /// endpoint's HLS fallback.
    private static func musicBitrate(_ appModel: AppModel) -> Int {
        let kbps = appModel.activeStreamingQualityKbps
        return kbps > 0 ? kbps * 1_000 : 140_000_000
    }
}
