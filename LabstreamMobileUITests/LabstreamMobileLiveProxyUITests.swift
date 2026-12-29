import XCTest

/// Real playback with a look at the requests the server got. The Emby test uses the app's local
/// playback proxy (#533, #534), which the app needs when a converted film resumes partway through.
/// The Plex test restarts a film while the server's answer to a stop is late or missing (#529).
/// Run one with
///
///     scripts/fixture-simulator-check.py iphone --allow-simulator --only LabstreamMobileLiveProxyUITests/testEmbyResumedConversionStopsWithThePlayer
///
/// Run one test at a time: Close saves the position, and only a new run rewinds it.
///
/// The film plays by way of `scripts/fault_proxy.py`, which lists every request the server gets and
/// says which of them came through the app's proxy. An advancing clock does not prove the picture is
/// right, so look at the screenshots: each frame shows the film's title and a clock.
final class LabstreamMobileLiveProxyUITests: XCTestCase {
    private struct Request: Decodable {
        let path: String
        let client: String
        let open: Bool
        var isMedia: Bool { path.contains(".ts") || path.contains(".m3u8") || path.contains(".mp4") }
        func query(_ name: String) -> String? {
            URLComponents(string: path)?.queryItems?.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
    }

    /// The server whose requests a test reads.
    private var backend = "emby"

    /// The first stop reaches the server six seconds late, after the app gave up waiting and started
    /// the replacement. Later ones never arrive while the film plays.
    @MainActor
    func testPlexQualityChangesSurviveLateAndLostStops() throws {
        backend = "plex"
        try setFaults([["path": "/universal/stop", "delay": 6, "times": 1], ["path": "/universal/stop", "delay": 50]])
        let app = try fixtureServerApp("plex", [
            "--ui-testing-capture", "--ui-testing-open-item", "Drift Harbor",
            "-homeMaxVideoBitrateKbps", "8000", "-remoteMaxVideoBitrateKbps", "8000", "-diagnosticLoggingEnabled", "YES"])
        let url = try XCTUnwrap(app.launchArguments.firstIndex(of: "--fixture-server-url")) + 1
        let direct = try XCTUnwrap(URL(string: app.launchArguments[url]))
        let token = app.launchArguments[try XCTUnwrap(app.launchArguments.firstIndex(of: "--fixture-server-token")) + 1]
        app.launchArguments[url] = try fixtureServerValue("FAULTS", "plex")
        app.launch()
        defer { app.terminate() }
        /// The app's sessions, oldest first, and those the server is transcoding.
        func sessions() throws -> (started: [String], running: [String]) {
            var started: [String] = []
            for request in try requests() where request.path.contains("/universal/decision") {
                if let id = request.query("session"), !started.contains(id) { started.append(id) }
            }
            var list = try XCTUnwrap(URLComponents(url: direct, resolvingAgainstBaseURL: false))
            list.path = "/transcode/sessions"
            list.queryItems = [.init(name: "X-Plex-Token", value: token)]
            let answer = fetch(try XCTUnwrap(list.url))
            XCTAssertEqual(answer.status, 200, "the server lists its transcodes")
            let text = String(decoding: answer.body, as: UTF8.self)
            return (started, started.filter { text.contains("key=\"\($0)\"") })
        }

        let resume = app.buttons["Resume"].firstMatch
        XCTAssertTrue(resume.waitForExistence(timeout: 45), "Drift Harbor opens partly watched")
        resume.tap()
        expectMoving(app, "resume", within: 225...330)
        XCTAssertEqual(try sessions().started.count, 1)

        for (count, kbps) in [(2, 3000), (3, 2000)] {
            try choose(app.buttons["playback.quality.\(kbps)"].firstMatch, from: "Quality", in: app)
            for _ in 0..<20 where try sessions().started.count < count { usleep(500_000) }
            sleep(7) // Past the late stop.
            let now = try sessions()
            XCTAssertEqual(now.started.count, count, "each restart has its own session")
            XCTAssertEqual(now.running, now.started.suffix(1), "only the replacement runs")
            let sent = try requests().filter { $0.path.contains("/universal/stop") || $0.path.contains("/universal/decision") }
            let stop = sent.firstIndex { $0.path.contains("/stop") && $0.query("session") == now.started[count - 2] }
            let start = sent.firstIndex { $0.path.contains("/decision") && $0.query("session") == now.started[count - 1] }
            XCTAssertLessThan(try XCTUnwrap(stop, "the old session is stopped"), try XCTUnwrap(start), "before the restart")
            expectMoving(app, "quality-\(kbps)", within: 225...480)
        }

        try setFaults([])
        closePlayer(app)
        for _ in 0..<20 where try !sessions().running.isEmpty { usleep(500_000) }
        XCTAssertEqual(try sessions().running, [], "Close ends the transcode")
    }

    @MainActor
    func testEmbyResumedConversionStopsWithThePlayer() throws {
        let (app, direct, token) = try resumeConvertedFilm()
        defer { app.terminate() }

        try seek(app, to: 450)
        expectMoving(app, "seek", within: 400...520)

        try choose(app.buttons["playback.quality.3000"].firstMatch, from: "Quality", in: app)
        expectMoving(app, "quality", within: 400...560)

        // Hold every segment, go back to 5:00, and close once the proxy is waiting for one.
        try setFaults([["path": "\\.ts", "delay": 15]])
        let earlier = Set(try requests().compactMap { $0.query("PlaySessionId") })
        try choose(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Chapter 2")).firstMatch,
                   from: "Chapters", in: app)
        var waiting: Request?
        for _ in 0..<60 where waiting == nil {
            waiting = try requests().last {
                $0.path.contains(".ts") && $0.client == "proxy" && $0.open
                    && $0.query("PlaySessionId").map(earlier.contains) == false
            }
            if waiting == nil { usleep(500_000) }
        }
        XCTAssertNotNil(waiting, "the proxy is waiting for a segment")
        checkpoint("emby-proxy-buffering")
        closePlayer(app)
        let closed = try requests()
        let ended = Set(closed.filter(\.isMedia).compactMap { $0.query("PlaySessionId") })
        XCTAssertFalse(ended.isEmpty)
        let closedAt = Date()
        try setFaults([])

        // Straight on to another film.
        app.navigationBars.buttons.firstMatch.tap()
        let next = titleButton(app, "Amber Coast")
        XCTAssertTrue(next.waitForExistence(timeout: 15))
        next.tap()
        let play = app.buttons.matching(NSPredicate(format: "label IN %@", ["Play", "Resume"])).firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 20))
        play.tap()
        expectMoving(app, "next-film", within: 0...60)
        while Date().timeIntervalSince(closedAt) < 20 { sleep(1) }
        let after = try requests()
        let late = after.dropFirst(closed.count).filter { $0.isMedia && $0.query("PlaySessionId").map(ended.contains) == true }
        XCTAssertTrue(late.isEmpty, "\(late.count) media requests for the closed film after Close")
        XCTAssertFalse(after.prefix(closed.count).contains { $0.isMedia && $0.open }, "a request of the closed film is still open")

        closePlayer(app)
        let count = try requests().filter(\.isMedia).count
        sleep(5)
        let final = try requests()
        XCTAssertEqual(final.filter(\.isMedia).count, count, "media requests after the last Close")
        let devices = Set(final.compactMap { $0.query("DeviceId") })
        XCTAssertFalse(devices.isEmpty)
        let busy = try sessions(direct, token: token).filter {
            devices.contains($0.DeviceId ?? "") && ($0.NowPlayingItem != nil || $0.TranscodingInfo != nil)
        }
        XCTAssertTrue(busy.isEmpty, "\(busy.count) of the app's sessions still play or convert")
    }

    /// #524: a smoke check of Close straight after a seek. Segments are held, so the app is still
    /// setting up the new stream. Nothing of the film may keep loading through the app's proxy. The
    /// exact orders are tested in `PlaybackFormalModelFindingsTests`.
    @MainActor
    func testEmbyCloseStraightAfterASeekStopsTheProxy() throws {
        let (app, _, _) = try resumeConvertedFilm()
        defer { app.terminate() }
        try setFaults([["path": "\\.ts", "delay": 15]])
        // Before the point it resumed from, so it is never buffered and the app has to reopen.
        try seek(app, to: 120)
        closePlayer(app)
        try setFaults([])
        sleep(3) // Requests already on their way to the server when the player closed.
        let closed = try requests()
        sleep(20)
        let after = try requests()
        let late = after.dropFirst(closed.count).filter { $0.isMedia && $0.client == "proxy" }
        XCTAssertTrue(late.isEmpty, "\(late.count) requests through the app's proxy after Close")
        XCTAssertFalse(after.contains { $0.isMedia && $0.client == "proxy" && $0.open }, "a proxy request is still open")
        checkpoint("emby-proxy-closed-after-seek")
    }

    /// Opens a film that Emby has to convert, resumes it partway through and checks that it plays
    /// through the app's proxy. Also returns the server's own address and token.
    @MainActor
    private func resumeConvertedFilm() throws -> (app: XCUIApplication, server: URL, token: String) {
        try setFaults([])
        // Drift Harbor is MPEG-2, so the server always converts it, and it starts at 4:00 of 10:00.
        let app = try fixtureServerApp("emby", [
            "--ui-testing-capture", "--ui-testing-open-item", "Drift Harbor",
            "-homeMaxVideoBitrateKbps", "8000", "-remoteMaxVideoBitrateKbps", "8000", "-diagnosticLoggingEnabled", "YES"])
        let url = try XCTUnwrap(app.launchArguments.firstIndex(of: "--fixture-server-url")) + 1
        let direct = try XCTUnwrap(URL(string: app.launchArguments[url]))
        let token = try XCTUnwrap(app.launchArguments.firstIndex(of: "--fixture-server-token")) + 1
        app.launchArguments[url] = try fixtureServerValue("FAULTS", "emby") + direct.path
        app.launch()

        let resume = app.buttons["Resume"].firstMatch
        XCTAssertTrue(resume.waitForExistence(timeout: 45), "Drift Harbor opens partly watched")
        resume.tap()
        expectMoving(app, "resume", within: 225...300)
        let proxied = try requests().filter { $0.isMedia && $0.client == "proxy" }
        XCTAssertFalse(proxied.isEmpty, "the film plays through the app's proxy")
        return (app, direct, app.launchArguments[token])
    }

    // MARK: - Player

    /// The controls hide by themselves. A tap on the picture brings them back.
    @MainActor
    private func showControls(_ app: XCUIApplication, timeout: TimeInterval = 15) {
        let timeline = app.sliders["playback.timeline"].firstMatch
        let surface = app.descendants(matching: .any)["playback.surface"].firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        while !timeline.waitForExistence(timeout: 2), Date() < deadline {
            if surface.exists { surface.tap() }
        }
    }

    /// The film's clock, or nil if the controls hid before it could be read. The film runs ten minutes.
    @MainActor
    private func position(_ app: XCUIApplication) -> Int? {
        guard let label = try? app.playbackRemainingTime.snapshot().label else { return nil }
        let parts = label.dropFirst("Remaining ".count).split(separator: ":").map { Int($0) }
        guard !parts.isEmpty, !parts.contains(nil) else { return nil }
        return 600 - parts.reduce(0) { $0 * 60 + ($1 ?? 0) }
    }

    /// Drag the timeline. The controls stay for five seconds after they appear, so let old ones hide
    /// and start with fresh ones. The clock already shows the target during a drag, so only a new
    /// playback request proves the seek.
    @MainActor
    private func seek(_ app: XCUIApplication, to seconds: Int) throws {
        func opens() throws -> Int { try requests().filter { $0.path.contains("PlaybackInfo") }.count }
        let timeline = app.sliders["playback.timeline"].firstMatch
        let before = try opens()
        for _ in 0..<4 {
            _ = timeline.waitForNonExistence(timeout: 8)
            showControls(app)
            guard timeline.exists else { continue }
            timeline.adjust(toNormalizedSliderPosition: CGFloat(seconds) / 600)
            for _ in 0..<10 {
                if try opens() > before { return }
                usleep(500_000)
            }
        }
        XCTFail("the app asks the server to continue from \(seconds) seconds")
    }

    /// Two screenshots a few seconds apart, with the clock inside `range` and moving between them.
    @MainActor
    private func expectMoving(_ app: XCUIApplication, _ step: String, within range: ClosedRange<Int>) {
        let deadline = Date().addingTimeInterval(90)
        var first: Int?, moved = false
        while Date() < deadline, !moved {
            showControls(app)
            guard let now = position(app) else { continue }
            if range.contains(now) {
                if let start = first { moved = now > start } else { first = now }
            } else {
                first = nil // Still showing the time from before a seek.
            }
            if !moved { sleep(1) }
        }
        XCTAssertTrue(moved, "\(step): the clock moves inside \(range)")
        checkpoint("\(backend)-proxy-\(step)-1")
        sleep(3)
        checkpoint("\(backend)-proxy-\(step)-2")
        showControls(app)
        if let now = position(app) { XCTAssertTrue(range.contains(now), "\(step): the clock stays inside \(range)") }
    }

    @MainActor
    private func choose(_ option: XCUIElement, from menu: String, in app: XCUIApplication) throws {
        for _ in 0..<6 where !option.exists {
            app.tapPlayerControl(menu)
            _ = option.waitForExistence(timeout: 2)
        }
        XCTAssertTrue(option.exists, "\(menu) menu")
        option.tap()
        let close = app.buttons["playback.menu.close"].firstMatch
        if close.waitForExistence(timeout: 1) { close.tap() }
    }

    @MainActor
    private func closePlayer(_ app: XCUIApplication) {
        let surface = app.descendants(matching: .any)["playback.surface"].firstMatch
        for _ in 0..<6 where surface.exists {
            app.tapPlayerControl("Close")
            _ = surface.waitForNonExistence(timeout: 2)
        }
        XCTAssertFalse(surface.exists, "the player closes")
    }

    // MARK: - Server

    private struct Session: Decodable {
        struct Present: Decodable { init(from decoder: any Decoder) throws {} }
        let DeviceId: String?
        let NowPlayingItem: Present?
        let TranscodingInfo: Present?
    }

    @MainActor
    private func sessions(_ server: URL, token: String) throws -> [Session] {
        try JSONDecoder().decode([Session].self, from: fetch(server.appendingPathComponent("Sessions"),
                                                             headers: ["X-Emby-Token": token]).body)
    }

    @MainActor
    private func requests() throws -> [Request] {
        try JSONDecoder().decode([Request].self, from: fetch(control("/__requests")).body)
    }

    @MainActor
    private func setFaults(_ rules: [[String: Any]]) throws {
        let answer = try fetch(control("/__faults"), posting: JSONSerialization.data(withJSONObject: rules))
        XCTAssertEqual(answer.status, 204, "the proxy accepts the rules")
    }

    private func control(_ path: String) throws -> URL {
        try XCTUnwrap(URL(string: fixtureServerValue("FAULTS", backend) + path))
    }

    @MainActor
    private func fetch(_ url: URL, posting body: Data? = nil,
                       headers: [String: String] = [:]) -> (status: Int?, body: Data) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.allHTTPHeaderFields = headers
        request.httpBody = body
        let done = expectation(description: "fetch \(url.lastPathComponent)")
        nonisolated(unsafe) var result: (status: Int?, body: Data) = (nil, Data())
        URLSession(configuration: .ephemeral).dataTask(with: request) { data, response, _ in
            result = ((response as? HTTPURLResponse)?.statusCode, data ?? Data())
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 10)
        return result
    }
}
