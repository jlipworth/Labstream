import XCTest

/// Server-free visionOS journeys using semantic elements only.
/// In-process screenshots are 1×1 on the visionOS simulator, so each
/// `checkpoint` lets a host driver capture the display (see `UITestCheckpoint`).
@MainActor
final class LabstreamVisionFixtureUITests: XCTestCase {
    private func launch(_ arguments: String...) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
        app.launchArguments = ["--ui-testing"] + arguments
        app.launch()
        return app
    }

    func testFixtureHomeOpensDetailAndPlay() {
        let app = launch("--ui-testing-backend", "plex", "--ui-testing-fixture", "browse")
        let item = app.buttons["labstream.home.fixture-resume.plex-orbit"]
        XCTAssertTrue(item.waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["house"].isSelected, "Home tab is selected at launch")
        checkpoint("1-home")
        item.tap()

        XCTAssertTrue(app.staticTexts["Some signals should stay distant."].waitForExistence(timeout: 10),
                      "detail page for the tapped item")
        let play = app.buttons.matching(NSPredicate(format: "label IN %@", ["Play", "Resume"])).firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 10))
        checkpoint("2-detail")
        play.tap()

        let pause = app.buttons["Pause"].firstMatch
        XCTAssertTrue(pause.waitForExistence(timeout: 30), "the generated clip started")
        pause.tap()
        XCTAssertTrue(app.buttons["Play"].firstMatch.waitForExistence(timeout: 5))
        let close = app.buttons["Close"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        checkpoint("3-after-play")
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Some signals should stay distant."].waitForExistence(timeout: 10))
        XCTAssertTrue(play.isHittable, "returned to the same detail")
    }

    func testPlayerClosesAndReopensPaused() {
        let app = launch("--ui-testing-fixture", "player", "--ui-testing-player-paused")
        let play = app.buttons["Play"].firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 30))
        app.buttons["Close"].firstMatch.tap()
        let reopen = app.buttons["vision.fixture.player.reopen"]
        XCTAssertTrue(reopen.waitForExistence(timeout: 10))
        reopen.tap()
        XCTAssertTrue(play.waitForExistence(timeout: 15))
        XCTAssertTrue(play.isHittable)
        checkpoint("reopened-player")
    }

    func testPlayerFailureClosesWithoutRetrying() {
        let app = launch("--ui-testing-fixture", "player", "--ui-testing-player-failed")
        let close = app.buttons["playback.failure.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 30) && close.isHittable)
        XCTAssertTrue(app.buttons["playback.retry"].isHittable)
        XCTAssertTrue(app.buttons["playback.report"].isHittable)
        checkpoint("player-failure")
        close.tap()
        XCTAssertTrue(app.buttons["vision.fixture.player.reopen"].waitForExistence(timeout: 10))
    }

    func testDownloadRowOffersInlineActionsAndCancelsRemoval() {
        let app = launch("--ui-testing-backend", "plex", "--ui-testing-fixture", "browse",
                         "--ui-testing-initial-tab", "offline", "--ui-testing-download-rows")
        let pause = app.buttons["Pause download: Atlas Station"]
        let remove = app.buttons["Delete download: Atlas Station"]
        XCTAssertTrue(pause.waitForExistence(timeout: 15) && pause.isHittable)
        XCTAssertTrue(remove.isHittable)
        checkpoint("download-actions")
        remove.tap()
        let confirm = app.buttons["Delete Download"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Delete download of “Atlas Station”?"].exists)
        checkpoint("download-confirmation")
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.isHittable)
        cancel.tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
        XCTAssertTrue(pause.isHittable)
    }

    func testOfflineLaunchHasRecoveryActions() {
        let app = launch("--ui-testing-fixture", "offline")
        let reconnect = app.buttons["labstream.offline-launch.reconnect"]
        XCTAssertTrue(reconnect.waitForExistence(timeout: 15) && reconnect.isHittable)
        XCTAssertTrue(app.buttons["Sign In"].isHittable)
        XCTAssertTrue(app.buttons["Settings"].isHittable)
        checkpoint("offline-launch")
    }

    func testEmbyLaunchShowsSignInOptions() {
        let app = launch("--ui-testing-backend", "emby")
        XCTAssertTrue(app.buttons["Sign in with Emby Connect"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["Sign in with server URL"].isHittable)
        checkpoint("emby-sign-in")
    }
}
