import XCTest

/// Browse, search, playback and music journeys against the local servers from
/// `scripts/fixture-servers.py`, through the app's normal session, networking and player code.
/// Run with `scripts/fixture-simulator-check.py`, which supplies the launch arguments and rewinds
/// the watch state first. Without them every test skips.
///
/// Tests share one server state, so each one that plays something uses its own title.
final class LabstreamMobileLiveFixtureServerUITests: XCTestCase {
    @MainActor
    private func launch(_ backend: String) throws -> XCUIApplication {
        let key = "LABSTREAM_FIXTURE_ARGS_\(backend.uppercased())"
        guard let arguments = ProcessInfo.processInfo.environment[key], !arguments.isEmpty else {
            throw XCTSkip("Run scripts/fixture-simulator-check.py to test against the fixture servers.")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
        app.launchArguments = arguments.split(separator: " ").map(String.init)
        app.launch()
        XCTAssertTrue(tab("Home", in: app).waitForExistence(timeout: 30), "\(backend) reaches the browse UI")
        return app
    }

    /// iPhone shows tabs in a tab bar, iPad as plain buttons or sidebar cells.
    @MainActor
    private func tab(_ name: String, in app: XCUIApplication) -> XCUIElement {
        let kinds = [XCUIElement.ElementType.button.rawValue, XCUIElement.ElementType.cell.rawValue]
        return app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ AND elementType IN %@", name, kinds)).firstMatch
    }

    /// The Command-F shortcut is a zero-size button with the same label as the Search tab.
    @MainActor
    private func openSearch(in app: XCUIApplication, typing query: String) throws -> XCUIElement {
        let targets = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Search"))
        try XCTUnwrap(targets.allElementsBoundByIndex.first { $0.isHittable }, "Search is reachable from Home").tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText(query)
        return field
    }

    @MainActor
    private func openLibrary(_ name: String, showing title: String, in app: XCUIApplication) {
        tab("Libraries", in: app).tap()
        // Shown only the first time a simulator opens Libraries.
        libraryChooserConfirm(app, timeout: 2)?.tap()
        let library = titleButton(app, name)
        XCTAssertTrue(library.waitForExistence(timeout: 15), "\(name) library")
        library.tap()
        XCTAssertTrue(titleButton(app, title).waitForExistence(timeout: 20), "\(name) lists \(title)")
    }

    @MainActor
    private func scroll(to element: XCUIElement, in app: XCUIApplication) {
        // A card that is only partly on screen can be hittable and still ignore a tap at its center.
        func inView() -> Bool {
            guard element.exists else { return false }
            // Asking whether an off-screen element is hittable fails the test.
            let scene = app.sceneFrame, frame = element.frame
            return frame.minY >= scene.minY && frame.maxY < scene.maxY - 100 && element.isHittable
        }
        for _ in 0..<8 where !inView() { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(inView(), "\(element) is reachable by scrolling")
    }

    /// The controls hide by themselves, and a tap toggles them, so a tap can land as they go.
    @MainActor
    private func revealClose(in app: XCUIApplication) -> XCUIElement {
        let close = app.buttons["Close"].firstMatch
        for _ in 0..<4 where !(close.exists && close.isHittable) {
            // Above the centered transport controls. `windows.firstMatch` can be zero-size on iPad.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
            _ = close.waitForExistence(timeout: 2)
        }
        XCTAssertTrue(close.exists && close.isHittable, "player controls return")
        return close
    }

    // MARK: Home, detail and playback

    @MainActor
    func testPlexPlaysAndCloses() throws { try playAndClose("plex") }

    @MainActor
    func testJellyfinPlaysAndCloses() throws { try playAndClose("jellyfin") }

    @MainActor
    func testEmbyPlaysAndCloses() throws { try playAndClose("emby") }

    @MainActor
    private func playAndClose(_ backend: String) throws {
        let app = try launch(backend)
        defer { app.terminate() }
        let film = titleButton(app, "Amber Coast")
        XCTAssertTrue(film.waitForExistence(timeout: 30), "\(backend) Home shows the film")
        checkpoint("\(backend)-home")
        film.tap()
        let play = app.buttons.matching(NSPredicate(format: "label IN %@", ["Play", "Resume"])).firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 20), "\(backend) detail")
        play.tap()

        let timeline = app.descendants(matching: .any)["playback.timeline"].firstMatch
        XCTAssertTrue(timeline.waitForExistence(timeout: 45), "\(backend) player controls")
        let start = timeline.value as? String
        let advanced = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value != %@", start ?? ""), object: timeline)
        XCTAssertEqual(XCTWaiter.wait(for: [advanced], timeout: 30), .completed, "\(backend) playback position moves")
        checkpoint("\(backend)-playback")

        let close = revealClose(in: app)
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10), "\(backend) player closes")
        XCTAssertTrue(play.waitForExistence(timeout: 10), "\(backend) returns to the film")
        guard backend != "plex" else { return } // An offline Plex server suggests nothing similar.
        scroll(to: app.staticTexts["More Like This"], in: app)
        checkpoint("\(backend)-similar")
    }

    // MARK: Libraries

    /// The catalog is 1,500 films, so the jump crosses many pages.
    @MainActor
    func testAlphabetJumpCrossesALargeLibraryOnEachBackend() throws {
        for backend in ["plex", "jellyfin", "emby"] {
            let app = try launch(backend)
            openLibrary("Catalog", showing: "Arbor", in: app)
            XCTAssertEqual(app.buttons["Collections"].exists, backend == "plex", "only Plex offers Collections")
            let jump = app.buttons["Jump to Z"]
            XCTAssertTrue(jump.waitForExistence(timeout: 30) && jump.isHittable, "\(backend) alphabet")
            checkpoint("\(backend)-catalog")
            jump.tap()
            let last = titleButton(app, "Zephyr")
            XCTAssertTrue(last.waitForExistence(timeout: 10) && last.isHittable, "\(backend) jumps to the last letter")
            app.terminate()
        }
    }

    @MainActor
    func testSortAndFilterRebuildTheGridAndAlphabet() throws {
        let app = try launch("jellyfin")
        openLibrary("Movies", showing: "Amber Coast", in: app)
        let amber = titleButton(app, "Amber Coast")
        let jump = app.buttons["Jump to F"]
        XCTAssertTrue(jump.waitForExistence(timeout: 10))
        app.buttons["Filter"].tap()
        app.buttons["In Progress"].tap()
        let clear = app.buttons["Clear In Progress filter"]
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        XCTAssertTrue(titleButton(app, "Drift Harbor").waitForExistence(timeout: 10))
        let fen = titleButton(app, "Fen Light")
        XCTAssertTrue(fen.waitForNonExistence(timeout: 5), "only started films remain")
        XCTAssertTrue(jump.waitForNonExistence(timeout: 5), "a filtered grid has no alphabet")
        checkpoint("library-filtered")
        clear.tap()
        XCTAssertTrue(jump.waitForExistence(timeout: 10))

        app.buttons["Title A–Z"].tap()
        app.buttons["Title Z–A"].tap()
        XCTAssertTrue(jump.waitForNonExistence(timeout: 5), "a descending grid has no alphabet")
        XCTAssertTrue(fen.waitForExistence(timeout: 10))
        let reordered = expectation(for: NSPredicate { _, _ in
            !amber.exists || (fen.frame.minY, fen.frame.minX) < (amber.frame.minY, amber.frame.minX)
        }, evaluatedWith: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [reordered], timeout: 10), .completed, "F comes before A")
    }

    @MainActor
    func testPlexCollectionOpensItsFilms() throws {
        let app = try launch("plex")
        openLibrary("Movies", showing: "Amber Coast", in: app)
        app.buttons["Collections"].tap()
        let collection = titleButton(app, "Movie Night")
        XCTAssertTrue(collection.waitForExistence(timeout: 10))
        collection.tap()
        let film = titleButton(app, "Copper Lantern")
        XCTAssertTrue(film.waitForExistence(timeout: 10))
        XCTAssertFalse(titleButton(app, "Fen Light").exists, "only the collection's films")
        checkpoint("collection")
        film.tap()
        XCTAssertTrue(titleButton(app, "Play").waitForExistence(timeout: 10))
    }

    /// Atlas Station starts with two episodes watched and the third four minutes into ten.
    @MainActor
    func testShowOpensSeasonAndResumesEpisode() throws {
        let app = try launch("emby")
        openLibrary("TV Shows", showing: "Atlas Station", in: app)
        titleButton(app, "Atlas Station").tap()
        let season = titleButton(app, "Season 1")
        XCTAssertTrue(season.waitForExistence(timeout: 10))
        XCTAssertTrue(titleButton(app, "Resume").waitForExistence(timeout: 10), "the show offers its started episode")
        checkpoint("show")
        assertShowContentFits(in: app, lastSeason: "Season 2")

        func episode(_ code: String) -> XCUIElement {
            app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
                                                 "container.episode.title.", code)).firstMatch
        }
        let started = episode("S01E03")
        let scene = app.sceneFrame
        if scene.height > scene.width, scene.width >= 700 {
            // A wide landscape scene lists episodes beside the posters. Pick another season, then
            // return to Season 1 and collapse into the pushed page.
            XCUIDevice.shared.orientation = .landscapeLeft
            defer { XCUIDevice.shared.orientation = .portrait }
            try waitForWindow(app, landscape: true, context: "show and episodes")
            XCTAssertTrue(started.waitForExistence(timeout: 10))
            XCTAssertGreaterThan(started.frame.minX, season.frame.maxX)
            assertShowContentFits(in: app, lastSeason: "Season 2")
            titleButton(app, "Season 2").tap()
            XCTAssertTrue(episode("S02E03").waitForExistence(timeout: 10))
            XCTAssertFalse(started.exists)
            checkpoint("show-split")
            season.tap()
            XCTAssertTrue(started.waitForExistence(timeout: 10))
        } else {
            season.tap()
        }
        XCTAssertTrue(started.waitForExistence(timeout: 10))
        XCTAssertTrue(season.waitForNonExistence(timeout: 5), "the single-column season page replaces the grid")
        checkpoint("season")
        started.tap()
        XCTAssertTrue(app.staticTexts["Synthetic fixture S01E03."].waitForExistence(timeout: 10))
        let resume = titleButton(app, "Resume")
        XCTAssertTrue(resume.waitForExistence(timeout: 10))
        resume.tap()
        let pause = app.buttons["Pause"].firstMatch
        XCTAssertTrue(pause.waitForExistence(timeout: 30))
        pause.tap()
        XCTAssertTrue(app.buttons["Play"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(try app.playbackRemainingSeconds(), 360, accuracy: 20, "Resume seeks into the episode")
        checkpoint("resumed-episode")
        let close = revealClose(in: app)
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10))
        XCTAssertTrue(resume.waitForExistence(timeout: 10) && resume.isHittable, "back on the same episode")
    }

    // MARK: Search

    @MainActor
    func testSearchReplacesAndClearsTypedResults() throws {
        let app = try launch("emby")
        XCTAssertTrue(app.staticTexts["Continue Watching"].waitForExistence(timeout: 15))
        let field = try openSearch(in: app, typing: "Drift")
        let movies = app.buttons["View all Movies"].firstMatch
        XCTAssertTrue(movies.waitForExistence(timeout: 10))
        let clear = field.buttons["Clear text"].firstMatch
        XCTAssertTrue(clear.waitForExistence(timeout: 5) && clear.isHittable)
        clear.tap()
        // iPad can dismiss the keyboard when the last character disappears.
        XCTAssertTrue(app.staticTexts["Search your libraries"].waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Atlas")
        let shows = app.buttons["View all Shows"].firstMatch
        XCTAssertTrue(shows.waitForExistence(timeout: 10))
        XCTAssertFalse(movies.exists, "the first query must not survive the edit")
        checkpoint("search-edited")
        clear.tap()
        XCTAssertTrue(app.staticTexts["Search your libraries"].waitForExistence(timeout: 5))
        XCTAssertFalse(shows.exists)
    }

    @MainActor
    func testSearchViewAllStaysInTheShowsLibrary() throws {
        let app = try launch("jellyfin")
        _ = try openSearch(in: app, typing: "Atlas")
        let all = app.buttons["View all Shows"].firstMatch
        XCTAssertTrue(all.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["View all Movies"].exists)
        checkpoint("search-shows")
        all.tap()
        let show = titleButton(app, "Atlas Station")
        XCTAssertTrue(show.waitForExistence(timeout: 10))
        XCTAssertFalse(titleButton(app, "Tidewater").exists, "View All keeps the search query")
        show.tap()
        XCTAssertTrue(app.staticTexts["Seasons"].waitForExistence(timeout: 10))
    }

    // MARK: Music

    @MainActor
    private func miniPlayer(_ song: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@ AND value BEGINSWITH %@", "Open Now Playing", song)).firstMatch
    }

    /// Opens the album from Music's home and starts its first song.
    @MainActor
    private func playBlueHour(in app: XCUIApplication) {
        tab("Music", in: app).tap()
        let album = titleButton(app, "Blue Hour")
        XCTAssertTrue(album.waitForExistence(timeout: 20))
        checkpoint("music-home")
        album.tap()
        let song = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Blue Hour Track 01")).firstMatch
        XCTAssertTrue(song.waitForExistence(timeout: 10))
        song.tap()
        XCTAssertTrue(miniPlayer("Blue Hour Track 01", in: app).waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["Pause"].firstMatch.waitForExistence(timeout: 10))
    }

    @MainActor
    func testMusicAlbumControlsPlayback() throws {
        let app = try launch("jellyfin")
        playBlueHour(in: app)
        let pause = app.buttons["Pause"].firstMatch
        pause.tap()
        XCTAssertTrue(pause.waitForNonExistence(timeout: 5))
        checkpoint("music-album-paused")
        app.buttons["Next track"].firstMatch.tap()
        XCTAssertTrue(miniPlayer("Blue Hour Track 02", in: app).waitForExistence(timeout: 10))
        app.buttons["Stop music"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Open Now Playing"].firstMatch.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testMoviePlaybackPausesMusicUntilExplicitResume() throws {
        let app = try launch("jellyfin")
        playBlueHour(in: app)
        let now = miniPlayer("Blue Hour Track 01", in: app)
        let pause = app.buttons["Pause"].firstMatch

        tab("Home", in: app).tap()
        let film = titleButton(app, "Fen Light")  // Near the start of its rail, so already in view.
        XCTAssertTrue(film.waitForExistence(timeout: 15))
        scroll(to: film, in: app)
        film.tap()
        // The mini player's own button reads "Pause" while music plays.
        let start = app.buttons["Play"].firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        XCTAssertTrue(pause.exists, "music continues until the film starts")
        start.tap()
        let close = app.buttons["Close"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 30))
        XCTAssertTrue(pause.waitForExistence(timeout: 10))
        pause.tap()
        revealClose(in: app).tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10))

        XCTAssertTrue(now.waitForExistence(timeout: 10))
        XCTAssertFalse(pause.exists, "closing the film leaves music paused")
        checkpoint("music-after-video")
        now.tap()
        let play = app.buttons["Play"].firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 5) && play.isHittable)
        play.tap()
        XCTAssertTrue(pause.waitForExistence(timeout: 10))
    }

    @MainActor
    func testExpandedSongSearchKeepsTheSelectedTrackAndPlaysNext() throws {
        let app = try launch("emby")
        _ = try openSearch(in: app, typing: "Blue Hour Track")
        let expand = app.buttons["Show all 25 songs"].firstMatch
        XCTAssertTrue(expand.waitForExistence(timeout: 15))
        // A swipe from the center of a folded screen can type on the keyboard.
        if !expand.isHittable { titleButton(app, "Blue Hour Track 02").swipeUp() }
        expand.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        let last = titleButton(app, "Blue Hour Track 25")
        scroll(to: last, in: app)
        last.tap()
        // A tap beyond the first twenty songs used to substitute the first song.
        let selected = miniPlayer("Blue Hour Track 25", in: app)
        XCTAssertTrue(selected.waitForExistence(timeout: 15))
        XCTAssertTrue(selected.isHittable)
        checkpoint("music-search-playing")
        let previous = titleButton(app, "Blue Hour Track 24")
        if !previous.isHittable { app.swipeUp() }
        previous.press(forDuration: 1)
        let playNext = app.buttons["Play Next"].firstMatch
        XCTAssertTrue(playNext.waitForExistence(timeout: 5))
        checkpoint("music-play-next")
        playNext.tap()
        XCTAssertTrue(playNext.waitForNonExistence(timeout: 5))
        app.buttons["Next track"].firstMatch.tap()
        let now = miniPlayer("Blue Hour Track 24", in: app)
        XCTAssertTrue(now.waitForExistence(timeout: 10))
        now.tap()
        XCTAssertTrue(app.buttons["Blue Hour"].firstMatch.waitForExistence(timeout: 5), "links to the album")
        var targets: [CGRect] = []
        for name in ["Shuffle", "Previous track", "Pause", "Next track", "Repeat"] {
            let control = app.buttons[name].firstMatch
            XCTAssertTrue(control.isHittable, name)
            let frame = assertHitTarget(control, name)
            XCTAssertFalse(targets.contains { $0.intersects(frame) }, "overlapping tap target for \(name)")
            targets.append(frame)
        }
        checkpoint("music-now-playing")

        // This is the last of two tracks. Shuffling must bring the first back as the only upcoming
        // row, and Next must play exactly that song.
        let current = app.buttons["nowPlaying.track.1"]
        let upcoming = app.buttons["nowPlaying.track.0"]
        XCTAssertTrue(current.waitForExistence(timeout: 4))
        XCTAssertFalse(upcoming.exists)
        let shuffle = app.buttons["Shuffle"].firstMatch
        shuffle.tap()
        XCTAssertEqual(shuffle.value as? String, "On")
        XCTAssertTrue(upcoming.waitForExistence(timeout: 4))
        XCTAssertTrue(upcoming.label.contains("Blue Hour Track 25"))
        XCTAssertGreaterThan(upcoming.frame.midY, current.frame.midY)
        checkpoint("music-shuffled-queue")
        let repeatButton = app.buttons["Repeat"].firstMatch
        for mode in ["All tracks", "One track", "Off"] {
            repeatButton.tap()
            XCTAssertEqual(repeatButton.value as? String, mode)
            if mode == "One track" {
                let pause = app.buttons["Pause"].firstMatch
                pause.tap()
                let play = app.buttons["Play"].firstMatch
                XCTAssertTrue(play.waitForExistence(timeout: 5))
                XCTAssertEqual(repeatButton.value as? String, mode)
                play.tap()
                XCTAssertTrue(pause.waitForExistence(timeout: 5))
            }
        }
        app.buttons["Next track"].firstMatch.tap()
        let title = app.staticTexts["nowPlaying.title"]
        let playing = expectation(for: NSPredicate(format: "label == %@", "Blue Hour Track 25"), evaluatedWith: title)
        XCTAssertEqual(XCTWaiter().wait(for: [playing], timeout: 10), .completed)
        let clear = app.buttons["nowPlaying.clearUpcoming"]
        XCTAssertEqual(clear.label, "Clear Queue")
        clear.tap()
        XCTAssertTrue(clear.waitForNonExistence(timeout: 5))
        XCTAssertEqual(title.label, "Blue Hour Track 25")
        XCTAssertTrue(app.buttons["Pause"].firstMatch.isHittable)
    }
}
