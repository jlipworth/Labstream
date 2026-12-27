import XCTest

/// Journeys that need a request to fail or take too long. The app reaches the fixture server through
/// `scripts/fault_proxy.py`, and each test tells that proxy which requests to fail or delay.
extension LabstreamTVLiveFixtureServerUITests {
    /// An app whose server address is the proxy, after replacing the proxy's rules.
    private func makeApp(_ backend: String, faults: [[String: Any]]) throws -> XCUIApplication {
        try setFaults(faults, for: backend)
        let app = try fixtureServerApp(backend)
        let url = try XCTUnwrap(app.launchArguments.firstIndex(of: "--fixture-server-url")) + 1
        app.launchArguments[url] = try fixtureServerValue("FAULTS", backend)
        return app
    }

    private func setFaults(_ rules: [[String: Any]], for backend: String) throws {
        let control = try XCTUnwrap(URL(string: fixtureServerValue("FAULTS", backend) + "/__faults"))
        XCTAssertEqual(fetch(control, posting: try JSONSerialization.data(withJSONObject: rules)).status, 204,
                       "the proxy accepts the rules")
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

    /// #736: the page says so when an item's details can't be loaded, and focus stays on the button
    /// that was pressed. Mark Watched clears the message without opening the player over it.
    func testMissingDetailsShowAMessageAndKeepFocus() throws {
        let app = try launch(makeApp("jellyfin", faults: []), "jellyfin")
        try openLibrary("Movies", showing: "Amber Coast", in: app)
        try select(button("Amber Coast", in: app), in: app)
        let play = app.buttons.matching(NSPredicate(format: "label IN %@", ["Play", "Resume"])).firstMatch
        assertFocus(play, in: app, "The film opens on its main action")
        let message = app.staticTexts
            .matching(NSPredicate(format: "label BEGINSWITH %@", "This item’s details couldn’t be loaded.")).firstMatch
        func failDetails() throws {
            try setFaults([["path": "/Users/[^/]+/Items/(?!Latest|Resume)[^/?]+([?]|$)", "fail": 503]], for: "jellyfin")
            sleep(11) // MetadataRepository reuses details for ten seconds.
        }
        /// The code shows that the request reached the server and failed there.
        func assertMessage(_ context: String) {
            XCTAssertTrue(message.waitForExistence(timeout: 15), "\(context) shows the message")
            XCTAssertTrue(message.label.hasSuffix("[LS-PB-002 · HTTP 503]"), message.label)
            XCTAssertTrue(app.frame.contains(message.frame), "the whole message is on screen: \(message.frame)")
        }

        try failDetails()
        remote.press(.right)
        let watched = app.buttons["Mark Watched"]
        assertFocus(watched, in: app, "Right to Mark Watched")
        remote.press(.select)
        assertMessage("Mark Watched")
        assertFocus(watched, in: app, "Mark Watched keeps focus when the message appears")
        checkpoint("watched-details-failed")
        try setFaults([], for: "jellyfin")
        remote.press(.select)
        let undo = app.buttons["Mark Unwatched"]
        assertFocus(undo, in: app, "The same button keeps focus when the message clears")
        XCTAssertFalse(message.exists, "Mark Watched clears the message")
        checkpoint("watched-details-recovered")
        remote.press(.select)
        assertFocus(watched, in: app, "The film is unwatched again")

        try failDetails()
        remote.press(.left)
        assertFocus(play, in: app, "Left to Play")
        remote.press(.select)
        assertMessage("Play")
        assertFocus(play, in: app, "Play keeps focus when the message appears")
        checkpoint("play-details-failed")
        try setFaults([], for: "jellyfin")
        remote.press(.select)
        let timeline = app.buttons["tv.player.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 45), "the film opens")
        let start = timeline.value as? String
        var advanced = false
        for _ in 0..<10 where !advanced {
            if !timeline.exists { remote.press(.down) } // The controls hide by themselves.
            let moved = expectation(for: NSPredicate(format: "exists == true AND value != %@", start ?? ""),
                                    evaluatedWith: timeline)
            advanced = XCTWaiter().wait(for: [moved], timeout: 3) == .completed
        }
        XCTAssertTrue(advanced, "the film plays")
        checkpoint("play-details-recovered")
        // Menu first hides the controls if they are showing.
        for _ in 0..<3 where !play.exists || !play.hasFocus {
            remote.press(.menu)
            if waitForFocus(play, timeout: 3) { break }
        }
        assertFocus(play, in: app, "Play has focus again after the film closes")
        XCTAssertFalse(message.exists, "Play clears the message")
        checkpoint("play-after-closing")
    }
}
