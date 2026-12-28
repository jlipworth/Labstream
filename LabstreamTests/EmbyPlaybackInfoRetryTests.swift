import Foundation
import PMSKit
import Testing
@testable import Labstream

/// Counts the `PlaybackInfo` requests that leave the app when Emby fails one (#666).
@Suite("Emby PlaybackInfo retry", .serialized)
@MainActor
struct EmbyPlaybackInfoRetryTests {
    @Test func serverErrorThenSuccessOpensTheSecondAnswersSession() async throws {
        let server = PlaybackInfoServer([.status(500), .session("second")])
        let result = try await open(server)
        #expect(server.playbackInfoCount == 2)
        #expect(result.playSessionId == "second")
        #expect(server.otherCount == 0, "nothing was opened by the failed attempt, so nothing is stopped")
    }

    @Test func secondServerErrorIsShownAfterExactlyTwoRequests() async throws {
        let server = PlaybackInfoServer([.status(500), .status(500), .session("third")])
        let failure = await openFailure { try await open(server) }
        #expect(failure?.code == .serverHTTP)
        #expect(failure?.httpStatus == 500)
        #expect(server.playbackInfoCount == 2)
    }

    @Test(arguments: [400, 401, 403, 404, 501, 502, 503, 504])
    func otherStatusesAreSentOnce(status: Int) async throws {
        let server = PlaybackInfoServer([.status(status), .session("second")])
        #expect(await openFailure { try await open(server) } != nil)
        #expect(server.playbackInfoCount == 1)
    }

    @Test(arguments: [URLError.Code.timedOut, .networkConnectionLost, .notConnectedToInternet])
    func transportErrorsAreSentOnce(code: URLError.Code) async throws {
        let server = PlaybackInfoServer([.transport(code), .session("second")])
        #expect(await openFailure { try await open(server) } != nil)
        #expect(server.playbackInfoCount == 1)
    }

    @Test func cancellingTheFirstRequestSendsNoSecond() async throws {
        let server = PlaybackInfoServer([.hold, .session("second")])
        let task = Task { try await open(server) }
        try #require(await eventually { server.playbackInfoCount == 1 })
        task.cancel()
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(server.playbackInfoCount == 1)
    }

    enum Route: CaseIterable { case open, reopen }

    /// Signing in again while the first answer is pending, on both of the launcher's paths.
    @Test(arguments: Route.allCases, [false, true])
    func accountChangeSendsNoSecondRequest(route: Route, changesAccount: Bool) async throws {
        let server = PlaybackInfoServer([.hold, .session("second")])
        let model = AppModel(identity: Self.identity, activeBackend: .emby)
        model.embyServerBaseURL = Self.url
        model.embyAccessToken = "first"
        model.embyUserID = "fixture"
        model.embyServerID = "fixture"
        let context = try DetailPlaybackLauncher.context(backend: .emby, appModel: model)
        let task = Task { () -> String? in
            switch route {
            case .open:
                return try await DetailPlaybackLauncher.open(item: Self.item, context: context, appModel: model,
                                                      quality: Self.quality, urlSession: server.session)
                    .playback.playSessionId
            case .reopen:
                return try await DetailPlaybackLauncher.reopenStream(
                    context: context, item: Self.item, appModel: model, mediaSourceId: "wanted",
                    qualityDefaultsKey: Self.quality.defaultsKey,
                    request: RemoteStreamReopenRequest(offsetMs: 0, bitrateKbps: 2000), urlSession: server.session)
                    .playSessionId
            }
        }
        try #require(await eventually { server.playbackInfoCount == 1 })
        if changesAccount { model.embyAccessToken = "second" }
        server.answerHeld(status: 500)
        if changesAccount {
            await #expect(throws: (any Error).self) { try await task.value }
        } else {
            #expect(try await task.value == "second")
        }
        #expect(server.playbackInfoCount == (changesAccount ? 1 : 2))
    }

    /// The caller says the request is no longer wanted, as the detail page does once it is gone.
    @Test func unwantedRequestIsNotSentAgain() async throws {
        let server = PlaybackInfoServer([.status(500), .session("second")])
        let service = MediaBrowserBrowseService(backend: .emby, appModel: AppModel(identity: Self.identity),
                                                session: server.session)
        let failure = await openFailure {
            try await service.playbackOpen(item: Self.item, session: Self.backend(.emby), identity: Self.identity,
                                           maxVideoBitrateKbps: 2000, mediaSourceId: "wanted",
                                           mayRepeatRequest: { false })
        }
        #expect(failure?.httpStatus == 500)
        #expect(server.playbackInfoCount == 1)
    }

    @Test func jellyfinIsSentOnce() async throws {
        let server = PlaybackInfoServer([.status(500), .session("second")])
        let service = MediaBrowserBrowseService(backend: .jellyfin, appModel: AppModel(identity: Self.identity),
                                                session: server.session)
        #expect(await openFailure {
            try await service.playbackOpen(item: Self.item, session: Self.backend(.jellyfin), identity: Self.identity,
                                           maxVideoBitrateKbps: 2000, mediaSourceId: "wanted")
        } != nil)
        #expect(server.playbackInfoCount == 1)
    }

    /// A quality change uses the controller's own reopen path. Its failure must not add attempts.
    @Test(arguments: [1, 2])
    func qualityChangeNegotiatesAtMostTwice(failures: Int) async throws {
        let server = PlaybackInfoServer(Array(repeating: .status(500), count: failures) + [.session("reopened")])
        let controller = controller(server)
        defer { controller.stop() }
        controller.reload(bitrateKbps: 2000)
        if failures == 1 {
            #expect(await eventually { controller.remotePlaySessionId == "reopened" })
        } else {
            #expect(await eventually { controller.playbackError.failure?.httpStatus == 500 })
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(server.playbackInfoCount == 2)
    }

    /// Closing the player cancels the request in flight. PMSKit's executor tests cover a cancel that
    /// lands after the 500.
    @Test func closingThePlayerSendsNoSecondRequest() async throws {
        let server = PlaybackInfoServer([.hold, .session("late")])
        let controller = controller(server)
        controller.reload(bitrateKbps: 2000)
        try #require(await eventually { server.playbackInfoCount == 1 })
        controller.stop()
        server.answerHeld(status: 500)
        try await Task.sleep(for: .milliseconds(300))
        #expect(server.playbackInfoCount == 1)
        #expect(controller.remotePlaySessionId != "late")
        #expect(controller.player.currentItem == nil)
    }

    // MARK: - Fixtures

    static let identity = PlatformClientIdentity.make(clientIdentifier: "playbackinfo-retry")
    static let item = MediaItem(ratingKey: "fixture", title: "Fixture", type: "movie")
    static let quality = StreamingQualitySelection(kbps: 2000, defaultsKey: "playbackinfo-retry")
    static let url = URL(string: "https://192.0.2.10")!

    static func backend(_ kind: MediaBackendKind) -> BackendSession {
        BackendSession(kind: kind, baseURL: url, token: "fixture", userID: "fixture")
    }

    private func open(_ server: PlaybackInfoServer) async throws -> MediaBrowserPlaybackOpenResult {
        try await MediaBrowserBrowseService(backend: .emby, appModel: AppModel(identity: Self.identity),
                                            session: server.session)
            .playbackOpen(item: Self.item, session: Self.backend(.emby), identity: Self.identity,
                          maxVideoBitrateKbps: 2000, mediaSourceId: "wanted")
    }

    private func openFailure(_ body: () async throws -> MediaBrowserPlaybackOpenResult) async -> PlaybackFailure? {
        do { _ = try await body(); return nil } catch { return PlaybackFailure.classify(error) }
    }

    private func controller(_ server: PlaybackInfoServer) -> PlaybackController {
        let session = MediaBrowserPlaybackSession(
            streamURL: Self.url.appendingPathComponent("original.mp4"), backend: .emby, backendLabel: "Emby",
            httpHeaders: [:], playSessionID: "original", sourceMetadata: .init(videoCodec: "h264"),
            playMethod: .directPlay, transcodeReasons: [], progressSession: nil, onStop: {},
            reopener: { _ in
                let result = try await self.open(server)
                return RemoteStreamOpenResult(url: result.url, headers: [:], playSessionId: result.playSessionId,
                                              playMethod: result.playMethod, onStop: {}, onStopAcknowledged: { true })
            },
            onStopAcknowledged: { true })
        return PlaybackController(item: Self.item, sessionSource: .mediaBrowser(session), identity: Self.identity,
                                  client: PlexClient(identity: Self.identity), maxVideoBitrateKbps: 4000)
    }
}

/// Answers each `PlaybackInfo` with the next scripted reply; anything else gets an empty 200.
final class PlaybackInfoServer: @unchecked Sendable {
    enum Reply: Sendable { case status(Int), session(String), transport(URLError.Code), hold }

    let session: URLSession
    private let stub: TestURLProtocolStub
    private let state: TestLockedBox<State>

    private struct State {
        var replies: [Reply]
        var playbackInfo = 0
        var other = 0
        var held: [TestHeldURLRequest] = []
    }

    init(_ replies: [Reply]) {
        let state = TestLockedBox(State(replies: replies))
        self.state = state
        stub = TestURLProtocolStub(onStart: { held in
            guard held.request.url?.path.hasSuffix("/PlaybackInfo") == true else {
                state.withValue { $0.other += 1 }
                Self.finish(held, status: 200, body: "{}")
                return
            }
            let reply = state.withValue { value -> Reply in
                value.playbackInfo += 1
                let next = value.replies.isEmpty ? .status(599) : value.replies.removeFirst()
                if case .hold = next { value.held.append(held) }
                return next
            }
            switch reply {
            case .status(let status): Self.finish(held, status: status, body: "interrupted")
            case .transport(let code): held.fail(URLError(code))
            case .hold: break
            case .session(let id): Self.finish(held, status: 200, body: Self.answer(session: id))
            }
        })
        session = URLSession(configuration: stub.configuration)
    }

    deinit { stub.invalidate() }

    var playbackInfoCount: Int { state.value.playbackInfo }
    var otherCount: Int { state.value.other }

    func answerHeld(status: Int) { finishHeld(status: status, body: "interrupted") }

    func answerHeld(session id: String) { finishHeld(status: 200, body: Self.answer(session: id)) }

    private static func answer(session id: String) -> String {
        """
        {"PlaySessionId":"\(id)","MediaSources":[{"Id":"wanted","Container":"mp4","VideoCodec":"h264","SupportsDirectPlay":true,\
        "SupportsDirectStream":true,"DirectStreamUrl":"/videos/fixture/stream.mp4"}]}
        """
    }

    private func finishHeld(status: Int, body: String) {
        let held = state.withValue { value -> [TestHeldURLRequest] in
            defer { value.held = [] }
            return value.held
        }
        for request in held where !request.isFinished { Self.finish(request, status: status, body: body) }
    }

    private static func finish(_ held: TestHeldURLRequest, status: Int, body: String) {
        held.finish(response: HTTPURLResponse(url: held.request.url!, statusCode: status,
                                              httpVersion: "HTTP/1.1", headerFields: nil)!, data: Data(body.utf8))
    }
}
