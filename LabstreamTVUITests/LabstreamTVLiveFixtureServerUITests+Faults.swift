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

    /// Opens Atlas Station S1E3 through the proxy, with focus on Next. The next pages then load with `rule`.
    private func openEpisodeBeforeStepping(_ rule: [String: Any]) throws -> (app: XCUIApplication, third: XCUIElement) {
        let app = try launch(makeApp("jellyfin", faults: []), "jellyfin")
        try openLibrary("TV Shows", showing: "Atlas Station", in: app)
        try select(button("Atlas Station", in: app), in: app)
        try select(button("Season 1", in: app), in: app)
        let third = button("S1E3", in: app)
        try select(third, in: app)
        assertFocus(app.buttons["Resume"], in: app, "Episode opens on Resume")
        try focus(app.buttons["detail.episode.next"], in: app)
        // One item's own page, not a list such as /Items/Latest.
        let itemPage = "/Users/[^/]+/Items/[0-9a-fA-F-]{32,36}([?]|$)"
        try setFaults([rule.merging(["path": itemPage]) { $1 }], for: "jellyfin")
        return (app, third)
    }

    private func waitForValue(_ value: String, of element: XCUIElement, timeout: TimeInterval) -> Bool {
        let reached = expectation(for: NSPredicate { _, _ in
            element.exists && (element.value as? String ?? "") == value
        }, evaluatedWith: nil)
        return XCTWaiter().wait(for: [reached], timeout: timeout) == .completed
    }

    /// #659: focus must wait on Play while the page loads, and stay wherever the viewer moves it.
    func testSteppingToASlowEpisodeKeepsFocusOnPlayUntilTheViewerMoves() throws {
        let (app, third) = try openEpisodeBeforeStepping(["delay": 10])
        let play = app.buttons["Play"]
        remote.press(.select)
        assertFocus(play, in: app, "Play while the next episode loads")
        XCTAssertEqual(play.value as? String, "Loading", "the page should still be loading")
        checkpoint("episode-loading")
        remote.press(.select)
        XCTAssertTrue(waitForValue("", of: play, timeout: 20), "the episode finishes loading")
        assertFocus(play, in: app, "Play once the episode has loaded")
        XCTAssertFalse(app.buttons["tv.player.timeline"].exists, "Select while loading does nothing")

        try select(app.buttons["detail.episode.next"], in: app)
        assertFocus(play, in: app, "Play while the first episode of Season 2 loads")
        XCTAssertEqual(play.value as? String, "Loading", "the page should still be loading")
        remote.press(.up)
        let show = app.buttons["Atlas Station"].firstMatch
        assertFocus(show, in: app, "Up to the show link while loading")
        XCTAssertEqual(play.value as? String, "Loading", "the viewer moved before the page loaded")
        XCTAssertTrue(waitForValue("", of: play, timeout: 20), "the episode finishes loading")
        XCTAssertFalse(waitForFocus(play, timeout: 2), "a late page must not take focus")
        assertFocus(show, in: app, "Focus stays on the viewer's choice")
        checkpoint("episode-loaded-after-moving")
        remote.press(.menu)
        assertFocus(third, in: app, "Back to the original row")
    }

    func testSteppingToAnEpisodeThatFailsToLoadLeavesFocusOnPlay() throws {
        let (app, third) = try openEpisodeBeforeStepping(["fail": 503, "delay": 5])
        let play = app.buttons["Play"]
        remote.press(.select)
        assertFocus(play, in: app, "Play while the episode loads")
        XCTAssertEqual(play.value as? String, "Loading", "the page should still be loading")
        XCTAssertTrue(waitForValue("", of: play, timeout: 20), "loading ends")
        assertFocus(play, in: app, "Play for the episode that failed to load")
        remote.press(.select)
        XCTAssertTrue(waitForValue("Preparing video", of: play, timeout: 4), "Play tries again")
        XCTAssertTrue(waitForValue("", of: play, timeout: 20), "the attempt ends")
        XCTAssertFalse(app.buttons["tv.player.timeline"].exists, "it cannot play")
        assertFocus(play, in: app, "Play keeps focus when the episode cannot play")
        checkpoint("episode-failed")
        // The season page refreshes when it reappears. A failed refresh must keep its list.
        try setFaults([["path": "[?&][Pp]arentId=", "fail": 503]], for: "jellyfin")
        remote.press(.menu)
        assertFocus(third, in: app, "Back to the original row")
        XCTAssertFalse(app.buttons["Retry"].waitForExistence(timeout: 3), "a failed refresh keeps the list")
        assertFocus(third, in: app, "The row keeps focus after the failed refresh")
        // Opening the season again needs its first load, which shows that the rule does fail the list.
        remote.press(.menu)
        assertFocus(button("Season 1", in: app), in: app, "Back to the season after its own failed refresh")
        remote.press(.select)
        XCTAssertTrue(app.buttons["Retry"].waitForExistence(timeout: 20), "a first load that fails offers Retry")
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

    /// #690: stepping through a show downloads its episode list once. The proxy answers one list
    /// request and fails any later one, which would remove Previous and Next.
    func testSteppingThroughEpisodesLoadsTheListOnce() throws {
        let list = "(?i)[?&]includeItemTypes=Episode(&|$)"
        let once: [[String: Any]] = [["path": list, "times": 1], ["path": list, "fail": 503]]
        let app = try launch(makeApp("jellyfin", faults: []), "jellyfin")
        try openLibrary("TV Shows", showing: "Atlas Station", in: app)
        try select(button("Atlas Station", in: app), in: app)
        try select(button("Season 1", in: app), in: app)
        let third = button("S1E3", in: app)
        XCTAssertTrue(third.waitForExistence(timeout: 10))
        try setFaults(once, for: "jellyfin")
        try select(third, in: app)

        let next = app.buttons["detail.episode.next"], previous = app.buttons["detail.episode.previous"]
        let watch = app.buttons["Mark Watched"], unwatch = app.buttons["Mark Unwatched"]
        func step(_ control: XCUIElement, to code: String) throws {
            try select(control, in: app)
            XCTAssertTrue(app.staticTexts["Synthetic fixture \(code)."].waitForExistence(timeout: 10), "steps to \(code)")
        }
        for code in ["S01E04", "S02E01", "S02E02", "S02E03"] {
            try step(next, to: code)
            XCTAssertTrue(previous.waitForExistence(timeout: 10), "\(code) still has the list")
            checkpoint("step-\(code)")
        }
        XCTAssertFalse(next.exists, "the last episode has no Next")
        try step(previous, to: "S02E02")

        // A watched change needs one new list, and only one.
        try select(watch, in: app)
        XCTAssertTrue(unwatch.waitForExistence(timeout: 10))
        try setFaults(once, for: "jellyfin")
        try step(next, to: "S02E03")
        XCTAssertTrue(watch.waitForExistence(timeout: 10), "the next episode is still unwatched")
        try step(previous, to: "S02E02")
        XCTAssertTrue(unwatch.waitForExistence(timeout: 10), "the mark is current")
        XCTAssertTrue(next.waitForExistence(timeout: 10))
        checkpoint("step-back-to-watched")

        // Putting the mark back drops the list again. This time the proxy fails the request, which
        // shows that the rule matches it.
        try select(unwatch, in: app)
        XCTAssertTrue(watch.waitForExistence(timeout: 10))
        try step(next, to: "S02E03")
        XCTAssertFalse(previous.waitForExistence(timeout: 5), "a second list request fails")
        try setFaults([], for: "jellyfin")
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
