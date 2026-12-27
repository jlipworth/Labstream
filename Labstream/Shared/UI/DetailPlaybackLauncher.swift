import Foundation
import PMSKit

@MainActor
enum DetailPlaybackLauncher {
    static func itemWithResumeRewind(_ item: MediaItem, resumeRewindSeconds: Int) -> MediaItem {
        guard item.viewOffset != nil, resumeRewindSeconds > 0 else { return item }
        return item.updating {
            $0.viewOffset = adjustedResumeOffsetMs(item.viewOffset,
                                                   resumeRewindSeconds: resumeRewindSeconds)
        }
    }

    static func metadataItem(ratingKey: String,
                             fallback: MediaItem,
                             trustedDetailSnapshot: MetadataSnapshot? = nil,
                             metadataRepository: MetadataRepository? = nil,
                             context: MediaBrowserPlaybackContext,
                             appModel: AppModel,
                             resumeRewindSeconds: Int) async -> MediaItem {
        if let trustedDetailSnapshot,
           metadataRepository?.mayAuthorizeAction(trustedDetailSnapshot,
                                                   appModel: appModel,
                                                   backend: context.backend,
                                                   itemID: ratingKey)
            ?? trustedDetailSnapshot.mayAuthorizeAction(in: appModel,
                                                        backend: context.backend,
                                                        itemID: ratingKey) {
            return itemWithResumeRewind(trustedDetailSnapshot.item,
                                        resumeRewindSeconds: resumeRewindSeconds)
        }
        let fetched: MediaItem?
        if context.backend.isMediaBrowser {
            fetched = try? await MediaBrowserBrowseService(backend: context.backend, appModel: appModel)
                .metadata(itemId: ratingKey, session: context.session, identity: context.identity)
        } else {
            fetched = nil
        }
        return itemWithResumeRewind(fetched ?? fallback, resumeRewindSeconds: resumeRewindSeconds)
    }

    enum OpenError: Error {
        case unsupportedBackend
        case sessionUnavailable
        case staleSession
    }

    static func context(backend: MediaBackendKind,
                        appModel: AppModel) throws -> MediaBrowserPlaybackContext {
        guard backend != .plex,
              let session = appModel.backendSession(for: backend) else {
            throw backend == .plex ? OpenError.unsupportedBackend : OpenError.sessionUnavailable
        }
        return MediaBrowserPlaybackContext(
            backend: backend,
            session: session,
            authRevision: appModel.authSessionRevision(for: backend),
            identity: appModel.identity)
    }

    static func open(item: MediaItem,
                     backend: MediaBackendKind,
                     appModel: AppModel,
                     mediaIndex: Int = 0,
                     quality: StreamingQualitySelection) async throws -> DetailRemotePlaybackOpen {
        let context = try context(backend: backend, appModel: appModel)
        return try await open(item: item,
                              context: context,
                              appModel: appModel,
                              mediaIndex: mediaIndex,
                              quality: quality)
    }

    static func open(item: MediaItem,
                     context: MediaBrowserPlaybackContext,
                     appModel: AppModel,
                     mediaIndex: Int = 0,
                     quality: StreamingQualitySelection,
                     urlSession: URLSession = ServerSession.shared,
                     requestStillCurrent: @escaping @MainActor @Sendable () -> Bool = { true }
    ) async throws -> DetailRemotePlaybackOpen {
        let selection = MediaBrowserPlaybackPreferencePolicy.initialSelection(for: item,
                                                                               mediaIndex: mediaIndex)
        let mediaSourceID = MediaBrowserPlaybackPreferencePolicy.mediaSourceID(for: item,
                                                                               mediaIndex: mediaIndex)
        guard context.backend.isMediaBrowser else { throw OpenError.unsupportedBackend }
        let result = try await MediaBrowserBrowseService(backend: context.backend, appModel: appModel,
                                                         session: urlSession)
            .playbackOpen(item: item,
                          session: context.session,
                          identity: context.identity,
                          maxVideoBitrateKbps: quality.kbps,
                          mediaSourceId: mediaSourceID,
                          audioStreamIndex: selection.audioStreamIndex,
                          subtitleStreamIndex: selection.subtitleStreamIndex,
                          mayRepeatRequest: { requestStillCurrent() && context.isCurrent(in: appModel) })
        return DetailRemotePlaybackOpen(
            playback: MediaBrowserRemotePlayback(context: context,
                                                  result: result,
                                                  quality: quality,
                                                  mediaIndex: mediaIndex),
            playMethod: result.playMethod.rawValue)
    }

    static func playbackController(remote: MediaBrowserRemotePlayback,
                                   item: MediaItem,
                                   appModel: AppModel) -> PlaybackController {
        let progressBackend: MediaBrowserPlaybackProgressSession.Backend = switch remote.backend {
        case .jellyfin: .jellyfin
        case .emby: .emby
        case .plex: preconditionFailure("Plex cannot produce MediaBrowser remote playback")
        }
        let progressSession = mediaBrowserProgressSession(
            backend: progressBackend,
            item: item,
            context: remote.context,
            mediaSourceId: remote.mediaSourceId,
            playSessionId: remote.playSessionId,
            playMethod: remote.playMethod)
        let session = MediaBrowserPlaybackSession(
            streamURL: remote.url,
            backend: remote.backend,
            backendLabel: remote.backend.displayName,
            httpHeaders: remote.headers,
            playSessionID: remote.playSessionId,
            sourceMetadata: remote.sourceMetadata,
            playMethod: remote.playMethod,
            transcodeReasons: remote.transcodeReasons,
            progressSession: progressSession,
            onStop: {
                stopActiveEncoding(remote: remote, appModel: appModel)
            },
            reopener: { request in
                try await reopenStream(context: remote.context,
                                       item: item,
                                       appModel: appModel,
                                       mediaSourceId: remote.mediaSourceId,
                                       qualityDefaultsKey: remote.quality.defaultsKey,
                                       request: request)
            },
            onStopAndWait: {
                _ = await stopActiveEncodingNow(remote: remote, appModel: appModel)
            },
            onStopAcknowledged: {
                await stopActiveEncodingNow(remote: remote, appModel: appModel)
            })
        return PlaybackController(
            item: item,
            sessionSource: .mediaBrowser(session),
            identity: remote.context.identity,
            client: appModel.client,
            maxVideoBitrateKbps: remote.quality.kbps,
            qualityDefaultsKey: remote.quality.defaultsKey,
            mediaIndex: remote.mediaIndex,
            initialAudioStreamIndex: MediaBrowserPlaybackPreferencePolicy
                .initialAudioStreamIndex(for: item, mediaIndex: remote.mediaIndex),
            initialSubtitleStreamIndex: MediaBrowserPlaybackPreferencePolicy
                .preferredSubtitleStreamIndex(for: item, mediaIndex: remote.mediaIndex))
    }

    /// Resolve the race between an async PlaybackInfo response and detail/auth replacement. A
    /// successful stale response may already own an encoder, so rejecting it includes exact-context
    /// cleanup rather than merely dropping the value.
    static func acceptInitialOpen(
        _ opened: DetailRemotePlaybackOpen,
        requestStillCurrent: Bool,
        appModel: AppModel,
        cleanup: @MainActor (MediaBrowserRemotePlayback) async -> Void
    ) async -> Bool {
        guard requestStillCurrent, opened.playback.context.isCurrent(in: appModel) else {
            await cleanup(opened.playback)
            return false
        }
        return true
    }

    static func shouldSurfaceOpenFailure(requestStillCurrent: Bool,
                                         context: MediaBrowserPlaybackContext?,
                                         appModel: AppModel) -> Bool {
        requestStillCurrent && (context?.isCurrent(in: appModel) ?? true)
    }

    static func shouldContinueAfterMetadata(requestStillCurrent: Bool,
                                            context: MediaBrowserPlaybackContext,
                                            appModel: AppModel) -> Bool {
        requestStillCurrent && context.isCurrent(in: appModel)
    }

    static func reopenStream(context: MediaBrowserPlaybackContext,
                             item: MediaItem,
                             appModel: AppModel,
                             mediaSourceId: String,
                             qualityDefaultsKey: String,
                             request: RemoteStreamReopenRequest,
                             urlSession: URLSession = ServerSession.shared) async throws -> RemoteStreamOpenResult {
        guard context.isCurrent(in: appModel) else { throw OpenError.staleSession }
        guard context.backend.isMediaBrowser else { throw OpenError.unsupportedBackend }
        let result = try await MediaBrowserBrowseService(backend: context.backend, appModel: appModel,
                                                         session: urlSession)
            .playbackOpen(item: item,
                          session: context.session,
                          identity: context.identity,
                          maxVideoBitrateKbps: request.bitrateKbps,
                          videoTranscodeApproved: request.videoTranscodeApproved,
                          preferVideoCopyHLS: context.backend == .emby ? request.preferVideoCopyHLS : false,
                          resumeOffsetMs: request.offsetMs,
                          mediaSourceId: mediaSourceId,
                          audioStreamIndex: request.audioStreamIndex,
                          subtitleStreamIndex: request.subtitleStreamIndex,
                          mayRepeatRequest: { context.isCurrent(in: appModel) })
        let reopened = MediaBrowserRemotePlayback(
            context: context, result: result,
            quality: StreamingQualitySelection(kbps: request.bitrateKbps, defaultsKey: qualityDefaultsKey))
        guard context.isCurrent(in: appModel) else {
            await stopActiveEncodingNow(remote: reopened, appModel: appModel)
            throw OpenError.staleSession
        }
        return RemoteStreamOpenResult(
            url: reopened.url,
            headers: reopened.headers,
            playSessionId: reopened.playSessionId,
            mediaSourceId: reopened.mediaSourceId,
            sourceMetadata: reopened.sourceMetadata,
            playMethod: reopened.playMethod,
            transcodeReasons: reopened.transcodeReasons,
            onStop: {
                stopActiveEncoding(remote: reopened, appModel: appModel)
            },
            onStopAndWait: {
                _ = await stopActiveEncodingNow(remote: reopened, appModel: appModel)
            },
            onStopAcknowledged: {
                await stopActiveEncodingNow(remote: reopened, appModel: appModel)
            })
    }

    static func stopActiveEncoding(remote: MediaBrowserRemotePlayback,
                                   appModel: AppModel) {
        guard remote.requiresActiveEncodingStop else { return }
        Task { await stopActiveEncodingNow(remote: remote, appModel: appModel) }
    }

    @discardableResult
    static func stopActiveEncodingNow(remote: MediaBrowserRemotePlayback,
                                      appModel: AppModel) async -> Bool {
        guard remote.requiresActiveEncodingStop else { return true }
        AppDiagnostics.record(.playback, "playback.remote_stop_requested", fields: [
            "backend": .label(remote.backend.rawValue),
            "play_session": .identifier(remote.playSessionId),
        ])
        guard remote.backend.isMediaBrowser else { return true }
        let acknowledged = await MediaBrowserBrowseService(backend: remote.backend, appModel: appModel)
            .stopActiveEncoding(playSessionId: remote.playSessionId,
                                session: remote.context.session,
                                identity: remote.context.identity)
        // HTTP acknowledgement is not proof of worker absence: already accepted HLS
        // requests may race with the server's active-job snapshot during teardown.
        AppDiagnostics.record(.playback, "playback.remote_stop_finished", fields: [
            "backend": .label(remote.backend.rawValue),
            "play_session": .identifier(remote.playSessionId),
            "request_acknowledged": .bool(acknowledged),
        ])
        return acknowledged
    }

    private static func mediaBrowserProgressSession(backend: MediaBrowserPlaybackProgressSession.Backend,
                                                    item: MediaItem,
                                                    context: MediaBrowserPlaybackContext,
                                                    mediaSourceId: String,
                                                    playSessionId: String,
                                                    playMethod: MediaBrowserPlayMethod) -> MediaBrowserPlaybackProgressSession? {
        guard let userID = context.session.userID else { return nil }
        return MediaBrowserPlaybackProgressSession(backend: backend,
                                                   server: context.session.baseURL,
                                                   token: context.session.token,
                                                   userID: userID,
                                                   identity: context.identity,
                                                   itemID: item.ratingKey,
                                                   mediaSourceID: mediaSourceId,
                                                   playSessionID: playSessionId,
                                                   playMethod: playMethod)
    }

    private static func adjustedResumeOffsetMs(_ offset: Int?, resumeRewindSeconds: Int) -> Int? {
        guard let offset, offset > 0, resumeRewindSeconds > 0 else { return offset }
        return max(0, offset - resumeRewindSeconds * 1000)
    }
}

struct DetailRemotePlaybackOpen {
    let playback: MediaBrowserRemotePlayback
    let playMethod: String
}

struct MediaBrowserPlaybackContext: Equatable, Sendable {
    let backend: MediaBackendKind
    let session: BackendSession
    let authRevision: Int
    let identity: ClientIdentity

    @MainActor
    func isCurrent(in appModel: AppModel) -> Bool {
        appModel.backendSession(for: backend) == session
            && appModel.authSessionRevision(for: backend) == authRevision
            && appModel.identity == identity
    }
}

struct MediaBrowserRemotePlayback: Identifiable, Equatable {
    let id: UUID
    let context: MediaBrowserPlaybackContext
    let result: MediaBrowserPlaybackOpenResult
    /// The quality this stream was requested with. The player must use the same one.
    let quality: StreamingQualitySelection
    /// Canonical `Media` index whose stream metadata backs the player's track pickers.
    let mediaIndex: Int

    init(id: UUID = UUID(),
         context: MediaBrowserPlaybackContext,
         result: MediaBrowserPlaybackOpenResult,
         quality: StreamingQualitySelection,
         mediaIndex: Int = 0) {
        precondition(context.backend != .plex, "Plex cannot produce MediaBrowser remote playback")
        self.id = id
        self.context = context
        self.result = result
        self.quality = quality
        self.mediaIndex = mediaIndex
    }

    var backend: MediaBackendKind { context.backend }
    var url: URL { result.url }
    var headers: [String: String] { result.requiredHTTPHeaders }
    var playSessionId: String { result.playSessionId }
    var mediaSourceId: String { result.mediaSourceId }
    var sourceMetadata: MediaBrowserPlaybackSourceMetadata { result.sourceMetadata }
    var playMethod: MediaBrowserPlayMethod { result.playMethod }
    var usesServerEncoding: Bool { result.usesServerEncoding }
    var transcodeReasons: [String] { result.transcodeReasons }

    /// Jellyfin historically sends the idempotent active-encoding stop for every remote session;
    /// Emby must send it only for server-encoded streams. Preserve that backend contract exactly.
    var requiresActiveEncodingStop: Bool {
        backend == .jellyfin || usesServerEncoding
    }
}
