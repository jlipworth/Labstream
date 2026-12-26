import XCTest

/// #331: on tvOS the Stats summary needs no focus, but See more, the section picker, and Show
/// less must all be reachable with the Siri Remote. Runs against the local player fixture with
/// a synthetic Stats scenario.
@MainActor
final class LabstreamTVStatsTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testStatsExpandsAndCollapsesWithTheRemote() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--ui-testing-fixture", "player",
                               "--ui-testing-stats-reset", "--ui-testing-stats-scenario", "encode"]
        app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
        app.launch()

        let timeline = app.buttons["tv.player.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 25), "player chrome")
        if !waitForFocus(timeline, timeout: 2) {
            XCUIRemote.shared.press(.down)
            XCTAssertTrue(waitForFocus(timeline), "timeline focus")
        }
        XCUIRemote.shared.press(.up)
        let stats = app.buttons["Stats"]
        XCTAssertTrue(stats.waitForExistence(timeout: 3))
        for _ in 0..<6 where !stats.hasFocus {
            XCUIRemote.shared.press(.right)
            if waitForFocus(stats, timeout: 1) { break }
        }
        XCTAssertTrue(stats.hasFocus, "menu strip focus should reach Stats")
        XCUIRemote.shared.press(.select)

        XCTAssertTrue(app.descendants(matching: .any)["playback.stats.summary"]
            .waitForExistence(timeout: 5), "compact summary")
        attachScreen(named: "tv-stats-compact", app: app)

        let seeMore = app.buttons["playback.stats.expand"]
        XCTAssertTrue(seeMore.waitForExistence(timeout: 3))
        try moveFocus(to: seeMore, using: .down)
        XCUIRemote.shared.press(.select)

        let sections = app.descendants(matching: .any)["playback.stats.sections"]
        XCTAssertTrue(sections.waitForExistence(timeout: 5), "expanded section picker")
        attachScreen(named: "tv-stats-expanded", app: app)

        let showLess = app.buttons["playback.stats.collapse"]
        XCTAssertTrue(showLess.waitForExistence(timeout: 3))
        try moveFocus(to: showLess, using: .down)
        attachScreen(named: "tv-stats-expanded-scrolled", app: app)
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.buttons["playback.stats.expand"].waitForExistence(timeout: 5),
                      "Show less returns to the compact summary")

        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(stats.waitForExistence(timeout: 3),
                      "closing Stats returns to the chrome, not exit playback")
    }

    /// #668: swapping the views removes the focused button. Focus must move with the swap, and
    /// Back must close Stats, then the player.
    func testStatsKeepsFocusAndBackClosesOnlyStats() throws {
        let app = launchStatsFixture()
        let stats = try openStats(in: app)
        let seeMore = app.buttons["playback.stats.expand"]
        let sections = app.descendants(matching: .any)["playback.stats.sections"]
        let showLess = app.buttons["playback.stats.collapse"]

        try moveFocus(to: seeMore, using: .down)
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(sections.waitForExistence(timeout: 5), "expanded section picker")
        assertFocusInside(sections, in: app)
        attachScreen(named: "tv-stats-see-more-focus", app: app)

        try moveFocus(to: showLess, using: .down)
        XCUIRemote.shared.press(.select)
        assertFocus(seeMore, in: app, "Show less moves focus to See more")
        attachScreen(named: "tv-stats-show-less-focus", app: app)

        XCUIRemote.shared.press(.menu)
        assertFocus(stats, in: app, "Back from the compact view returns to the Stats button")
        XCTAssertFalse(seeMore.exists, "Stats is closed")

        // The expanded choice is remembered, and Back works from it too.
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(seeMore.waitForExistence(timeout: 5))
        try moveFocus(to: seeMore, using: .down)
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(sections.waitForExistence(timeout: 5))
        XCUIRemote.shared.press(.menu)
        assertFocus(stats, in: app, "Back from the expanded view returns to the Stats button")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(sections.waitForExistence(timeout: 5), "Stats reopens expanded")

        // Back straight after the swap, without waiting for focus to settle.
        try moveFocus(to: showLess, using: .down)
        XCUIRemote.shared.press(.select)
        XCUIRemote.shared.press(.menu)
        assertFocus(stats, in: app, "Back during the swap closes only Stats")

        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(app.buttons["Reopen Player"].waitForExistence(timeout: 5),
                      "Back with no menu open closes the player")
    }

    /// #668: Back must close only the menu even when nothing has focus. The fixture disables the
    /// menu's controls, because a real menu loses focus too briefly to test reliably.
    func testBackClosesOnlyTheMenuWhenNothingHasFocus() throws {
        let app = launchStatsFixture(extraArguments: ["--ui-testing-player-menu-unfocused"])
        let stats = try openStats(in: app)
        let focused = app.descendants(matching: .any)
            .matching(NSPredicate(format: "hasFocus == true")).firstMatch
        XCTAssertTrue(focused.waitForNonExistence(timeout: 3), "the open menu has no focused control")
        attachScreen(named: "tv-stats-nothing-focused", app: app)

        XCUIRemote.shared.press(.menu)
        assertFocus(stats, in: app, "Back with nothing focused returns to the Stats button")
        XCTAssertFalse(app.buttons["playback.stats.expand"].exists, "Stats is closed")

        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(app.buttons["Reopen Player"].waitForExistence(timeout: 5),
                      "Back with no menu open closes the player")
    }

    private func launchStatsFixture(extraArguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--ui-testing-fixture", "player",
                               "--ui-testing-stats-reset", "--ui-testing-stats-scenario", "encode"]
            + extraArguments
        app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
        app.launch()
        return app
    }

    private func openStats(in app: XCUIApplication) throws -> XCUIElement {
        let timeline = app.buttons["tv.player.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 25), "player chrome")
        if !waitForFocus(timeline, timeout: 2) {
            XCUIRemote.shared.press(.down)
            XCTAssertTrue(waitForFocus(timeline), "timeline focus")
        }
        XCUIRemote.shared.press(.up)
        let stats = app.buttons["Stats"]
        XCTAssertTrue(stats.waitForExistence(timeout: 3))
        try moveFocus(to: stats, using: .right)
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.buttons["playback.stats.expand"].waitForExistence(timeout: 5), "compact summary")
        return stats
    }

    /// The system reports focus on one segment, not on the picker that carries the identifier.
    private func assertFocusInside(_ container: XCUIElement, in app: XCUIApplication) {
        let inside = expectation(for: NSPredicate { _, _ in
            let focused = app.descendants(matching: .any)
                .matching(NSPredicate(format: "hasFocus == true")).firstMatch
            guard container.exists, focused.exists else { return false }
            return container.frame.insetBy(dx: -20, dy: -20)
                .contains(CGPoint(x: focused.frame.midX, y: focused.frame.midY))
        }, evaluatedWith: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [inside], timeout: 5), .completed,
                       "See more moves focus to the section picker")
    }

    private func moveFocus(to element: XCUIElement, using direction: XCUIRemote.Button) throws {
        for _ in 0..<8 where !element.hasFocus {
            XCUIRemote.shared.press(direction)
            if waitForFocus(element, timeout: 1) { return }
        }
        XCTAssertTrue(element.hasFocus, "focus should reach \(element.identifier)")
    }
}
