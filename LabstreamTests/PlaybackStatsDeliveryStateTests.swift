import AVFoundation
import Foundation
import PMSKit
import Testing
@testable import Labstream

/// #654: Stats names a delivery method only while one is chosen. A prompt, a failure, Retry and a
/// quality change each drop the previous answer; a seek restart keeps it.
@Suite(.serialized)
@MainActor
struct PlaybackStatsDeliveryStateTests {
    private func title(_ controller: PlaybackController) -> String {
        PlaybackStatsSummary.make(controller.diagnostics).path.title
    }

    @Test func plexPromptThenDeclineNeverShowsDirectPlay() async throws {
        let stub = TestURLProtocolStub { request in
            let body = request.url?.path.hasSuffix("decision") == true
                ? #"{"MediaContainer":{"generalDecisionCode":1001,"Metadata":[{"Media":[{"Part":[{"Stream":[{"streamType":1,"decision":"transcode"}]}]}]}]}}"#
                : "{}"
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                    headerFields: nil)!, Data(body.utf8))
        }
        let identity = Self.identity
        let controller = PlaybackController(
            item: Self.item,
            sessionSource: .plex(PlexPlaybackSession(server: try #require(URL(string: "https://fixture.invalid")),
                                                     token: "fixture-token")),
            identity: identity,
            client: PlexClient(session: URLSession(configuration: stub.configuration), identity: identity),
            maxVideoBitrateKbps: 0)
        defer { withExtendedLifetime(stub) { controller.stop() } }
        #expect(title(controller) == "Not playing yet")
        controller.start()
        #expect(title(controller) == "Not playing yet")
        try await waitForObservedState { controller.videoTranscodeConsent.isPending }
        #expect(title(controller) == "Waiting for permission to transcode")
        controller.declineVideoTranscoding(generation: try #require(controller.videoTranscodeConsent.generation))
        #expect(title(controller) == "Not playing yet")
    }

    @Test(arguments: [MediaBackendKind.jellyfin, .emby])
    func mediaBrowserPromptThenApprovalNeverShowsDirectPlay(backend: MediaBackendKind) async throws {
        let gate = TestGate()
        let controller = try mediaBrowserController(backend: backend, kbps: 0, gate: gate)
        defer { controller.stop() }
        controller.start()
        #expect(title(controller) == "Not playing yet")
        try await waitForObservedState { controller.videoTranscodeConsent.isPending }
        #expect(title(controller) == "Waiting for permission to transcode")
        controller.approveVideoTranscoding(generation: try #require(controller.videoTranscodeConsent.generation))
        #expect(title(controller) == "Not playing yet")
        await gate.open()
    }

    @Test func offlinePlaybackIsDirectFromTheStart() {
        let controller = PlaybackController(
            item: Self.item,
            sessionSource: .offline(OfflinePlaybackSession(fileURL: URL(fileURLWithPath: "/fixture.invalid"))),
            identity: Self.identity, client: PlexClient(identity: Self.identity))
        defer { controller.stop() }
        controller.start()
        #expect(PlaybackStatsSummary.make(controller.diagnostics).path == .direct)
        controller.surfaceFailure(URLError(.timedOut))
        #expect(title(controller) == "Not playing yet")
    }

    @Test func failureThenRetryDropTheOldAnswer() async throws {
        let gate = TestGate()
        let controller = try mediaBrowserController(backend: .jellyfin, kbps: 8_000, gate: gate)
        defer { controller.stop() }
        controller.diagnostics.applyMediaBrowserSource(.init(videoCodec: "h264"), playMethod: .transcode)
        #expect(title(controller) == "Transcoding")
        controller.surfaceFailure(URLError(.timedOut))
        #expect(title(controller) == "Not playing yet")
        // Put an answer back, so this shows that Retry clears it too.
        controller.diagnostics.applyMediaBrowserSource(.init(videoCodec: "h264"), playMethod: .transcode)
        controller.retry()
        try await waitForObservedState { !controller.playbackError.isFailed }
        #expect(title(controller) == "Not playing yet")
        await gate.open()
    }

    @Test func aQualityChangeDropsTheOldAnswer() async throws {
        let gate = TestGate()
        let controller = try mediaBrowserController(backend: .jellyfin, kbps: 0, gate: gate)
        defer { controller.stop() }
        controller.diagnostics.applyMediaBrowserSource(.init(videoCodec: "h264"), playMethod: .directPlay)
        #expect(title(controller) == "Direct play")
        controller.reload(bitrateKbps: 8_000)
        #expect(title(controller) == "Not playing yet")
        await gate.open()
    }

    @Test func anAutomaticRetryDropsTheOldAnswer() async throws {
        let gate = TestGate()
        let controller = try mediaBrowserController(backend: .jellyfin, kbps: 8_000, gate: gate)
        defer { controller.stop() }
        controller.diagnostics.applyMediaBrowserSource(.init(videoCodec: "h264"), playMethod: .transcode)
        #expect(controller.attemptStartupDeadlineRetry(codes: [-12889], trigger: "test"))
        #expect(title(controller) == "Not playing yet")
        await gate.open()
    }

    @Test func aSeekRestartKeepsTheAnswerUntilItFails() async throws {
        let gate = TestGate()
        let controller = try mediaBrowserController(backend: .jellyfin, kbps: 8_000, gate: gate)
        defer { controller.stop() }
        controller.diagnostics.applyMediaBrowserSource(.init(videoCodec: "h264"), playMethod: .transcode)
        controller.reopenRemoteStream(offsetMs: 600_000, bitrateKbps: 8_000)
        #expect(title(controller) == "Transcoding")
        await gate.open()
        try await waitForObservedState { controller.playbackError.isFailed }
        #expect(title(controller) == "Not playing yet")
    }

    @Test func theLogNamesAnUnchosenMethod() throws {
        // A transcode that ended is not logged as still transcoding.
        let controller = try mediaBrowserController(backend: .jellyfin, kbps: 0, gate: TestGate())
        #expect(controller.playbackExplanationDiagnosticFields()["playback_explanation_lane"] == .label("not_chosen"))
        controller.diagnostics.applyMediaBrowserSource(.init(videoCodec: "h264"), playMethod: .directPlay)
        #expect(controller.playbackExplanationDiagnosticFields()["playback_explanation_lane"] == .label("direct_play"))
        controller.diagnostics.applyMediaBrowserSource(.init(videoCodec: "h264"), playMethod: .transcode)
        #expect(controller.runtimeSnapshotFields()["is_transcoding"] == .bool(true))
        controller.diagnostics.clearDelivery()
        #expect(controller.runtimeSnapshotFields()["is_transcoding"] == nil)
    }

    private static let identity = ClientIdentity(clientIdentifier: "stats-delivery-test", product: "Labstream",
                                                 version: "1", deviceName: "Test")
    private static let item = MediaItem(ratingKey: "fixture", title: "Fixture", type: "movie", viewOffset: 120_000)

    /// The replacement stream waits on `gate`, then fails.
    private func mediaBrowserController(backend: MediaBackendKind, kbps: Int,
                                        gate: TestGate) throws -> PlaybackController {
        let session = MediaBrowserPlaybackSession(
            streamURL: try #require(URL(string: "https://fixture.invalid/master.m3u8")),
            backend: backend, backendLabel: backend.displayName, httpHeaders: [:],
            playSessionID: "fixture-session", sourceMetadata: .init(videoCodec: "unsupported"),
            playMethod: .transcode, transcodeReasons: ["VideoCodecNotSupported"],
            progressSession: nil, onStop: {},
            reopener: { _ in
                await gate.wait()
                throw MediaBrowserRequestError.httpStatus(503)
            },
            onStopAndWait: {}, onStopAcknowledged: { true })
        return PlaybackController(item: Self.item, sessionSource: .mediaBrowser(session),
                                  identity: Self.identity, client: PlexClient(identity: Self.identity),
                                  maxVideoBitrateKbps: kbps)
    }
}
