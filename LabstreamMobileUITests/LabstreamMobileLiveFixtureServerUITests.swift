import XCTest

/// Browse, search, playback and music journeys against the local servers from
/// `scripts/fixture-servers.py`, through the app's normal session, networking and player code.
/// Run with `scripts/fixture-simulator-check.py`, which supplies the launch arguments and rewinds
/// the watch state first. Without them every test skips.
///
/// Tests share one server state, so each one that plays something uses its own title.
final class LabstreamMobileLiveFixtureServerUITests: XCTestCase {
    @MainActor
    private func launch(_ backend: String, _ route: String...) throws -> XCUIApplication {
        let app = try fixtureServerApp(backend, route + [keepPlayerControls])
        app.launch()
        XCTAssertTrue(tab("Home", in: app).waitForExistence(timeout: 30), "\(backend) reaches the browse UI")
        return app
    }

    /// iPhone shows tabs in a tab bar, iPad as plain buttons or sidebar cells.
    @MainActor
    func tab(_ name: String, in app: XCUIApplication) -> XCUIElement {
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
    func scroll(to element: XCUIElement, in app: XCUIApplication) {
        // A card that is only partly on screen can be hittable and still ignore a tap at its center.
        // The iPhone's tab bar covers the bottom of the screen. The iPad's is at the top and the
        // Duo's is at the side.
        let bottomBar = UIDevice.current.userInterfaceIdiom != .pad && app.verticalTabColumn(in: app.sceneFrame) == nil
        let covered: CGFloat = bottomBar ? 100 : 0
        func inView() -> Bool {
            guard element.exists else { return false }
            // Asking whether an off-screen element is hittable fails the test.
            let scene = app.sceneFrame, frame = element.frame
            return frame.minY >= scene.minY && frame.maxY < scene.maxY - covered && element.isHittable
        }
        for _ in 0..<8 where !inView() { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(inView(), "\(element) is reachable by scrolling")
    }

    @MainActor
    func closePlayer(in app: XCUIApplication) {
        let surface = app.descendants(matching: .any)["playback.surface"].firstMatch
        for _ in 0..<6 where surface.exists {
            app.tapPlayerControl("Close")
            _ = surface.waitForNonExistence(timeout: 2)
        }
        XCTAssertFalse(surface.exists, "the player closes")
    }

    // MARK: Home, detail and playback

    @MainActor
    func testPlexPlaysAndCloses() throws { try playAndClose("plex") }

    @MainActor
    func testJellyfinPlaysAndCloses() throws { try playAndClose("jellyfin") }

    @MainActor
    func testEmbyPlaysAndCloses() throws { try playAndClose("emby") }

    /// #666: Emby can fail one `PlaybackInfo` because the app dropped another request. One press of
    /// Play must still start the film. The app reaches Emby through `scripts/fault_proxy.py` here.
    @MainActor
    func testEmbyStartsWhenTheFirstPlaybackInfoFails() async throws {
        let proxy = try fixtureServerValue("FAULTS", "emby")
        let control = try XCTUnwrap(URL(string: proxy + "/__faults"))
        var rules = URLRequest(url: control, timeoutInterval: 5)
        rules.httpMethod = "POST"
        rules.httpBody = Data(#"[{"path": "/PlaybackInfo", "fail": 500, "times": 1}]"#.utf8)
        let (_, response) = try await URLSession.shared.data(for: rules)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 204, "the proxy accepts the rule")

        let app = try fixtureServerApp("emby", [keepPlayerControls])
        let url = try XCTUnwrap(app.launchArguments.firstIndex(of: "--fixture-server-url")) + 1
        app.launchArguments[url] = proxy
        app.launch()
        try playAndClose("emby", in: app, checkpoints: "emby-one-failure")

        let (left, _) = try await URLSession(configuration: .ephemeral).data(from: control)
        let used = try XCTUnwrap(JSONSerialization.jsonObject(with: left) as? [[String: Any]])
        XCTAssertEqual(used.first?["times"] as? Int, 0, "the first PlaybackInfo failed")
    }

    @MainActor
    private func playAndClose(_ backend: String) throws {
        try playAndClose(backend, in: launch(backend), checkpoints: backend)
    }

    @MainActor
    private func playAndClose(_ backend: String, in app: XCUIApplication, checkpoints name: String) throws {
        defer { app.terminate() }
        let film = titleButton(app, "Amber Coast")
        XCTAssertTrue(film.waitForExistence(timeout: 30), "\(backend) Home shows the film")
        checkpoint("\(name)-home")
        film.tap()
        let play = app.buttons.matching(NSPredicate(format: "label IN %@", ["Play", "Resume"])).firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 20), "\(backend) detail")
        // A typical badge row shows the whole chapter count without horizontal scrolling. Longer formats
        // and larger text can still scroll, and so can the folded Duo, whose side bar narrows the row.
        let chapters = app.staticTexts["5 chapters"].firstMatch
        XCTAssertTrue(chapters.waitForExistence(timeout: 10), "\(backend) chapter count")
        for viewport in app.scrollViews.containing(.staticText, identifier: "5 chapters").allElementsBoundByIndex
        where viewport.frame.width > 0 && app.verticalTabColumn(in: app.sceneFrame) == nil {
            XCTAssertLessThanOrEqual(chapters.frame.maxX, viewport.frame.maxX + 0.5, "\(backend) chapters clipped")
        }
        checkpoint("\(name)-detail")
        play.tap()

        let timeline = app.descendants(matching: .any)["playback.timeline"].firstMatch
        XCTAssertTrue(timeline.waitForExistence(timeout: 45), "\(backend) player controls")
        let start = timeline.value as? String
        let advanced = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value != %@", start ?? ""), object: timeline)
        XCTAssertEqual(XCTWaiter.wait(for: [advanced], timeout: 30), .completed, "\(backend) playback position moves")
        checkpoint("\(name)-playback")

        closePlayer(in: app)
        XCTAssertTrue(play.waitForExistence(timeout: 10), "\(backend) returns to the film")
        guard backend != "plex" else { return } // An offline Plex server suggests nothing similar.
        scroll(to: app.staticTexts["More Like This"], in: app)
        checkpoint("\(name)-similar")
    }

    // MARK: Downloads

    /// #688: the choices must not wait for the search for converted copies, which takes over five
    /// seconds. The end of the search must not change the pick. Starts no download.
    @MainActor
    func testEmbyDownloadSheetIsUsableWhileItLooksForCopies() throws {
        let app = try launch("emby")
        defer { app.terminate() }
        openLibrary("Movies", showing: "Basalt Ridge", in: app)
        titleButton(app, "Basalt Ridge").tap()
        let download = app.buttons["Download"].firstMatch
        XCTAssertTrue(download.waitForExistence(timeout: 20), "detail offers Download")
        scroll(to: download, in: app)
        download.tap()

        let choice = app.descendants(matching: .any)["download.option.1080p 8 Mbps"].firstMatch
        XCTAssertTrue(choice.waitForExistence(timeout: 4), "choices appear before the search ends")
        checkpoint("emby-download-choices")
        scroll(to: choice, in: app)
        choice.tap()
        XCTAssertTrue(choice.isSelected, "the tapped choice is selected")
        let frame = choice.frame
        Thread.sleep(forTimeInterval: 8) // Outlast the search.
        XCTAssertTrue(choice.isSelected, "the pick survives the search")
        XCTAssertEqual(choice.frame, frame, "the row does not move")
        checkpoint("emby-download-after-search")

        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(choice.waitForNonExistence(timeout: 5), "the sheet closes")
    }

    // MARK: Home rows

    /// #360: Drift Harbor's poster is landscape and leads the rail. Every card must still have the
    /// same height, including those that only appear after scrolling sideways.
    @MainActor
    func testHomeRailsKeepTheirHeightWithMixedArtwork() throws {
        for (backend, title) in [("plex", "Recently Added Videos"), ("jellyfin", "Recently Added Movies"),
                                 ("emby", "Recently Added Movies")] {
            let app = try launch(backend)
            let header = app.staticTexts[title].firstMatch
            scroll(to: header, in: app)
            // Cards leave the row as it scrolls, so find it by a card once and then keep its own ID.
            let rail = app.scrollViews[app.scrollViews
                .matching(NSPredicate(format: "identifier BEGINSWITH %@", "labstream.home.rail."))
                .containing(NSPredicate(format: "label BEGINSWITH %@", "Fen Light")).firstMatch.identifier]
            func card(_ film: String) -> XCUIElement {
                rail.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", film)).firstMatch
            }
            scroll(to: card("Drift Harbor"), in: app)
            let first = card("Drift Harbor").frame, second = card("Fen Light").frame
            XCTAssertGreaterThan(first.height, 0)
            XCTAssertEqual(first.height, second.height, accuracy: 1, "\(backend) mixed artwork")
            XCTAssertEqual(first.minY, second.minY, accuracy: 1)
            XCTAssertLessThanOrEqual(header.frame.maxY, first.minY, "cards start below their own header")
            checkpoint("\(backend)-mixed-artwork")
            // Jellyfin and Emby leave out Echo Valley because it is already watched.
            let last = card(backend == "plex" ? "Echo Valley" : "Copper Lantern")
            for _ in 0..<6 where !(last.exists && app.sceneFrame.contains(last.frame) && last.isHittable) {
                rail.swipeLeft(velocity: .slow) // A fast swipe skips past the card on a narrow screen.
            }
            XCTAssertTrue(last.isHittable, "\(backend) last card")
            XCTAssertEqual(first.height, last.frame.height, accuracy: 1, "later artwork must not resize the rail")
            XCTAssertEqual(first.minY, last.frame.minY, accuracy: 1)
            app.terminate()
        }
    }

    // MARK: Settings

    /// Regular-width Settings (iPad, unfolded iPhone Duo) is two columns: categories on the left,
    /// the selected category's form on the right, with the selection marked on the row.
    /// A compact Settings sheet must actually open and dismiss before taking that branch.
    @MainActor
    func testRegularWidthSettingsShowsCategoriesBesideTheDetail() throws {
        let app = try launch("plex", "--ui-testing-initial-tab", "settings")
        XCTAssertTrue(app.staticTexts["Backend"].waitForExistence(timeout: 10), "Account & Server detail")
        let accountRow = app.buttons["labstream.settings.category.accountServer"]
        let close = app.buttons["Close"].firstMatch
        if close.exists && close.isHittable {
            XCTAssertFalse(accountRow.exists, "compact Settings uses a single form")
            checkpoint("settings-compact")
            close.tap()
            XCTAssertTrue(app.staticTexts["Continue Watching"].waitForExistence(timeout: 15))
            return
        }
        XCTAssertTrue(accountRow.waitForExistence(timeout: 5), "missing regular-width category list")
        XCTAssertTrue(accountRow.isSelected, "the first category is selected by default")

        let playbackRow = app.buttons["labstream.settings.category.playback"]
        playbackRow.tap()
        let quality = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Home / Local Quality")).firstMatch
        XCTAssertTrue(quality.waitForExistence(timeout: 5), "Playback detail")
        XCTAssertTrue(playbackRow.isSelected, "the tapped category is selected")
        XCTAssertFalse(accountRow.isSelected, "one selected category")
        XCTAssertFalse(app.staticTexts["Backend"].exists, "the detail shows only the selected category")
        XCTAssertGreaterThan(quality.frame.minX, playbackRow.frame.maxX, "detail sits right of the list")
        checkpoint("settings-two-columns")
    }

    /// #345: Settings hides what the active server can't do, and a hidden option keeps its value.
    @MainActor
    func testSettingsShowOnlyWhatTheServerSupports() throws {
        let plexOnly: Set = ["Auto Play Up Next", "Up Next Countdown", "Burn Subtitles"]
        let always: Set = ["Skip Intro", "Skip Credits", "Use cellular data for downloads"]
        var app = try openPlaybackSettings("plex")
        setCountdown("15s", in: app)
        XCTAssertEqual(try settingsRows(plexOnly.union(always), in: app, capturing: "plex"), plexOnly.union(always))
        app.terminate()
        for backend in ["jellyfin", "emby"] {
            app = try openPlaybackSettings(backend)
            XCTAssertEqual(try settingsRows(plexOnly.union(always), in: app, capturing: backend), always, backend)
            app.terminate()
        }
        app = try openPlaybackSettings("plex")
        let countdown = settingsRow("Up Next Countdown", in: app)
        XCTAssertTrue("\(countdown.label) \(countdown.value as? String ?? "")".contains("15s"), "the hidden value is kept")
        checkpoint("settings-plex-restored")
        setCountdown("10s", in: app)
    }

    /// Screenshots only: look for text that is cut off.
    @MainActor
    func testSettingsAtTheLargestTextSize() throws {
        let shared: Set = ["Skip Intro", "Skip Credits", "Use cellular data for downloads"]
        for (backend, extra) in [("plex", ["Up Next Countdown", "Burn Subtitles"]), ("jellyfin", []), ("emby", [])] {
            let app = try openPlaybackSettings(backend, "-UIPreferredContentSizeCategoryName",
                                               "UICTContentSizeCategoryAccessibilityXXXL")
            let rows = shared.union(extra)
            XCTAssertEqual(try settingsRows(rows, in: app, capturing: "\(backend)-largest-text"), rows)
            app.terminate()
        }
    }

    /// #691: a Jellyfin or Emby server on this device's own network uses the Home setting.
    @MainActor
    func testSettingsNameTheHomeQualityLimitForJellyfinAndEmby() throws {
        for backend in ["jellyfin", "emby"] {
            let app = try launch(backend, "--ui-testing-initial-tab", "settings")
            XCTAssertTrue(app.staticTexts["Backend"].waitForExistence(timeout: 10))
            let playback = app.buttons["labstream.settings.category.playback"]
            if playback.exists { playback.tap() }
            let footer = app.staticTexts
                .matching(NSPredicate(format: "label BEGINSWITH %@", "Current Home/Local cap")).firstMatch
            for _ in 0..<12 where !footer.exists { app.swipeUp() }
            XCTAssertTrue(footer.exists, "\(backend) uses the Home setting")
            checkpoint("\(backend)-home-quality")
            app.terminate()
        }
    }

    @MainActor
    private func openPlaybackSettings(_ backend: String, _ extra: String...) throws -> XCUIApplication {
        let app = try fixtureServerApp(backend, ["--ui-testing-initial-tab", "settings"] + extra)
        app.launch()
        // The two-column layout opens on Account & Server.
        let category = app.buttons["labstream.settings.category.playback"]
        XCTAssertTrue(app.staticTexts["Backend"].waitForExistence(timeout: 30), "\(backend) Settings")
        if category.exists { category.tap() }
        return app
    }

    @MainActor
    private func settingsRow(_ title: String, in app: XCUIApplication) -> XCUIElement {
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        for _ in 0..<20 where !(row.exists && row.isHittable) { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(row.exists && row.isHittable, "Settings has no reachable \(title)")
        return row
    }

    @MainActor
    private func setCountdown(_ choice: String, in app: XCUIApplication) {
        settingsRow("Up Next Countdown", in: app).tap()
        let option = app.buttons[choice].firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 5), "\(choice) in the countdown menu")
        option.tap()
        XCTAssertTrue(option.waitForNonExistence(timeout: 5))
    }

    /// Scrolls from Playback to the end of Downloads, captures each screen, and returns which of
    /// `titles` appeared. The form is lazy, so a row off screen may not exist yet.
    @MainActor
    private func settingsRows(_ titles: Set<String>, in app: XCUIApplication, capturing name: String) throws -> Set<String> {
        var found: Set<String> = [], page = 0
        func collect(until last: String, limit: Int) throws {
            for _ in 0..<limit {
                let labels = try visibleLabels(in: app)
                found.formUnion(titles.filter { title in labels.contains { $0.hasPrefix(title) } })
                page += 1
                checkpoint(String(format: "settings-%@-%02d", name, page))
                if labels.contains(where: { $0.hasPrefix(last) }) { return }
                app.swipeUp(velocity: .slow)
            }
            XCTFail("\(name): never reached \(last)")
        }
        if app.buttons["labstream.settings.category.playback"].exists {
            try collect(until: "Current ", limit: 20)  // The Playback footer.
            app.buttons["labstream.settings.category.audioSubtitles"].tap()
            try collect(until: "Auto-select Subtitles", limit: 5)
            app.buttons["labstream.settings.category.downloads"].tap()
            try collect(until: "Download quality is the default", limit: 20)
        } else {
            try collect(until: "Clear image cache", limit: 60)  // The first row after Downloads.
        }
        return found
    }

    /// One snapshot is far quicker than asking for each element.
    @MainActor
    private func visibleLabels(in app: XCUIApplication) throws -> [String] {
        let scene = app.sceneFrame
        func labels(_ element: any XCUIElementSnapshot) -> [String] {
            (element.frame.intersects(scene) ? [element.label] : []) + element.children.flatMap(labels)
        }
        return try labels(app.snapshot())
    }

    /// Report a problem opens from Settings with the note field, the GitHub handoff and a report
    /// that names the device.
    @MainActor
    func testReportAProblemOpensFromSettings() throws {
        let app = try launch("plex", "--ui-testing-initial-tab", "settings")
        // Regular width shows Settings in two columns; open the category that holds the row.
        XCTAssertTrue(app.staticTexts["Backend"].waitForExistence(timeout: 10))
        let about = app.buttons["labstream.settings.category.about"]
        if about.exists { about.tap() }
        let report = app.buttons["Report a problem"].firstMatch
        for _ in 0..<12 where !(report.exists && report.isHittable) { app.swipeUp() }
        XCTAssertTrue(report.exists && report.isHittable, "Settings has no reachable Report a problem row")
        report.tap()

        XCTAssertTrue(app.buttons["feedback.openIssue"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["feedback.note"].exists)
        let model = NSPredicate(format: "label CONTAINS %@", "- Device model: ")
        XCTAssertTrue(app.staticTexts.containing(model).firstMatch.waitForExistence(timeout: 5),
                      "the previewed report names the device model")
        checkpoint("report-a-problem")
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(app.buttons["feedback.openIssue"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(report.isHittable, "Cancel returns to the same Settings row")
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
        let resumed = Date()
        resume.tap()
        let pause = app.buttons["Pause"].firstMatch
        XCTAssertTrue(pause.waitForExistence(timeout: 30))
        assertClock(in: app, left: 360, accuracy: 20, resumed: resumed, "Resume seeks into the episode")
        pause.tap()
        XCTAssertTrue(app.buttons["Play"].firstMatch.waitForExistence(timeout: 5))
        checkpoint("resumed-episode")
        closePlayer(in: app)
        XCTAssertTrue(resume.waitForExistence(timeout: 10) && resume.isHittable, "back on the same episode")
    }

    /// #690: after playback or Mark Watched, the show page must offer the new episode, not the one from
    /// its kept list. These change Atlas Station's watch state. They run after the test above, which
    /// needs its starting state, because tests run in name order. The next run rewinds the servers.
    @MainActor
    func testShowResumeFollowsWatchingOnPlex() throws { try resumeFollowsWatching("plex") }

    @MainActor
    func testShowResumeFollowsWatchingOnJellyfin() throws { try resumeFollowsWatching("jellyfin") }

    @MainActor
    func testShowResumeFollowsWatchingOnEmby() throws { try resumeFollowsWatching("emby") }

    @MainActor
    private func resumeFollowsWatching(_ backend: String) throws {
        let app = try launch(backend)
        defer { app.terminate() }
        openLibrary("TV Shows", showing: "Atlas Station", in: app)
        titleButton(app, "Atlas Station").tap()
        let back = app.navigationBars.buttons.element(boundBy: 0)
        func assertShow(offers label: String, timeLeft: [String] = [], _ name: String) {
            XCTAssertTrue(app.buttons[label].firstMatch.waitForExistence(timeout: 15), "\(backend) offers \(label)")
            XCTAssertTrue(titleButton(app, "Season 2").waitForExistence(timeout: 10), "\(backend) seasons")
            let left = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH %@", "m left")).firstMatch
            if timeLeft.isEmpty {
                XCTAssertFalse(left.exists, "time left shows only for a started episode")
            } else {
                // The button is unchanged after playback, so wait for its time on its own.
                let current = NSPredicate(format: "label IN %@", timeLeft)
                let updated = XCTNSPredicateExpectation(predicate: current, object: left)
                XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 10), .completed, "\(left.label), not \(timeLeft)")
            }
            checkpoint("\(backend)-\(name)")
        }
        assertShow(offers: "Resume S1, E3", timeLeft: ["6m left"], "show-start")

        // Watch part of the episode, then close it well past where it started.
        let resumed = Date()
        app.buttons["Resume S1, E3"].firstMatch.tap()
        let pause = app.buttons["Pause"].firstMatch
        XCTAssertTrue(pause.waitForExistence(timeout: 45), "\(backend) plays")
        assertClock(in: app, left: 360, accuracy: 20, resumed: resumed, "starts at the resume point")
        pause.tap()
        XCTAssertTrue(app.buttons["Play"].firstMatch.waitForExistence(timeout: 5))
        for _ in 0..<12 where try app.playbackRemainingSeconds() > 230 {
            app.tapPlayerControl("Skip forward 30 seconds")
        }
        let skipped = try app.playbackRemainingSeconds()
        XCTAssertLessThanOrEqual(skipped, 230)
        app.tapPlayerControl("Play")
        for _ in 0..<30 where try app.playbackRemainingSeconds() >= skipped { usleep(500_000) }
        let remaining = try app.playbackRemainingSeconds()
        XCTAssertLessThan(remaining, skipped, "plays on after skipping")
        checkpoint("\(backend)-show-playback")
        closePlayer(in: app)
        XCTAssertTrue(app.buttons["Mark Watched"].firstMatch.waitForExistence(timeout: 10), "back on the episode")
        back.tap()
        // The clock runs on until the player closes, and the page rounds to minutes.
        let minutes = Set([remaining, remaining - 12].map { "\(Int((Double($0) / 60).rounded()))m left" })
        assertShow(offers: "Resume S1, E3", timeLeft: Array(minutes), "show-after-playback")

        // Plex names these files itself. The other servers read the titles beside them.
        let plex = backend == "plex"
        for (title, next, name) in [(plex ? "Episode 3" : "S01E03", "Play S1, E4", "S1E3"),
                                    (plex ? "Episode 4" : "S01E04", "Play S2, E1", "S1E4")] {
            titleButton(app, "Season 1").tap()
            let episode = app.staticTexts.matching(NSPredicate(
                format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "container.episode.title.", title)).firstMatch
            XCTAssertTrue(episode.waitForExistence(timeout: 10))
            scroll(to: episode, in: app)
            episode.tap()
            let mark = app.buttons["Mark Watched"].firstMatch
            XCTAssertTrue(mark.waitForExistence(timeout: 10))
            mark.tap()
            XCTAssertTrue(app.buttons["Mark Unwatched"].firstMatch.waitForExistence(timeout: 10))
            back.tap()
            XCTAssertTrue(episode.waitForExistence(timeout: 10), "back on the season")
            back.tap()
            assertShow(offers: next, "show-after-\(name)")
        }

        // The last season makes the whole show watched, so it starts over.
        let season = titleButton(app, "Season 2")
        scroll(to: season, in: app)
        season.press(forDuration: 1.2)
        let mark = app.buttons["Mark Watched"].firstMatch
        XCTAssertTrue(mark.waitForExistence(timeout: 5), "\(backend) season menu")
        mark.tap()
        XCTAssertTrue(mark.waitForNonExistence(timeout: 5))
        back.tap()
        let show = titleButton(app, "Atlas Station")
        XCTAssertTrue(show.waitForExistence(timeout: 10))
        show.tap()
        assertShow(offers: "Play S1, E1", "show-after-season")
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

    /// Leaves the last two 20-second songs alone, then checks the end of the queue. The
    /// `music.track_started` diagnostics show the time between the songs.
    @MainActor
    func testAlbumContinuesByItselfAndStopsAtTheEnd() throws {
        let app = try launch("jellyfin")
        startSecondToLastSong(in: app).tap()
        checkpoint("music-before-next-song")
        let pause = app.buttons["Pause"].firstMatch
        // Up Next lists the song too, so ask the title.
        let next = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label == %@", "nowPlaying.title", "First Light Track 05")).firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 30))
        XCTAssertTrue(pause.waitForExistence(timeout: 5), "the next song plays")
        checkpoint("music-after-next-song")
        XCTAssertTrue(pause.waitForNonExistence(timeout: 35), "playback stops after the last song")
        app.buttons["Play"].firstMatch.tap()
        XCTAssertTrue(pause.waitForExistence(timeout: 10), "Play starts the album again")
    }

    /// At 320 kbps both servers convert these FLAC songs. The server's log shows whether each
    /// conversion also ended.
    @MainActor
    func testEmbyPlaysConvertedSongsInARow() throws { try playConvertedSongs(on: "emby") }

    @MainActor
    func testJellyfinPlaysConvertedSongsInARow() throws { try playConvertedSongs(on: "jellyfin") }

    @MainActor
    private func playConvertedSongs(on backend: String) throws {
        let app = try launch(backend, "-remoteMaxVideoBitrateKbps", "320")
        startSecondToLastSong(in: app)
        checkpoint("music-converted-first-\(backend)")
        XCTAssertTrue(miniPlayer("First Light Track 05", in: app).waitForExistence(timeout: 30))
        // A song that cannot play is skipped, which would end the queue here.
        XCTAssertFalse(app.buttons["Pause"].firstMatch.waitForNonExistence(timeout: 5), "the second song keeps playing")
        checkpoint("music-converted-second-\(backend)")
        app.buttons["Stop music"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Open Now Playing"].firstMatch.waitForNonExistence(timeout: 5))
    }

    /// Starts First Light's fourth song of five and returns its mini player.
    @discardableResult
    @MainActor
    private func startSecondToLastSong(in app: XCUIApplication) -> XCUIElement {
        tab("Music", in: app).tap()
        let album = titleButton(app, "First Light")
        XCTAssertTrue(album.waitForExistence(timeout: 20))
        scroll(to: album, in: app)
        album.tap()
        let song = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "First Light Track 04")).firstMatch
        XCTAssertTrue(song.waitForExistence(timeout: 10))
        scroll(to: song, in: app)
        song.tap()
        let now = miniPlayer("First Light Track 04", in: app)
        XCTAssertTrue(now.waitForExistence(timeout: 15))
        return now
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
        XCTAssertTrue(app.buttons["Close"].firstMatch.waitForExistence(timeout: 30))
        XCTAssertTrue(pause.waitForExistence(timeout: 10))
        pause.tap()
        closePlayer(in: app)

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
