import AVFoundation
import Foundation
import PMSKit
import Testing
@testable import Labstream

@MainActor
@Suite("Serialized playback reports", .timeLimit(.minutes(1)))
struct TimelineReporterTests {
    enum Scenario: CaseIterable, Sendable {
        case accepted, rejected, replacement, replacementAfterRejection, stopped

        var changesSession: Bool { self == .replacement || self == .replacementAfterRejection }
        var acceptsStart: Bool { self == .accepted || self == .replacement }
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
        let limit = endAtLimit(requests.continuation, waitingFor: "the reports to be sent")
        defer { limit.cancel() }
        var sent = requests.stream.makeAsyncIterator()
        reporter.report(state: .playing, force: false, positionMs: 100)
        let first = await sent.next()
        #expect(first?.url?.path == "/Sessions/Playing")

        // Keep the response pending until the next report has been queued.
        if scenario.changesSession {
            session.withValue { $0.playSessionID = "second" }
            reporter.report(state: .playing, force: false, positionMs: 200)
        } else {
            reporter.report(state: .playing, force: true, positionMs: 150)
            reporter.report(state: scenario == .stopped ? .stopped : .paused,
                            force: false, positionMs: 200)
        }
        session.withValue { $0.playSessionID = "unqueued" }
        responses.continuation.yield(scenario.acceptsStart ? 204 : 500)
        var next = await sent.next()
        responses.continuation.yield(204)
        if scenario.changesSession, backend == .emby {
            // Emby would save this position a minute later if the session were left open (#810).
            let stop = try #require(next)
            let stopData = try #require(stop.httpBody)
            let stopBody = try #require(JSONSerialization.jsonObject(with: stopData) as? [String: Any])
            #expect(stop.url?.path == "/Sessions/Playing/Stopped")
            #expect(stopBody["PlaySessionId"] as? String == "first")
            #expect(stopBody["PositionTicks"] as? Int == 1_000_000)
            next = await sent.next()
            responses.continuation.yield(204)
        }
        let request = try #require(next)
        let body = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["PositionTicks"] as? Int == 2_000_000)
        #expect(json["PlaySessionId"] as? String == (scenario.changesSession ? "second" : "first"))
        switch scenario {
        case .accepted:
            #expect(request.url?.path == "/Sessions/Playing/Progress")
            #expect(json["IsPaused"] as? Bool == true)
        case .replacement: // Another start would count another play (#712).
            #expect(request.url?.path == "/Sessions/Playing/Progress")
        case .rejected, .replacementAfterRejection:
            #expect(request.url?.path == "/Sessions/Playing")
        case .stopped:
            #expect(request.url?.path == "/Sessions/Playing/Stopped")
        }
    }

    enum StopAnswer: CaseIterable, Sendable { case none, refused }

    /// A server that doesn't confirm the replaced session's stop delays the new session's reports by
    /// no more than the limit. It is asked three times, and once more before the final stop (#810).
    @Test(arguments: StopAnswer.allCases)
    func unconfirmedStopOfAReplacedSessionIsBounded(_ answer: StopAnswer) async throws {
        let identity = ClientIdentity(clientIdentifier: "timeline-test", product: "Labstream",
                                      version: "1", deviceName: "Test")
        let server = try #require(URL(string: "https://fixture.invalid"))
        let session = TestLockedBox(MediaBrowserPlaybackProgressSession(
            backend: .emby, server: server, token: "fixture", userID: "user",
            identity: identity, itemID: "item", mediaSourceID: "source",
            playSessionID: "first", playMethod: .transcode))
        let log = TestLockedBox<[String]>([])
        let executor = MediaBrowserRequestExecutor { request in
            let data = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let id = try #require(body["PlaySessionId"] as? String)
            let event = try #require(request.url?.lastPathComponent)
            log.withValue { $0.append("\(event) \(id)") }
            let isReplacedStop = event == "Stopped" && id == "first"
            // Ends early only because the reporter stops waiting.
            if isReplacedStop, answer == .none { try await Task.sleep(for: .seconds(600)) }
            return (Data(), try #require(HTTPURLResponse(url: server, statusCode: isReplacedStop ? 500 : 204,
                                                         httpVersion: nil, headerFields: nil)))
        }
        let reporter = TimelineReporter(
            item: MediaItem(ratingKey: "item", title: "Fixture", type: "movie", duration: 60_000),
            server: nil, token: nil, identity: identity, client: PlexClient(identity: identity),
            player: AVPlayer(), mediaBrowserProgressSession: { session.value },
            mediaBrowserProgressExecutor: executor)
        reporter.replacedSessionStopLimit = answer == .none ? 0.05 : 30
        reporter.isReadyForReporting = true
        var expected: [String] = []
        func send(_ state: TimelineRequest.State, _ requests: String...) async {
            expected += requests
            reporter.report(state: state, force: true, positionMs: expected.count * 1_000)
            #expect(await eventually(within: 20) { log.value.count >= expected.count })
            #expect(log.value == expected)
        }
        await send(.playing, "Playing first")
        session.withValue { $0.playSessionID = "second" }
        for _ in 1...3 { await send(.playing, "Stopped first", "Progress second") }
        await send(.playing, "Progress second")
        await send(.stopped, "Stopped first", "Stopped second")
    }

    /// Two reopens while the server hangs: one stop without an answer can't hold back the other (#810).
    @Test func everyReplacedSessionIsStoppedAtOnce() async throws {
        let identity = ClientIdentity(clientIdentifier: "timeline-test", product: "Labstream",
                                      version: "1", deviceName: "Test")
        let server = try #require(URL(string: "https://fixture.invalid"))
        let session = TestLockedBox(MediaBrowserPlaybackProgressSession(
            backend: .emby, server: server, token: "fixture", userID: "user",
            identity: identity, itemID: "item", mediaSourceID: "source",
            playSessionID: "first", playMethod: .transcode))
        let log = TestLockedBox<[String]>([])
        let executor = MediaBrowserRequestExecutor { request in
            let data = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let id = try #require(body["PlaySessionId"] as? String)
            let event = try #require(request.url?.lastPathComponent)
            try Task.checkCancellation() // As URLSession does, a cancelled task sends nothing.
            log.withValue { $0.append("\(event) \(id)") }
            if event == "Stopped" { try await Task.sleep(for: .seconds(600)) }
            return (Data(), try #require(HTTPURLResponse(url: server, statusCode: 204,
                                                         httpVersion: nil, headerFields: nil)))
        }
        let reporter = TimelineReporter(
            item: MediaItem(ratingKey: "item", title: "Fixture", type: "movie", duration: 60_000),
            server: nil, token: nil, identity: identity, client: PlexClient(identity: identity),
            player: AVPlayer(), mediaBrowserProgressSession: { session.value },
            mediaBrowserProgressExecutor: executor)
        reporter.replacedSessionStopLimit = 3 // Leaves a busy host time to start both.
        reporter.isReadyForReporting = true
        for id in ["first", "second", "third"] {
            session.withValue { $0.playSessionID = id }
            reporter.report(state: .playing, force: true, positionMs: 1_000)
            #expect(await eventually(within: 20) { log.value.last?.hasSuffix(" \(id)") == true })
        }
        #expect(log.value.prefix(3) == ["Playing first", "Stopped first", "Progress second"])
        #expect(Set(log.value.dropFirst(3).dropLast()) == ["Stopped first", "Stopped second"])
        #expect(log.value.last == "Progress third")
    }

    /// #690: a kept episode list must not outlive a report that moved its resume point.
    @Test(arguments: [("episode", true), ("track", false)])
    func reportsDropKeptEpisodeLists(type: String, expected: Bool) async throws {
        let identity = ClientIdentity(clientIdentifier: "timeline-test", product: "Labstream",
                                      version: "1", deviceName: "Test")
        let server = try #require(URL(string: "https://fixture.invalid"))
        let watchState = WatchStateRevision()
        let sends = TestLockedBox<[Bool]>([])
        let session = MediaBrowserPlaybackProgressSession(
            backend: .jellyfin, server: server, token: "fixture", userID: "user", identity: identity,
            itemID: "item", mediaSourceID: "source", playSessionID: "play", playMethod: .directPlay)
        let executor = MediaBrowserRequestExecutor { _ in
            let isChanging = await watchState.isChanging
            sends.withValue { $0.append(isChanging) }
            throw URLError(.timedOut)
        }
        let reporter = TimelineReporter(
            item: MediaItem(ratingKey: "item", title: "Fixture", type: type, duration: 60_000),
            server: nil, token: nil, identity: identity, client: PlexClient(identity: identity),
            player: AVPlayer(), mediaBrowserProgressSession: { session },
            mediaBrowserProgressExecutor: executor, watchState: watchState)
        // Closing in the credits: the position, then the watched mark, which is retried once.
        reporter.report(state: .stopped, force: true, positionMs: 1_000)
        reporter.scrobble(trigger: .exit)
        #expect(watchState.isChanging == expected)
        await yieldUntil("three reports are sent") { sends.value.count >= 3 && !watchState.isChanging }
        // No gap between the three, in which a page could read a half-updated list.
        #expect(sends.value == [expected, expected, expected])
        #expect(watchState.value == (expected ? 2 : 0))
    }
}
