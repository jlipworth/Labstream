import XCTest

/// iPhone Duo smoke (credential-free fixtures): browse → detail → playback in folded portrait and
/// both folded-landscape rotations.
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
final class LabstreamMobileDuoUITests: XCTestCase {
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
            let app = launchBrowse(orientation: direction, item: "plex-atlas")
            defer { app.terminate() }
            try waitForWindow(app, landscape: true, context: direction)
            XCTAssertTrue(app.staticTexts["Seasons"].waitForExistence(timeout: 10))
            checkpoint("duo-show-\(direction)")
            assertShowContentFits(in: app, expectsVerticalBar: true)
        }
    }

    @MainActor
    func testFoldedLandscapeMusicControlsClearTheVerticalBar() throws {
        continueAfterFailure = false
        for direction in ["landscape-left", "landscape-right"] {
            let app = XCUIApplication()
            app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
            app.launchArguments = ["--ui-testing", "--ui-testing-backend", "jellyfin",
                                   "--ui-testing-fixture", "browse", "--ui-testing-music",
                                   "--ui-testing-initial-tab", "music", "--ui-testing-orientation", direction]
            app.launch()
            defer { app.terminate() }
            let window = try waitForWindow(app, landscape: true, context: direction)
            let recent = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Night Shift 01")).firstMatch
            XCTAssertTrue(recent.waitForExistence(timeout: 10))
            if !recent.isHittable { app.swipeUp() }
            recent.tap()
            let title = app.buttons["Open Now Playing"].firstMatch
            XCTAssertTrue(title.waitForExistence(timeout: 8))
            XCTAssertTrue((title.value as? String)?.hasPrefix("Night Shift 01") == true)

            app.buttons["Libraries"].firstMatch.tap()
            XCTAssertTrue(recent.waitForNonExistence(timeout: 5))
            let column = try XCTUnwrap(app.verticalTabColumn(in: window), direction)
            for label in ["Open Now Playing", "Pause", "Next track", "Stop music"] {
                let control = app.buttons[label].firstMatch
                XCTAssertTrue(control.waitForExistence(timeout: 5) && control.isHittable, label)
                assertClear(control, of: column, window: window, context: "\(label) \(direction)")
                XCTAssertTrue(window.contains(control.frame), "\(label) clipped in \(direction)")
            }
            checkpoint("duo-music-\(direction)")
            app.buttons["Next track"].firstMatch.tap()
            let second = NSPredicate(format: "label == %@ AND value BEGINSWITH %@", "Open Now Playing", "Night Shift 02")
            XCTAssertTrue(app.buttons.matching(second).firstMatch.waitForExistence(timeout: 5))
            app.buttons["Stop music"].firstMatch.tap()
            XCTAssertTrue(title.waitForNonExistence(timeout: 5))
        }
    }

    @MainActor
    private func browseDetailPlayback(orientation: String?, expectLandscape: Bool) throws {
        continueAfterFailure = false
        let label = orientation ?? "portrait"
        let app = launchBrowse(orientation: orientation)
        defer { app.terminate() }

        let card = app.buttons["labstream.home.fixture-resume.plex-orbit"]
        XCTAssertTrue(card.waitForExistence(timeout: 15), "Home card (\(label))")
        let window = try waitForWindow(app, landscape: expectLandscape, context: label)
        let column = try XCTUnwrap(app.verticalTabColumn(in: window), "vertical bar (\(label))")
        XCTAssertLessThan(column.width, 100, "a vertical column, not a bottom bar (\(label))")

        // Home: headers, View All and every whole card stay in the content region.
        for header in ["Continue Watching", "Recently Added"] {
            let element = app.staticTexts[header]
            XCTAssertTrue(element.waitForExistence(timeout: 5), "\(header) (\(label))")
            assertClear(element, of: column, window: window, context: "\(header) \(label)")
        }
        let viewAll = app.buttons["View all Recently Added"]
        XCTAssertTrue(viewAll.exists, "View All (\(label))")
        assertClear(viewAll, of: column, window: window, context: "View All \(label)")
        XCTAssertTrue(card.isHittable, "first card hittable (\(label))")
        let cards = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@",
                                                     "labstream.home.fixture-resume."))
            .allElementsBoundByIndex
        let wholeCards = cards.filter { clears($0.frame, of: column, window: window) }
        XCTAssertGreaterThanOrEqual(wholeCards.count, 3, "at least 3 whole cards (\(label))")
        // A card clipped at the content edge must not take taps through the column's empty
        // stretch (between the toolbar items and the tab capsule). Tap there and stay on Home.
        // (XCUI's `isHittable` uses accessibility hit testing, which ignores the clip, so the
        // check is a real tap.)
        if let cue = cards.first(where: { column.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }) {
            let point = CGPoint(x: cue.frame.midX, y: cue.frame.midY)
            let onControl = app.buttons.allElementsBoundByIndex.contains {
                !$0.identifier.hasPrefix("labstream.home.") && $0.frame.insetBy(dx: -6, dy: -6).contains(point)
            }
            if !onControl {
                app.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: point.x, dy: point.y)).tap()
                Thread.sleep(forTimeInterval: 1.5)
                XCTAssertTrue(app.staticTexts["Continue Watching"].isHittable,
                              "a tap on the column over the clipped cue card stays on Home (\(label))")
            }
        }
        // The Settings toolbar item sits in the column, never over a card.
        let settings = app.buttons["Settings"].firstMatch
        XCTAssertTrue(settings.exists && settings.isHittable, "Settings toolbar item (\(label))")
        XCTAssertTrue(column.insetBy(dx: -4, dy: 0).contains(CGPoint(x: settings.frame.midX,
                                                                     y: settings.frame.midY)),
                      "Settings lives in the column (\(label))")
        checkpoint("duo-home-\(label)")

        // Detail: one title, the prominent Resume capsule and the circles, clear of the column.
        card.tap()
        let title = app.staticTexts["The Long Orbit"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10), "movie detail (\(label))")
        let resume = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Resume")).firstMatch
        XCTAssertTrue(resume.waitForExistence(timeout: 5), "Resume capsule (\(label))")
        XCTAssertTrue(resume.isHittable, "Resume hittable (\(label))")
        assertClear(title, of: column, window: window, context: "detail title \(label)")
        assertClear(resume, of: column, window: window, context: "Resume \(label)")
        checkpoint("duo-detail-\(label)")
        resume.tap()
        try checkPlaybackAndClose(in: app, context: label)
        try waitForWindow(app, landscape: expectLandscape, context: "return to detail \(label)")
        XCTAssertTrue(title.waitForExistence(timeout: 5) && resume.isHittable, "returned to movie (\(label))")
    }

    @MainActor
    private func checkPlaybackAndClose(in app: XCUIApplication, context: String) throws {
        let surface = app.descendants(matching: .any)["playback.surface"].firstMatch
        let pause = app.buttons["Pause"].firstMatch
        XCTAssertTrue(pause.waitForExistence(timeout: 30) && surface.exists, "playing (\(context))")
        // Pause can appear while the player is rotating. A tap then waits for an
        // animation notification and can outlive the controls’ five-second auto-hide.
        try waitForWindow(app, landscape: true, context: "player rotation \(context)")
        XCTAssertTrue(pause.isHittable, "Pause hittable after rotation (\(context))")
        pause.tap()
        let play = app.buttons["Play"].firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 5), "paused (\(context))")
        let window = try waitForWindow(app, landscape: true, context: "player \(context)")
        let close = app.buttons["Close"].firstMatch
        for element in [play, close, app.sliders["playback.timeline"]] {
            XCTAssertTrue(element.exists, "missing \(element) (\(context))")
            XCTAssertTrue(window.contains(element.frame), "\(element.label) inside window (\(context))")
            XCTAssertTrue(element.isHittable, "\(element.label) hittable (\(context))")
        }
        let first = try app.playbackRemainingSeconds()
        XCTAssertEqual(first, 837, accuracy: 15, "resume The Long Orbit (\(context))")
        checkpoint("duo-player-\(context)")
        let time = app.playbackRemainingTime
        let changed = NSPredicate(format: "exists == true AND label != %@", time.label)
        play.tap()
        let tick = XCTNSPredicateExpectation(predicate: changed, object: time)
        XCTAssertEqual(XCTWaiter().wait(for: [tick], timeout: 5), .completed, "clock moved (\(context))")
        let second = try app.playbackRemainingSeconds()
        XCTAssertLessThan(second, first, "playhead advances (\(context)): \(first)s → \(second)s")
        close.tap()
        XCTAssertTrue(surface.waitForNonExistence(timeout: 10), "player dismissed (\(context))")
    }

    // MARK: - Folded Settings sheet

    /// The folded Settings sheet keeps its vertical bar, like Apple's single-button sheets
    /// (Settings ▸ Apple Account sign-in): the close button sits in a narrow trailing column, not
    /// in a horizontal header that pushes the status bar onto the presenter's title.
    @MainActor
    func testFoldedSettingsSheetKeepsTheVerticalBar() throws {
        let app = launchBrowse(orientation: nil)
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
    private func launchBrowse(orientation: String?, item: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
        app.launchArguments = ["--ui-testing", "--ui-testing-backend", "plex", "--ui-testing-fixture", "browse"]
            + (orientation.map { ["--ui-testing-orientation", $0] } ?? [])
            + (item.map { ["--ui-testing-open-item", $0] } ?? [])
        app.launch()
        return app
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
