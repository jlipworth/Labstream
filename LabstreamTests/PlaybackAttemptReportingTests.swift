import AVFoundation
import Foundation
import PMSKit
import Testing
@testable import Labstream

/// A viewing can hold several playback attempts. Each reports progress and one final stop, and the
/// servers count one play for all of them (#523), however often the stream is reopened (#712).
@Suite(.serialized, .timeLimit(.minutes(2)))
@MainActor
struct PlaybackAttemptReportingTests {
    enum Backend: CaseIterable, Sendable { case plex, jellyfin, emby }

    private enum Report: Equatable { case start, progress, stopped }

    /// A report sent at this position came from an attempt that had already stopped.
    private let latePositionMs = 77_000

    /// With two failures, the first replacement fails before it has reported anything.
    @Test(arguments: Backend.allCases, [1, 2])
    func retryReportsProgressAndOneMoreStop(_ backend: Backend, failures: Int) async throws {
        let log = TestLockedBox<[URLRequest]>([])
        let stub = Self.makeStub(log)
        defer { stub.invalidate() }
        let controller = try makeController(backend, stub: stub, durationMs: 600_000)
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil }, "the first stream never attached")
        controller.timeline.isReadyForReporting = true
        controller.timeline.report(state: .playing, force: true, positionMs: 10_000)
        try #require(await eventually { !Self.reports(log).isEmpty })

        for failure in 1...failures {
            controller.surfaceFailure(URLError(.timedOut))
            controller.timeline.report(state: .playing, force: true, positionMs: latePositionMs)
            try #require(await eventually { Self.stops(log) == failure }, "failure \(failure) sent no stop")
            controller.retry()
            try #require(await eventually { controller.player.currentItem != nil }, "Retry attached no stream")
        }
        controller.timeline.isReadyForReporting = true
        controller.timeline.report(state: .playing, force: true, positionMs: 20_000)
        #expect(try await eventually { try log.value.contains { try Self.positionMs($0) == 20_000 } },
                "no progress after Retry")

        try await closeAndCheck(controller, backend: backend, stops: failures + 1, log: log)
        if backend != .plex {
            let last = try #require(log.value.last { $0.url?.path.hasSuffix("/Sessions/Playing/Stopped") == true })
            #expect(try Self.body(last)["PlaySessionId"] as? String == "session-\(failures)")
        }
    }

    @Test(arguments: Backend.allCases)
    func playingOnAfterTheEndReportsProgressAndOneMoreStop(_ backend: Backend) async throws {
        let log = TestLockedBox<[URLRequest]>([])
        let stub = Self.makeStub(log)
        defer { stub.invalidate() }
        let media = try Self.makeSilentAudio(seconds: 3)
        defer { try? FileManager.default.removeItem(at: media) }
        let controller = try makeController(backend, stub: stub, durationMs: 3_000)
        controller.player.isMuted = true
        controller.load(AVPlayerItem(url: media), resumeOffsetMs: nil)
        try #require(await eventually { controller.player.currentItem?.status == .readyToPlay })
        controller.requestPlay()
        try #require(await eventually(within: 20) { Self.stops(log) == 1 }, "playing to the end sent no stop")

        // Still at the end: nothing more is sent.
        controller.timeline.report(state: .playing, force: true, positionMs: latePositionMs)
        try await Task.sleep(for: .milliseconds(700))
        #expect(Self.reports(log).last == .stopped)

        await controller.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        controller.requestPlay()
        #expect(await eventually { Self.reports(log).last == .progress }, "no progress after scrubbing back")

        try await closeAndCheck(controller, backend: backend, stops: 2, log: log)
    }

    enum Reopen: CaseIterable, Sendable { case quality, seekOrTrack }

    /// The replacement stream counts no second play (#712). Emby gets a stop for each session it
    /// replaces, before the new one reports (#810). Jellyfin gets only the final stop.
    @Test(arguments: [Backend.jellyfin, .emby], Reopen.allCases)
    func reopeningMidFilmReportsProgressForTheNewSession(_ backend: Backend, _ reopen: Reopen) async throws {
        let log = TestLockedBox<[URLRequest]>([])
        let stub = Self.makeStub(log)
        defer { stub.invalidate() }
        let controller = try makeController(backend, stub: stub, durationMs: 600_000)
        controller.start()
        try #require(await eventually { controller.player.currentItem != nil }, "the first stream never attached")
        controller.timeline.isReadyForReporting = true
        controller.timeline.report(state: .playing, force: true, positionMs: 10_000)
        // The player's own heartbeats can follow at any time, so wait for sessions, not exact reports.
        try #require(await eventually { Self.reports(log).first == .start })

        for (count, position) in [(1, 20_000), (2, 30_000)] {
            switch reopen {
            case .quality: controller.reload(bitrateKbps: 1_000 * count)
            case .seekOrTrack: controller.reopenRemoteStream(offsetMs: position, bitrateKbps: 4_000)
            }
            try #require(await eventually {
                controller.remotePlaySessionId == "session-\(count)" && controller.player.currentItem != nil
            }, "reopen \(count) attached no stream")
            controller.timeline.isReadyForReporting = true
            controller.timeline.report(state: .playing, force: true, positionMs: position)
            #expect(try await eventually { try Self.lastReportedSession(log) == "session-\(count)" },
                    "reopen \(count) sent no report for its session")
            #expect(Self.reports(log).last == .progress)
        }

        try await closeAndCheck(controller, backend: backend, stops: backend == .emby ? 3 : 1, log: log)
        #expect(try Self.lastReportedSession(log) == "session-2", "the final stop ends the current session")
        // One run of reports per session, so no session reports again after its stop.
        var runs: [String] = []
        for request in log.value where request.url?.path.contains("/Sessions/Playing") == true {
            let session = try #require(try Self.body(request)["PlaySessionId"] as? String)
            if runs.last != session { runs.append(session) }
        }
        #expect(runs == ["session-0", "session-1", "session-2"])
    }

    private func closeAndCheck(_ controller: PlaybackController, backend: Backend, stops: Int,
                               log: TestLockedBox<[URLRequest]>) async throws {
        controller.stop()
        controller.timeline.report(state: .playing, force: true, positionMs: latePositionMs)
        #expect(await eventually { Self.stops(log) == stops }, "Close sent no final stop")
        try await Task.sleep(for: .milliseconds(200))
        let reports = Self.reports(log)
        #expect(reports.last == .stopped)
        #expect(reports.count { $0 == .stopped } == stops)
        if backend != .plex { #expect(reports.count { $0 == .start } == 1, "each accepted start adds a play") }
        #expect(try !log.value.contains { try Self.positionMs($0) == latePositionMs })
    }

    // MARK: - Fixtures

    private func makeController(_ backend: Backend, stub: TestURLProtocolStub,
                                durationMs: Int) throws -> PlaybackController {
        let identity = ClientIdentity(clientIdentifier: "attempt-test", product: "Labstream",
                                      version: "1", deviceName: "Test")
        // Documentation address: AVPlayer's own requests go nowhere.
        let server = try #require(URL(string: "https://192.0.2.10:32400"))
        let http = URLSession(configuration: stub.configuration)
        let client = PlexClient(session: http, identity: identity)
        let item = MediaItem(ratingKey: "item", title: "Fixture", type: "movie", duration: durationMs)
        let source: PlaybackSessionSource
        if backend == .plex {
            source = .plex(PlexPlaybackSession(server: server, token: "fixture"))
        } else {
            var reopened = 0
            let stream = server.appendingPathComponent("stream.mp4")
            source = .mediaBrowser(MediaBrowserPlaybackSession(
                streamURL: stream, backend: backend == .emby ? .emby : .jellyfin,
                backendLabel: backend == .emby ? "Emby" : "Jellyfin", httpHeaders: [:],
                playSessionID: "session-0", sourceMetadata: .init(videoCodec: "h264"),
                playMethod: .directPlay, transcodeReasons: [],
                progressSession: MediaBrowserPlaybackProgressSession(
                    backend: backend == .emby ? .emby : .jellyfin, server: server, token: "fixture",
                    userID: "user", identity: identity, itemID: "item", mediaSourceID: "source",
                    playSessionID: "session-0", playMethod: .directPlay),
                onStop: {},
                reopener: { _ in
                    reopened += 1
                    return RemoteStreamOpenResult(url: stream, headers: [:], playSessionId: "session-\(reopened)",
                                                  onStop: {}, onStopAcknowledged: { true })
                },
                onStopAcknowledged: { true }))
        }
        let controller = PlaybackController(item: item, sessionSource: source, identity: identity,
                                            client: client, maxVideoBitrateKbps: 4_000)
        controller.makeRecoveryClient = { PlexClient(session: http, identity: $0) }
        if backend != .plex {
            controller.timeline = TimelineReporter(
                item: item, server: nil, token: nil, identity: identity, client: client,
                player: controller.player,
                mediaBrowserProgressSession: { [weak controller] in controller?.mediaBrowserProgressSession },
                mediaBrowserProgressExecutor: MediaBrowserRequestExecutor(session: http))
        }
        return controller
    }

    private static func makeStub(_ log: TestLockedBox<[URLRequest]>) -> TestURLProtocolStub {
        TestURLProtocolStub(handler: { request in
            var recorded = request
            // URLSession hands a protocol the body as a stream.
            if recorded.httpBody == nil, let stream = request.httpBodyStream { recorded.httpBody = read(stream) }
            log.withValue { $0.append(recorded) }
            let url = try #require(request.url)
            let body = switch url.lastPathComponent {
            case "decision":
                #"{"MediaContainer":{"generalDecisionCode":1001,"Metadata":[{"Media":[{"Part":[{"Stream":[{"streamType":1,"decision":"transcode"}]}]}]}]}}"#
            case "start.m3u8": "#EXTM3U\n"
            default: "{}"
            }
            return (try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)),
                    Data(body.utf8))
        })
    }

    private nonisolated static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
            data.append(contentsOf: buffer[..<count])
        }
        return data
    }

    private static func reports(_ log: TestLockedBox<[URLRequest]>) -> [Report] {
        log.value.compactMap { request in
            guard let url = request.url else { return nil }
            if url.path.hasSuffix("/Sessions/Playing") { return .start }
            if url.path.hasSuffix("/Sessions/Playing/Progress") { return .progress }
            if url.path.hasSuffix("/Sessions/Playing/Stopped") { return .stopped }
            guard url.path.hasSuffix("/:/timeline") else { return nil }
            return query(url, "state") == "stopped" ? .stopped : .progress
        }
    }

    private static func lastReportedSession(_ log: TestLockedBox<[URLRequest]>) throws -> String? {
        let last = try #require(log.value.last { $0.url?.path.contains("/Sessions/Playing") == true })
        return try body(last)["PlaySessionId"] as? String
    }

    private static func stops(_ log: TestLockedBox<[URLRequest]>) -> Int {
        reports(log).count { $0 == .stopped }
    }

    private static func positionMs(_ request: URLRequest) throws -> Int? {
        if let time = request.url.flatMap({ query($0, "time") }) { return Int(time) }
        guard request.url?.path.contains("/Sessions/Playing") == true else { return nil }
        return (try body(request)["PositionTicks"] as? Int).map { $0 / 10_000 }
    }

    private static func body(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func query(_ url: URL, _ name: String) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }

    /// 16-bit mono PCM silence, so AVPlayer really plays, ends and seeks without network or sound.
    private static func makeSilentAudio(seconds: Int) throws -> URL {
        let rate = 8_000
        let bytes = rate * 2 * seconds
        var data = Data()
        func append(_ value: Int, size: Int) {
            for shift in 0..<size { data.append(UInt8((value >> (8 * shift)) & 0xff)) }
        }
        data.append(Data("RIFF".utf8)); append(36 + bytes, size: 4)
        data.append(Data("WAVEfmt ".utf8)); append(16, size: 4)
        append(1, size: 2); append(1, size: 2)
        append(rate, size: 4); append(rate * 2, size: 4)
        append(2, size: 2); append(16, size: 2)
        data.append(Data("data".utf8)); append(bytes, size: 4)
        data.append(Data(count: bytes))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("attempt-\(UUID().uuidString).wav")
        try data.write(to: url)
        return url
    }
}
