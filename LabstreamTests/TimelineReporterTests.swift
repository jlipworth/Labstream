import AVFoundation
import Foundation
import PMSKit
import Testing
@testable import Labstream

@MainActor
@Suite("Serialized playback reports", .timeLimit(.minutes(1)))
struct TimelineReporterTests {
    enum Scenario: CaseIterable, Sendable {
        case accepted, rejected, replacement, stopped
    }

    @Test(arguments: Scenario.allCases, [MediaBrowserPlaybackProgressSession.Backend.jellyfin, .emby])
    func heartbeatWhileStartIsPending(
        _ scenario: Scenario, backend: MediaBrowserPlaybackProgressSession.Backend
    ) async throws {
        let identity = ClientIdentity(clientIdentifier: "timeline-test", product: "Labstream",
                                      version: "1", deviceName: "Test")
        let server = try #require(URL(string: "https://fixture.invalid"))
        let session = TestLockedBox(MediaBrowserPlaybackProgressSession(
            backend: backend, server: server, token: "fixture", userID: "user",
            identity: identity, itemID: "item", mediaSourceID: "source",
            playSessionID: "first", playMethod: .directPlay))
        let requests = AsyncStream.makeStream(of: URLRequest.self)
        let responses = AsyncStream.makeStream(of: Int.self)
        defer {
            requests.continuation.finish()
            responses.continuation.finish()
        }
        let executor = MediaBrowserRequestExecutor { request in
            requests.continuation.yield(request)
            var statuses = responses.stream.makeAsyncIterator()
            guard let status = await statuses.next(),
                  let response = HTTPURLResponse(url: server, statusCode: status,
                                                 httpVersion: nil, headerFields: nil) else {
                throw URLError(.cancelled)
            }
            return (Data(), response)
        }
        let reporter = TimelineReporter(
            item: MediaItem(ratingKey: "item", title: "Fixture", type: "movie", duration: 60_000),
            server: nil, token: nil, identity: identity, client: PlexClient(identity: identity),
            player: AVPlayer(), mediaBrowserProgressSession: { session.value },
            mediaBrowserProgressExecutor: executor)
        reporter.isReadyForReporting = true
        var sent = requests.stream.makeAsyncIterator()
        reporter.report(state: .playing, force: false, positionMs: 100)
        let first = await sent.next()
        #expect(first?.url?.path == "/Sessions/Playing")

        // Keep the response pending until the next report has been queued.
        if scenario == .replacement {
            session.withValue { $0.playSessionID = "second" }
            reporter.report(state: .playing, force: false, positionMs: 200)
        } else {
            reporter.report(state: .playing, force: true, positionMs: 150)
            reporter.report(state: scenario == .stopped ? .stopped : .paused,
                            force: false, positionMs: 200)
        }
        session.withValue { $0.playSessionID = "unqueued" }
        responses.continuation.yield(scenario == .rejected || scenario == .stopped ? 500 : 204)
        let next = await sent.next()
        responses.continuation.yield(204)
        let request = try #require(next)
        let body = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["PositionTicks"] as? Int == 2_000_000)
        #expect(json["PlaySessionId"] as? String == (scenario == .replacement ? "second" : "first"))
        switch scenario {
        case .accepted:
            #expect(request.url?.path == "/Sessions/Playing/Progress")
            #expect(json["IsPaused"] as? Bool == true)
        case .rejected, .replacement:
            #expect(request.url?.path == "/Sessions/Playing")
        case .stopped:
            #expect(request.url?.path == "/Sessions/Playing/Stopped")
        }
    }
}
