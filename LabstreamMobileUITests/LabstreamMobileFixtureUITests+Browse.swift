import XCTest

/// Journeys through the real mobile shell. All items, sessions and media are local fixtures.
extension LabstreamMobileFixtureUITests {
    @MainActor
    private func browse(_ backend: String, _ route: String...) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
        app.launchArguments = ["--ui-testing", "--ui-testing-backend", backend,
                               "--ui-testing-fixture", "browse"] + route
        app.launch()
        return app
    }

    @MainActor
    private func button(_ prefix: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }

    @MainActor
    func testServerSignInFormsRequireAnAddress() {
        continueAfterFailure = false
        for backend in ["jellyfin", "emby"] {
            let app = XCUIApplication()
            app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
            app.launchArguments = ["--ui-testing", "--ui-testing-backend", backend]
            app.launch()
            if backend == "emby" {
                XCTAssertTrue(app.buttons["Sign in with Emby Connect"].waitForExistence(timeout: 10))
                app.buttons["Sign in with server URL"].tap()
            }
            let address = app.textFields["https://\(backend).example.com"]
            XCTAssertTrue(address.waitForExistence(timeout: 10) && address.isHittable)
            let submit = app.buttons[backend == "emby" ? "Sign in with Emby" : "Quick Connect"]
            XCTAssertTrue(submit.exists)
            XCTAssertFalse(submit.isEnabled, "an empty address must not start authentication")
            checkpoint("sign-in-\(backend)")
            address.tap()
            let server = "https://fixture.invalid"
            address.typeText(server)
            XCTAssertEqual(address.value as? String, server)
            // Jellyfin can choose Quick Connect with just a server. Emby still needs a username.
            XCTAssertEqual(submit.isEnabled, backend == "jellyfin")
            XCTAssertFalse(app.buttons["Sign in with Plex"].exists)
            // Leave the URL field before changing methods. End each flow on the chooser,
            // without starting a PIN request or leaving a keyboard up for the next launch.
            address.typeText("\n")
            let back = app.buttons["Choose a different sign-in method"]
            if backend == "jellyfin" {
                // The local guard must reject even a syntactically valid .invalid URL.
                submit.tap()
                XCTAssertTrue(app.staticTexts["Sign-in is disabled in UI fixtures."].waitForExistence(timeout: 5))
                back.tap()
                app.buttons["Username / Password"].tap()
                XCTAssertTrue(app.buttons["Sign in with Jellyfin"].waitForExistence(timeout: 5))
                XCTAssertFalse(app.buttons["Sign in with Jellyfin"].isEnabled)
            }
            XCTAssertTrue(app.textFields["Username"].exists)
            XCTAssertTrue(app.secureTextFields["Password"].exists)
            checkpoint("credentials-\(backend)")
            back.tap()
            // Emby Connect uses a fixed external service. Leave it on the chooser.
            let chooser = backend == "emby" ? app.buttons["Sign in with Emby Connect"] : submit
            XCTAssertTrue(chooser.waitForExistence(timeout: 5))
            app.terminate()
        }
    }

    @MainActor
    func testFirstLibraryUsesItsOwnBackendAndAlphabet() {
        for backend in ["plex", "jellyfin", "emby"] {
            let app = browse(backend, "--ui-testing-open-first-library")
            let atlas = button("Atlas", in: app)
            XCTAssertTrue(atlas.waitForExistence(timeout: 12), "\(backend) first grid page")
            XCTAssertEqual(app.buttons["Collections"].exists, backend == "plex",
                           "Only Plex has a section Collections toolbar item")
            let jump = app.buttons["Jump to Z"]
            XCTAssertTrue(jump.waitForExistence(timeout: 5) && jump.isHittable)
            checkpoint("grid-\(backend)")
            jump.tap()
            let zephyr = button("Zephyr", in: app)
            XCTAssertTrue(zephyr.waitForExistence(timeout: 5) && zephyr.isHittable,
                          "\(backend) jumps to the last letter")
            app.terminate()
        }
    }

    @MainActor
    func testLibrarySortAndFilterRebuildTheGridAndAlphabet() {
        let app = browse("jellyfin", "--ui-testing-open-first-library")
        let jump = app.buttons["Jump to Z"]
        XCTAssertTrue(jump.waitForExistence(timeout: 10))
        app.buttons["Filter"].tap()
        app.buttons["In Progress"].tap()
        let clear = app.buttons["Clear In Progress filter"]
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        XCTAssertTrue(button("Atlas 2", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(jump.waitForNonExistence(timeout: 5))
        checkpoint("library-filtered")
        clear.tap()
        XCTAssertTrue(jump.waitForExistence(timeout: 5))
        app.buttons["Title A–Z"].tap()
        app.buttons["Title Z–A"].tap()
        XCTAssertTrue(jump.waitForNonExistence(timeout: 5))
        XCTAssertTrue(button("Zephyr 3", in: app).waitForExistence(timeout: 5))
    }

    @MainActor
    func testPlexCollectionsOpenTheirContents() {
        let app = browse("plex", "--ui-testing-open-first-library")
        let collections = app.buttons["Collections"]
        XCTAssertTrue(collections.waitForExistence(timeout: 10))
        collections.tap()
        let group = button("Movie Night", in: app)
        XCTAssertTrue(group.waitForExistence(timeout: 5))
        group.tap()
        let movie = button("The Long Orbit", in: app)
        XCTAssertTrue(movie.waitForExistence(timeout: 5))
        checkpoint("collection")
        movie.tap()
        XCTAssertTrue(button("Resume", in: app).waitForExistence(timeout: 5))
    }

    @MainActor
    func testShowLibraryOpensSeasonAndEpisode() throws {
        let app = browse("emby", "--ui-testing-initial-tab", "libraries")
        let shows = button("TV Shows", in: app)
        XCTAssertTrue(shows.waitForExistence(timeout: 10))
        XCTAssertEqual(shows.label, "TV Shows", "the type should not repeat the library name")
        checkpoint("libraries")
        shows.tap()
        let show = button("Atlas Station", in: app)
        XCTAssertTrue(show.waitForExistence(timeout: 5))
        show.tap()
        let season = button("Season 1", in: app)
        XCTAssertTrue(season.waitForExistence(timeout: 5))
        let resume = button("Resume", in: app)
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        checkpoint("show")
        assertShowContentFits(in: app)
        let episode = app.staticTexts["container.episode.title.emby-atlas-s1e3"].firstMatch
        let scene = app.sceneFrame
        if scene.height > scene.width, scene.width >= 700 {
            // A wide landscape scene shows the episode list beside the posters. Pick a
            // different season, then return to Season 1 and collapse into the pushed page.
            orientDevice(.landscapeLeft)
            defer { orientDevice(.portrait) }
            try waitForWindow(app, landscape: true, context: "show and episodes")
            XCTAssertTrue(episode.waitForExistence(timeout: 10))
            XCTAssertGreaterThan(episode.frame.minX, season.frame.maxX)
            assertShowContentFits(in: app)
            button("Season 2", in: app).tap()
            let second = app.staticTexts["container.episode.title.emby-atlas-s2e3"].firstMatch
            XCTAssertTrue(second.waitForExistence(timeout: 5))
            XCTAssertFalse(episode.exists)
            checkpoint("show-split")
            season.tap()
            XCTAssertTrue(episode.waitForExistence(timeout: 5))
        } else {
            season.tap()
        }
        XCTAssertTrue(episode.waitForExistence(timeout: 5))
        XCTAssertTrue(season.waitForNonExistence(timeout: 5), "the single-column season page replaces the grid")
        checkpoint("season")
        episode.tap()
        XCTAssertTrue(app.staticTexts["The crew keeps the station running through another long shift."]
            .waitForExistence(timeout: 5))
        let episodeResume = button("Resume", in: app)
        XCTAssertTrue(episodeResume.waitForExistence(timeout: 5))
        checkpoint("episode")
        // Fifteen minutes into a 38-minute episode, scaled to the 20-minute clip.
        try assertResumeAndReturn(in: app, resume: episodeResume, remaining: 726, name: "resumed-episode")
    }

    @MainActor
    func testSearchTabReplacesAndClearsTypedResults() throws {
        let app = browse("emby")
        XCTAssertTrue(app.staticTexts["Continue Watching"].waitForExistence(timeout: 10))
        // The zero-size Command-F shortcut has the same label as the visible tab.
        let targets = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Search"))
        let search = try XCTUnwrap(targets.allElementsBoundByIndex.first { $0.isHittable },
                                   "Search must be reachable from Home")
        search.tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Orbit")
        let movies = app.buttons["View all Movies"].firstMatch
        XCTAssertTrue(movies.waitForExistence(timeout: 5))
        let clear = field.buttons["Clear text"].firstMatch
        XCTAssertTrue(clear.waitForExistence(timeout: 5) && clear.isHittable)
        clear.tap()
        // iPad can dismiss the keyboard when the last search character disappears.
        XCTAssertTrue(app.staticTexts["Search your libraries"].waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Atlas")
        let shows = app.buttons["View all TV Shows"].firstMatch
        XCTAssertTrue(shows.waitForExistence(timeout: 5))
        XCTAssertFalse(movies.exists, "the first query must not survive the edit")
        checkpoint("search-edited")
        clear.tap()
        XCTAssertTrue(app.staticTexts["Search your libraries"].waitForExistence(timeout: 5))
        XCTAssertFalse(shows.exists)
    }

    @MainActor
    func testSearchViewAllStaysInTheShowsLibrary() {
        let app = browse("jellyfin", "--ui-testing-initial-tab", "search", "--ui-testing-search-query", "Atlas")
        let all = app.buttons["View all TV Shows"].firstMatch
        XCTAssertTrue(all.waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts.matching(identifier: "TV Shows").count, 1)
        XCTAssertFalse(app.staticTexts["Movies"].exists)
        checkpoint("search-shows")
        all.tap()
        let show = button("Atlas Station", in: app)
        XCTAssertTrue(show.waitForExistence(timeout: 5))
        XCTAssertFalse(button("Signal House", in: app).exists, "View All retains the search query")
        show.tap()
        XCTAssertTrue(app.staticTexts["Seasons"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testBrowseResumesPausesAndReturnsToTheSameDetail() throws {
        let app = browse("plex", "--ui-testing-open-item", "plex-orbit")
        let resume = button("Resume", in: app)
        XCTAssertTrue(resume.waitForExistence(timeout: 10))
        // Thirty-six minutes into a 119-minute movie, scaled to the 20-minute clip.
        try assertResumeAndReturn(in: app, resume: resume, remaining: 837, name: "resumed-player")
        let similar = app.staticTexts["More Like This"]
        for _ in 0..<4 {
            if similar.exists && similar.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(similar.isHittable)
        checkpoint("movie-similar")
    }

    @MainActor
    private func assertResumeAndReturn(in app: XCUIApplication, resume: XCUIElement,
                                       remaining: Int, name: String) throws {
        resume.tap()
        let pause = app.buttons["Pause"].firstMatch
        XCTAssertTrue(pause.waitForExistence(timeout: 30))
        pause.tap()
        XCTAssertTrue(app.buttons["Play"].firstMatch.waitForExistence(timeout: 5))
        let close = app.buttons["Close"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 5) && close.isHittable)
        let seconds = try app.playbackRemainingSeconds()
        XCTAssertEqual(seconds, remaining, accuracy: 15, "Resume must seek into the selected item")
        checkpoint(name)
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10))
        XCTAssertTrue(resume.waitForExistence(timeout: 5) && resume.isHittable)
    }

    @MainActor
    private func miniPlayer(_ song: String, in app: XCUIApplication) -> XCUIElement {
        let current = NSPredicate(format: "label == %@ AND value BEGINSWITH %@", "Open Now Playing", song)
        return app.buttons.matching(current).firstMatch
    }

    @MainActor
    func testMusicHomeOpensAlbumAndControlsPlayback() {
        let app = browse("jellyfin", "--ui-testing-music", "--ui-testing-initial-tab", "music")
        let album = button("Blue Hour", in: app)
        XCTAssertTrue(album.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Recently Played"].exists)
        checkpoint("music-home")
        album.tap()
        let song = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Night Shift 01")).firstMatch
        XCTAssertTrue(song.waitForExistence(timeout: 5))
        song.tap()
        let now = miniPlayer("Night Shift 01", in: app)
        XCTAssertTrue(now.waitForExistence(timeout: 8) && now.isHittable)
        let pause = app.buttons["Pause"].firstMatch
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        pause.tap()
        XCTAssertTrue(pause.waitForNonExistence(timeout: 5))
        checkpoint("music-album-paused")
        app.buttons["Next track"].firstMatch.tap()
        XCTAssertTrue(miniPlayer("Night Shift 02", in: app).waitForExistence(timeout: 5))
        app.buttons["Stop music"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Open Now Playing"].firstMatch.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testMoviePlaybackPausesMusicUntilExplicitResume() throws {
        let app = browse("jellyfin", "--ui-testing-music", "--ui-testing-initial-tab", "music")
        let album = button("Blue Hour", in: app)
        XCTAssertTrue(album.waitForExistence(timeout: 10))
        album.tap()
        let song = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Night Shift 01")).firstMatch
        XCTAssertTrue(song.waitForExistence(timeout: 5))
        song.tap()
        let now = miniPlayer("Night Shift 01", in: app)
        XCTAssertTrue(now.waitForExistence(timeout: 8))
        let pause = app.buttons["Pause"].firstMatch
        XCTAssertTrue(pause.waitForExistence(timeout: 5))

        app.buttons["Home"].firstMatch.tap()
        let movie = button("The Long Orbit", in: app)
        XCTAssertTrue(movie.waitForExistence(timeout: 5))
        movie.tap()
        let resume = button("Resume", in: app)
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        XCTAssertTrue(pause.exists, "Music continues until playback starts")
        resume.tap()
        let close = app.buttons["Close"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 30))
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        pause.tap()
        XCTAssertEqual(try app.playbackRemainingSeconds(), 837, accuracy: 15)
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10))

        XCTAssertTrue(now.waitForExistence(timeout: 5))
        XCTAssertFalse(pause.exists, "Closing the movie must leave music paused")
        let play = app.buttons["Play"].firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 5) && play.isHittable)
        checkpoint("music-after-video")
        play.tap()
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        app.buttons["Stop music"].firstMatch.tap()
        XCTAssertTrue(now.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testExpandedSongSearchKeepsTheSelectedTrackAndPlaysNext() {
        let app = browse("emby", "--ui-testing-music", "--ui-testing-initial-tab", "search",
                         "--ui-testing-search-query", "Night Shift")
        let expand = app.buttons["Show all 25 songs"].firstMatch
        XCTAssertTrue(expand.waitForExistence(timeout: 10))
        // A swipe from the center of a folded screen can type on the keyboard.
        if !expand.isHittable { button("Night Shift 02", in: app).swipeUp() }
        expand.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        let last = button("Night Shift 25", in: app)
        for _ in 0..<7 {
            if last.exists && last.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(last.isHittable)
        last.tap()
        // A tap beyond the first twenty songs used to substitute the first song.
        let selected = miniPlayer("Night Shift 25", in: app)
        XCTAssertTrue(selected.waitForExistence(timeout: 8))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(selected.isHittable)
        checkpoint("music-search-playing")
        let previous = button("Night Shift 24", in: app)
        if !previous.isHittable { app.swipeUp() }
        previous.press(forDuration: 1)
        let playNext = app.buttons["Play Next"].firstMatch
        XCTAssertTrue(playNext.waitForExistence(timeout: 5))
        checkpoint("music-play-next")
        playNext.tap()
        XCTAssertTrue(playNext.waitForNonExistence(timeout: 5))
        let next = app.buttons["Next track"].firstMatch
        XCTAssertTrue(next.isHittable)
        next.tap()
        let now = miniPlayer("Night Shift 24", in: app)
        XCTAssertTrue(now.waitForExistence(timeout: 5))
        now.tap()
        let album = app.buttons["Blue Hour"].firstMatch
        XCTAssertTrue(album.waitForExistence(timeout: 5))
        var targets: [CGRect] = []
        for name in ["Shuffle", "Previous track", "Pause", "Next track", "Repeat"] {
            let control = app.buttons[name].firstMatch
            XCTAssertTrue(control.isHittable, name)
            let frame = assertHitTarget(control, name)
            XCTAssertFalse(targets.contains { $0.intersects(frame) }, "overlapping tap target for \(name)")
            targets.append(frame)
        }
        checkpoint("music-now-playing")

        // We are on the last of two tracks. Shuffling must surface the first
        // song as the only upcoming row, and Next must play that exact song.
        let current = app.buttons["nowPlaying.track.1"]
        let upcoming = app.buttons["nowPlaying.track.0"]
        XCTAssertTrue(current.waitForExistence(timeout: 4))
        XCTAssertFalse(upcoming.exists)
        let shuffle = app.buttons["Shuffle"].firstMatch
        shuffle.tap()
        XCTAssertEqual(shuffle.value as? String, "On")
        XCTAssertTrue(upcoming.waitForExistence(timeout: 4))
        XCTAssertTrue(upcoming.label.contains("Night Shift 25"))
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
                checkpoint("music-repeat-one")
                play.tap()
                XCTAssertTrue(pause.waitForExistence(timeout: 5))
            }
        }
        app.buttons["Next track"].firstMatch.tap()
        let title = app.staticTexts["nowPlaying.title"]
        let playing = expectation(for: NSPredicate(format: "label == %@", "Night Shift 25"),
                                  evaluatedWith: title)
        XCTAssertEqual(XCTWaiter().wait(for: [playing], timeout: 5), .completed)
        let clear = app.buttons["nowPlaying.clearUpcoming"]
        XCTAssertEqual(clear.label, "Clear Queue")
        clear.tap()
        XCTAssertTrue(clear.waitForNonExistence(timeout: 5))
        XCTAssertEqual(title.label, "Night Shift 25")
        XCTAssertTrue(app.buttons["Pause"].firstMatch.isHittable)
        album.tap()
        XCTAssertTrue(app.buttons["Shuffle"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Stop music"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["Stop music"].firstMatch.tap()
        XCTAssertTrue(now.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testMusicUsesTheVideoOnlyFixtureCatalog() {
        let app = browse("emby", "--ui-testing-initial-tab", "music")
        XCTAssertTrue(app.staticTexts["No Music Libraries"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Couldn’t load Music"].exists)
    }
}
