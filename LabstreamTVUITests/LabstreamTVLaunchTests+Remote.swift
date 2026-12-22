import XCTest

/// Exercise the same directional presses available on a Siri Remote.
extension LabstreamTVLaunchTests {
    private func button(_ prefix: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }

    /// tvOS reports focus on an anonymous wrapper for certain native menus and form rows.
    /// Check the focused wrapper against the named control before ever pressing Select.
    private func menuHasFocus(_ control: XCUIElement, in app: XCUIApplication) -> Bool {
        guard control.exists else { return false }
        if control.hasFocus { return true }
        let focused = app.descendants(matching: .any)
            .matching(NSPredicate(format: "hasFocus == true")).firstMatch
        guard focused.exists else { return false }
        let owner = focused.frame
        let target = control.frame
        return !target.isEmpty && owner.contains(CGPoint(x: target.midX, y: target.midY))
            && abs(owner.midY - target.midY) < 8 && owner.height < target.height * 2
    }

    func assertMenuFocus(_ control: XCUIElement, in app: XCUIApplication, _ context: String,
                         file: StaticString = #filePath, line: UInt = #line) {
        let focused = expectation(for: NSPredicate { _, _ in self.menuHasFocus(control, in: app) },
                                  evaluatedWith: nil)
        if XCTWaiter().wait(for: [focused], timeout: 4) != .completed {
            assertFocus(control, in: app, context, file: file, line: line)
        }
    }

    private func assertFocus(_ element: XCUIElement, in app: XCUIApplication, _ context: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        guard !waitForFocus(element) else { return }
        let focused = app.descendants(matching: .any)
            .matching(NSPredicate(format: "hasFocus == true")).firstMatch
        let actual = focused.exists
            ? "\(focused.elementType) \(focused.identifier) \(focused.label) \(focused.frame)"
            : "none"
        attachScreen(named: "Unexpected focus \(context)", app: app)
        XCTFail("\(context). Actual focus: \(actual)", file: file, line: line)
    }

    func testRemoteTogglesWatchedAndKeepsTheActionFocused() {
        let (app, homeCard) = openFixtureMovie()
        let remote = XCUIRemote.shared
        let resume = app.buttons["Resume"]
        assertFocus(resume, in: app, "Resume after opening detail")
        remote.press(.right)
        let watched = app.buttons["Mark Watched"]
        assertFocus(watched, in: app, "Right to Mark Watched")
        remote.press(.select)
        assertFocus(app.buttons["Mark Unwatched"], in: app, "Offer to undo on the same button")
        attachScreen(named: "TV watched action", app: app)
        remote.press(.select)
        assertFocus(watched, in: app, "Undo watched")
        remote.press(.left)
        assertFocus(resume, in: app, "Left to Resume")
        remote.press(.menu)
        assertFocus(homeCard, in: app, "Return to the original movie card")
    }

    func testRemoteChoosesAnotherFileAndReturnsToResume() {
        let (app, _) = openFixtureMovie()
        let remote = XCUIRemote.shared
        assertFocus(app.buttons["Resume"], in: app, "Start at Resume")
        remote.press(.down)
        let file = app.descendants(matching: .any)["detail.file"].firstMatch
        assertMenuFocus(file, in: app, "Down to Choose File")
        XCTAssertTrue((file.value as? String)?.contains("HEVC") == true)
        remote.press(.select)
        let second = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "H264")).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 4))
        remote.press(.down)
        assertMenuFocus(second, in: app, "Second movie file")
        attachScreen(named: "TV choose file", app: app)
        remote.press(.select)
        assertMenuFocus(file, in: app, "Return to Choose File")
        XCTAssertTrue((file.value as? String)?.contains("H264") == true)
        remote.press(.up)
        assertFocus(app.buttons["Resume"], in: app, "Up to Resume with the new file")
    }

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

    private func openMovies(delayPage: Bool = false) -> XCUIApplication {
        let app = makeApp(backend: "plex", fixture: "browse")
        if delayPage { app.launchArguments.append("--ui-testing-delay-grid-page") }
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

    private func moviesAtJump(delayPage: Bool = false) -> XCUIApplication {
        let app = openMovies(delayPage: delayPage)
        let remote = XCUIRemote.shared
        let jump = app.buttons["Jump through library"]
        XCTAssertTrue(jump.waitForExistence(timeout: 8))
        if button("Atlas", in: app).hasFocus { remote.press(.up) }
        remote.press(.right)
        remote.press(.right)
        assertFocus(jump, in: app, "Right to the alphabet picker")
        return app
    }

    func testRemoteAlphabetJumpMovesFocusToTheSelectedMovie() {
        let app = moviesAtJump()
        let remote = XCUIRemote.shared
        let jump = app.buttons["Jump through library"]
        attachScreen(named: "TV Movies grid", app: app)
        remote.press(.select)
        assertFocus(app.buttons["Jump to A"], in: app, "Start at A")
        remote.press(.menu)
        assertFocus(jump, in: app, "Cancel restores Jump without moving the grid")
        remote.press(.select)
        assertFocus(app.buttons["Jump to A"], in: app, "Reopen the alphabet")
        remote.press(.down)
        remote.press(.down)
        assertFocus(app.buttons["Jump to M"], in: app, "Second Down to M")
        attachScreen(named: "TV alphabet picker", app: app)
        remote.press(.select)
        let movie = button("Meridian", in: app)
        assertFocus(movie, in: app, "Move focus to the first M movie")
        attachScreen(named: "TV jumped grid", app: app)
        remote.press(.select)
        assertFocus(app.buttons["Play"], in: app, "Select the M movie")
        remote.press(.menu)
        assertFocus(movie, in: app, "Return to the same M movie")
        remote.press(.menu)
        assertFocus(button("Movies", in: app), in: app, "Return to Movies")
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
        let app = moviesAtJump(delayPage: true)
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

    func testRemoteJumpToZSelectsTheFirstMovieEvenInTheLastRow() {
        let app = moviesAtJump()
        let remote = XCUIRemote.shared
        jumpToZ(in: app)
        let last = button("Zephyr", in: app)
        assertFocus(last, in: app, "The first Z movie")
        attachScreen(named: "TV last movie row", app: app)
        remote.press(.select)
        XCTAssertTrue(app.staticTexts["Zephyr"].waitForExistence(timeout: 4))
        assertFocus(app.buttons["Play"], in: app, "Open Zephyr")
        remote.press(.menu)
        assertFocus(last, in: app, "Restore the last row")
    }

    func testRemoteMovieCollectionsReturnToTheLibraryControl() {
        let app = moviesAtJump()
        let remote = XCUIRemote.shared
        remote.press(.right)
        let collections = app.buttons["Collections"]
        assertFocus(collections, in: app, "Right to Collections")
        remote.press(.select)
        let collection = button("Movie Night", in: app)
        assertFocus(collection, in: app, "Enter the collection list")
        remote.press(.select)
        let movie = button("The Long Orbit", in: app)
        assertFocus(movie, in: app, "First movie in the collection")
        attachScreen(named: "TV collection", app: app)
        remote.press(.select)
        assertFocus(app.buttons["Resume"], in: app, "Open the collection movie")
        remote.press(.menu)
        assertFocus(movie, in: app, "Back to the collection")
        remote.press(.menu)
        assertFocus(collection, in: app, "Back to the list")
        remote.press(.menu)
        assertFocus(collections, in: app, "Back to the library control")
    }

    func testRemoteSortsMoviesAndOpensTheNewFirstResult() {
        let app = openMovies()
        let remote = XCUIRemote.shared
        if button("Atlas", in: app).hasFocus { remote.press(.up) }
        let sort = app.descendants(matching: .any)["library.sort"].firstMatch
        assertMenuFocus(sort, in: app, "Sort movies")
        remote.press(.select)
        let descending = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Title Z–A")).firstMatch
        XCTAssertTrue(descending.waitForExistence(timeout: 4))
        remote.press(.down)
        assertMenuFocus(descending, in: app, "Down to descending title order")
        remote.press(.select)
        let movie = button("Zephyr 3", in: app)
        XCTAssertTrue(movie.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Jump through library"].waitForNonExistence(timeout: 3))
        assertMenuFocus(sort, in: app, "Changing the order preserves Sort focus")
        remote.press(.down)
        assertFocus(movie, in: app, "Down to the new first movie")
        attachScreen(named: "TV movies in descending order", app: app)
        remote.press(.select)
        XCTAssertTrue(app.staticTexts["Zephyr 3"].waitForExistence(timeout: 5))
        remote.press(.menu)
        assertFocus(movie, in: app, "Return to the same sorted result")
    }

    func testRemoteFiltersMoviesAndClearsTheSelection() {
        let app = openMovies()
        let remote = XCUIRemote.shared
        if button("Atlas", in: app).hasFocus { remote.press(.up) }
        remote.press(.right)
        let filter = app.descendants(matching: .any)["library.filter"].firstMatch
        assertMenuFocus(filter, in: app, "Right to Filter")
        remote.press(.select)
        let unwatched = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Unwatched")).firstMatch
        XCTAssertTrue(unwatched.waitForExistence(timeout: 4))
        remote.press(.down)
        assertMenuFocus(unwatched, in: app, "Down to Unwatched")
        remote.press(.select)
        let clear = app.buttons["Clear Unwatched filter"]
        XCTAssertTrue(clear.waitForExistence(timeout: 4))
        assertMenuFocus(filter, in: app, "Return to Filter after choosing an option")
        remote.press(.right)
        assertFocus(clear, in: app, "Clear the active filter")
        attachScreen(named: "TV clear filter", app: app)
        remote.press(.select)
        XCTAssertTrue(clear.waitForNonExistence(timeout: 4))
        assertMenuFocus(filter, in: app, "Clear returns focus to Filter")
        remote.press(.down)
        XCTAssertTrue(button("Atlas", in: app).exists)
        remote.press(.select)
        XCTAssertTrue(app.buttons["Mark Watched"].waitForExistence(timeout: 5)
                      || app.buttons["Mark Unwatched"].exists)
    }

    func testRemoteStepsThroughEpisodesAndBackToTheOriginalRow() {
        let app = makeApp(backend: "plex", fixture: "browse")
        app.launchArguments += ["--ui-testing-open-item", "plex-atlas"]
        app.launch()
        let remote = XCUIRemote.shared
        let season = button("Season 1", in: app)
        XCTAssertTrue(season.waitForExistence(timeout: 8))
        if !season.hasFocus { remote.press(.down) }
        assertFocus(season, in: app, "First season")
        remote.press(.select)
        let first = button("S1E1", in: app)
        let third = button("S1E3", in: app)
        assertFocus(first, in: app, "First episode")
        remote.press(.down)
        remote.press(.down)
        assertFocus(third, in: app, "The Crossing")
        remote.press(.select)
        assertFocus(app.buttons["Resume"], in: app, "Episode primary action")
        remote.press(.right)
        assertFocus(app.buttons["Mark Watched"], in: app, "Episode watch state")
        remote.press(.right)
        assertFocus(app.buttons["detail.episode.previous"], in: app, "Previous episode")
        remote.press(.right)
        let next = app.buttons["detail.episode.next"]
        assertFocus(next, in: app, "Next episode")
        XCTAssertTrue(next.label.contains("Signals"))
        attachScreen(named: "TV episode actions", app: app)
        remote.press(.select)
        let stepped = app.staticTexts["Signals"].waitForExistence(timeout: 6)
        attachScreen(named: "TV episode after Next", app: app)
        XCTAssertTrue(stepped)
        assertFocus(app.buttons["Play"], in: app, "Play the chosen episode")
        remote.press(.menu)
        assertFocus(third, in: app, "Return to the original row after stepping")
        remote.press(.menu)
        assertFocus(season, in: app, "Return to the season")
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

    private func openSettingsAtChooseLibraries() -> XCUIApplication {
        let app = openSettings()
        // Jellyfin has three stops from the tab: backend, switch server, then libraries.
        // Let focus settle at the destination. Sending another Down while the form
        // is scrolling can move past the control before XCTest sees its highlight.
        for _ in 0..<3 { XCUIRemote.shared.press(.down) }
        assertMenuFocus(button("Choose Libraries", in: app), in: app, "Choose Libraries")
        return app
    }

    func testRemoteSelectingSettingsAgainReturnsFromChooseLibraries() {
        let app = openSettingsAtChooseLibraries()
        let remote = XCUIRemote.shared
        remote.press(.select)
        let movies = app.switches.matching(NSPredicate(format: "label BEGINSWITH %@", "Movies")).firstMatch
        XCTAssertTrue(movies.waitForExistence(timeout: 6))
        attachScreen(named: "TV choose libraries", app: app)
        let tab = app.tabBars.buttons["Settings"].firstMatch
        for _ in 0..<4 where !tab.hasFocus { remote.press(.up) }
        assertFocus(tab, in: app, "Up to Settings")
        remote.press(.select)
        XCTAssertTrue(movies.waitForNonExistence(timeout: 5))
        XCTAssertTrue(button("Choose Libraries", in: app).waitForExistence(timeout: 5))
    }

    func testRemoteBackDismissesTheSettingsPickerWithoutChangingQuality() {
        let app = openSettingsAtChooseLibraries()
        let remote = XCUIRemote.shared
        let local = app.descendants(matching: .any)["settings.quality.local"].firstMatch
        remote.press(.down)
        assertMenuFocus(local, in: app, "Local quality picker")
        attachScreen(named: "TV playback settings", app: app)
        XCTAssertEqual(local.label, "Home / Local Quality")
        let original = local.value as? String
        XCTAssertFalse(original?.isEmpty ?? true, "The focused menu must announce the current quality")
        remote.press(.select)
        let quality = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "20 Mbps")).firstMatch
        let hasQuality = quality.waitForExistence(timeout: 4)
        attachScreen(named: "TV quality picker", app: app)
        XCTAssertTrue(hasQuality)
        remote.press(.menu)
        assertMenuFocus(local, in: app, "Return to the picker")
        XCTAssertEqual(local.value as? String, original)
        remote.press(.down)
        let internet = app.descendants(matching: .any)["settings.quality.remote"].firstMatch
        assertMenuFocus(internet, in: app, "Next quality setting")
        XCTAssertEqual(internet.label, "Internet / Remote Quality")
        XCTAssertFalse((internet.value as? String)?.isEmpty ?? true)
    }

    private func openMusic(delayVideo: Bool = false) -> XCUIApplication {
        let app = makeApp(backend: "jellyfin", fixture: "browse")
        app.launchArguments.append("--ui-testing-music")
        if delayVideo { app.launchArguments.append("--ui-testing-delay-video-open") }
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

    func testRemoteMusicViewAllOpensAlbumsAndReturnsToTheSameCard() {
        let app = openMusic()
        let remote = XCUIRemote.shared
        remote.press(.right)
        let all = app.buttons["View all Recently Added"]
        assertFocus(all, in: app, "Album rail View All")
        remote.press(.select)
        let album = button("Blue Hour", in: app)
        assertFocus(album, in: app, "First album in the collection")
        attachScreen(named: "TV album grid", app: app)
        remote.press(.select)
        XCTAssertTrue(app.staticTexts["Night Shift 01"].waitForExistence(timeout: 5))
        remote.press(.menu)
        assertFocus(album, in: app, "Back to album grid")
        remote.press(.menu)
        assertFocus(all, in: app, "Back to album rail")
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

    private func openMovieWhileMusicPlays(delayVideo: Bool) -> XCUIApplication {
        let app = openMusic(delayVideo: delayVideo)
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
        let app = openMovieWhileMusicPlays(delayVideo: true)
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

    func testRemotePlayPauseControlsOnlyTheMovieUntilDismissal() {
        let app = openMovieWhileMusicPlays(delayVideo: true)
        let remote = XCUIRemote.shared
        let resume = app.buttons["Resume"]
        remote.press(.select)
        // Play/Pause still belongs to music while the movie is being prepared.
        XCTAssertTrue(app.buttons["Pause"].exists)
        remote.press(.playPause)
        XCTAssertTrue(app.buttons["Play"].waitForExistence(timeout: 2))
        remote.press(.playPause)
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 2))
        let timeline = app.buttons["tv.player.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 25))
        remote.press(.playPause)
        // Paused video keeps its controls visible past the five-second auto-hide.
        XCTAssertFalse(timeline.waitForNonExistence(timeout: 7))
        remote.press(.playPause)
        XCTAssertTrue(timeline.waitForNonExistence(timeout: 12))
        remote.press(.menu)
        assertFocus(resume, in: app, "Return to the movie")
        let now = app.buttons["Open Now Playing"]
        XCTAssertTrue(now.waitForExistence(timeout: 5))
        XCTAssertTrue((now.value as? String)?.hasPrefix("Night Shift 01") == true)
        XCTAssertTrue(app.buttons["Play"].exists)
        XCTAssertFalse(app.buttons["Pause"].exists)
        attachScreen(named: "TV music after video", app: app)
        remote.press(.playPause)
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 5))
        app.terminate()
    }

    /// tvOS consumes Back while its system song-change notification is up.
    /// Check the one-minute fixture track advances past that banner first.
    private func waitForPlaybackPastBanner(in app: XCUIApplication) {
        let elapsed = app.staticTexts["nowPlaying.elapsed"]
        let advancing = expectation(
            for: NSPredicate(format: "label MATCHES %@", "0:(1[4-9]|[2-5][0-9])"),
            evaluatedWith: elapsed)
        XCTAssertEqual(XCTWaiter().wait(for: [advancing], timeout: 20), .completed)
    }

    private func openQueue() -> (XCUIApplication, XCUIElement) {
        let app = openMusic()
        let remote = XCUIRemote.shared
        _ = playRecentSong(in: app)
        remote.press(.down)
        let now = app.buttons["Open Now Playing"]
        assertFocus(now, in: app, "Mini player")
        for _ in 0..<4 { remote.press(.right) }
        let queue = button("Queue, ", in: app)
        assertFocus(queue, in: app, "Queue shortcut")
        remote.press(.select)
        let first = app.buttons["nowPlaying.track.0"]
        assertFocus(first, in: app, "Current song in the queue")
        return (app, queue)
    }

    func testRemoteClearsUpcomingAfterChoosingAnOffscreenSong() {
        let (app, _) = openQueue()
        let remote = XCUIRemote.shared
        for _ in 0..<8 { remote.press(.down) }
        let ninth = app.buttons["nowPlaying.track.8"]
        assertFocus(ninth, in: app, "Scroll beyond the first page of songs")
        attachScreen(named: "TV scrolled song queue", app: app)
        remote.press(.select)
        XCTAssertTrue(app.staticTexts["Night Shift 09"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["nowPlaying.track.7"].waitForNonExistence(timeout: 6))
        assertFocus(ninth, in: app, "Selected track stays focused as the queue scrolls")
        remote.press(.up)
        let clear = app.buttons["nowPlaying.clearUpcoming"]
        assertFocus(clear, in: app, "Up to Clear Queue")
        XCTAssertEqual(clear.label, "Clear Queue")
        remote.press(.select)
        XCTAssertTrue(clear.waitForNonExistence(timeout: 4))
        let remaining = app.buttons["nowPlaying.track.0"]
        assertFocus(remaining, in: app, "Focus returns to the one remaining song")
        XCTAssertTrue(remaining.label.contains("Night Shift 09"))
        XCTAssertEqual(app.buttons["nowPlaying.transport"].label, "Pause")
        attachScreen(named: "TV current song after clearing upcoming tracks", app: app)
    }

    private func assertQueueAction(_ name: String, in app: XCUIApplication,
                                   file: StaticString = #filePath, line: UInt = #line) {
        let action = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", name)).firstMatch
        XCTAssertTrue(action.waitForExistence(timeout: 5), file: file, line: line)
        assertMenuFocus(action, in: app, name, file: file, line: line)
    }

    func testRemoteMovesAnUpcomingSongAndPlaysItNext() {
        let (app, _) = openQueue()
        let remote = XCUIRemote.shared
        remote.press(.down)
        remote.press(.down)
        let third = app.buttons["nowPlaying.track.2"]
        assertFocus(third, in: app, "Third song")
        remote.press(.select, forDuration: 1.2)
        assertQueueAction("Move Up", in: app)
        attachScreen(named: "TV upcoming song actions", app: app)
        remote.press(.select)
        let second = app.buttons["nowPlaying.track.1"]
        let promoted = expectation(for: NSPredicate(format: "label CONTAINS %@", "Night Shift 03"),
                                   evaluatedWith: second)
        XCTAssertEqual(XCTWaiter().wait(for: [promoted], timeout: 5), .completed)
        XCTAssertTrue(app.staticTexts["Night Shift 01"].exists)
        assertFocus(second, in: app, "Keep focus on the moved song")
        remote.press(.select)
        XCTAssertTrue(app.staticTexts["Night Shift 03"].waitForExistence(timeout: 5))
        attachScreen(named: "TV playing the moved song", app: app)
    }

    func testRemoteMovesASongDownThenRemovesIt() {
        let (app, _) = openQueue()
        let remote = XCUIRemote.shared
        remote.press(.down)
        let second = app.buttons["nowPlaying.track.1"]
        assertFocus(second, in: app, "First upcoming song")
        remote.press(.select, forDuration: 1.2)
        assertQueueAction("Move Down", in: app)
        remote.press(.select)
        let third = app.buttons["nowPlaying.track.2"]
        assertFocus(third, in: app, "Follow the song down one place")
        XCTAssertTrue(third.label.contains("Night Shift 02"))
        XCTAssertTrue(second.label.contains("Night Shift 03"))
        remote.press(.select, forDuration: 1.2)
        assertQueueAction("Move Up", in: app)
        remote.press(.down)
        assertQueueAction("Move Down", in: app)
        remote.press(.down)
        assertQueueAction("Remove from Queue", in: app)
        remote.press(.select)
        assertFocus(third, in: app, "Focus the song that took its place")
        XCTAssertTrue(third.label.contains("Night Shift 04"))
        XCTAssertTrue(app.staticTexts["Night Shift 01"].exists)
        attachScreen(named: "TV remaining songs after removal", app: app)
    }

    func testRemoteRemovingLastPlayingSongKeepsEarlierSongsReachable() {
        let (app, _) = openQueue()
        let remote = XCUIRemote.shared
        for _ in 0..<19 { remote.press(.down) }
        let last = app.buttons["nowPlaying.track.19"]
        assertFocus(last, in: app, "Last song in Recently Played")
        remote.press(.select)
        XCTAssertTrue(app.staticTexts["Night Shift 20"].waitForExistence(timeout: 5))
        waitForPlaybackPastBanner(in: app)
        assertFocus(last, in: app, "Playing row after previous songs scroll away")
        remote.press(.select, forDuration: 1.2)
        assertQueueAction("Remove from Queue", in: app)
        remote.press(.select)

        let first = app.buttons["nowPlaying.track.0"]
        assertFocus(first, in: app, "First retained song when there is no successor")
        XCTAssertTrue(first.label.contains("Night Shift 01"))
        XCTAssertTrue(app.staticTexts["Nothing Playing"].exists)
        XCTAssertFalse(app.buttons["nowPlaying.transport"].exists)
        XCTAssertTrue(app.buttons["Clear Queue"].exists)
        attachScreen(named: "TV retained queue after removing the last song", app: app)

        remote.press(.menu)
        let queue = app.buttons["Queue, 19 tracks"]
        assertFocus(queue, in: app, "Back to the retained queue shortcut")
        attachScreen(named: "TV retained queue shortcut", app: app)
        remote.press(.select)
        assertFocus(first, in: app, "Reopen the retained queue")
        remote.press(.select)
        let transport = app.buttons["nowPlaying.transport"]
        XCTAssertTrue(transport.waitForExistence(timeout: 5))
        XCTAssertEqual(transport.label, "Pause")
        XCTAssertTrue(app.staticTexts["Night Shift 01"].exists)
    }

    func testRemoteOpensTheQueueAndReturnsToItsButton() {
        let (app, queue) = openQueue()
        let remote = XCUIRemote.shared
        let now = app.buttons["Open Now Playing"]
        remote.press(.down)
        let second = app.buttons["nowPlaying.track.1"]
        assertFocus(second, in: app, "Next song in the queue")
        attachScreen(named: "TV music queue", app: app)
        remote.press(.select)
        XCTAssertTrue(app.staticTexts["Night Shift 02"].waitForExistence(timeout: 5))
        waitForPlaybackPastBanner(in: app)
        assertFocus(second, in: app, "Keep focus on the current track after the queue advances")
        remote.press(.menu)
        assertFocus(queue, in: app, "Back to Queue")
        XCTAssertTrue((now.value as? String)?.hasPrefix("Night Shift 02") == true)
        remote.press(.right)
        let more = app.descendants(matching: .any)["More music controls"].firstMatch
        assertMenuFocus(more, in: app, "More controls")
        remote.press(.select)
        let shuffle = app.descendants(matching: .any)["Turn Shuffle On"].firstMatch
        XCTAssertTrue(shuffle.waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["Repeat All Tracks"].firstMatch.exists)
        attachScreen(named: "TV more music controls", app: app)
        remote.press(.menu)
        assertMenuFocus(more, in: app, "Cancel more controls")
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

    func testRemoteSeeksWhilePausedAndCyclesMusicModes() throws {
        let (app, _) = openSongTransport()
        let remote = XCUIRemote.shared
        remote.press(.playPause)
        let transport = app.buttons["nowPlaying.transport"]
        XCTAssertEqual(transport.label, "Play")
        let elapsed = app.staticTexts["nowPlaying.elapsed"]
        // The generated song is one minute long. Read the paused position
        // after navigating so the first seek has a stable baseline.
        remote.press(.right)
        assertFocus(app.buttons["nowPlaying.nextTrack"], in: app, "Next track")
        remote.press(.up)
        let forward = app.buttons["Skip forward 10 seconds"]
        assertFocus(forward, in: app, "Up to seek within this song")
        let start = try XCTUnwrap(Int(elapsed.label.suffix(2)))
        remote.press(.select)
        remote.press(.select)
        XCTAssertEqual(Int(elapsed.label.suffix(2)), start + 20)
        attachScreen(named: "TV music skip forward while paused", app: app)
        remote.press(.left)
        assertFocus(app.buttons["Skip back 10 seconds"], in: app, "Seek backward")
        remote.press(.select)
        XCTAssertEqual(Int(elapsed.label.suffix(2)), start + 10)
        XCTAssertEqual(transport.label, "Play")
        XCTAssertTrue(app.staticTexts["Night Shift 01"].exists)
        remote.press(.down)
        let shuffle = app.buttons["Shuffle"]
        assertFocus(shuffle, in: app, "Down to Shuffle")
        remote.press(.select)
        XCTAssertEqual(shuffle.value as? String, "On")
        attachScreen(named: "TV music shuffle on", app: app)
        remote.press(.select)
        XCTAssertEqual(shuffle.value as? String, "Off")
        for control in ["nowPlaying.previousTrack", "nowPlaying.transport", "nowPlaying.nextTrack"] {
            remote.press(.right)
            assertFocus(app.buttons[control], in: app, "Right to \(control)")
        }
        remote.press(.right)
        let repeatMode = app.buttons["Repeat"]
        assertFocus(repeatMode, in: app, "Right to Repeat")
        for mode in ["All tracks", "One track", "Off"] {
            remote.press(.select)
            XCTAssertEqual(repeatMode.value as? String, mode)
            if mode == "One track" { attachScreen(named: "TV music repeat one", app: app) }
        }
        XCTAssertEqual(transport.label, "Play")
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

    func testRemoteControlsMusicOpensNowPlayingAndStops() {
        let app = openMusic()
        let remote = XCUIRemote.shared
        let firstTrack = playRecentSong(in: app)
        let pause = app.buttons["Pause"]
        let now = app.buttons["Open Now Playing"]
        let visible = expectation(for: NSPredicate { _, _ in
            firstTrack.frame.maxY <= now.frame.minY
        }, evaluatedWith: nil)
        let cleared = XCTWaiter().wait(for: [visible], timeout: 4)
        attachScreen(named: "TV Music playing", app: app)
        XCTAssertEqual(cleared, .completed,
                       "Track \(firstTrack.frame) should clear the mini player \(now.frame)")
        remote.press(.down)
        assertFocus(now, in: app, "Down to the mini player")
        remote.press(.right)
        assertFocus(app.buttons["Previous track"], in: app, "Previous")
        remote.press(.right)
        assertFocus(pause, in: app, "Pause")
        remote.press(.select)
        assertFocus(app.buttons["Play"], in: app, "Play after pausing")
        remote.press(.playPause)
        assertFocus(pause, in: app, "Resume with Play/Pause")
        remote.press(.right)
        assertFocus(app.buttons["Next track"], in: app, "Next")
        remote.press(.select)
        let next = expectation(for: NSPredicate(format: "value BEGINSWITH %@", "Night Shift 02"),
                               evaluatedWith: now)
        XCTAssertEqual(XCTWaiter().wait(for: [next], timeout: 5), .completed)
        for _ in 0..<3 { remote.press(.left) }
        assertFocus(now, in: app, "Return to Now Playing")
        attachScreen(named: "TV mini player focused", app: app)
        remote.press(.select)
        let close = app.buttons["Close Now Playing"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        let transport = app.buttons["nowPlaying.transport"]
        assertFocus(transport, in: app, "Now Playing transport")
        XCTAssertEqual(transport.label, "Pause")
        remote.press(.playPause)
        assertFocus(transport, in: app, "Paused in Now Playing")
        XCTAssertEqual(transport.label, "Play")
        remote.press(.playPause)
        assertFocus(transport, in: app, "Resumed in Now Playing")
        XCTAssertEqual(transport.label, "Pause")
        attachScreen(named: "TV Now Playing", app: app)
        remote.press(.down)
        assertFocus(close, in: app, "Down to Close without stopping music")
        remote.press(.right)
        assertFocus(app.buttons["Stop Music"], in: app, "Right to Stop Music")
        remote.press(.left)
        assertFocus(close, in: app, "Left to Close Now Playing")
        attachScreen(named: "TV close Now Playing", app: app)
        remote.press(.select)
        assertFocus(now, in: app, "Back to the mini player")
        for _ in 0..<4 { remote.press(.right) }
        assertFocus(button("Queue, ", in: app), in: app, "Return through the transport controls")
        remote.press(.right)
        let more = app.descendants(matching: .any)["More music controls"].firstMatch
        assertMenuFocus(more, in: app, "Right to More")
        remote.press(.right)
        let stop = app.buttons["music.stop"]
        assertFocus(stop, in: app, "Stop music")
        XCTAssertEqual(stop.label, "Stop music")
        attachScreen(named: "TV stop music", app: app)
        remote.press(.select)
        XCTAssertTrue(now.waitForNonExistence(timeout: 5))
        assertFocus(firstTrack, in: app, "Return to the rail after stopping")
    }
}
