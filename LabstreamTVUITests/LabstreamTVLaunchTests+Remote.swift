import XCTest

/// Remote journeys that need a forced failure or delay, or a Recently Played list, which the fixture
/// servers cannot give.
/// The rest are in `LabstreamTVLiveFixtureServerUITests`.
extension LabstreamTVLaunchTests {
    func testRemoteRetriesHomeWithoutLeavingTheTab() {
        let app = makeApp(backend: "plex", fixture: "browse")
        app.launchArguments.append("--ui-testing-fail-first-home")
        app.launch()
        let retry = app.buttons["Retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        let remote = XCUIRemote.shared
        if !retry.hasFocus { remote.press(.down) }
        assertFocus(retry, in: app, "Home retry")
        attachScreen(named: "TV Home retry", app: app)
        remote.press(.select)
        let movie = app.buttons["labstream.home.fixture-resume.plex-orbit"]
        XCTAssertTrue(movie.waitForExistence(timeout: 8))
        XCTAssertFalse(retry.exists)
        if app.tabBars.buttons["Home"].firstMatch.hasFocus { remote.press(.down) }
        assertFocus(movie, in: app, "Home content after retry")
        remote.press(.select)
        assertFocus(app.buttons["Resume"], in: app, "Open the recovered movie")
    }

    func testRemoteRetriesSearchWithoutRetyping() {
        let app = makeApp(backend: "plex", fixture: "browse")
        app.launchArguments += ["--ui-testing-search-query", "Orbit", "--ui-testing-fail-first-search"]
        app.launch()
        XCTAssertTrue(app.staticTexts["The Long Orbit"].waitForExistence(timeout: 10))
        let remote = XCUIRemote.shared
        remote.press(.right)
        remote.press(.right)
        let retry = app.buttons["Retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 8))
        for _ in 0..<4 where !retry.hasFocus { remote.press(.down) }
        assertFocus(retry, in: app, "Search retry below the keyboard")
        let field = app.searchFields.firstMatch
        // tvOS appends a comma and a dictation hint only while the keyboard has focus.
        func currentQuery() -> String? {
            (field.value as? String)?.components(separatedBy: ", ").first
        }
        XCTAssertEqual(currentQuery(), "Orbit")
        attachScreen(named: "TV Search retry", app: app)
        remote.press(.select)
        let movie = button("The Long Orbit", in: app)
        XCTAssertTrue(movie.waitForExistence(timeout: 8))
        XCTAssertEqual(currentQuery(), "Orbit")
        for _ in 0..<4 where !movie.hasFocus { remote.press(.down) }
        assertFocus(movie, in: app, "Recovered search result")
        remote.press(.select)
        assertFocus(app.buttons["Resume"], in: app, "Open recovered search result")
    }

    private func openMovies() -> XCUIApplication {
        let app = makeApp(backend: "plex", fixture: "browse")
        app.launchArguments.append("--ui-testing-delay-grid-page")
        app.launch()
        XCTAssertTrue(app.buttons["labstream.home.fixture-resume.plex-orbit"].waitForExistence(timeout: 8))
        let remote = XCUIRemote.shared
        remote.press(.right)
        let movies = button("Movies", in: app)
        XCTAssertTrue(movies.waitForExistence(timeout: 6))
        remote.press(.down)
        assertFocus(movies, in: app, "Down into Movies")
        remote.press(.select)
        XCTAssertTrue(button("Atlas", in: app).waitForExistence(timeout: 8))
        return app
    }

    private func moviesAtJump() -> XCUIApplication {
        let app = openMovies()
        let remote = XCUIRemote.shared
        let jump = app.buttons["Jump through library"]
        XCTAssertTrue(jump.waitForExistence(timeout: 8))
        if button("Atlas", in: app).hasFocus { remote.press(.up) }
        remote.press(.right)
        remote.press(.right)
        assertFocus(jump, in: app, "Right to the alphabet picker")
        return app
    }

    private func jumpToZ(in app: XCUIApplication) {
        let remote = XCUIRemote.shared
        remote.press(.select)
        assertFocus(app.buttons["Jump to A"], in: app, "First letter")
        for _ in 0..<4 { remote.press(.down) }
        remote.press(.right)
        assertFocus(app.buttons["Jump to Z"], in: app, "Last letter")
        remote.press(.select)
    }

    func testRemoteMovingOnDuringAnAlphabetJumpKeepsTheNewFocus() {
        let app = moviesAtJump()
        let remote = XCUIRemote.shared
        jumpToZ(in: app)
        let jump = app.buttons["Jump through library"]
        assertFocus(jump, in: app, "Jump while the second page loads")
        let last = button("Zephyr", in: app)
        XCTAssertFalse(last.exists, "The second page should still be loading")
        remote.press(.left)
        let filter = app.descendants(matching: .any)["library.filter"].firstMatch
        assertMenuFocus(filter, in: app, "Leave Jump while loading")
        XCTAssertTrue(last.waitForExistence(timeout: 10))
        assertMenuFocus(filter, in: app, "The late page must not take focus")
        attachScreen(named: "TV late page keeps Filter focused", app: app)
        remote.press(.right)
        assertFocus(jump, in: app, "Ready for another jump")
        jumpToZ(in: app)
        assertFocus(last, in: app, "A fresh selection can focus Z")
        attachScreen(named: "TV repeated Z jump focuses Zephyr", app: app)
        remote.press(.select)
        XCTAssertTrue(app.staticTexts["Zephyr"].waitForExistence(timeout: 4))
        assertFocus(app.buttons["Play"], in: app, "Select after a second jump opens the movie")
    }

    private func openSettings(backend: String = "jellyfin") -> XCUIApplication {
        let app = makeApp(backend: backend, fixture: "browse")
        app.launch()
        XCTAssertTrue(app.staticTexts["The Long Orbit"].waitForExistence(timeout: 8))
        let remote = XCUIRemote.shared
        for _ in 0..<4 { remote.press(.right) }
        assertFocus(app.tabBars.buttons["Settings"].firstMatch, in: app, "Settings tab")
        return app
    }

    /// Walk the real form. The diagnostics list is lazy, so query again after each
    /// step. Only press Select once the requested button itself has focus.
    func openSupportScreen(_ label: String) -> (XCUIApplication, XCUIElement) {
        let app = openSettings(backend: "plex")
        let remote = XCUIRemote.shared
        let action = app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
        for _ in 0..<40 {
            if menuHasFocus(action, in: app) { break }
            remote.press(.down)
        }
        assertMenuFocus(action, in: app, "Navigate to \(label)")
        remote.press(.select)
        return (app, action)
    }

    private func openMusic() -> XCUIApplication {
        let app = makeApp(backend: "jellyfin", fixture: "browse")
        app.launchArguments += ["--ui-testing-music", "--ui-testing-delay-video-open"]
        app.launch()
        let remote = XCUIRemote.shared
        XCTAssertTrue(app.staticTexts["The Long Orbit"].waitForExistence(timeout: 8))
        for _ in 0..<3 { remote.press(.right) }
        assertFocus(app.tabBars.buttons["Music"].firstMatch, in: app, "Music tab")
        let album = button("Blue Hour", in: app)
        XCTAssertTrue(album.waitForExistence(timeout: 8))
        attachScreen(named: "TV Music home", app: app)
        for _ in 0..<2 where !album.hasFocus { remote.press(.down) }
        assertFocus(album, in: app, "First album")
        return app
    }

    private func playRecentSong(in app: XCUIApplication) -> XCUIElement {
        let remote = XCUIRemote.shared
        remote.press(.down)
        let firstTrack = button("Night Shift 01", in: app)
        assertFocus(firstTrack, in: app, "Recently Played")
        remote.press(.select)
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 6))
        assertFocus(firstTrack, in: app, "Starting a track keeps its row focused")
        return firstTrack
    }

    private func openMovieWhileMusicPlays() -> XCUIApplication {
        let app = openMusic()
        let remote = XCUIRemote.shared
        _ = playRecentSong(in: app)
        let musicTab = app.tabBars.buttons["Music"].firstMatch
        for _ in 0..<4 where !musicTab.hasFocus { remote.press(.up) }
        assertFocus(musicTab, in: app, "Up through Music")
        for _ in 0..<3 { remote.press(.left) }
        assertFocus(app.tabBars.buttons["Home"].firstMatch, in: app, "Home tab")
        let movie = button("The Long Orbit", in: app)
        XCTAssertTrue(movie.waitForExistence(timeout: 6))
        remote.press(.down)
        assertFocus(movie, in: app, "Home while music is playing")
        remote.press(.select)
        let resume = app.buttons["Resume"]
        assertFocus(resume, in: app, "Resume the movie")
        return app
    }

    func testRemoteBackDuringVideoPreparationKeepsMusicPlaying() {
        let app = openMovieWhileMusicPlays()
        let remote = XCUIRemote.shared
        let resume = app.buttons["Resume"]
        remote.press(.select)
        let preparing = expectation(for: NSPredicate(format: "value == %@", "Preparing video"),
                                    evaluatedWith: resume)
        XCTAssertEqual(XCTWaiter().wait(for: [preparing], timeout: 4), .completed)
        XCTAssertTrue(app.buttons["Pause"].exists)
        attachScreen(named: "TV video preparing", app: app)
        remote.press(.menu)
        let movie = button("The Long Orbit", in: app)
        assertFocus(movie, in: app, "Return to Home before the open finishes")
        XCTAssertFalse(app.buttons["tv.player.timeline"].waitForExistence(timeout: 7))
        assertFocus(movie, in: app, "A late video open must not take over the screen")
        XCTAssertTrue(app.buttons["Pause"].exists, "An abandoned open must leave music playing")
        attachScreen(named: "TV music after cancel", app: app)
    }

    func testRemotePlayPauseControlsMusicWhileAVideoPrepares() {
        let app = openMovieWhileMusicPlays()
        let remote = XCUIRemote.shared
        remote.press(.select)
        XCTAssertTrue(app.buttons["Pause"].exists)
        remote.press(.playPause)
        XCTAssertTrue(app.buttons["Play"].waitForExistence(timeout: 2))
        remote.press(.playPause)
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 2))
        XCTAssertFalse(app.buttons["tv.player.timeline"].exists, "the video should still be preparing")
    }

    private func openSongTransport() -> (XCUIApplication, XCUIElement) {
        let app = openMusic()
        let remote = XCUIRemote.shared
        let first = playRecentSong(in: app)
        remote.press(.down)
        assertFocus(app.buttons["Open Now Playing"], in: app, "Open Now Playing")
        remote.press(.select)
        assertFocus(app.buttons["nowPlaying.transport"], in: app, "Start on Play or Pause")
        return (app, first)
    }

    func testRemoteStopsFromNowPlayingAndStartsAnotherSong() {
        let (app, first) = openSongTransport()
        let remote = XCUIRemote.shared
        let now = app.buttons["Open Now Playing"]
        let transport = app.buttons["nowPlaying.transport"]
        remote.press(.down)
        remote.press(.right)
        assertFocus(app.buttons["Stop Music"], in: app, "Stop from Now Playing")
        remote.press(.select)
        XCTAssertTrue(transport.waitForNonExistence(timeout: 5))
        assertFocus(first, in: app, "Return from the closed player to the song")
        XCTAssertFalse(now.exists)
        remote.press(.right)
        let second = button("Night Shift 02", in: app)
        assertFocus(second, in: app, "Move to another song")
        remote.press(.select)
        XCTAssertTrue(now.waitForExistence(timeout: 6))
        assertFocus(second, in: app, "Starting another song stays on the rail")
        XCTAssertFalse(transport.exists)
        XCTAssertTrue((now.value as? String)?.hasPrefix("Night Shift 02") == true)
        attachScreen(named: "TV second song after stopping from Now Playing", app: app)
    }
}
