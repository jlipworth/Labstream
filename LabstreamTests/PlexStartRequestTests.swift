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

    private nonisolated static func answer(_ held: TestHeldURLRequest) {
        guard let url = held.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else { return }
        let body = switch url.lastPathComponent {
        case "start.m3u8": master
        case "index.m3u8": child
        case "decision":
            #"{"MediaContainer":{"generalDecisionCode":1001,"Metadata":[{"Media":[{"Part":[{"Stream":[{"streamType":1,"decision":"transcode"}]}]}]}]}}"#
        default: "{}"
        }
        held.finish(response: response, data: Data(body.utf8))
    }

    /// The header and the first segment are both held, so this finishes only when they overlap.
    @Test func prewarmReusesTheMasterAndPollsHeaderAndSegmentTogether() async throws {
        let host = TestURLProtocolStub.uniqueHost("prewarm")
        let names = TestLockedBox<[String]>([])
        let waiting = TestLockedBox<[TestHeldURLRequest]>([])
        let stub = TestURLProtocolStub(route: .host(host), onStart: { held in
            let name = held.url?.lastPathComponent ?? ""
            names.withValue { $0.append(name) }
            guard name == "header" || name == "00000.m4s" else { return Self.answer(held) }
            let both = waiting.withValue { list -> [TestHeldURLRequest] in
                list.append(held)
                return list.count == 2 ? list : []
            }
            both.forEach(Self.answer)
        })
        URLProtocol.registerClass(PrewarmHostProtocol.self)
        defer { URLProtocol.unregisterClass(PrewarmHostProtocol.self); stub.invalidate() }

        let start = try #require(URL(string: "https://\(host)/video/:/transcode/universal/start.m3u8"))
        let result = await HLSSessionPrewarmer.prewarm(startURL: start, headers: [:], master: Self.master,
                                                       together: true, budgetSeconds: 5)
        #expect(result.outcome == .ready)
        #expect(result.polls == 2)
        #expect(names.value.first == "index.m3u8")
        #expect(names.value.sorted() == ["00000.m4s", "header", "index.m3u8"])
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

/// The prewarmer uses the shared session, so this must not claim other tests' requests.
private final class PrewarmHostProtocol: TestURLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasPrefix("prewarm-") == true
    }
}
