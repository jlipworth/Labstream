import XCTest

/// iPhone Duo against the local fixture servers: browse → detail → playback in folded portrait and
/// both folded-landscape rotations. Run with `scripts/fixture-simulator-check.py duo`.
///
/// - Folded landscape: the Duo simulator on Xcode 27.1 ignores `XCUIDevice.orientation`, so the
///   rotations come from the DEBUG `--ui-testing-orientation` capture route (a scene geometry
///   request, the same mechanism the player lock uses).
/// - Inner size (669×951 / 951×669) and resize-during-playback are not covered here: on Xcode
///   27.1 XCUITest keeps reporting the outer-display window (466×678) while a host
///   `devicectl device appResize` session (`scripts/duo-appresize.sh`) has moved the app to the
///   Resizable display. That proxy is judged from screenshots and `AppDiagnostics` instead; the
///   DEBUG book override on a folded landscape player is
///   `LabstreamMobileFixtureUITests.testBookPoseMovesTheControlGroupIntoTheTrailingHalf`.
/// - "Nothing under the system column" compares element frames with the vertical bar's measured
///   frame (the tab buttons' union), never a hardcoded inset.
final class LabstreamMobileLiveDuoUITests: XCTestCase {
    private static let duoModel = "iPhone19,4"

    override func setUpWithError() throws {
        continueAfterFailure = true
        let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? ""
        try XCTSkipUnless(model == Self.duoModel, "iPhone Duo only (model \(model))")
    }

    // MARK: - Folded browse → detail → playback

    @MainActor
    func testFoldedPortraitBrowseDetailPlayback() throws {
        try browseDetailPlayback(orientation: nil, expectLandscape: false)
    }

    @MainActor
    func testFoldedLandscapeLeftBrowseDetailPlayback() throws {
        try browseDetailPlayback(orientation: "landscape-left", expectLandscape: true)
    }

    @MainActor
    func testFoldedLandscapeRightBrowseDetailPlayback() throws {
        try browseDetailPlayback(orientation: "landscape-right", expectLandscape: true)
    }

    @MainActor
    func testShowGridClearsTheVerticalBarInBothLandscapeDirections() throws {
        for direction in ["landscape-left", "landscape-right"] {
            let app = try launchBrowse("plex", orientation: direction, "--ui-testing-open-item", "Atlas Station")
            defer { app.terminate() }
            try waitForWindow(app, landscape: true, context: direction)
            XCTAssertTrue(app.staticTexts["Seasons"].waitForExistence(timeout: 10))
            checkpoint("duo-show-\(direction)")
            assertShowContentFits(in: app, lastSeason: "Season 2", expectsVerticalBar: true)
        }
    }

    @MainActor
    func testFoldedLandscapeMusicControlsClearTheVerticalBar() throws {
        continueAfterFailure = false
        for direction in ["landscape-left", "landscape-right"] {
            let app = try launchBrowse("jellyfin", orientation: direction, "--ui-testing-initial-tab", "music")
            defer { app.terminate() }
            let window = try waitForWindow(app, landscape: true, context: direction)
            let album = titleButton(app, "Blue Hour")
            XCTAssertTrue(album.waitForExistence(timeout: 20))
            album.tap()
            let song = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Blue Hour Track 01")).firstMatch
            XCTAssertTrue(song.waitForExistence(timeout: 10))
            for _ in 0..<4 where !song.isHittable { drag(app, from: 0.7, to: 0.5) }
            song.tap()
            let title = app.buttons["Open Now Playing"].firstMatch
            XCTAssertTrue(title.waitForExistence(timeout: 15))
            XCTAssertTrue((title.value as? String)?.hasPrefix("Blue Hour Track 01") == true)

            app.buttons["Libraries"].firstMatch.tap()
            XCTAssertTrue(song.waitForNonExistence(timeout: 5))
            let column = try XCTUnwrap(app.verticalTabColumn(in: window), direction)
            for label in ["Open Now Playing", "Pause", "Next track", "Stop music"] {
                let control = app.buttons[label].firstMatch
                XCTAssertTrue(control.waitForExistence(timeout: 5) && control.isHittable, label)
                assertClear(control, of: column, window: window, context: "\(label) \(direction)")
                XCTAssertTrue(window.contains(control.frame), "\(label) clipped in \(direction)")
            }
            checkpoint("duo-music-\(direction)")
            app.buttons["Next track"].firstMatch.tap()
            let second = NSPredicate(format: "label == %@ AND value BEGINSWITH %@", "Open Now Playing", "Blue Hour Track 02")
            XCTAssertTrue(app.buttons.matching(second).firstMatch.waitForExistence(timeout: 5))
            app.buttons["Stop music"].firstMatch.tap()
            XCTAssertTrue(title.waitForNonExistence(timeout: 5))
        }
    }

    @MainActor
    private func browseDetailPlayback(orientation: String?, expectLandscape: Bool) throws {
        continueAfterFailure = false
        let label = orientation ?? "portrait"
        try rewindEpisode()
        let earlierReports = try playbackReports().count
        let app = try launchBrowse("jellyfin", orientation: orientation, throughProxy: true)
        defer { app.terminate() }

        let card = titleButton(app, "Atlas Station")  // The episode that starts four minutes in.
        XCTAssertTrue(card.waitForExistence(timeout: 30), "Home card (\(label))")
        let window = try waitForWindow(app, landscape: expectLandscape, context: label)
        let column = try XCTUnwrap(app.verticalTabColumn(in: window), "vertical bar (\(label))")
        XCTAssertLessThan(column.width, 100, "a vertical column, not a bottom bar (\(label))")

        // Home: headers, View All and every whole card stay in the content region.
        for header in ["Continue Watching", "Next Up"] {
            let element = app.staticTexts[header]
            XCTAssertTrue(element.waitForExistence(timeout: 5), "\(header) (\(label))")
            assertClear(element, of: column, window: window, context: "\(header) \(label)")
        }
        XCTAssertTrue(card.isHittable, "first card hittable (\(label))")
        checkpoint("duo-home-\(label)")
        let top = app.staticTexts["Continue Watching"].firstMatch, start = top.frame.minY
        try checkWideRail(in: app, column: column, window: window, label: label)
        // Lower rails hold other Atlas Station cards, so go all the way back to the first rail. It
        // counts as hittable while still under the title, so compare its position instead.
        // Short drags: a long one at the top pulls to refresh and empties the rails.
        func atTop() -> Bool { top.exists && top.frame.minY >= start - 1 }
        for _ in 0..<16 where !atTop() { drag(app, from: 0.4, to: 0.65) }
        XCTAssertTrue(atTop() && card.isHittable, "back at the top of Home (\(label))")
        // The Settings toolbar item sits in the column, never over a card.
        let settings = app.buttons["Settings"].firstMatch
        XCTAssertTrue(settings.exists && settings.isHittable, "Settings toolbar item (\(label))")
        XCTAssertTrue(column.insetBy(dx: -4, dy: 0).contains(CGPoint(x: settings.frame.midX,
                                                                     y: settings.frame.midY)),
                      "Settings lives in the column (\(label))")

        // Detail: one title, the prominent Resume capsule and the circles, clear of the column.
        card.tap()
        let title = app.staticTexts["Synthetic fixture S01E03."].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10), "episode detail (\(label))")
        let resume = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Resume")).firstMatch
        XCTAssertTrue(resume.waitForExistence(timeout: 5), "Resume capsule (\(label))")
        XCTAssertTrue(resume.isHittable, "Resume hittable (\(label))")
        assertClear(title, of: column, window: window, context: "summary \(label)")
        assertClear(resume, of: column, window: window, context: "Resume \(label)")
        checkpoint("duo-detail-\(label)")
        let resumed = Date()
        resume.tap()
        try checkPlaybackAndClose(in: app, resumed: resumed, earlierReports: earlierReports, context: label)
        try waitForWindow(app, landscape: expectLandscape, context: "return to detail \(label)")
        XCTAssertTrue(title.waitForExistence(timeout: 5) && resume.isHittable, "returned to the episode (\(label))")
    }

    /// XCTest can wait a minute for the rotation's animations before or after any tap (#704). The film
    /// plays on meanwhile and the controls hide after five seconds, so nothing here counts on them
    /// still being there.
    @MainActor
    private func checkPlaybackAndClose(in app: XCUIApplication, resumed: Date, earlierReports: Int,
                                       context: String) throws {
        let surface = app.descendants(matching: .any)["playback.surface"].firstMatch
        let pause = app.buttons["Pause"].firstMatch
        XCTAssertTrue(surface.waitForExistence(timeout: 45), "player opens (\(context))")
        var playing = false
        for _ in 0..<20 where !playing {
            playing = pause.waitForExistence(timeout: 2)
            if !playing { app.revealPlayerControls() }
        }
        XCTAssertTrue(playing, "playing (\(context))")
        try waitForWindow(app, landscape: true, context: "player rotation \(context)")

        // Where the player started, from its first report to the server. No wait can change that. A
        // report sent before the player has moved to the resume point says about zero, so skip those.
        var started: Int?
        for _ in 0..<20 where started == nil {
            started = try playbackReports().dropFirst(earlierReports).compactMap(\.position).first { $0 > 30 }
            if started == nil { usleep(500_000) }
        }
        let origin = try XCTUnwrap(started, "the player reports its position (\(context))")
        XCTAssertTrue((230...260).contains(origin), "resume the episode (\(context)): started at \(origin)s, not 240s")

        // The clock on screen, read before the first tap. After a long wait the film may be further
        // on, but never by more than the time since Resume.
        var start: Int?, allowed = 320...400
        for _ in 0..<20 {
            start = app.visiblePlaybackRemainingSeconds
            allowed = min(320, 355 - Int(Date().timeIntervalSince(resumed)))...400
            if let start, allowed.contains(start) { break }
            if start == nil { app.revealPlayerControls() }
            usleep(500_000)
        }
        let left = try XCTUnwrap(start, "remaining time (\(context))")
        XCTAssertTrue(allowed.contains(left), "the clock shows the resumed episode (\(context)): \(left)s left, not \(allowed)")

        let play = app.buttons["Play"].firstMatch
        press("Pause", in: app, context: context) { play.waitForExistence(timeout: 2) }
        // The controls stay while the player is paused.
        let window = try waitForWindow(app, landscape: true, context: "player \(context)")
        let close = app.buttons["Close"].firstMatch
        for element in [play, close, app.sliders["playback.timeline"]] {
            XCTAssertTrue(element.exists, "missing \(element) (\(context))")
            XCTAssertTrue(window.contains(element.frame), "\(element.label) inside window (\(context))")
            XCTAssertTrue(element.isHittable, "\(element.label) hittable (\(context))")
        }
        let first = try app.playbackRemainingSeconds()
        checkpoint("duo-player-\(context)")
        play.tap()
        var second = first
        for _ in 0..<10 where second >= first {
            usleep(500_000)
            if let now = app.visiblePlaybackRemainingSeconds { second = now } else { app.revealPlayerControls() }
        }
        XCTAssertLessThan(second, first, "playhead advances (\(context)): \(first)s → \(second)s")
        press("Close", in: app, context: context) { surface.waitForNonExistence(timeout: 2) }
    }

    /// Taps a player control on freshly shown controls, which stay for five seconds. If the reveal and
    /// the tap took less than that, the control was there and has to work. Otherwise XCTest waited for
    /// animations and the controls may have hidden first, so try again.
    @MainActor
    private func press(_ name: String, in app: XCUIApplication, context: String, until done: () -> Bool) {
        let timeline = app.sliders["playback.timeline"].firstMatch
        for _ in 0..<6 {
            _ = timeline.waitForNonExistence(timeout: 8)
            let revealed = Date()
            app.revealPlayerControls()
            guard app.buttons[name].firstMatch.waitForExistence(timeout: 2) else { continue }
            app.tapPlayerControl(name)
            let quick = Date().timeIntervalSince(revealed) < 5
            if done() { return }
            XCTAssertFalse(quick, "\(name) ignores a tap (\(context))")
        }
        XCTFail("\(name) has no effect (\(context))")
    }

    private struct PlaybackReport: Decodable {
        let path: String
        let position: Int?
    }

    /// The playback reports Jellyfin got through the fault proxy in this whole run, oldest first.
    @MainActor
    private func playbackReports() throws -> [PlaybackReport] {
        let list = try XCTUnwrap(URL(string: fixtureServerValue("FAULTS", "jellyfin") + "/__requests"))
        return try JSONDecoder().decode([PlaybackReport].self, from: fetch(list).body)
            .filter { $0.path.contains("/Sessions/Playing") }
    }

    /// Puts the episode these tests share back to four minutes in, so one test cannot move the next
    /// one's starting point.
    @MainActor
    private func rewindEpisode() throws {
        XCUIApplication().terminate() // A failed test can leave the player running and saving its position.
        let arguments = try fixtureServerValue("ARGS", "jellyfin").split(separator: " ").map(String.init)
        func value(_ name: String) throws -> String {
            arguments[try XCTUnwrap(arguments.firstIndex(of: "--fixture-server-\(name)")) + 1]
        }
        struct Episode: Decodable {
            struct Progress: Decodable { let PlaybackPositionTicks: Int }
            let Id: String, Name: String, SeriesName: String?, UserData: Progress
        }
        struct Page: Decodable { let Items: [Episode] }
        let items = try value("url") + "/Users/" + value("user") + "/Items"
        let headers = ["Authorization": "MediaBrowser Token=\"\(try value("token"))\"", "Content-Type": "application/json"]
        let list = try XCTUnwrap(URL(string: items + "?Recursive=true&IncludeItemTypes=Episode"))
        func episode() throws -> Episode {
            try XCTUnwrap(JSONDecoder().decode(Page.self, from: fetch(list, headers: headers).body).Items
                .first { $0.SeriesName == "Atlas Station" && $0.Name.contains("S01E03") }, "Atlas Station S01E03")
        }
        let position = 240 * 10_000_000
        let progress = try XCTUnwrap(URL(string: items + "/" + episode().Id + "/UserData"))
        let answer = fetch(progress, posting: try JSONEncoder().encode(["PlaybackPositionTicks": position]), headers: headers)
        XCTAssertTrue((200..<300).contains(answer.status ?? 0), "the server accepts the position")
        XCTAssertEqual(try episode().UserData.PlaybackPositionTicks, position, "the episode starts four minutes in")
    }

    // MARK: - Folded Settings sheet

    /// The folded Settings sheet keeps its vertical bar, like Apple's single-button sheets
    /// (Settings ▸ Apple Account sign-in): the close button sits in a narrow trailing column, not
    /// in a horizontal header that pushes the status bar onto the presenter's title.
    @MainActor
    func testFoldedSettingsSheetKeepsTheVerticalBar() throws {
        let app = try launchBrowse("plex", orientation: nil)
        defer { app.terminate() }
        let settings = app.buttons["Settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 15), "Settings toolbar item")
        settings.tap()
        let backend = app.staticTexts["Backend"].firstMatch
        XCTAssertTrue(backend.waitForExistence(timeout: 10), "Settings sheet")
        let close = app.buttons["Close"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 5) && close.isHittable, "sheet close button")
        let window = try waitForWindow(app, landscape: false, context: "folded Settings")
        XCTAssertGreaterThan(close.frame.midX, window.midX, "close button on the trailing side")
        // In a horizontal header the form spans the full sheet width under the close button; in
        // the vertical bar the form ends before the column.
        let segment = app.buttons["Emby"].firstMatch
        XCTAssertTrue(segment.exists, "backend picker")
        XCTAssertLessThanOrEqual(segment.frame.maxX, close.frame.minX + 0.5,
                                 "form \(segment.frame) clears the sheet's column (close \(close.frame))")
        checkpoint("duo-settings-sheet-portrait")
        close.tap()
        XCTAssertTrue(app.staticTexts["Continue Watching"].waitForExistence(timeout: 5), "back on Home")
    }

    // MARK: - Helpers

    @MainActor
    private func launchBrowse(_ backend: String, orientation: String?, throughProxy: Bool = false,
                              _ route: String...) throws -> XCUIApplication {
        let app = try fixtureServerApp(backend, ["--ui-testing-capture"] + route
            + (orientation.map { ["--ui-testing-orientation", $0] } ?? []))
        if throughProxy {
            let proxy = try fixtureServerValue("FAULTS", backend)
            let rules = fetch(try XCTUnwrap(URL(string: proxy + "/__faults")), posting: Data("[]".utf8))
            XCTAssertEqual(rules.status, 204, "the proxy passes everything on")
            app.launchArguments[try XCTUnwrap(app.launchArguments.firstIndex(of: "--fixture-server-url")) + 1] = proxy
        }
        app.launch()
        return app
    }

    /// Scrolls between two heights, as fractions of the screen. A whole swipe can carry a rail past
    /// the short landscape screen, and `swipeDown` does nothing in landscape-right.
    @MainActor
    private func drag(_ app: XCUIApplication, from: CGFloat, to: CGFloat) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: from))
        start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: to)),
                    withVelocity: .slow, thenHoldForDuration: 0.2)
    }

    /// The film rail is wider than the folded screen, so one card is cut off at the column.
    @MainActor
    private func checkWideRail(in app: XCUIApplication, column: CGRect, window: CGRect, label: String) throws {
        let viewAll = app.buttons["View all Recently Added Movies"]
        let cards = app.scrollViews.matching(NSPredicate(format: "identifier BEGINSWITH %@", "labstream.home.rail."))
            .containing(NSPredicate(format: "label BEGINSWITH %@", "Fen Light")).firstMatch
            .buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "labstream.home."))
        for _ in 0..<16 where !(viewAll.exists && viewAll.isHittable && cards.firstMatch.exists
            && cards.firstMatch.frame.maxY <= window.maxY) {
            drag(app, from: 0.7, to: 0.5)
        }
        XCTAssertTrue(viewAll.isHittable, "View All (\(label))")
        assertClear(viewAll, of: column, window: window, context: "View All \(label)")
        let all = cards.allElementsBoundByIndex
        let wholeCards = all.filter { clears($0.frame, of: column, window: window) }
        XCTAssertGreaterThanOrEqual(wholeCards.count, 3, "at least 3 whole cards (\(label))")
        checkpoint("duo-rail-\(label)")
        // A card clipped at the content edge must not take taps through the column's empty
        // stretch (between the toolbar items and the tab capsule). Tap there and stay on Home.
        // (XCUI's `isHittable` uses accessibility hit testing, which ignores the clip, so the
        // check is a real tap.)
        guard let cue = all.first(where: { column.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }) else { return }
        let point = CGPoint(x: cue.frame.midX, y: cue.frame.midY)
        let onControl = app.buttons.allElementsBoundByIndex.contains {
            !$0.identifier.hasPrefix("labstream.home.") && $0.frame.insetBy(dx: -6, dy: -6).contains(point)
        }
        guard !onControl else { return }
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap()
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertTrue(viewAll.isHittable, "a tap on the column over the clipped card stays on Home (\(label))")
    }

    private func clears(_ frame: CGRect, of column: CGRect, window: CGRect) -> Bool {
        column.midX > window.midX ? frame.maxX <= column.minX + 0.5 : frame.minX >= column.maxX - 0.5
    }

    @MainActor
    private func assertClear(_ element: XCUIElement, of column: CGRect, window: CGRect, context: String) {
        guard element.exists else { return XCTFail("\(context) missing") }
        XCTAssertTrue(clears(element.frame, of: column, window: window),
                      "\(context) \(element.frame) clears the column \(column)")
    }

}
