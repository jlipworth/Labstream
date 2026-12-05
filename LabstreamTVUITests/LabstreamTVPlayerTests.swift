import XCTest

/// TVUI-024/TVUI-025 player-chrome remote-input coverage against the deterministic local-file
/// player fixture (`--ui-testing-fixture player`). The app-side evidence recorder logs every
/// window press, focus update, and SwiftUI command receipt with `TVEvidence:` /
/// `TVPlayerEvidence:` prefixes for post-run log analysis.
@MainActor
final class LabstreamTVPlayerTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// Bounded agent evidence path: prove local playback accepts a semantic remote reveal, then
    /// close playback so Xcode can finalize the result bundle without an active media session.
    func testBasicPlaybackRevealAndExit() throws {
        let app = launchPlayerFixture()
        try awaitAutoHide(app)

        XCUIRemote.shared.press(.down)
        let timeline = app.buttons["tv.player.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 4),
                      "directional press should reveal hidden playback chrome")
        attachScreen(named: "basic playback chrome revealed", app: app)

        try awaitAutoHide(app)
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(app.staticTexts["tv.fixture.player.closed"].waitForExistence(timeout: 4),
                      "bounded playback evidence must close the local player")
        app.terminate()
    }

    /// Play/Pause on hidden chrome must toggle exactly once and reveal the chrome. There is
    /// no on-screen Play/Pause to read anymore; the paused proof is that paused chrome pins
    /// itself visible past the 5s auto-hide window.
    func testPlayPausePressPausesAndRevealsHiddenChrome() throws {
        let app = launchPlayerFixture()
        try awaitAutoHide(app)

        XCUIRemote.shared.press(.playPause)
        let timeline = app.buttons["tv.player.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 4),
                      "Play/Pause should reveal chrome")
        // Playing chrome hides again within ~5s; paused chrome must not.
        sleep(7)
        XCTAssertTrue(timeline.exists,
                      "paused chrome should pin itself visible (playback did not pause?)")
    }

    /// Revealed chrome must give deterministic initial focus to the timeline and allow
    /// remote traversal into EVERY player menu the fixture offers; closing each menu
    /// must restore focus to its originating button. The local fixture has no Quality menu
    /// (no server reload available); Quality is covered by live-Plex validation.
    func testRevealedChromeReachesMenusAndRestoresFocus() throws {
        let app = launchPlayerFixture()
        try awaitAutoHide(app)

        XCUIRemote.shared.press(.down)
        let timeline = app.buttons["tv.player.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 4))
        XCTAssertTrue(waitForFocus(timeline), "revealed chrome should focus the timeline")

        // Up moves from the timeline into the menu strip. The full-width timeline gives the
        // engine latitude on WHICH strip button it enters, so walk Left to the strip's start.
        XCUIRemote.shared.press(.up)
        let firstMenu = app.buttons["Subtitles"]
        XCTAssertTrue(firstMenu.waitForExistence(timeout: 3))
        for _ in 0..<5 where !firstMenu.hasFocus {
            XCUIRemote.shared.press(.left)
            if waitForFocus(firstMenu, timeout: 1) { break }
        }

        // Strip order in the fixture (Quality absent): open and close every menu, moving
        // right one button at a time. Auto-hide never fires while a menu is open, and the
        // strip stays visible between menus because closing restores focus into the strip.
        let menus = ["Subtitles", "Audio", "Chapters", "Speed", "Stats"]
        for (index, title) in menus.enumerated() {
            let button = app.buttons[title]
            XCTAssertTrue(button.waitForExistence(timeout: 3), "\(title) button should exist")
            XCTAssertTrue(waitForFocus(button), "menu strip focus should reach \(title)")

            XCUIRemote.shared.press(.select)
            XCTAssertTrue(app.buttons["Close menu"].waitForExistence(timeout: 3),
                          "\(title) menu should open")
            attachScreen(named: "\(title) menu", app: app)

            XCUIRemote.shared.press(.menu)
            XCTAssertTrue(button.waitForExistence(timeout: 3),
                          "closing \(title) should return to the chrome, not exit playback")
            XCTAssertTrue(waitForFocus(button),
                          "closing \(title) should restore focus to its button")

            if index < menus.count - 1 {
                XCUIRemote.shared.press(.right)
            }
        }
    }

    /// Every remote command must reveal the chrome FROM THE HIDDEN STATE — each press gets a
    /// confirmed fresh auto-hide first, so no press is tested against already-visible chrome.
    /// Play/Pause runs last: it pauses playback, and paused chrome pins itself visible.
    func testHiddenChromeEvidenceSweep() throws {
        let app = launchPlayerFixture()
        try awaitAutoHide(app)
        attachScreen(named: "chrome hidden", app: app)

        let timeline = app.buttons["tv.player.timeline"]
        // Side presses additionally perform an instant ±10s skip by design; every press
        // must still reveal the chrome from a confirmed hidden state.
        for press in [XCUIRemote.Button.right, .left, .up, .down, .select] {
            XCUIRemote.shared.press(press)
            XCTAssertTrue(timeline.waitForExistence(timeout: 4),
                          "\(press) on hidden chrome should reveal it")
            let hidden = expectation(for: NSPredicate(format: "exists == false"),
                                     evaluatedWith: timeline)
            wait(for: [hidden], timeout: 12)
        }

        XCUIRemote.shared.press(.playPause)
        XCTAssertTrue(timeline.waitForExistence(timeout: 4),
                      "Play/Pause on hidden chrome should pause and reveal")
        attachScreen(named: "after hidden-chrome press sweep", app: app)
    }

    /// TVUI-004 regression guard: drives the real Search tab (the browse fixture hosts the
    /// production RootView/SearchView) with remote presses only: move down onto the system
    /// search keyboard, Select a letter, and require the letter to land in the query.
    func testLiveSearchTabSystemKeyboardInsertsLetter() throws {
        let app = makeBrowseApp()
        app.launch()
        XCTAssertTrue(app.staticTexts["The Long Orbit"].waitForExistence(timeout: 5))

        // Launch focus starts in the tab bar; walking Right moves Home → Libraries → Search
        // (tvOS tab bars switch selection on focus).
        XCUIRemote.shared.press(.right)
        XCUIRemote.shared.press(.right)
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5),
                      "focusing the Search tab should mount the system search field")

        // tvOS reports focus on the keyboard as a whole, not on the highlighted key.
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        for _ in 0..<3 where !keyboard.hasFocus {
            XCUIRemote.shared.press(.down)
            usleep(600_000)
        }
        XCTAssertTrue(keyboard.hasFocus, "Down should reach the keyboard row")
        attachScreen(named: "live search keyboard", app: app)

        XCUIRemote.shared.press(.select)
        let inserted = expectation(for: NSPredicate(format: "value.length > 0 AND value != %@",
                                                    "Movies, shows, music…"),
                                   evaluatedWith: field)
        if XCTWaiter().wait(for: [inserted], timeout: 4) != .completed {
            let dump = XCTAttachment(string: app.debugDescription)
            dump.name = "live search hierarchy at failure"
            dump.lifetime = .keepAlways
            add(dump)
            attachScreen(named: "live search after letter select", app: app)
            XCTFail("keyboard Select should insert a letter into the live search field; "
                    + "value is '\(String(describing: field.value))'")
        }
    }

    /// The Chapters menu must open with the remote on the current chapter, not on whichever
    /// card is leftmost (found on a physical Apple TV, 2026-11-14). Jump to the last fixture
    /// chapter, reopen the menu, and require that card to hold focus.
    func testChaptersMenuOpensOnTheCurrentChapter() throws {
        let app = launchPlayerFixture()
        let timeline = app.buttons["tv.player.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 25), "player chrome")
        let late = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Late")).firstMatch

        try openChaptersMenu(app)
        XCTAssertTrue(late.waitForExistence(timeout: 3), "Late chapter card")
        for _ in 0..<4 where !late.hasFocus {
            XCUIRemote.shared.press(.right)
            if waitForFocus(late, timeout: 1) { break }
        }
        XCTAssertTrue(late.hasFocus, "focus should reach the Late card")
        XCUIRemote.shared.press(.select)
        sleep(2)
        if app.buttons["Close menu"].exists { XCUIRemote.shared.press(.menu) }
        sleep(1)

        try openChaptersMenu(app)
        XCTAssertTrue(late.waitForExistence(timeout: 3), "Late chapter card after reopening")
        XCTAssertTrue(waitForFocus(late, timeout: 4),
                      "reopened Chapters menu should focus the current chapter")
        attachScreen(named: "chapters focus on current", app: app)
        XCUIRemote.shared.press(.menu)
    }

    /// Holding Right on the timeline must keep scrubbing, not move one 10-second step and
    /// stop (found on a physical Apple TV, 2026-11-14, #458). A three-second hold has to
    /// travel well past what a single press does.
    func testHoldingRightOnTheTimelineKeepsScrubbing() throws {
        let app = launchPlayerFixture()
        let timeline = app.buttons["tv.player.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 25), "player chrome")
        if !timeline.exists { XCUIRemote.shared.press(.down) }
        XCUIRemote.shared.press(.playPause)   // paused chrome stays visible
        XCTAssertTrue(timeline.waitForExistence(timeout: 4), "chrome revealed")
        XCTAssertTrue(waitForFocus(timeline, timeout: 4), "timeline should hold focus")
        let before = clockSeconds(timeline.value)

        XCUIRemote.shared.press(.right, forDuration: 3)
        sleep(1)
        let held = clockSeconds(timeline.value)
        attachScreen(named: "timeline after holding right", app: app)
        XCTAssertGreaterThanOrEqual(held - before, 60,
                                    "a 3s hold moved the draft only \(held - before)s")

        // Releasing must stop the scrub.
        sleep(2)
        XCTAssertEqual(clockSeconds(timeline.value), held, "scrub kept going after release")

        XCUIRemote.shared.press(.left, forDuration: 2)
        sleep(1)
        XCTAssertLessThan(clockSeconds(timeline.value), held, "holding Left should scrub back")
        XCUIRemote.shared.press(.menu)
    }

    /// Skip Intro must take remote focus when it appears (one Select skips, wherever focus
    /// was), keep it through the chrome auto-hide, and be reachable with a single Up from ANY
    /// menu-strip button — not only from the trailing buttons under it (Siri Remote report,
    /// 2026-12: Up from the leading strip buttons was dead).
    func testSkipIntroTakesFocusAndIsReachableFromAnyStripButton() throws {
        let app = launchPlayerFixture(extraArguments: [
            "--ui-testing-player-skip-marker",
            // Pin the user preference: an earlier run may have set Skip Intro to automatic.
            "-playerSkipIntroMode", "manual",
        ])
        let skip = app.buttons["playback.skipMarker"]
        XCTAssertTrue(skip.waitForExistence(timeout: 25), "Skip Intro should appear")
        XCTAssertTrue(waitForFocus(skip, timeout: 5), "Skip Intro should take focus on appearance")

        // The playing chrome auto-hides; the Skip button stays on screen and keeps focus.
        let timeline = app.buttons["tv.player.timeline"]
        let hidden = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: timeline)
        wait(for: [hidden], timeout: 12)
        XCTAssertTrue(skip.exists, "Skip Intro stays visible with the chrome hidden")
        XCTAssertTrue(waitForFocus(skip, timeout: 2), "chrome auto-hide must not steal focus from Skip Intro")
        attachScreen(named: "skip intro focused, chrome hidden", app: app)

        // Pause (paused chrome pins itself visible), then walk down into the menu strip.
        XCUIRemote.shared.press(.playPause)
        XCTAssertTrue(timeline.waitForExistence(timeout: 4), "Play/Pause should reveal chrome")
        XCTAssertTrue(waitForFocus(skip, timeout: 2), "revealing the chrome keeps focus on Skip Intro")
        let firstMenu = app.buttons["Subtitles"]
        for _ in 0..<4 where !anyStripButtonFocused(app) {
            XCUIRemote.shared.press(.down)
            usleep(600_000)
        }
        if timeline.hasFocus { XCUIRemote.shared.press(.up) }
        for _ in 0..<6 where !firstMenu.hasFocus {
            XCUIRemote.shared.press(.left)
            if waitForFocus(firstMenu, timeout: 1) { break }
        }
        XCTAssertTrue(firstMenu.hasFocus, "focus should reach the leading strip button")

        // The bug: Up from the leading strip button never reached the trailing-pinned Skip.
        XCUIRemote.shared.press(.up)
        XCTAssertTrue(waitForFocus(skip, timeout: 3), "Up from the leading strip button should reach Skip Intro")
        attachScreen(named: "skip intro reached from leading strip button", app: app)

        XCUIRemote.shared.press(.select)
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: skip)
        wait(for: [gone], timeout: 5)
        XCTAssertTrue(waitForFocus(timeline, timeout: 4), "after skipping, focus should return to the timeline")
        XCUIRemote.shared.press(.menu)
    }

    /// The failure card (Retry / Close / Report a problem) must take focus when it appears and
    /// be reachable with a single Up from ANY strip button, including the trailing ones whose
    /// vertical projection misses the centered card (Siri Remote report, 2026-12).
    func testFailureCardTakesFocusAndIsReachableFromAnyStripButton() throws {
        let app = launchPlayerFixture(extraArguments: ["--ui-testing-player-failed"])
        let retry = app.buttons["playback.retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 25), "failure card should appear")
        XCTAssertTrue(waitForFocus(retry, timeout: 5), "Retry should take focus on appearance")
        attachScreen(named: "failure card retry focused", app: app)

        // Failure pins the chrome; walk down out of the card into the strip, then to its end.
        let timeline = app.buttons["tv.player.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 4), "failure keeps the chrome visible")
        for _ in 0..<6 where !anyStripButtonFocused(app) {
            XCUIRemote.shared.press(.down)
            usleep(600_000)
        }
        if timeline.hasFocus { XCUIRemote.shared.press(.up) }
        let lastMenu = app.buttons["Stats"]
        for _ in 0..<6 where !lastMenu.hasFocus {
            XCUIRemote.shared.press(.right)
            if waitForFocus(lastMenu, timeout: 1) { break }
        }
        XCTAssertTrue(lastMenu.hasFocus, "focus should reach the trailing strip button")

        XCUIRemote.shared.press(.up)
        let cardButtons = [retry, app.buttons["playback.failure.close"], app.buttons["playback.report"]]
        let reached = expectation(for: NSPredicate { _, _ in cardButtons.contains { $0.exists && $0.hasFocus } },
                                  evaluatedWith: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [reached], timeout: 3), .completed,
                       "Up from the trailing strip button should reach the failure card")
        attachScreen(named: "failure card reached from trailing strip button", app: app)
        XCUIRemote.shared.press(.menu)
    }

    private func anyStripButtonFocused(_ app: XCUIApplication) -> Bool {
        ["Subtitles", "Audio", "Chapters", "Speed", "Stats", "Quality"]
            .contains { app.buttons[$0].exists && app.buttons[$0].hasFocus }
            || app.buttons["tv.player.timeline"].hasFocus
    }

    private func clockSeconds(_ value: Any?) -> Int {
        let parts = (value as? String ?? "").split(separator: ":").compactMap { Int($0) }
        return parts.reduce(0) { $0 * 60 + $1 }
    }

    private func openChaptersMenu(_ app: XCUIApplication) throws {
        let timeline = app.buttons["tv.player.timeline"]
        if !timeline.exists { XCUIRemote.shared.press(.down) }
        XCTAssertTrue(timeline.waitForExistence(timeout: 4), "chrome revealed")
        let chapters = app.buttons["Chapters"]
        if !chapters.hasFocus {
            if !waitForFocus(timeline, timeout: 2) { XCUIRemote.shared.press(.down) }
            XCUIRemote.shared.press(.up)
            XCTAssertTrue(chapters.waitForExistence(timeout: 3))
            for _ in 0..<5 where !app.buttons["Subtitles"].hasFocus && !chapters.hasFocus {
                XCUIRemote.shared.press(.left)
                usleep(400_000)
            }
            for _ in 0..<5 where !chapters.hasFocus {
                XCUIRemote.shared.press(.right)
                if waitForFocus(chapters, timeout: 1) { break }
            }
        }
        XCTAssertTrue(chapters.hasFocus, "menu strip focus should reach Chapters")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.buttons["Close menu"].waitForExistence(timeout: 3), "Chapters menu should open")
    }

    private func makeBrowseApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--ui-testing-backend", "plex",
                               "--ui-testing-fixture", "browse"]
        app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
        return app
    }

    private func launchPlayerFixture(extraArguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        // The exhaustive player suite is an evidence lane. Ordinary Debug and the small PR
        // smoke plan intentionally do not install the UIWindow event-method swizzle.
        app.launchArguments = ["--ui-testing", "--ui-testing-fixture", "player",
                               "--tv-input-evidence"] + extraArguments
        app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
        app.launch()
        return app
    }

    /// Waits for the chrome to be visible (playing state) and then auto-hide.
    private func awaitAutoHide(_ app: XCUIApplication) throws {
        let timeline = app.buttons["tv.player.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 25),
                      "player chrome should appear in playing state")
        let hidden = expectation(for: NSPredicate(format: "exists == false"),
                                 evaluatedWith: timeline)
        wait(for: [hidden], timeout: 12)
    }

    /// Focus settles asynchronously after an XCUIRemote press; poll instead of reading
    /// `hasFocus` immediately.
    private func waitForFocus(_ element: XCUIElement, timeout: TimeInterval = 3) -> Bool {
        let focused = expectation(for: NSPredicate(format: "hasFocus == true"),
                                  evaluatedWith: element)
        return XCTWaiter().wait(for: [focused], timeout: timeout) == .completed
    }
}
