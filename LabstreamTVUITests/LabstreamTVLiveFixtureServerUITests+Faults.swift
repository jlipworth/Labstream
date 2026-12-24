import XCTest

/// Journeys that need a request to fail or take too long. The app reaches the fixture server through
/// `scripts/fault_proxy.py`, and each test tells that proxy which requests to fail or delay.
extension LabstreamTVLiveFixtureServerUITests {
    /// An app whose server address is the proxy, after replacing the proxy's rules.
    private func makeApp(_ backend: String, faults: [[String: Any]]) throws -> XCUIApplication {
        try setFaults(faults, for: backend)
        let app = try makeApp(backend)
        let url = try XCTUnwrap(app.launchArguments.firstIndex(of: "--fixture-server-url")) + 1
        app.launchArguments[url] = try fixtureValue("FAULTS", backend)
        return app
    }

    private func setFaults(_ rules: [[String: Any]], for backend: String) throws {
        var request = URLRequest(url: try XCTUnwrap(URL(string: fixtureValue("FAULTS", backend) + "/__faults")))
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: rules)
        let done = expectation(description: "set faults")
        nonisolated(unsafe) var status: Int?
        URLSession(configuration: .ephemeral).dataTask(with: request) { _, response, _ in
            status = (response as? HTTPURLResponse)?.statusCode
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 10)
        XCTAssertEqual(status, 204, "the proxy accepts the rules")
    }

    func testRetriesHomeWithoutLeavingTheTab() throws {
        let app = try makeApp("plex", faults: [["path": "^/hubs", "fail": 503]])
        app.launch()
        let retry = app.buttons["Retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 30))
        try focus(retry, in: app)
        checkpoint("home-retry")
        try setFaults([], for: "plex")
        remote.press(.select)
        let film = button("Drift Harbor", in: app)
        XCTAssertTrue(film.waitForExistence(timeout: 20))
        XCTAssertFalse(retry.exists)
        try select(film, in: app)
        assertFocus(app.buttons["Resume"], in: app, "Open the recovered film")
    }

    func testRetriesSearchWithoutRetyping() throws {
        let app = try launch(makeApp("plex", faults: [["path": "^/hubs/search", "fail": 503]]), "plex")
        remote.press(.right)
        remote.press(.right)
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        remote.press(.down)
        app.typeText("basalt")
        let retry = app.buttons["Retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 20))
        for _ in 0..<5 where !retry.hasFocus {
            remote.press(.down)
            usleep(600_000)
        }
        assertFocus(retry, in: app, "Retry below the keyboard")
        // tvOS appends a comma and a dictation hint only while the keyboard has focus.
        func query() -> String? { (field.value as? String)?.components(separatedBy: ", ").first }
        XCTAssertEqual(query(), "basalt")
        checkpoint("search-retry")
        try setFaults([], for: "plex")
        remote.press(.select)
        let result = button("Basalt Ridge", in: app)
        XCTAssertTrue(result.waitForExistence(timeout: 15))
        XCTAssertEqual(query(), "basalt")
        for _ in 0..<5 where !result.hasFocus {
            remote.press(.down)
            usleep(600_000)
        }
        assertFocus(result, in: app, "The recovered result")
        remote.press(.select)
        assertFocus(app.buttons["Play"], in: app, "Open the recovered result")
    }

    func testMovingOnDuringAnAlphabetJumpKeepsTheNewFocus() throws {
        let laterPages = "/all\\?.*X-Plex-Container-Start=[1-9]"
        let app = try launch(makeApp("plex", faults: [["path": laterPages, "delay": 6]]), "plex")
        try openLibrary("Catalog", showing: "Arbor 0000", in: app)
        let jump = app.buttons["Jump through library"]
        XCTAssertTrue(jump.waitForExistence(timeout: 20))
        try focus(jump, in: app)
        remote.press(.select)
        try focus(app.buttons["Jump to Z"], in: app)
        remote.press(.select)
        assertFocus(jump, in: app, "Jump while the page loads")
        let film = button("Zephyr 0025", in: app)
        XCTAssertFalse(film.exists, "the page should still be loading")
        remote.press(.left)
        let filter = app.descendants(matching: .any)["library.filter"].firstMatch
        assertMenuFocus(filter, in: app, "Leave Jump while loading")
        XCTAssertTrue(film.waitForExistence(timeout: 20))
        assertMenuFocus(filter, in: app, "The late page must not take focus")
        checkpoint("late-page")
        remote.press(.right)
        assertFocus(jump, in: app, "Ready for another jump")
        remote.press(.select)
        try focus(app.buttons["Jump to Z"], in: app)
        remote.press(.select)
        XCTExpectFailure("#662: focus can land on the row's first film", options: .nonStrict()) {
            assertFocus(film, in: app, "A fresh selection can focus Z")
        }
        try select(film, in: app)
        assertFocus(app.buttons["Play"], in: app, "Select after a second jump opens the film")
    }

    /// Music is playing and focus is on Resume. Opening the film then takes six seconds.
    private func openSlowFilmWhileMusicPlays() throws -> (app: XCUIApplication, film: XCUIElement) {
        let (app, _) = try playBlueHour(in: launch(makeApp("jellyfin", faults: []), "jellyfin"))
        try setFaults([["path": "/PlaybackInfo", "delay": 6]], for: "jellyfin")
        try openTab("Home", in: app)
        let film = button("Drift Harbor", in: app)
        XCTAssertTrue(film.waitForExistence(timeout: 10))
        remote.press(.down)
        try select(film, in: app)
        assertFocus(app.buttons["Resume"], in: app, "Open the film")
        return (app, film)
    }

    func testBackWhileAVideoPreparesKeepsMusicPlaying() throws {
        let (app, film) = try openSlowFilmWhileMusicPlays()
        remote.press(.select)
        let preparing = expectation(for: NSPredicate(format: "value == %@", "Preparing video"),
                                    evaluatedWith: app.buttons["Resume"])
        XCTAssertEqual(XCTWaiter().wait(for: [preparing], timeout: 4), .completed)
        XCTAssertTrue(app.buttons["Pause"].exists)
        checkpoint("video-preparing")
        remote.press(.menu)
        assertFocus(film, in: app, "Return to Home before the film opens")
        XCTAssertFalse(app.buttons["tv.player.timeline"].waitForExistence(timeout: 9))
        assertFocus(film, in: app, "A late film must not take over the screen")
        XCTAssertTrue(app.buttons["Pause"].exists, "an abandoned film leaves music playing")
    }

    func testPlayPauseControlsMusicWhileAVideoPrepares() throws {
        let (app, _) = try openSlowFilmWhileMusicPlays()
        remote.press(.select)
        XCTAssertTrue(app.buttons["Pause"].exists)
        remote.press(.playPause)
        XCTAssertTrue(app.buttons["Play"].waitForExistence(timeout: 2))
        remote.press(.playPause)
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 2))
        XCTAssertFalse(app.buttons["tv.player.timeline"].exists, "the film should still be preparing")
    }
}
