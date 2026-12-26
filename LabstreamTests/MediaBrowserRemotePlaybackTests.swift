import Foundation
import PMSKit
import Testing
@testable import Labstream

@MainActor
struct MediaBrowserRemotePlaybackTests {
    private let quality = StreamingQualitySelection(
        kbps: 8_000, defaultsKey: PlaybackPreferences.Keys.remoteQualityKbps)

    /// The network check can change its answer while a stream opens. A stream requested at
    /// Original must still get a player that asks before converting (#691).
    @Test(arguments: [MediaBackendKind.jellyfin, .emby])
    func playerKeepsTheQualityItsStreamWasRequestedWith(backend: MediaBackendKind) throws {
        let appModel = configuredAppModel(token: "token-A")
        #expect(appModel.activeStreamingQualityDefaultsKey == PlaybackPreferences.Keys.remoteQualityKbps)
        let original = StreamingQualitySelection(
            kbps: StreamingQuality.maximumOriginalKbps,
            defaultsKey: PlaybackPreferences.Keys.homeQualityKbps)
        let remote = MediaBrowserRemotePlayback(
            context: try playbackContext(backend: backend),
            result: try openResult(playSessionID: "original"), quality: original)
        let controller = DetailPlaybackLauncher.playbackController(
            remote: remote, item: MediaItem(ratingKey: "item-1", title: "Fixture", type: "movie"),
            appModel: appModel)
        #expect(controller.maxVideoBitrateKbps == StreamingQuality.maximumOriginalKbps)
        #expect(controller.qualityPreferenceDefaultsKey == PlaybackPreferences.Keys.homeQualityKbps)
    }

    @Test func cleanupPolicyPreservesBackendSpecificBehavior() throws {
        let url = try #require(URL(string: "https://media.example.test/video.mp4"))
        let direct = MediaBrowserPlaybackOpenResult(url: url,
                                                    playSessionId: "play-direct",
                                                    mediaSourceId: "source-direct",
                                                    playMethod: .directPlay,
                                                    usesServerEncoding: false)

        #expect(MediaBrowserRemotePlayback(
            context: try playbackContext(backend: .jellyfin), result: direct, quality: quality
        ).requiresActiveEncodingStop)
        #expect(!MediaBrowserRemotePlayback(
            context: try playbackContext(backend: .emby), result: direct, quality: quality
        ).requiresActiveEncodingStop)
        let encoded = MediaBrowserPlaybackOpenResult(url: url,
                                                     playSessionId: "play-encoded",
                                                     mediaSourceId: "source-encoded",
                                                     playMethod: .transcode,
                                                     usesServerEncoding: true)
        #expect(MediaBrowserRemotePlayback(
            context: try playbackContext(backend: .emby), result: encoded, quality: quality
        ).requiresActiveEncodingStop)
    }

    @Test func heldOpenAuthSwitchRejectsStaleSuccessAndCleansExactRemote() async throws {
        let appModel = configuredAppModel(token: "token-A")
        let captured = try DetailPlaybackLauncher.context(backend: .jellyfin, appModel: appModel)
        let held = HeldOpen()
        let task = Task { try await held.value() }
        await Task.yield()

        appModel.jellyfinAccessToken = "token-B"
        appModel.jellyfinAccessToken = "token-A"
        let opened = DetailRemotePlaybackOpen(
            playback: MediaBrowserRemotePlayback(
                context: captured,
                result: try openResult(playSessionID: "stale-session"),
                quality: quality),
            playMethod: MediaBrowserPlayMethod.transcode.rawValue)
        held.resume(.success(opened))

        let completed = try await task.value
        var cleaned: MediaBrowserRemotePlayback?
        let accepted = await DetailPlaybackLauncher.acceptInitialOpen(
            completed, requestStillCurrent: true, appModel: appModel,
            cleanup: { cleaned = $0 })

        #expect(!accepted)
        #expect(cleaned == completed.playback)
        #expect(cleaned?.context.session.token == "token-A")
        #expect(!captured.isCurrent(in: appModel))
    }

    @Test func leavingDetailRejectsAndCleansTheLateOpenInTheSameSession() async throws {
        let appModel = configuredAppModel(token: "token-A")
        let context = try DetailPlaybackLauncher.context(backend: .jellyfin, appModel: appModel)
        let opened = DetailRemotePlaybackOpen(
            playback: MediaBrowserRemotePlayback(
                context: context,
                result: try openResult(playSessionID: "abandoned-open"),
                quality: quality),
            playMethod: MediaBrowserPlayMethod.transcode.rawValue)
        var cleaned: [MediaBrowserRemotePlayback] = []
        let accepted = await DetailPlaybackLauncher.acceptInitialOpen(
            opened, requestStillCurrent: false, appModel: appModel,
            cleanup: { cleaned.append($0) })

        #expect(context.isCurrent(in: appModel))
        #expect(!accepted)
        #expect(cleaned == [opened.playback])
    }

    @Test func heldOpenStaleFailureDoesNotSurfaceOnCurrentDetail() async throws {
        let appModel = configuredAppModel(token: "token-A")
        let captured = try DetailPlaybackLauncher.context(backend: .jellyfin, appModel: appModel)
        let held = HeldOpen()
        let task = Task { try await held.value() }
        await Task.yield()

        appModel.jellyfinAccessToken = "token-B"
        appModel.jellyfinAccessToken = "token-A"
        held.resume(.failure(HeldFailure.expected))
        do {
            _ = try await task.value
            Issue.record("Expected held open failure")
        } catch {
            #expect(!DetailPlaybackLauncher.shouldSurfaceOpenFailure(
                requestStillCurrent: true, context: captured, appModel: appModel))
        }
    }

    @Test func heldMetadataAuthSwitchAndViewInvalidationRejectBeforeOpen() async throws {
        let appModel = configuredAppModel(token: "token-A")
        let captured = try DetailPlaybackLauncher.context(backend: .jellyfin, appModel: appModel)
        let held = HeldMetadata()
        let task = Task { await held.value() }
        await Task.yield()

        // Return to byte-for-byte equal credentials to prove the auth revision, not merely token
        // comparison, invalidates metadata minted by the abandoned generation.
        appModel.jellyfinAccessToken = "token-B"
        appModel.jellyfinAccessToken = "token-A"
        held.resume(MediaItem(ratingKey: "item-1", title: "Held metadata", type: "movie"))
        _ = await task.value

        #expect(!DetailPlaybackLauncher.shouldContinueAfterMetadata(
            requestStillCurrent: true, context: captured, appModel: appModel))
        let current = try DetailPlaybackLauncher.context(backend: .jellyfin, appModel: appModel)
        #expect(!DetailPlaybackLauncher.shouldContinueAfterMetadata(
            requestStillCurrent: false, context: current, appModel: appModel))
    }

    @Test func itemWithResumeRewindPreservesExtendedMediaItemFields() {
        let altVersion = MediaItem(ratingKey: "v2", title: "Movie", type: "movie", year: 2024)
        let extra = MediaItem(ratingKey: "extra-1", title: "Trailer", type: "clip", subtype: "trailer")
        let availability = MediaRelatedAvailability(extraIds: ["extra-1"],
                                                    localTrailerCount: 1,
                                                    specialFeatureCount: 3)
        let original = MediaItem(ratingKey: "m1",
                                 key: "/library/metadata/m1",
                                 title: "Movie",
                                 type: "clip",
                                 subtype: "trailer",
                                 duration: 120_000,
                                 viewOffset: 45_000,
                                 viewCount: 0,
                                 year: 2024,
                                 versions: [altVersion],
                                 providerIds: ["Tmdb": "42"],
                                 relatedItems: [extra],
                                 relatedAvailability: availability)

        let rewound = DetailPlaybackLauncher.itemWithResumeRewind(original, resumeRewindSeconds: 5)
        #expect(rewound.viewOffset == 40_000)
        #expect(rewound.subtype == "trailer")
        #expect(rewound.versions?.map(\.ratingKey) == ["v2"])
        #expect(rewound.providerIds == ["Tmdb": "42"])
        #expect(rewound.relatedItems?.map(\.ratingKey) == ["extra-1"])
        #expect(rewound.relatedAvailability == availability)
    }

    private func configuredAppModel(token: String) -> AppModel {
        let model = AppModel(identity: identity(), activeBackend: .jellyfin)
        model.jellyfinServerBaseURL = URL(string: "https://jellyfin.example.test")!
        model.jellyfinAccessToken = token
        model.jellyfinUserID = "user-1"
        model.jellyfinServerID = "server-1"
        return model
    }

    private func playbackContext(backend: MediaBackendKind) throws -> MediaBrowserPlaybackContext {
        let baseURL = try #require(URL(string: "https://media.example.test"))
        return MediaBrowserPlaybackContext(
            backend: backend,
            session: BackendSession(kind: backend,
                                    baseURL: baseURL,
                                    token: "token-A",
                                    userID: "user-1",
                                    serverID: "server-1"),
            authRevision: 7,
            identity: identity())
    }

    private func identity() -> ClientIdentity {
        ClientIdentity(clientIdentifier: "device-1", product: "Labstream", version: "1",
                       deviceName: "Test Device")
    }

    private func openResult(playSessionID: String) throws -> MediaBrowserPlaybackOpenResult {
        MediaBrowserPlaybackOpenResult(
            url: try #require(URL(string: "https://media.example.test/master.m3u8")),
            playSessionId: playSessionID,
            mediaSourceId: "source-1",
            playMethod: .transcode,
            usesServerEncoding: true)
    }
}

@MainActor
private final class HeldOpen {
    private var continuation: CheckedContinuation<DetailRemotePlaybackOpen, Error>?

    func value() async throws -> DetailRemotePlaybackOpen {
        try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func resume(_ result: Result<DetailRemotePlaybackOpen, Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }
}

@MainActor
private final class HeldMetadata {
    private var continuation: CheckedContinuation<MediaItem, Never>?

    func value() async -> MediaItem {
        await withCheckedContinuation { continuation = $0 }
    }

    func resume(_ value: MediaItem) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

private enum HeldFailure: Error {
    case expected
}
