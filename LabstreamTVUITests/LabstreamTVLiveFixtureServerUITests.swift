import XCTest

/// Siri Remote journeys against the local servers from `scripts/fixture-servers.py`, through the
/// app's normal session, networking and player code. Run with `scripts/fixture-simulator-check.py`,
/// which supplies the launch arguments and rewinds the watch state first. Without them every test
/// skips.
///
/// Tests share one server state, so each one that changes something uses its own title.
@MainActor
final class LabstreamTVLiveFixtureServerUITests: XCTestCase {
    let remote = XCUIRemote.shared

    private func launch(_ backend: String) throws -> XCUIApplication {
        try launch(fixtureServerApp(backend), backend)
    }

    func launch(_ app: XCUIApplication, _ backend: String) throws -> XCUIApplication {
        app.launch()
        XCTAssertTrue(app.staticTexts["Continue Watching"].waitForExistence(timeout: 30), "\(backend) reaches Home")
        assertFocus(tab("Home", in: app), in: app, "Launch focuses the Home tab")
        return app
    }

    func tab(_ name: String, in app: XCUIApplication) -> XCUIElement {
        app.tabBars.buttons[name].firstMatch
    }

    private func labelled(_ label: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    /// Passing Libraries opens its chooser the first time a simulator uses a server.
    func openTab(_ name: String, in app: XCUIApplication) throws {
        let target = tab(name, in: app)
        let focusedTab = app.tabBars.buttons.matching(NSPredicate(format: "hasFocus == true")).firstMatch
        for _ in 0..<12 {
            if let confirm = libraryChooserConfirm(app, timeout: 0.5) {
                try select(confirm, in: app)
                XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
            }
            if target.hasFocus { return }
            if focusedTab.exists {
                remote.press(target.frame.midX > focusedTab.frame.midX ? .right : .left)
            } else {
                remote.press(.up)
            }
        }
        assertFocus(target, in: app, "The \(name) tab")
    }

    /// The page under a player or mini player can hold a second button with the same name.
    private func assertFocus(label: String, in app: XCUIApplication, _ context: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        let focused = app.buttons.matching(NSPredicate(format: "label == %@ AND hasFocus == true", label)).firstMatch
        if !focused.waitForExistence(timeout: 5) {
            assertFocus(app.buttons[label].firstMatch, in: app, context, file: file, line: line)
        }
    }

    func openLibrary(_ name: String, showing title: String, in app: XCUIApplication) throws {
        try openTab("Libraries", in: app)
        // Shown only the first time a simulator opens Libraries.
        if let confirm = libraryChooserConfirm(app, timeout: 2) { try select(confirm, in: app) }
        try select(button(name, in: app), in: app)
        XCTAssertTrue(button(title, in: app).waitForExistence(timeout: 20), "\(name) lists \(title)")
    }

    private func openFilm(_ title: String, in app: XCUIApplication) throws {
        try openLibrary("Movies", showing: "Amber Coast", in: app)
        try select(button(title, in: app), in: app)
        assertFocus(app.buttons["Play"], in: app, "\(title) opens on Play")
    }

    // MARK: Home and playback

    func testHomeResumesAFilmAndRestoresFocus() throws {
        let app = try launch("plex")
        let film = button("Drift Harbor", in: app)
        remote.press(.down)
        XCTAssertTrue(button("Atlas Station", in: app).waitForExistence(timeout: 10))
        try focus(film, in: app)
        checkpoint("home")
        remote.press(.up)
        assertFocus(tab("Home", in: app), in: app, "Up to the tab bar")
        remote.press(.down)
        assertFocus(film, in: app, "Home restores the last focused card")
        remote.press(.select)

        let resume = app.buttons["Resume"]
        assertFocus(resume, in: app, "Detail opens on Resume")
        checkpoint("detail")
        remote.press(.select)
        let timeline = app.buttons["tv.player.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 45))
        // Plex can only convert MPEG-2, so the app asks before using the server's processor.
        let allow = app.buttons["playback.allowVideoTranscoding"]
        assertFocus(allow, in: app, "Offer to convert the video")
        checkpoint("transcode-prompt")
        remote.press(.select)
        XCTAssertTrue(allow.waitForNonExistence(timeout: 10))
        // Drift Harbor starts four minutes in, and the timeline reads 4:00 before the first picture.
        // The server can take longer to start than the controls stay up, so bring them back.
        let advanced = NSPredicate(format: "value MATCHES %@", "4:(0[1-9]|[1-5][0-9])")
        var resumed = false
        for _ in 0..<15 where !resumed {
            if !timeline.exists { remote.press(.down) }
            let clock = expectation(for: advanced, evaluatedWith: timeline)
            resumed = XCTWaiter().wait(for: [clock], timeout: 3) == .completed
        }
        XCTAssertTrue(resumed, "Resume seeks into the film")
        checkpoint("resumed-film")
        XCTAssertTrue(timeline.waitForNonExistence(timeout: 20), "controls hide while playing")
        remote.press(.menu)
        assertFocus(resume, in: app, "Closing playback restores Resume")
        remote.press(.menu)
        assertFocus(film, in: app, "Back to the original card")
    }

    func testRecentlyAddedViewAllReturnsThroughTheGrid() throws {
        let app = try launch("jellyfin")
        let viewAll = app.buttons["View all Recently Added Movies"].firstMatch
        remote.press(.down)
        for _ in 0..<5 where !button("Fen Light", in: app).exists { remote.press(.down) }
        try focus(button("Fen Light", in: app), in: app)
        for _ in 0..<24 where !(viewAll.exists && viewAll.hasFocus) { remote.press(.right) }
        assertFocus(viewAll, in: app, "The rail ends with View All")
        remote.press(.select)
        let header = app.descendants(matching: .any)["tv.page.header"].firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 10))
        XCTAssertEqual(header.label, "Recently Added Movies")
        let first = button("Drift Harbor", in: app)
        assertFocus(first, in: app, "The first film in the grid")
        checkpoint("recently-added")
        remote.press(.select)
        XCTAssertTrue(app.buttons["Resume"].waitForExistence(timeout: 10))
        remote.press(.menu)
        assertFocus(first, in: app, "Back to the grid")
        remote.press(.menu)
        assertFocus(viewAll, in: app, "Back to the rail")
    }

    /// A lazy-container crash once happened while changing rows on Home. Sweep every rail.
    func testRowAndRailTraversalSurvivesLazyContainerUpdates() throws {
        let app = try launch("jellyfin")
        for _ in 0..<7 {
            remote.press(.down)
            for _ in 0..<4 { remote.press(.right) }
            for _ in 0..<4 { remote.press(.left) }
        }
        for _ in 0..<8 { remote.press(.up) }
        for _ in 0..<7 { remote.press(.down) }
        for _ in 0..<8 { remote.press(.up) }
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 2))
        XCTAssertTrue(app.staticTexts["Continue Watching"].waitForExistence(timeout: 5))
    }

    // MARK: Film details

    func testWatchedToggleKeepsTheActionFocused() throws {
        let app = try launch("plex")
        try openFilm("Fen Light", in: app)
        remote.press(.right)
        let watched = app.buttons["Mark Watched"]
        assertFocus(watched, in: app, "Right to Mark Watched")
        remote.press(.select)
        assertFocus(app.buttons["Mark Unwatched"], in: app, "Offer to undo on the same button")
        checkpoint("watched")
        remote.press(.select)
        assertFocus(watched, in: app, "Undo watched")
        remote.press(.menu)
        assertFocus(button("Fen Light", in: app), in: app, "Back to the same film")
    }

    func testChoosesAnotherFile() throws {
        let app = try launch("plex")
        try openFilm("Copper Lantern", in: app)
        remote.press(.down)
        let file = app.descendants(matching: .any)["detail.file"].firstMatch
        assertMenuFocus(file, in: app, "Down to Choose File")
        let original = try XCTUnwrap(file.value as? String)
        remote.press(.select)
        let other = original.contains("1080") ? "480" : "1080"
        let second = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS[c] %@ AND identifier != 'detail.file'", other)).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        remote.press(.down)
        assertMenuFocus(second, in: app, "Second file")
        checkpoint("choose-file")
        remote.press(.select)
        assertMenuFocus(file, in: app, "Return to Choose File")
        XCTAssertTrue((file.value as? String)?.contains(other) == true)
        remote.press(.up)
        assertFocus(app.buttons["Play"], in: app, "Up to Play with the new file")
    }

    // MARK: Libraries

    /// The catalog is 1,500 films, so the jumps cross many pages.
    func testAlphabetJumpMovesFocusAcrossALargeLibrary() throws {
        let app = try launch("plex")
        let jump = app.buttons["Jump through library"]
        for (letter, title) in [("M", "Meridian 0012"), ("Z", "Zephyr 0025")] {
            try openLibrary("Catalog", showing: "Arbor 0000", in: app)
            XCTAssertTrue(jump.waitForExistence(timeout: 20))
            try focus(jump, in: app)
            remote.press(.select)
            assertFocus(app.buttons["Jump to A"], in: app, "Start at A")
            remote.press(.menu)
            assertFocus(jump, in: app, "Cancel restores Jump without moving the grid")
            remote.press(.select)
            try focus(app.buttons["Jump to \(letter)"], in: app)
            checkpoint("alphabet-\(letter)")
            remote.press(.select)
            let film = button(title, in: app)
            XCTExpectFailure("#662: focus can land on the row's first film", options: .nonStrict()) {
                assertFocus(film, in: app, "Focus the first \(letter) film")
            }
            try focus(film, in: app)
            checkpoint("jumped-\(letter)")
            remote.press(.select)
            assertFocus(app.buttons["Play"], in: app, "Open \(title)")
            remote.press(.menu)
            assertFocus(film, in: app, "Return to \(title)")
            remote.press(.menu)
            assertFocus(button("Catalog", in: app), in: app, "Return to Libraries")
        }
    }

    func testCollectionsReturnToTheLibraryControl() throws {
        let app = try launch("plex")
        try openLibrary("Movies", showing: "Amber Coast", in: app)
        let collections = app.buttons["Collections"]
        try select(collections, in: app)
        let collection = button("Movie Night", in: app)
        assertFocus(collection, in: app, "Enter the collection list")
        remote.press(.select)
        assertFocus(button("Copper Lantern", in: app), in: app, "The collection's oldest film is first")
        XCTAssertTrue(button("Amber Coast", in: app).exists)
        XCTAssertFalse(button("Fen Light", in: app).exists, "only the collection's films")
        checkpoint("collection")
        remote.press(.menu)
        assertFocus(collection, in: app, "Back to the list")
        remote.press(.menu)
        assertFocus(collections, in: app, "Back to the library control")
    }

    func testSortsAndFiltersAFullLibrary() throws {
        let app = try launch("emby")
        try openLibrary("Movies", showing: "Amber Coast", in: app)
        let sort = app.descendants(matching: .any)["library.sort"].firstMatch
        try focus(button("Amber Coast", in: app), in: app)
        remote.press(.up)
        assertMenuFocus(sort, in: app, "Up to Sort")
        remote.press(.select)
        XCTAssertTrue(labelled("Title Z–A", in: app).waitForExistence(timeout: 5))
        remote.press(.down)
        assertMenuFocus(labelled("Title Z–A", in: app), in: app, "Descending title order")
        remote.press(.select)
        XCTAssertTrue(app.buttons["Jump through library"].waitForNonExistence(timeout: 10))
        assertMenuFocus(sort, in: app, "Changing the order keeps Sort focused")
        remote.press(.down)
        assertFocus(button("Fen Light", in: app), in: app, "F is now first")
        checkpoint("sorted")

        remote.press(.up)
        remote.press(.right)
        let filter = app.descendants(matching: .any)["library.filter"].firstMatch
        assertMenuFocus(filter, in: app, "Right to Filter")
        remote.press(.select)
        XCTAssertTrue(labelled("Unwatched", in: app).waitForExistence(timeout: 5))
        remote.press(.down)
        assertMenuFocus(labelled("Unwatched", in: app), in: app, "Down to Unwatched")
        remote.press(.select)
        let clear = app.buttons["Clear Unwatched filter"]
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        XCTAssertTrue(button("Echo Valley", in: app).waitForNonExistence(timeout: 10), "the watched film is gone")
        assertMenuFocus(filter, in: app, "Return to Filter")
        remote.press(.right)
        assertFocus(clear, in: app, "Clear the active filter")
        checkpoint("filtered")
        remote.press(.select)
        XCTAssertTrue(clear.waitForNonExistence(timeout: 5))
        assertMenuFocus(filter, in: app, "Clearing returns to Filter")
        XCTAssertTrue(button("Echo Valley", in: app).waitForExistence(timeout: 10))
    }

    /// Atlas Station starts with two episodes watched and the third in progress.
    func testStepsThroughEpisodesAndBackToTheOriginalRow() throws {
        let app = try launch("jellyfin")
        try openLibrary("TV Shows", showing: "Atlas Station", in: app)
        try select(button("Atlas Station", in: app), in: app)
        let season = button("Season 1", in: app)
        try focus(season, in: app)
        checkpoint("show")
        remote.press(.select)
        let third = button("S1E3", in: app)
        try focus(third, in: app)
        XCTAssertFalse(app.buttons["Download"].exists, "Apple TV streams only")
        remote.press(.select)
        assertFocus(app.buttons["Resume"], in: app, "Episode opens on Resume")
        XCTAssertFalse(app.buttons["Download"].exists)
        remote.press(.right)
        assertFocus(app.buttons["Mark Watched"], in: app, "Episode watch state")
        remote.press(.right)
        assertFocus(app.buttons["detail.episode.previous"], in: app, "Previous episode")
        remote.press(.right)
        let next = app.buttons["detail.episode.next"]
        assertFocus(next, in: app, "Next episode")
        checkpoint("episode")
        remote.press(.select)
        XCTAssertTrue(app.staticTexts["Synthetic fixture S01E04."].waitForExistence(timeout: 10))
        assertFocus(app.buttons["Play"], in: app, "Play the chosen episode")
        remote.press(.menu)
        assertFocus(third, in: app, "Return to the original row after stepping")
        remote.press(.menu)
        assertFocus(season, in: app, "Return to the season")
    }

    /// Show and season pages refresh when they reappear. Back must still land where the viewer left.
    func testBackFromAnEpisodeReturnsToItsRowAndSeason() throws {
        let app = try launch("jellyfin")
        try openLibrary("TV Shows", showing: "Atlas Station", in: app)
        try select(button("Atlas Station", in: app), in: app)
        let season = button("Season 2", in: app)
        try select(season, in: app)
        let episode = button("S2E3", in: app)
        try select(episode, in: app)
        assertFocus(app.buttons["Play"], in: app, "Episode opens on Play")
        remote.press(.menu)
        assertFocus(episode, in: app, "Back to the episode's row")
        remote.press(.menu)
        assertFocus(season, in: app, "Back to the season")
    }

    /// The list keeps its rows while it refreshes, so a row's own Mark Watched must not outlive a later change.
    func testRowMenuFollowsAWatchedChangeMadeOnTheEpisodePage() throws {
        let app = try launch("jellyfin")
        try openLibrary("TV Shows", showing: "Tidewater", in: app)
        try select(button("Tidewater", in: app), in: app)
        try select(button("Season 1", in: app), in: app)
        let episode = button("S1E1", in: app)
        try focus(episode, in: app)
        let watch = labelled("Mark Watched", in: app), unwatch = labelled("Mark Unwatched", in: app)
        remote.press(.select, forDuration: 1.2)
        assertMenuFocus(watch, in: app, "Hold Select for the row's menu")
        remote.press(.select)
        XCTAssertTrue(watch.waitForNonExistence(timeout: 5), "choosing an action closes the menu")
        assertFocus(episode, in: app, "Back on the row")

        remote.press(.select)
        assertFocus(app.buttons["Play"], in: app, "Open the episode")
        try select(app.buttons["Mark Unwatched"], in: app)
        assertFocus(app.buttons["Mark Watched"], in: app, "Mark it unwatched on its page")
        remote.press(.menu)
        assertFocus(episode, in: app, "Back to the row")
        remote.press(.select, forDuration: 1.2)
        XCTAssertTrue(watch.waitForExistence(timeout: 5), "the row's menu offers Mark Watched again")
        XCTAssertFalse(unwatch.exists)
        checkpoint("row-menu-after-change")
        remote.press(.menu)
        assertFocus(episode, in: app, "Closing the menu keeps the row")
    }

    // MARK: Search and Settings

    /// From a result's detail page, selecting the Search tab once moved focus to Play instead of
    /// going back to the results.
    func testSearchTabReturnsFromAResult() throws {
        let app = try launch("emby")
        // Focus can leave the tab for the keyboard as soon as Search opens.
        remote.press(.right)
        remote.press(.right)
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        remote.press(.down)
        app.typeText("basalt")
        let result = button("Basalt Ridge", in: app)
        XCTAssertTrue(result.waitForExistence(timeout: 15), "a typed search finds the film")
        checkpoint("search")
        for _ in 0..<5 where !result.hasFocus {
            remote.press(.down)
            usleep(600_000)
        }
        assertFocus(result, in: app, "Down to the result")
        remote.press(.select)
        let play = app.buttons["Play"]
        assertFocus(play, in: app, "Open the result")
        for _ in 0..<6 where !tab("Search", in: app).hasFocus {
            remote.press(.up)
            usleep(600_000)
        }
        assertFocus(tab("Search", in: app), in: app, "Up to the Search tab")
        remote.press(.select)
        XCTAssertTrue(play.waitForNonExistence(timeout: 10), "Search leaves the detail page")
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue(result.exists, "the query and its results are still there")
    }

    func testSettingsPickersAndLibraryChoiceReturnFocus() throws {
        let app = try launch("jellyfin")
        try openTab("Settings", in: app)
        let choose = button("Choose Libraries", in: app)
        // Backend, switch server, then libraries. Let focus settle between steps.
        for _ in 0..<6 where !menuHasFocus(choose, in: app) {
            remote.press(.down)
            usleep(500_000)
        }
        assertMenuFocus(choose, in: app, "Choose Libraries")
        remote.press(.down)
        let local = app.descendants(matching: .any)["settings.quality.local"].firstMatch
        assertMenuFocus(local, in: app, "Local quality")
        XCTAssertEqual(local.label, "Home / Local Quality")
        let original = try XCTUnwrap(local.value as? String)
        XCTAssertFalse(original.isEmpty, "the focused menu announces the current quality")
        checkpoint("settings")
        remote.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "20 Mbps")).firstMatch.waitForExistence(timeout: 5))
        checkpoint("quality-picker")
        remote.press(.menu)
        assertMenuFocus(local, in: app, "Return to the picker")
        XCTAssertEqual(local.value as? String, original, "Back changes nothing")
        remote.press(.down)
        let internet = app.descendants(matching: .any)["settings.quality.remote"].firstMatch
        assertMenuFocus(internet, in: app, "Internet quality")
        XCTAssertEqual(internet.label, "Internet / Remote Quality")
        remote.press(.up)
        remote.press(.up)
        assertMenuFocus(choose, in: app, "Back up to Choose Libraries")

        remote.press(.select)
        let movies = app.switches.matching(NSPredicate(format: "label BEGINSWITH %@", "Movies")).firstMatch
        XCTAssertTrue(movies.waitForExistence(timeout: 10))
        checkpoint("choose-libraries")
        for _ in 0..<8 where !tab("Settings", in: app).hasFocus { remote.press(.up) }
        assertFocus(tab("Settings", in: app), in: app, "Up to Settings")
        remote.press(.select)
        XCTAssertTrue(movies.waitForNonExistence(timeout: 5), "selecting Settings again leaves Choose Libraries")
        XCTAssertTrue(choose.waitForExistence(timeout: 5))
    }

    // MARK: Music

    func track(_ number: Int, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", song(number))).firstMatch
    }

    func song(_ number: Int) -> String { String(format: "Blue Hour Track %02d", number) }

    private func openMusic() throws -> (app: XCUIApplication, album: XCUIElement) {
        try openMusic(in: launch("jellyfin"))
    }

    private func openMusic(in app: XCUIApplication) throws -> (app: XCUIApplication, album: XCUIElement) {
        try openTab("Music", in: app)
        let album = button("Blue Hour, ", in: app)  // Not one of its songs.
        XCTAssertTrue(album.waitForExistence(timeout: 20))
        try focus(album, in: app)
        return (app, album)
    }

    /// Starts the album's first song and goes back to Music's home, above the mini player.
    private func playBlueHour() throws -> (app: XCUIApplication, album: XCUIElement) {
        try playBlueHour(in: launch("jellyfin"))
    }

    func playBlueHour(in app: XCUIApplication) throws -> (app: XCUIApplication, album: XCUIElement) {
        let (app, album) = try openMusic(in: app)
        remote.press(.select)
        let first = track(1, in: app)
        try focus(first, in: app)
        remote.press(.select)
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 15))
        assertFocus(first, in: app, "Starting a track keeps its row focused")
        checkpoint("album-playing")
        // tvOS spends Back on its song-change banner while that is up.
        for _ in 0..<4 where !album.exists {
            remote.press(.menu)
            _ = album.waitForExistence(timeout: 2)
        }
        assertFocus(album, in: app, "Back to the album card")
        return (app, album)
    }

    func nowPlaying(in app: XCUIApplication) -> XCUIElement { app.buttons["Open Now Playing"] }

    /// Older songs leave the queue list as it scrolls, so rows keep their queue position as ID.
    private func queued(_ position: Int, in app: XCUIApplication) -> XCUIElement {
        app.buttons["nowPlaying.track.\(position)"]
    }

    private func openQueue() throws -> XCUIApplication {
        let (app, _) = try playBlueHour()
        try focus(nowPlaying(in: app), in: app)
        try select(button("Queue, ", in: app), in: app)
        assertFocus(queued(0, in: app), in: app, "Current song in the queue")
        return app
    }

    private func assertQueueAction(_ name: String, in app: XCUIApplication,
                                   file: StaticString = #filePath, line: UInt = #line) {
        let action = labelled(name, in: app)
        XCTAssertTrue(action.waitForExistence(timeout: 5), file: file, line: line)
        assertMenuFocus(action, in: app, name, file: file, line: line)
    }

    func testMusicViewAllReturnsToTheSameCard() throws {
        let (app, _) = try openMusic()
        let all = app.buttons["View all Recently Added"].firstMatch
        try focus(all, in: app)
        remote.press(.select)
        XCTAssertTrue(all.waitForNonExistence(timeout: 10))
        let album = button("Blue Hour, ", in: app)
        try focus(album, in: app)
        checkpoint("album-grid")
        remote.press(.select)
        XCTAssertTrue(track(1, in: app).waitForExistence(timeout: 10))
        remote.press(.menu)
        assertFocus(album, in: app, "Back to the album grid")
        remote.press(.menu)
        assertFocus(all, in: app, "Back to the album rail")
    }

    func testMiniPlayerAndNowPlayingControls() throws {
        let (app, _) = try playBlueHour()
        let now = nowPlaying(in: app)
        try focus(now, in: app)
        checkpoint("mini-player")
        remote.press(.right)
        assertFocus(app.buttons["Previous track"], in: app, "Previous")
        remote.press(.right)
        assertFocus(label: "Pause", in: app, "Pause")
        remote.press(.select)
        assertFocus(label: "Play", in: app, "Play after pausing")
        remote.press(.playPause)
        assertFocus(label: "Pause", in: app, "Resume with Play/Pause")
        remote.press(.right)
        assertFocus(app.buttons["Next track"], in: app, "Next")
        remote.press(.select)
        let next = expectation(for: NSPredicate(format: "value BEGINSWITH %@", song(2)), evaluatedWith: now)
        XCTAssertEqual(XCTWaiter().wait(for: [next], timeout: 10), .completed)
        for _ in 0..<3 { remote.press(.left) }
        assertFocus(now, in: app, "Return to the song")
        remote.press(.select)
        let transport = app.buttons["nowPlaying.transport"]
        assertFocus(transport, in: app, "Now Playing opens on Pause")
        XCTAssertEqual(transport.label, "Pause")
        remote.press(.playPause)
        XCTAssertEqual(transport.label, "Play")
        remote.press(.playPause)
        XCTAssertEqual(transport.label, "Pause")
        checkpoint("now-playing")
        waitForPlaybackPastBanner(in: app)
        remote.press(.down)
        let close = app.buttons["Close Now Playing"]
        assertFocus(close, in: app, "Down to Close")
        remote.press(.right)
        assertFocus(app.buttons["Stop Music"], in: app, "Right to Stop Music")
        remote.press(.left)
        assertFocus(close, in: app, "Left to Close")
        remote.press(.select)
        assertFocus(now, in: app, "Back to the mini player")
        for _ in 0..<4 { remote.press(.right) }
        assertFocus(button("Queue, ", in: app), in: app, "Through the transport controls to Queue")
        remote.press(.right)
        let more = app.descendants(matching: .any)["More music controls"].firstMatch
        assertMenuFocus(more, in: app, "Right to More")
        remote.press(.select)
        XCTAssertTrue(labelled("Turn Shuffle On", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(labelled("Repeat All Tracks", in: app).exists)
        checkpoint("more-controls")
        remote.press(.menu)
        assertMenuFocus(more, in: app, "Cancel More")
        remote.press(.right)
        assertFocus(app.buttons["music.stop"], in: app, "Right to Stop")
        remote.press(.select)
        XCTAssertTrue(now.waitForNonExistence(timeout: 5))
        assertFocus(tab("Music", in: app), in: app, "An album's song has no rail card to return to")
    }

    func testSeeksWhilePausedAndCyclesModesThenStops() throws {
        let (app, _) = try playBlueHour()
        try select(nowPlaying(in: app), in: app)
        let transport = app.buttons["nowPlaying.transport"]
        assertFocus(transport, in: app, "Start on Pause")
        remote.press(.playPause)
        XCTAssertEqual(transport.label, "Play")
        let elapsed = app.staticTexts["nowPlaying.elapsed"]
        func seconds() throws -> Int {
            let parts = elapsed.label.split(separator: ":").compactMap { Int($0) }
            return try XCTUnwrap(parts.count == 2 ? parts[0] * 60 + parts[1] : nil, elapsed.label)
        }
        remote.press(.right)
        assertFocus(app.buttons["nowPlaying.nextTrack"], in: app, "Next track")
        remote.press(.up)
        assertFocus(app.buttons["Skip forward 10 seconds"], in: app, "Up to seek")
        let start = try seconds()
        remote.press(.select)
        remote.press(.select)
        XCTAssertEqual(try seconds(), start + 20)
        checkpoint("music-seek")
        remote.press(.left)
        assertFocus(app.buttons["Skip back 10 seconds"], in: app, "Seek backward")
        remote.press(.select)
        XCTAssertEqual(try seconds(), start + 10)
        XCTAssertEqual(transport.label, "Play", "seeking does not start playback")
        remote.press(.down)
        assertFocus(label: "Shuffle", in: app, "Down to Shuffle")
        let shuffle = app.buttons.matching(NSPredicate(format: "label == 'Shuffle' AND value IN {'On', 'Off'}")).firstMatch
        remote.press(.select)
        XCTAssertEqual(shuffle.value as? String, "On")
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
        }
        checkpoint("music-modes")
        try select(app.buttons["Stop Music"], in: app)
        XCTAssertTrue(transport.waitForNonExistence(timeout: 5))
        XCTAssertFalse(nowPlaying(in: app).exists)
        assertFocus(tab("Music", in: app), in: app, "Stopping leaves focus on screen")
    }

    /// The app reports music to Plex only, so other servers never list a song it played. Marks songs
    /// played on the server instead, the last one most recently, and undoes it after the test.
    private func markPlayedOnJellyfin(_ songs: [String]) throws {
        let arguments = try fixtureServerApp("jellyfin").launchArguments
        func value(_ flag: String) throws -> String { arguments[try XCTUnwrap(arguments.firstIndex(of: flag)) + 1] }
        let user = try value("--fixture-server-url") + "/Users/" + value("--fixture-server-user")
        let headers = ["Authorization": "MediaBrowser Token=\"\(try value("--fixture-server-token"))\""]
        struct Page: Decodable {
            struct Item: Decodable { let Id: String, Name: String }
            let Items: [Item]
        }
        let list = try XCTUnwrap(URL(string: user + "/Items?Recursive=true&IncludeItemTypes=Audio"))
        let items = try JSONDecoder().decode(Page.self, from: Data(fetch(list, headers: headers).body.utf8)).Items
        for (index, song) in songs.enumerated() {
            let id = try XCTUnwrap(items.first { $0.Name == song }?.Id, song)
            let played = user + "/PlayedItems/" + id
            let mark = try XCTUnwrap(URL(string: played + "?datePlayed=2026-01-0\(index + 1)T00:00:00Z"))
            XCTAssertEqual(fetch(mark, method: "POST", headers: headers).status, 200, song)
            let undo = try XCTUnwrap(URL(string: played))
            addTeardownBlock { @MainActor in _ = self.fetch(undo, method: "DELETE", headers: headers) }
        }
    }

    func testStopsFromNowPlayingAndStartsAnotherRecentSong() throws {
        try markPlayedOnJellyfin([song(1), song(2)])
        let app = try launch("jellyfin")
        try openTab("Music", in: app)
        let latest = button(song(2), in: app), earlier = button(song(1), in: app)
        // The third row is built only once the page scrolls near it.
        for _ in 0..<6 where !latest.exists {
            remote.press(.down)
            _ = latest.waitForExistence(timeout: 1)
        }
        try focus(latest, in: app)
        checkpoint("recently-played")
        remote.press(.select)
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 15))
        assertFocus(latest, in: app, "Starting a song keeps its card focused")
        let now = nowPlaying(in: app)
        try select(now, in: app)
        let transport = app.buttons["nowPlaying.transport"]
        assertFocus(transport, in: app, "Now Playing opens on Pause")
        try select(app.buttons["Stop Music"], in: app)
        XCTAssertTrue(transport.waitForNonExistence(timeout: 5))
        assertFocus(latest, in: app, "Return from the closed player to the song")
        XCTAssertFalse(now.exists)
        remote.press(.right)
        assertFocus(earlier, in: app, "Move to another song")
        remote.press(.select)
        XCTAssertTrue(now.waitForExistence(timeout: 15))
        assertFocus(earlier, in: app, "Starting another song stays on the rail")
        XCTAssertFalse(transport.exists)
        XCTAssertTrue((now.value as? String)?.hasPrefix(song(1)) == true)
    }

    func testQueueMovesRemovesAndPlaysSongs() throws {
        let app = try openQueue()
        checkpoint("queue")
        remote.press(.down)
        remote.press(.down)
        let second = queued(1, in: app), third = queued(2, in: app)
        assertFocus(third, in: app, "Third song")
        remote.press(.select, forDuration: 1.2)
        assertQueueAction("Move Up", in: app)
        checkpoint("queue-actions")
        remote.press(.select)
        assertFocus(second, in: app, "Follow the song up")
        XCTAssertTrue(second.label.contains(song(3)), second.label)
        remote.press(.select, forDuration: 1.2)
        assertQueueAction("Move Down", in: app)
        remote.press(.select)
        assertFocus(third, in: app, "Follow the song down")
        XCTAssertTrue(third.label.contains(song(3)), third.label)
        remote.press(.select, forDuration: 1.2)
        assertQueueAction("Move Up", in: app)
        remote.press(.down)
        assertQueueAction("Move Down", in: app)
        remote.press(.down)
        assertQueueAction("Remove from Queue", in: app)
        remote.press(.select)
        assertFocus(third, in: app, "Focus the song that took its place")
        XCTAssertTrue(third.label.contains(song(4)), third.label)
        remote.press(.select)
        XCTAssertTrue(app.staticTexts[song(4)].waitForExistence(timeout: 10), "Select plays the focused song")
    }

    func testClearsUpcomingAfterChoosingAnOffscreenSong() throws {
        let app = try openQueue()
        for _ in 0..<8 { remote.press(.down) }
        let ninth = queued(8, in: app)
        assertFocus(ninth, in: app, "Scroll beyond the first page of songs")
        remote.press(.select)
        XCTAssertTrue(app.staticTexts[song(9)].waitForExistence(timeout: 10))
        XCTAssertTrue(queued(7, in: app).waitForNonExistence(timeout: 6))
        assertFocus(ninth, in: app, "The selected song stays focused as the queue scrolls")
        remote.press(.up)
        let clear = app.buttons["nowPlaying.clearUpcoming"]
        assertFocus(clear, in: app, "Up to Clear Queue")
        XCTAssertEqual(clear.label, "Clear Queue")
        remote.press(.select)
        XCTAssertTrue(clear.waitForNonExistence(timeout: 5))
        let remaining = queued(0, in: app)
        assertFocus(remaining, in: app, "Focus the one remaining song")
        XCTAssertTrue(remaining.label.contains(song(9)), remaining.label)
        XCTAssertEqual(app.buttons["nowPlaying.transport"].label, "Pause")
        checkpoint("queue-cleared")
    }

    func testRemovingTheLastPlayingSongKeepsEarlierSongsReachable() throws {
        let app = try openQueue()
        for _ in 0..<24 { remote.press(.down) }
        let last = queued(24, in: app)
        assertFocus(last, in: app, "Last song")
        remote.press(.select)
        XCTAssertTrue(app.staticTexts[song(25)].waitForExistence(timeout: 10))
        waitForPlaybackPastBanner(in: app)
        assertFocus(last, in: app, "The playing row after earlier songs scroll away")
        remote.press(.select, forDuration: 1.2)
        assertQueueAction("Remove from Queue", in: app)
        remote.press(.select)
        let first = queued(0, in: app)
        assertFocus(first, in: app, "First retained song when there is no successor")
        XCTAssertTrue(app.staticTexts["Nothing Playing"].exists)
        XCTAssertFalse(app.buttons["nowPlaying.transport"].exists)
        checkpoint("queue-retained")
        remote.press(.menu)
        assertFocus(app.buttons["Queue, 24 tracks"], in: app, "Back to the retained queue shortcut")
        remote.press(.select)
        assertFocus(first, in: app, "Reopen the retained queue")
        remote.press(.select)
        let transport = app.buttons["nowPlaying.transport"]
        XCTAssertTrue(transport.waitForExistence(timeout: 10))
        XCTAssertEqual(transport.label, "Pause")
        XCTAssertTrue(app.staticTexts[song(1)].exists)
    }

    /// tvOS consumes Back while its system song-change notification is up.
    private func waitForPlaybackPastBanner(in app: XCUIApplication) {
        let advancing = expectation(for: NSPredicate(format: "label MATCHES %@", "0:(1[4-9]|[2-5][0-9])"),
                                    evaluatedWith: app.staticTexts["nowPlaying.elapsed"])
        XCTAssertEqual(XCTWaiter().wait(for: [advancing], timeout: 25), .completed)
    }

    func testPlayPauseControlsOnlyTheFilmUntilItCloses() throws {
        let (app, _) = try playBlueHour()
        try openTab("Home", in: app)
        let film = button("Drift Harbor", in: app)
        XCTAssertTrue(film.waitForExistence(timeout: 10))
        remote.press(.down)
        try select(film, in: app)
        let resume = app.buttons["Resume"]
        assertFocus(resume, in: app, "Open the film")
        XCTAssertTrue(app.buttons["Pause"].exists, "music plays until the film starts")
        remote.press(.select)
        let timeline = app.buttons["tv.player.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 45))
        // This server is on the home network, so the film opens at Original and the app asks
        // before Jellyfin converts its MPEG-2 video (#691).
        let allow = app.buttons["playback.allowVideoTranscoding"]
        assertFocus(allow, in: app, "Offer to convert the video")
        remote.press(.select)
        XCTAssertTrue(allow.waitForNonExistence(timeout: 10))
        remote.press(.playPause)
        // A paused film keeps its controls past the five-second auto-hide.
        XCTAssertFalse(timeline.waitForNonExistence(timeout: 7))
        remote.press(.playPause)
        XCTAssertTrue(timeline.waitForNonExistence(timeout: 20))
        remote.press(.menu)
        assertFocus(resume, in: app, "Return to the film")
        let now = nowPlaying(in: app)
        XCTAssertTrue(now.waitForExistence(timeout: 10))
        XCTAssertTrue((now.value as? String)?.hasPrefix(song(1)) == true)
        XCTAssertFalse(app.buttons["Pause"].exists, "closing the film leaves music paused")
        checkpoint("music-after-film")
        remote.press(.playPause)
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 10))
    }
}
