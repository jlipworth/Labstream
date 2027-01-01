import XCTest

/// #712: Jellyfin and Emby add a play for every "started playing" report, so one viewing must send
/// one, however often the app reopens the stream. The app reaches the server through
/// `scripts/fault_proxy.py`, which lists the reports. Counts and sessions come from the server.
extension LabstreamMobileLiveFixtureServerUITests {
    private struct Request: Decodable {
        let path: String
        let session: String?
        let play_method: String?
        let position: Int?
        var isStart: Bool { path.hasSuffix("/Sessions/Playing") }
        var isProgress: Bool { path.hasSuffix("/Sessions/Playing/Progress") }
        var isStop: Bool { path.hasSuffix("/Sessions/Playing/Stopped") }
    }

    private struct Watched: Decodable {
        struct Values: Decodable { let PlayCount: Int; let PlaybackPositionTicks: Int }
        let Id: String
        let UserData: Values
    }

    private struct Playing: Decodable {
        struct Item: Decodable { let Id: String }
        struct State: Decodable { let PlayMethod: String?; let PositionTicks: Int? }
        struct Conversion: Decodable { let IsVideoDirect: Bool? }
        let NowPlayingItem: Item?
        let PlayState: State?
        let TranscodingInfo: Conversion?
        var seconds: Int { (PlayState?.PositionTicks ?? 0) / 10_000_000 }
    }

    /// One film on one server. Asks the server directly, not through the proxy.
    @MainActor
    private struct Film {
        let backend: String, title: String, server: URL, token: String, user: String
        var id = ""
        /// The proxy lists requests from the whole run. These came before this film was opened.
        var earlierRequests = 0

        init(_ backend: String, _ title: String, arguments: [String]) async throws {
            func value(_ name: String) throws -> String {
                arguments[try XCTUnwrap(arguments.firstIndex(of: "--fixture-server-\(name)")) + 1]
            }
            self.backend = backend
            self.title = title
            server = try XCTUnwrap(URL(string: value("url")))
            token = try value("token")
            user = try value("user")
            struct Page: Decodable { let Items: [Watched] }
            let query = "Users/\(user)/Items?Recursive=true&IncludeItemTypes=Movie&SearchTerm="
                + title.replacingOccurrences(of: " ", with: "%20")
            let page = try await JSONDecoder().decode(Page.self, from: fetch(query))
            id = try XCTUnwrap(page.Items.first, title).Id
        }

        @discardableResult
        func fetch(_ path: String, method: String = "GET") async throws -> Data {
            var request = URLRequest(url: try XCTUnwrap(URL(string: "\(server.absoluteString)/\(path)")), timeoutInterval: 10)
            request.httpMethod = method
            request.setValue(backend == "emby" ? token : "MediaBrowser Token=\"\(token)\"",
                             forHTTPHeaderField: backend == "emby" ? "X-Emby-Token" : "Authorization")
            let (body, response) = try await URLSession(configuration: .ephemeral).data(for: request)
            let status = try XCTUnwrap((response as? HTTPURLResponse)?.statusCode)
            XCTAssertTrue((200..<300).contains(status), "HTTP \(status)")
            return body
        }

        func watched() async throws -> Watched.Values {
            try await JSONDecoder().decode(Watched.self, from: fetch("Users/\(user)/Items/\(id)")).UserData
        }

        func playing() async throws -> [Playing] {
            try await JSONDecoder().decode([Playing].self, from: fetch("Sessions"))
                .filter { $0.NowPlayingItem?.Id == id }
        }

        /// As `fixture-servers.py rewind` does, for this film only.
        func rewind() async throws { try await fetch("Users/\(user)/PlayedItems/\(id)", method: "DELETE") }
    }

    @MainActor
    private func requests(_ film: Film) async throws -> [Request] {
        let url = try XCTUnwrap(URL(string: fixtureServerValue("FAULTS", film.backend) + "/__requests"))
        let all = try await JSONDecoder().decode([Request].self,
                                                 from: URLSession(configuration: .ephemeral).data(from: url).0)
        return Array(all.dropFirst(film.earlierRequests))
    }

    private struct TimedOut: Error, CustomStringConvertible { let description: String }

    @MainActor
    private func waitUntil(_ what: String, seconds: Int = 60, _ done: () async throws -> Bool) async throws {
        for _ in 0..<(seconds * 2) {
            if try await done() { return }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw TimedOut(description: what)
    }

    @MainActor
    private func openFilm(_ backend: String, _ title: String, kbps: String) async throws -> (XCUIApplication, Film) {
        let app = try fixtureServerApp(backend, ["--ui-testing-open-item", title, keepPlayerControls, "-homeMaxVideoBitrateKbps", kbps,
                                                 "-remoteMaxVideoBitrateKbps", kbps])
        // Stopping at a failure can hang an async test before its teardown. Timeouts throw instead.
        continueAfterFailure = true
        var film = try await Film(backend, title, arguments: app.launchArguments)
        try await film.rewind()
        addTeardownBlock { [film] in try await film.rewind() }
        film.earlierRequests = try await requests(film).count
        try await setFaults([], for: backend)
        let url = try XCTUnwrap(app.launchArguments.firstIndex(of: "--fixture-server-url")) + 1
        app.launchArguments[url] = try fixtureServerValue("FAULTS", backend)
        app.launch()
        return (app, film)
    }

    @MainActor
    private func pressPlay(in app: XCUIApplication) {
        let play = app.buttons.matching(NSPredicate(format: "label IN %@", ["Play", "Resume"])).firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 30), "the film's page")
        play.tap()
    }

    /// Waits for a report from a session other than `previous`, at or past `position`, and then until
    /// the server's own position moves on from there, which only that session's next report can do.
    /// Then checks the count. The app reports every server stream as `Transcode`, so `copiesVideo`
    /// tells a remux from a conversion by the server's own job. Emby forgets a job once it is done,
    /// which takes a moment for a short film, so there may be none left to check.
    @MainActor
    private func assertPlaying(_ film: Film, after previous: String?, plays: Int, from position: Int = 0,
                               method: String = "Transcode", copiesVideo: Bool? = nil, _ step: String) async throws -> String {
        var report: Request?
        try await waitUntil("\(film.backend) \(step): the new session reports") {
            report = try await requests(film).last { $0.isStart || $0.isProgress }
            return report?.session != nil && report?.session != previous && (report?.position ?? 0) >= position
        }
        let latest = try XCTUnwrap(report)
        var shown: Playing?
        try await waitUntil("\(film.backend) \(step): the server shows it playing on", seconds: 30) {
            shown = try await film.playing().first { $0.seconds > latest.position ?? 0 }
            return shown != nil
        }
        XCTAssertEqual(latest.play_method, method, "\(film.backend) \(step): reported play method")
        let job = shown?.TranscodingInfo
        if job != nil || method == "DirectPlay" {
            XCTAssertEqual(shown?.PlayState?.PlayMethod, method, "\(film.backend) \(step): shown play method")
            XCTAssertEqual(job?.IsVideoDirect, copiesVideo, "\(film.backend) \(step): copies the video")
        }
        let count = try await film.watched().PlayCount
        print("PLAYS \(film.backend) \(step): \(count) plays, "
              + "reported \(latest.play_method ?? "?") at \(latest.position ?? -1)s, "
              + "shown \(shown?.PlayState?.PlayMethod ?? "?") at \(shown?.seconds ?? -1)s, "
              + (job.map { "job copies video: \($0.IsVideoDirect.map(String.init) ?? "?")" } ?? "no job"))
        XCTAssertEqual(count, plays, "\(film.backend) \(step): plays")
        checkpoint("\(film.backend)-plays-\(step)")
        return try XCTUnwrap(latest.session)
    }

    @MainActor
    private func assertClosed(_ app: XCUIApplication, _ film: Film, session: String, plays: Int) async throws {
        closePlayer(in: app)
        try await waitUntil("\(film.backend): the final stop") { try await requests(film).last { $0.session != nil }?.isStop == true }
        let last = try await requests(film).last(where: \.isStop)
        XCTAssertEqual(last?.session, session, "\(film.backend): the final stop ends the current session")
        try await waitUntil("\(film.backend): nothing plays", seconds: 15) { try await film.playing().isEmpty }
        let count = try await film.watched().PlayCount
        print("PLAYS \(film.backend) closed: \(count) plays")
        XCTAssertEqual(count, plays, "\(film.backend) after closing: plays")
    }

    /// Emby times out a session that was never stopped about a minute after its last report, and saves
    /// that older position (#810). Only for a long film closed well past its start: the servers save no
    /// position in the first 5%, and Jellyfin saves none at all for a film under five minutes.
    @MainActor
    private func assertPositionHolds(_ film: Film, plays: Int) async throws {
        let closed = try await film.watched()
        try await Task.sleep(for: .seconds(70))
        let later = try await film.watched()
        print("PLAYS \(film.backend) 70 s after closing: \(later.PlayCount) plays, "
              + "at \(later.PlaybackPositionTicks / 10_000_000)s, closed at \(closed.PlaybackPositionTicks / 10_000_000)s")
        XCTAssertGreaterThan(closed.PlaybackPositionTicks, 0, "\(film.backend): the resume position")
        XCTAssertEqual(later.PlaybackPositionTicks, closed.PlaybackPositionTicks,
                       "\(film.backend) 70 s after closing: the resume position")
        XCTAssertEqual(later.PlayCount, plays, "\(film.backend) 70 s after closing: plays")
    }

    @MainActor
    func testJellyfinCountsOnePlayThroughTrackAndQualityChanges() async throws { try await trackAndQuality("jellyfin") }

    @MainActor
    func testEmbyCountsOnePlayThroughTrackAndQualityChanges() async throws { try await trackAndQuality("emby") }

    /// Fen Light is H.264 at 6 Mbps with two audio languages: remuxed at first, converted at 3 Mbps.
    @MainActor
    private func trackAndQuality(_ backend: String) async throws {
        let (app, film) = try await openFilm(backend, "Fen Light", kbps: "20000")
        defer { app.terminate() }
        pressPlay(in: app)
        var session = try await assertPlaying(film, after: nil, plays: 1, copiesVideo: true, "start")
        choosePlayerOption(app.buttons["playback.audio.1"].firstMatch, from: "Audio", in: app)
        session = try await assertPlaying(film, after: session, plays: 1, copiesVideo: true, "audio")
        choosePlayerOption(app.buttons["playback.quality.3000"].firstMatch, from: "Quality", in: app)
        session = try await assertPlaying(film, after: session, plays: 1, copiesVideo: false, "quality")
        try await assertClosed(app, film, session: session, plays: 1)

        pressPlay(in: app)
        session = try await assertPlaying(film, after: session, plays: 2, copiesVideo: true, "opened-again")
        try await assertClosed(app, film, session: session, plays: 2)
    }

    @MainActor
    func testJellyfinCountsOnePlayFromDirectPlayToConversion() async throws { try await directToConversion("jellyfin") }

    @MainActor
    func testEmbyCountsOnePlayFromDirectPlayToConversion() async throws { try await directToConversion("emby") }

    /// Amber Coast is an MP4 that plays directly until the quality is lowered.
    @MainActor
    private func directToConversion(_ backend: String) async throws {
        let (app, film) = try await openFilm(backend, "Amber Coast", kbps: "20000")
        defer { app.terminate() }
        pressPlay(in: app)
        var session = try await assertPlaying(film, after: nil, plays: 1, method: "DirectPlay", "direct")
        choosePlayerOption(app.buttons["playback.quality.3000"].firstMatch, from: "Quality", in: app)
        session = try await assertPlaying(film, after: session, plays: 1, copiesVideo: false, "converted")
        try await assertClosed(app, film, session: session, plays: 1)
    }

    @MainActor
    func testJellyfinCountsOnePlayThroughJumpsAndRetry() async throws { try await jumpsAndRetry("jellyfin") }

    @MainActor
    func testEmbyCountsOnePlayThroughJumpsAndRetry() async throws { try await jumpsAndRetry("emby") }

    /// Dusk Meridian is two hours of MPEG-2 with a chapter every ten minutes. It is always converted,
    /// so a far jump reopens the stream.
    @MainActor
    private func jumpsAndRetry(_ backend: String) async throws {
        let (app, film) = try await openFilm(backend, "Dusk Meridian", kbps: "8000")
        defer { app.terminate() }
        func jump(toChapter number: Int) {
            let names = NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@", "Part \(number)", "Chapter \(number)")
            choosePlayerOption(app.buttons.matching(names).firstMatch, from: "Chapters", in: app)
        }
        // No start is accepted before the first jump, so the session after it must send one.
        try await setFaults([["path": "/Sessions/Playing$", "fail": 500]], for: backend)
        pressPlay(in: app)
        try await waitUntil("\(backend): a start was refused") { try await requests(film).contains(where: \.isStart) }
        let refused = try await requests(film).last(where: \.isStart)?.session
        let before = try await film.watched().PlayCount
        XCTAssertEqual(before, 0, "\(backend): a refused start is no play")
        jump(toChapter: 3)
        try await waitUntil("\(backend): the new session's start was refused") {
            try await requests(film).contains { $0.isStart && $0.session != refused }
        }
        try await setFaults([], for: backend)
        var session = try await assertPlaying(film, after: refused, plays: 1, from: 1_190, copiesVideo: false, "jump-after-refused-start")
        jump(toChapter: 5)
        session = try await assertPlaying(film, after: session, plays: 1, from: 2_390, copiesVideo: false, "jump")

        try await setFaults([["path": "/PlaybackInfo", "fail": 500]], for: backend)
        jump(toChapter: 6)
        let retry = app.buttons["playback.retry"].firstMatch
        XCTAssertTrue(retry.waitForExistence(timeout: 45), "\(backend): the failed jump offers Retry")
        checkpoint("\(backend)-plays-failed")
        try await setFaults([], for: backend)
        retry.tap()
        session = try await assertPlaying(film, after: session, plays: 1, from: 2_990, copiesVideo: false, "retry")
        // Two sessions replaced just before closing, the older one ten minutes back.
        jump(toChapter: 7)
        session = try await assertPlaying(film, after: session, plays: 1, from: 3_590, copiesVideo: false, "jump-before-closing")
        choosePlayerOption(app.buttons["playback.quality.3000"].firstMatch, from: "Quality", in: app)
        session = try await assertPlaying(film, after: session, plays: 1, from: 3_590, copiesVideo: false, "quality-before-closing")
        try await assertClosed(app, film, session: session, plays: 1)
        try await assertPositionHolds(film, plays: 1)
        let saved = try await film.watched().PlaybackPositionTicks / 10_000_000
        XCTAssertGreaterThanOrEqual(saved, 3_590, "\(backend): the resume position")
    }
}
