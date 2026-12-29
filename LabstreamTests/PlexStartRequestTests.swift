import AVFoundation
import Foundation
import PMSKit
import Testing
@testable import Labstream

/// Requests Plex playback makes before AVPlayer attaches. Each one that waits for the last costs a
/// full round trip on a distant server (#380).
@Suite(.serialized)
@MainActor
struct PlexStartRequestTests {
    private nonisolated static let master = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000\nsession/a/base/index.m3u8\n"
    private nonisolated static let child = "#EXTM3U\n#EXT-X-MAP:URI=\"header\"\n#EXTINF:10,\n00000.m4s\n#EXTINF:10,\n00001.m4s\n"

    private nonisolated static func body(for name: String, videoDecision: String = "transcode") -> String {
        switch name {
        case "start.m3u8": master
        case "index.m3u8": child
        case "decision":
            #"{"MediaContainer":{"generalDecisionCode":1001,"Metadata":[{"Media":[{"Part":[{"Stream":[{"streamType":1,"decision":"\#(videoDecision)"}]}]}]}]}}"#
        default: "{}"
        }
    }

    private nonisolated static func answer(_ held: TestHeldURLRequest) {
        guard let url = held.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else { return }
        held.finish(response: response, data: Data(body(for: url.lastPathComponent).utf8))
    }

    /// The header and the first segment each wait for the other, so this finishes only when they overlap.
    @Test func prewarmReusesTheMasterAndPollsHeaderAndSegmentTogether() async throws {
        let headerAsked = TestGate(), segmentAsked = TestGate()
        let server = try await TestHTTPServer { request in
            switch request.name {
            case "header": await headerAsked.open(); await segmentAsked.wait()
            case "00000.m4s": await segmentAsked.open(); await headerAsked.wait()
            default: break
            }
            return .init(Self.body(for: request.name))
        }
        defer { server.stop() }

        let result = await HLSSessionPrewarmer.prewarm(startURL: server.url("/video/:/transcode/universal/start.m3u8"),
                                                       headers: [:], master: Self.master, together: true, budgetSeconds: 5)
        #expect(result.outcome == .ready)
        #expect(result.polls == 2)
        let names = server.requests.map(\.name)
        #expect(names.first == "index.m3u8")
        #expect(names.sorted() == ["00000.m4s", "header", "index.m3u8"])
    }

    /// #678: opening at 0 and seeking later left the first frame on screen for seconds. The retry
    /// after AVPlayer gives up still opens at 0.
    @Test(arguments: [false, true])
    func originalQualityOpensAtTheResumePointExceptOnTheRetry(isRetry: Bool) async throws {
        let server = try await TestHTTPServer { .init(Self.body(for: $0.name, videoDecision: "copy")) }
        defer { server.stop() }
        let identity = ClientIdentity(clientIdentifier: "fixture", product: "Labstream", version: "1", deviceName: "Test")
        let preferences = TestUserDefaults()
        preferences.defaults.set(SubtitleAutoSelectMode.manual.rawValue,
                                 forKey: PlaybackPreferences.Keys.subtitleAutoSelectMode)
        let controller = PlaybackController(
            item: MediaItem(ratingKey: "fixture", title: "Fixture", type: "movie", media: [
                Media(id: 1, part: [Part(id: 10, key: "/part/10", streams: [])]),
            ]),
            sessionSource: .plex(PlexPlaybackSession(server: server.baseURL, token: "fixture-token")),
            identity: identity, client: PlexClient(identity: identity),
            maxVideoBitrateKbps: 0, trackPreferenceDefaults: preferences.defaults)
        defer { controller.stop() }
        controller.startupDeadlineRetryAttempted = isRetry

        await controller.startStreaming(resumeOffsetMsOverride: 15_250, stoppingPreviousTranscode: false,
                                        generation: controller.playbackGeneration)
        let item = try #require(controller.player.currentItem)
        let requested = server.requests
        func offset(_ name: String) throws -> String? {
            let request = try #require(requested.first { $0.name == name })
            return URLComponents(url: server.url(request.target), resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "offset" }?.value
        }
        #expect(try offset("decision") == (isRetry ? nil : "15"))
        #expect(try offset("start.m3u8") == (isRetry ? nil : "15"))
        let segments = requested.map(\.name).filter { $0.hasSuffix(".m4s") }
        #expect(segments.first == (isRetry ? "00000.m4s" : "00001.m4s"))
        #expect(item.currentTime().seconds == (isRetry ? 0 : 15.25))
    }

    /// #680: AVPlayer rejects a converted HDR film when it opens the master, because Plex does not declare
    /// the HDR marking there. Other films keep the master, which only AVPlayer then requests.
    @Test(arguments: [
        ConvertedFilm(streams: [.init(id: 1, streamType: 1, codec: "hevc", colorTrc: "smpte2084")], opened: "index.m3u8"),
        ConvertedFilm(streams: [.init(id: 1, streamType: 1, codec: "hevc", colorTrc: "arib-std-b67")], opened: "index.m3u8"),
        ConvertedFilm(streams: [.init(id: 1, streamType: 1, codec: "hevc", colorTrc: "smpte2084")], opened: "index.m3u8",
                      approvedUnderOriginal: true),
        ConvertedFilm(streams: [], opened: "index.m3u8"),  // A play queue entry can lack its streams.
        ConvertedFilm(streams: [.init(id: 1, streamType: 1, codec: "h264", colorTrc: "bt709")], opened: "start.m3u8"),
        ConvertedFilm(streams: [.init(id: 1, streamType: 1, codec: "h264")], opened: "start.m3u8"),
    ])
    func aConvertedHDRFilmOpensItsMediaPlaylist(film: ConvertedFilm) async throws {
        let server = try await TestHTTPServer { .init(Self.body(for: $0.name)) }
        defer { server.stop() }
        let identity = ClientIdentity(clientIdentifier: "fixture", product: "Labstream", version: "1", deviceName: "Test")
        let preferences = TestUserDefaults()
        preferences.defaults.set(SubtitleAutoSelectMode.manual.rawValue,
                                 forKey: PlaybackPreferences.Keys.subtitleAutoSelectMode)
        let controller = PlaybackController(
            item: MediaItem(ratingKey: "fixture", title: "Fixture", type: "movie", media: [
                Media(id: 1, part: [Part(id: 10, key: "/part/10", streams: film.streams)]),
            ]),
            sessionSource: .plex(PlexPlaybackSession(server: server.baseURL, token: "fixture-token")),
            identity: identity, client: PlexClient(identity: identity),
            maxVideoBitrateKbps: film.approvedUnderOriginal ? 0 : 4_000, trackPreferenceDefaults: preferences.defaults)
        defer { controller.stop() }
        controller.videoTranscodeApprovedForCurrentItem = film.approvedUnderOriginal

        await controller.startStreaming(resumeOffsetMsOverride: 15_250, stoppingPreviousTranscode: false,
                                        generation: controller.playbackGeneration)
        let asset = try #require(controller.player.currentItem?.asset as? AVURLAsset)
        #expect(asset.url.lastPathComponent == film.opened)
        // Plex still has to start converting at the resume point.
        if film.opened == "index.m3u8" {
            let start = try #require(server.requests.first { $0.name == "start.m3u8" })
            #expect(start.target.contains("offset=15"))
        }
    }

    struct ConvertedFilm: Sendable {
        let streams: [PMSKit.Stream]
        let opened: String
        var approvedUnderOriginal = false
    }

    /// #827: the prewarm of an approved conversion requests the start first. If that got no answer, it
    /// may still reach Plex, whatever the app's HDR request and AVPlayer get for the same session.
    @Test(arguments: [false, true], ["bt709", "smpte2084"])
    func closeRepeatsItsStopAfterAnUnansweredPrewarm(answered: Bool, transfer: String) async throws {
        // The prewarm and AVPlayer use this server. The app's own client uses the stub.
        let server = try await TestHTTPServer { request in
            var response = TestHTTPServer.Response(Self.body(for: request.name))
            response.dropsConnection = request.name == "start.m3u8" && !answered
            return response
        }
        defer { server.stop() }
        let names = TestLockedBox<[String]>([])
        let stub = TestURLProtocolStub(onStart: { held in
            names.withValue { $0.append(held.url?.lastPathComponent ?? "") }
            Self.answer(held)
        })
        defer { stub.invalidate() }
        let identity = ClientIdentity(clientIdentifier: "fixture", product: "Labstream", version: "1", deviceName: "Test")
        let controller = PlaybackController(
            item: MediaItem(ratingKey: "fixture", title: "Fixture", type: "movie", media: [
                Media(id: 1, part: [Part(id: 10, key: "/part/10", streams: [
                    .init(id: 1, streamType: 1, codec: "hevc", colorTrc: transfer),
                ])]),
            ]),
            sessionSource: .plex(PlexPlaybackSession(server: server.baseURL, token: "fixture-token")),
            identity: identity,
            client: PlexClient(session: URLSession(configuration: stub.configuration), identity: identity),
            maxVideoBitrateKbps: 0)
        controller.videoTranscodeApprovedForCurrentItem = true
        controller.plexLateStart.resendDelays = [0.05, 0.1]

        await controller.startStreaming(stoppingPreviousTranscode: false, generation: controller.playbackGeneration)
        try #require(controller.player.currentItem != nil)
        try #require(server.requests.contains { $0.name == "start.m3u8" })
        #expect(names.value.contains("start.m3u8") == (transfer != "bt709"))
        controller.plexLateStart.startAnswered() // As the item's readiness does.
        controller.stop()
        await controller.waitForPendingStopRequests()
        #expect(names.value.filter { $0 == "stop" }.count == (answered ? 1 : 3))
    }

    @Test func restartsDoNotRepeatAnAcceptedSubtitleChoice() async throws {
        let preferences = TestUserDefaults()
        preferences.defaults.set(SubtitleAutoSelectMode.manual.rawValue,
                                 forKey: PlaybackPreferences.Keys.subtitleAutoSelectMode)
        let names = TestLockedBox<[String]>([])
        let stub = TestURLProtocolStub(onStart: { held in
            names.withValue { $0.append("\(held.request.httpMethod ?? "") \(held.url?.lastPathComponent ?? "")") }
            Self.answer(held)
        })
        defer { stub.invalidate() }
        let identity = ClientIdentity(clientIdentifier: "fixture", product: "Labstream", version: "1", deviceName: "Test")
        let controller = PlaybackController(
            item: MediaItem(ratingKey: "fixture", title: "Fixture", type: "movie", media: [
                Media(id: 1, part: [Part(id: 10, key: "/part/10", streams: [])]),
            ]),
            sessionSource: .plex(PlexPlaybackSession(server: try #require(URL(string: "https://192.0.2.10:32400")),
                                                     token: "fixture-token")),
            identity: identity,
            client: PlexClient(session: URLSession(configuration: stub.configuration), identity: identity),
            maxVideoBitrateKbps: 4_000, trackPreferenceDefaults: preferences.defaults)
        defer { controller.stop() }
        func count(_ name: String) -> Int { names.value.filter { $0 == name }.count }

        await controller.startStreaming(stoppingPreviousTranscode: false, generation: controller.playbackGeneration)
        #expect(count("PUT 10") == 1)
        await controller.startStreaming(generation: controller.playbackGeneration)
        #expect(count("GET decision") == 2)
        #expect(count("PUT 10") == 1)

        // After a failure the account's choice may have changed elsewhere, so Retry sends it again.
        controller.surfaceFailure(URLError(.timedOut))
        #expect(controller.acceptedPlexSubtitle == nil)
        await controller.startStreaming(generation: controller.playbackGeneration)
        #expect(count("PUT 10") == 2)
    }
}
