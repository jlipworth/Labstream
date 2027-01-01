import XCTest

/// Journeys that need a request to fail or take too long. The app reaches the fixture server through
/// `scripts/fault_proxy.py`, and each test tells that proxy which requests to fail or delay.
extension LabstreamMobileLiveFixtureServerUITests {
    /// One item's own details, not a list such as /Items/Latest or a film's artwork.
    private static let itemDetails = [
        "plex": "/library/metadata/[0-9]+([?]|$)",
        "jellyfin": "/Users/[^/]+/Items/(?!Latest|Resume)[^/?]+([?]|$)",
        "emby": "/Users/[^/]+/Items/(?!Latest|Resume)[^/?]+([?]|$)",
    ]

    /// Launches the app at a film's page through the proxy, with every request working.
    @MainActor
    private func openPage(_ title: String, on backend: String, _ arguments: [String] = []) async throws -> XCUIApplication {
        try await setFaults([], for: backend)
        let app = try fixtureServerApp(backend, ["--ui-testing-open-item", title, keepPlayerControls] + arguments)
        let url = try XCTUnwrap(app.launchArguments.firstIndex(of: "--fixture-server-url")) + 1
        app.launchArguments[url] = try fixtureServerValue("FAULTS", backend)
        app.launch()
        return app
    }

    /// Opens a film's page through the proxy, with every request working.
    @MainActor
    private func openFilm(_ backend: String, _ arguments: String...) async throws -> (app: XCUIApplication, play: XCUIElement) {
        let app = try await openPage("Amber Coast", on: backend, arguments)
        let play = app.buttons.matching(NSPredicate(format: "label IN %@", ["Play", "Resume"])).firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 30), "\(backend) detail")
        // The chapters come from the item's own details, so they have loaded.
        XCTAssertTrue(app.staticTexts["5 chapters"].firstMatch.waitForExistence(timeout: 15), "\(backend) details")
        return (app, play)
    }

    /// Fails the next requests for an item's details, once the page's own copy is too old to use.
    @MainActor
    private func failDetails(_ backend: String, _ extra: [String: Any] = [:]) async throws {
        let path = try XCTUnwrap(Self.itemDetails[backend])
        try await setFaults([["path": path, "fail": 503].merging(extra) { $1 }], for: backend)
        try await Task.sleep(for: .seconds(11)) // MetadataRepository reuses details for ten seconds.
    }

    /// Posts new rules, or returns the current ones with the uses each has left.
    @MainActor
    @discardableResult
    private func faults(_ backend: String, posting rules: [[String: Any]]? = nil) async throws -> [[String: Any]] {
        var request = URLRequest(url: try XCTUnwrap(URL(string: fixtureServerValue("FAULTS", backend) + "/__faults")),
                                 timeoutInterval: 5)
        if let rules {
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: rules)
        }
        let (body, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, rules == nil ? 200 : 204, "the proxy accepts the request")
        return rules == nil ? try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [[String: Any]]) : []
    }

    @MainActor
    func setFaults(_ rules: [[String: Any]], for backend: String) async throws {
        try await faults(backend, posting: rules)
    }

    @MainActor
    private func message(in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "This item’s details couldn’t be loaded.")).firstMatch
    }

    /// The code in the message shows that the request reached the server and failed there.
    @MainActor
    private func assertMessage(_ context: String, in app: XCUIApplication) {
        let text = message(in: app)
        XCTAssertTrue(text.waitForExistence(timeout: 15), "\(context) shows the message")
        XCTAssertTrue(text.label.hasSuffix("[LS-PB-002 · HTTP 503]"), text.label)
    }

    /// The part of the page between the title bar and the tab bar. Both let the page show through,
    /// so an element behind them still counts as on screen.
    @MainActor
    private func uncoveredArea(in app: XCUIApplication) -> CGRect {
        let scene = app.sceneFrame, title = app.navigationBars.firstMatch, home = tab("Home", in: app)
        let top = title.exists ? title.frame.maxY : scene.minY
        // The iPad's tabs are at the top and the folded Duo's are at the side.
        let tabsAtBottom = home.exists && home.frame.minY > scene.midY && app.verticalTabColumn(in: scene) == nil
        let bottom = tabsAtBottom ? home.frame.minY : scene.maxY
        return CGRect(x: scene.minX, y: top, width: scene.width, height: bottom - top)
    }

    @MainActor
    private func assertFullyVisible(_ element: XCUIElement, in app: XCUIApplication) {
        let area = uncoveredArea(in: app)
        XCTAssertTrue(area.contains(element.frame), "\(element.frame) is inside \(area)")
        XCTAssertTrue(element.isHittable, "nothing covers the message")
    }

    /// Drags by the distance that is missing. A swipe can carry a tall message behind the title bar.
    @MainActor
    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<6 {
            let area = uncoveredArea(in: app), frame = element.frame
            if area.contains(frame) { return }
            let missing = frame.maxY > area.maxY ? frame.maxY - area.maxY + 12 : frame.minY - area.minY - 12
            let distance = min(max(missing, -area.height / 3), area.height / 3)
            let start = app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: area.midX - app.frame.minX, dy: area.midY - app.frame.minY))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -distance)),
                        withVelocity: .slow, thenHoldForDuration: 0.3)
        }
    }

    @MainActor
    private func assertAdvances(_ timeline: XCUIElement, _ context: String) {
        let start = timeline.value as? String
        let advanced = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", start ?? ""), object: timeline)
        XCTAssertEqual(XCTWaiter.wait(for: [advanced], timeout: 30), .completed, context)
    }

    // MARK: #736: an item's details can't be loaded

    @MainActor
    func testPlexPlayReportsMissingDetailsThenPlays() async throws { try await playAfterFailure("plex") }

    @MainActor
    func testJellyfinPlayReportsMissingDetailsThenPlays() async throws { try await playAfterFailure("jellyfin") }

    @MainActor
    func testEmbyPlayReportsMissingDetailsThenPlays() async throws { try await playAfterFailure("emby") }

    @MainActor
    private func playAfterFailure(_ backend: String) async throws {
        let (app, play) = try await openFilm(backend)
        defer { app.terminate() }
        try await failDetails(backend)
        play.tap()
        assertMessage("\(backend) Play", in: app)
        assertFullyVisible(message(in: app), in: app)
        XCTAssertFalse(app.descendants(matching: .any)["playback.surface"].exists, "nothing plays")
        checkpoint("\(backend)-details-failed")

        try await setFaults([], for: backend)
        play.tap()
        let timeline = app.descendants(matching: .any)["playback.timeline"].firstMatch
        XCTAssertTrue(timeline.waitForExistence(timeout: 45), "\(backend) player controls")
        assertAdvances(timeline, "\(backend) playback position moves")
        checkpoint("\(backend)-details-recovered")
        closePlayer(in: app)
        XCTAssertTrue(play.waitForExistence(timeout: 10), "\(backend) returns to the film")
        XCTAssertFalse(message(in: app).exists, "\(backend) clears the message")
    }

    @MainActor
    func testMarkWatchedAndDownloadReportMissingDetails() async throws {
        let (app, _) = try await openFilm("jellyfin")
        defer { app.terminate() }
        let watched = app.buttons["Mark Watched"].firstMatch
        try await failDetails("jellyfin")
        watched.tap()
        assertMessage("Mark Watched", in: app)
        XCTAssertTrue(watched.exists, "the film is still unwatched")
        checkpoint("watched-details-failed")

        try await setFaults([], for: "jellyfin")
        watched.tap()
        let undo = app.buttons["Mark Unwatched"].firstMatch
        XCTAssertTrue(undo.waitForExistence(timeout: 10))
        XCTAssertFalse(message(in: app).exists, "Mark Watched clears the message")
        undo.tap()
        XCTAssertTrue(watched.waitForExistence(timeout: 10), "the film is unwatched again")

        let download = app.buttons["Download"].firstMatch
        try await failDetails("jellyfin")
        download.tap()
        assertMessage("Download", in: app)
        XCTAssertFalse(app.navigationBars["Download"].exists, "no download options without details")
        checkpoint("download-details-failed")

        try await setFaults([], for: "jellyfin")
        download.tap()
        XCTAssertTrue(app.navigationBars["Download"].waitForExistence(timeout: 10), "the download options open")
        app.navigationBars["Download"].buttons["Close"].tap()
        XCTAssertTrue(app.navigationBars["Download"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(message(in: app).exists, "Download clears the message")
    }

    /// Another tab keeps the film's page alive, so a late failure could still write to it.
    @MainActor
    func testLeavingThePageKeepsALateFailureSilent() async throws {
        let (app, play) = try await openFilm("jellyfin")
        defer { app.terminate() }
        try await failDetails("jellyfin", ["delay": 6, "times": 1])
        play.tap()
        var left: Int?
        for _ in 0..<20 {
            left = try await faults("jellyfin").first?["times"] as? Int
            if left == 0 { break }
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTAssertEqual(left, 0, "the request that will fail has started")
        tab("Music", in: app).tap()
        XCTAssertTrue(titleButton(app, "Blue Hour").waitForExistence(timeout: 5), "Music opens before the failure")
        try await Task.sleep(for: .seconds(8))
        XCTAssertFalse(message(in: app).exists, "no message on another page")
        tab("Home", in: app).tap()
        XCTAssertTrue(play.waitForExistence(timeout: 10) && play.isHittable, "the same film page")
        XCTAssertTrue(play.isEnabled, "the request has ended")
        XCTAssertFalse(message(in: app).waitForExistence(timeout: 2), "no message after coming back")
        checkpoint("late-details-failure")
    }

    @MainActor
    func testMissingDetailsMessageFitsAtTheLargestTextSize() async throws {
        let (app, play) = try await openFilm("plex", "-UIPreferredContentSizeCategoryName",
                                             "UICTContentSizeCategoryAccessibilityXXXL")
        defer { app.terminate() }
        try await failDetails("plex")
        scroll(to: play, in: app)
        play.tap()
        assertMessage("Play", in: app)
        checkpoint("largest-text-after-play")
        reveal(message(in: app), in: app)
        assertFullyVisible(message(in: app), in: app)
        checkpoint("largest-text-message")
    }

    // MARK: #525: Plex handles a start after Close

    /// The session ids Plex is converting now, asked directly.
    @MainActor
    private func plexTranscodes() async throws -> [String] {
        let arguments = try fixtureServerValue("ARGS", "plex").split(separator: " ").map(String.init)
        func value(_ name: String) throws -> String { arguments[try XCTUnwrap(arguments.firstIndex(of: name)) + 1] }
        var request = URLRequest(url: try XCTUnwrap(URL(string: value("--fixture-server-url") + "/transcode/sessions")))
        request.setValue(try value("--fixture-server-token"), forHTTPHeaderField: "X-Plex-Token")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (body, _) = try await URLSession.shared.data(for: request)
        let container = (try JSONSerialization.jsonObject(with: body) as? [String: Any])?["MediaContainer"] as? [String: Any]
        return try XCTUnwrap(container)["TranscodeSession"].map { ($0 as? [[String: Any]] ?? []).compactMap { $0["key"] as? String } } ?? []
    }

    /// What reached the proxy on `path`, oldest first.
    @MainActor
    private func plexRequests(_ path: String) async throws -> [[String: Any]] {
        let url = try XCTUnwrap(URL(string: fixtureServerValue("FAULTS", "plex") + "/__requests"))
        let (body, _) = try await URLSession(configuration: .ephemeral).data(from: url)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [[String: Any]])
            .filter { ($0["path"] as? String)?.contains(path) == true }
    }

    @MainActor
    func testPlexStopsAStartThatArrivesAfterClose() async throws {
        let (app, play) = try await openFilm("plex")
        defer { app.terminate() }
        let stops = try await plexRequests("/universal/stop").count
        let starts = try await plexRequests("/start.m3u8").count
        try await setFaults([["path": "/start.m3u8", "delay": 12, "deliver": true, "times": 1]], for: "plex")
        play.tap()
        var held: [String: Any]?
        for _ in 0..<100 where held == nil {
            try await Task.sleep(for: .milliseconds(100))
            held = try await plexRequests("/start.m3u8").dropFirst(starts).first
        }
        let path = try XCTUnwrap(held?["path"] as? String, "the player asked for a stream")
        let session = try XCTUnwrap(URLComponents(string: path)?.queryItems?.first { $0.name == "session" }?.value)
        closePlayer(in: app)
        XCTAssertTrue(play.waitForExistence(timeout: 5), "Close returns to the film at once")

        var appeared = false, running = false
        for _ in 0..<120 {
            running = try await plexTranscodes().contains { $0.contains(session) }
            if running { appeared = true } else if appeared { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        XCTAssertTrue(appeared, "the late start created a transcode")
        XCTAssertFalse(running, "a repeated stop ended it")
        checkpoint("plex-late-start-closed")

        // A new player is unaffected, and a Close while it plays sends one stop.
        play.tap()
        let timeline = app.descendants(matching: .any)["playback.timeline"].firstMatch
        XCTAssertTrue(timeline.waitForExistence(timeout: 45), "player controls")
        assertAdvances(timeline, "the next player plays")
        let next = try await plexRequests("/start.m3u8").last?["path"] as? String
        let nextSession = try XCTUnwrap(URLComponents(string: try XCTUnwrap(next))?.queryItems?.first { $0.name == "session" }?.value)
        XCTAssertNotEqual(nextSession, session)
        try await Task.sleep(for: .seconds(20)) // Past the first player's last repeated stop.
        // The controls have hidden by now. A tap on the picture brings them back.
        let surface = app.descendants(matching: .any)["playback.surface"].firstMatch
        for _ in 0..<5 where !timeline.waitForExistence(timeout: 2) && surface.exists { surface.tap() }
        assertAdvances(timeline, "the first player's stops leave it alone")
        closePlayer(in: app)
        try await Task.sleep(for: .seconds(6))
        let sent = try await plexRequests("/universal/stop").dropFirst(stops).compactMap { $0["path"] as? String }
        XCTAssertGreaterThan(sent.filter { $0.contains(session) }.count, 1)
        XCTAssertEqual(sent.filter { $0.contains(nextSession) }.count, 1, "one stop after normal playback")
        let left = try await plexTranscodes().contains { $0.contains(nextSession) }
        XCTAssertFalse(left)
    }

    // MARK: Sign-in and downloads

    /// Signs in with the real form at an address that redirects to the server under another host name.
    /// The app then uses that name, still has the session after a relaunch, and signs out.
    @MainActor
    func testSignInThroughARedirectSurvivesARelaunchAndSignsOut() async throws {
        let arguments = try fixtureServerValue("ARGS", "jellyfin").split(separator: " ").map(String.init)
        let direct = arguments[try XCTUnwrap(arguments.firstIndex(of: "--fixture-server-url")) + 1]
        let server = direct.replacingOccurrences(of: "127.0.0.1", with: "localhost")
        XCTAssertNotEqual(server, direct)
        try await setFaults([["path": "", "redirect": server]], for: "jellyfin")

        // Without the fixture arguments the app keeps its session as it does for a person.
        let app = try fixtureServerApp("jellyfin")
        app.launchArguments = []
        app.launch()
        defer { app.terminate() }
        let backend = app.buttons["Jellyfin"].firstMatch, home = tab("Home", in: app)
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, !backend.exists, !home.exists { try await Task.sleep(for: .milliseconds(250)) }
        if home.exists { signOut(of: "Jellyfin", in: app) } // An earlier test signed in.
        XCTAssertTrue(backend.waitForExistence(timeout: 10), "the sign-in screen")
        backend.tap()
        let address = app.textFields["https://jellyfin.example.com"]
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        replaceText(in: address, with: try fixtureServerValue("FAULTS", "jellyfin"))
        app.buttons["Username / Password"].tap()
        let username = app.textFields["Username"]
        XCTAssertTrue(username.waitForExistence(timeout: 5))
        replaceText(in: username, with: "fixture")
        let password = app.secureTextFields["Password"]
        password.tap()
        password.typeText("fixture-password")
        app.buttons["Sign in with Jellyfin"].tap()
        XCTAssertTrue(home.waitForExistence(timeout: 30), "sign-in reaches the browse UI")

        // Nothing needs the redirect any more.
        try await setFaults([["path": "", "fail": 503]], for: "jellyfin")
        app.terminate()
        app.launch()
        XCTAssertTrue(home.waitForExistence(timeout: 30), "the session is restored")
        XCTAssertTrue(titleButton(app, "Amber Coast").waitForExistence(timeout: 30), "Home loads from the server")
        openSettings(in: app)
        let connection = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", server, server)).firstMatch
        find(connection, in: app)
        checkpoint("redirected-connection")
        signOut(of: "Jellyfin", in: app)
        XCTAssertTrue(backend.waitForExistence(timeout: 10), "signing out returns to sign-in")
        checkpoint("signed-out")
    }

    /// The proxy holds the file back, so there is time to pause before any of it arrives.
    @MainActor
    func testADownloadPausesAndResumes() async throws {
        let (app, _) = try await openFilm("jellyfin")
        defer { app.terminate() }
        try await setFaults([["path": "(?i)static=true", "delay": 20]], for: "jellyfin")
        startDownload(in: app)
        chooseDownloadAction("Pause", for: "Amber Coast", in: app)
        waitForDownloadStatus("BEGINSWITH[c]", "Paused", 15, in: app)
        checkpoint("download-paused")
        try await setFaults([], for: "jellyfin")
        chooseDownloadAction("Resume", for: "Amber Coast", in: app)
        waitForDownloadStatus("BEGINSWITH[c]", "Downloaded", 90, in: app)
        checkpoint("download-finished")
        deleteDownload("Amber Coast", in: app)
    }

    /// #741: Resume while the server fails the item's lookup waits, says why, and finishes by itself.
    @MainActor
    func testAPlexDownloadResumedDuringAnOutageFinishesByItself() async throws {
        let app = try await pausedPlexVersion()
        defer { app.terminate() }
        let details = try XCTUnwrap(Self.itemDetails["plex"])
        try await setFaults([["path": details, "fail": 503]], for: "plex")
        chooseDownloadAction("Resume", for: "Copper Lantern", in: app)
        waitForDownloadStatus("CONTAINS", "The server can’t be reached.", 20, in: app)
        checkpoint("download-waits-for-server")
        try await setFaults([], for: "plex")
        waitForDownloadStatus("BEGINSWITH[c]", "Downloaded", 120, in: app)
        checkpoint("download-finished-after-outage")
        deleteDownload("Copper Lantern", in: app)
    }

    /// #741: the server answers and no longer lists the saved version. Deletes that version, so it
    /// runs only with `--own-plex`, against a throwaway server.
    @MainActor
    func testAPlexDownloadReportsAVersionRemovedFromTheServer() async throws {
        guard ProcessInfo.processInfo.environment["LABSTREAM_FIXTURE_OWN_PLEX"] == "1" else {
            throw XCTSkip("Run scripts/fixture-simulator-check.py with --own-plex.")
        }
        let app = try await pausedPlexVersion()
        defer { app.terminate() }
        let server = try XCTUnwrap(URL(string: try fixtureServerValue("FAULTS", "plex")))
        func send(_ path: String, _ method: String = "GET") async throws -> Data {
            var request = URLRequest(url: try XCTUnwrap(URL(string: path, relativeTo: server)))
            request.httpMethod = method
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (body, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, "\(method) \(path)")
            return body
        }
        struct Films: Decodable {
            struct Container: Decodable { let Metadata: [Film] }
            struct Film: Decodable { let ratingKey: String; let title: String; let Media: [Version] }
            struct Version: Decodable { let id: Int; let height: Int }
            let MediaContainer: Container
        }
        let films = try JSONDecoder().decode(Films.self, from: try await send("/library/all?type=1&title=Copper%20Lantern"))
        let film = try XCTUnwrap(films.MediaContainer.Metadata.first { $0.title == "Copper Lantern" })
        let version = try XCTUnwrap(film.Media.first { $0.height == 480 })
        _ = try await send("/library/metadata/\(film.ratingKey)/media/\(version.id)", "DELETE")
        try await setFaults([], for: "plex")
        chooseDownloadAction("Resume", for: "Copper Lantern", in: app)
        waitForDownloadStatus("CONTAINS", "The saved server version is no longer available.", 30, in: app)
        checkpoint("download-version-removed")
        deleteDownload("Copper Lantern", in: app)
    }

    /// The film's 480p file, paused before any of it arrives. Choosing an existing version skips the
    /// playback check of the original, which asks for the same kind of address.
    @MainActor
    private func pausedPlexVersion() async throws -> XCUIApplication {
        let app = try await openPage("Copper Lantern", on: "plex")
        try await setFaults([["path": "^/library/parts/", "delay": 30]], for: "plex")
        startDownload(in: app) {
            let options = app.descendants(matching: .any)
            XCTAssertTrue(options.matching(NSPredicate(format: "identifier BEGINSWITH 'download.option.'")).firstMatch
                .waitForExistence(timeout: 20), "the choices load")
            // The file is below the presets, and its row exists only once it is near the screen.
            let version = options.matching(NSPredicate(
                format: "identifier BEGINSWITH 'download.option.480p' AND identifier CONTAINS 'H264'")).firstMatch
            self.scroll(to: version, in: app)
            version.tap()
        }
        chooseDownloadAction("Pause", for: "Copper Lantern", in: app)
        waitForDownloadStatus("BEGINSWITH[c]", "Paused", 15, in: app)
        return app
    }

    /// Starts a download from a film's page and opens Offline.
    @MainActor
    private func startDownload(in app: XCUIApplication, choosing: () -> Void = {}) {
        let download = app.buttons["Download"].firstMatch
        XCTAssertTrue(download.waitForExistence(timeout: 30), "the page offers Download")
        scroll(to: download, in: app)
        download.tap()
        let sheet = app.navigationBars["Download"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "the download options open")
        choosing()
        let start = sheet.buttons["Download"]
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        start.tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 10))
        tab("Offline", in: app).tap()
        XCTAssertTrue(downloadStatus(in: app).waitForExistence(timeout: 20), "the download is listed")
    }

    @MainActor
    private func downloadStatus(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "download.status").firstMatch
    }

    @MainActor
    private func chooseDownloadAction(_ action: String, for title: String, in app: XCUIApplication) {
        app.staticTexts[title].firstMatch.tap()
        let button = app.buttons[action].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10), "the row offers \(action)")
        button.tap()
    }

    @MainActor
    private func waitForDownloadStatus(_ comparison: String, _ text: String, _ seconds: TimeInterval, in app: XCUIApplication) {
        let status = downloadStatus(in: app)
        let matches = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value \(comparison) %@", text), object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [matches], timeout: seconds), .completed,
                       "\(text), but the status is \(String(describing: status.value))")
    }

    @MainActor
    private func deleteDownload(_ title: String, in app: XCUIApplication) {
        let delete = app.buttons["Delete Download"].firstMatch
        app.staticTexts[title].firstMatch.press(forDuration: 1)
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        let confirm = app.buttons["Delete Download"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(downloadStatus(in: app).waitForNonExistence(timeout: 15), "the download is removed")
    }

    /// #737: one failed `PlaybackInfo` must not end an Emby download. The sheet reads `PlaybackInfo`
    /// too, for about six seconds, so the rule is set once it has finished.
    @MainActor
    func testEmbyDownloadFinishesWhenItsFirstPlaybackInfoFails() async throws {
        let (app, _) = try await openFilm("emby")
        defer { app.terminate() }
        let download = app.buttons["Download"].firstMatch
        scroll(to: download, in: app)
        download.tap()
        let sheet = app.navigationBars["Download"]
        let start = sheet.buttons["Download"]
        XCTAssertTrue(start.waitForExistence(timeout: 20), "the download options open")
        try await Task.sleep(for: .seconds(10))
        try await setFaults([["path": "/PlaybackInfo", "fail": 500, "times": 1]], for: "emby")
        start.tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 10))

        tab("Offline", in: app).tap()
        let status = app.descendants(matching: .any).matching(identifier: "download.status").firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 20), "the download is listed")
        let finished = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value BEGINSWITH[c] %@", "Downloaded"), object: status)
        let result = await XCTWaiter.fulfillment(of: [finished], timeout: 90)
        XCTAssertEqual(result, .completed, "the status is \(String(describing: status.value))")
        checkpoint("emby-download-after-failure")
        let left = try await faults("emby")
        XCTAssertEqual(left.first?["times"] as? Int, 0, "the download's first PlaybackInfo failed")

        app.staticTexts["Amber Coast"].firstMatch.press(forDuration: 1)
        let delete = app.buttons["Delete Download"].firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        XCTAssertTrue(delete.waitForExistence(timeout: 5), "deleting asks first")
        delete.tap()
        XCTAssertTrue(status.waitForNonExistence(timeout: 15), "the download is removed")
    }

    @MainActor
    private func openSettings(in app: XCUIApplication) {
        let button = tab("Settings", in: app)
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        button.tap()
    }

    /// Settings creates its rows as they scroll into view.
    @MainActor
    private func find(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<15 where !(element.exists && element.isHittable) { app.swipeUp() }
        XCTAssertTrue(element.exists, "\(element) is in Settings")
    }

    @MainActor
    private func signOut(of name: String, in app: XCUIApplication) {
        let button = app.buttons["Sign Out of \(name)"].firstMatch
        if !app.navigationBars["Settings"].exists { openSettings(in: app) }
        find(button, in: app)
        button.tap()
        let confirm = app.buttons["Sign Out"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
    }
}
