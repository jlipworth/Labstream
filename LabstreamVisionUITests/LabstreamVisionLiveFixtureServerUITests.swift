import XCTest

/// Library and music journeys against the local servers from `scripts/fixture-servers.py`, using
/// semantic elements only. Run with `scripts/fixture-simulator-check.py visionos`, which supplies
/// the launch arguments. Without them every test skips.
@MainActor
final class LabstreamVisionLiveFixtureServerUITests: XCTestCase {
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
        // The ornament's tab buttons carry their SF Symbol names as identifiers.
        XCTAssertTrue(app.buttons["house"].firstMatch.waitForExistence(timeout: 30), "\(backend) reaches the browse UI")
        return app
    }

    func testAlphabetPickerJumpsAcrossALargeLibrary() throws {
        let app = try launch("jellyfin")
        app.buttons["rectangle.stack"].firstMatch.tap()
        libraryChooserConfirm(app, timeout: 2)?.tap()
        let library = titleButton(app, "Catalog")
        XCTAssertTrue(library.waitForExistence(timeout: 20))
        library.tap()
        let jump = app.buttons["Jump through library"]
        XCTAssertTrue(jump.waitForExistence(timeout: 30))
        jump.tap()
        let last = app.buttons["Jump to Z"]
        XCTAssertTrue(last.waitForExistence(timeout: 5))
        checkpoint("alphabet-picker")
        last.tap()
        let result = titleButton(app, "Zephyr")
        XCTAssertTrue(result.waitForExistence(timeout: 10) && result.isHittable)
        checkpoint("alphabet-last-page")
    }

    func testMusicOrnamentReturnsAfterClosingNowPlaying() throws {
        let app = try launch("jellyfin")
        app.buttons["music.note"].firstMatch.tap()
        let album = titleButton(app, "Blue Hour")
        XCTAssertTrue(album.waitForExistence(timeout: 20))
        album.tap()
        let song = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Blue Hour Track 01")).firstMatch
        XCTAssertTrue(song.waitForExistence(timeout: 10))
        song.tap()
        let mini = app.buttons["Open Now Playing"].firstMatch
        XCTAssertTrue(mini.waitForExistence(timeout: 15))
        XCTAssertTrue((mini.value as? String)?.hasPrefix("Blue Hour Track 01") == true)
        checkpoint("music-ornament")
        mini.tap()

        let close = app.buttons["Close"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        XCTAssertTrue(mini.waitForNonExistence(timeout: 5))
        let next = app.buttons["Next track"].firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 5))
        next.tap()
        checkpoint("music-now-playing")
        close.tap()
        let second = NSPredicate(format: "label == %@ AND value BEGINSWITH %@", "Open Now Playing", "Blue Hour Track 02")
        XCTAssertTrue(app.buttons.matching(second).firstMatch.waitForExistence(timeout: 10))
        app.buttons["Stop music"].firstMatch.tap()
        XCTAssertTrue(mini.waitForNonExistence(timeout: 5))
    }
}
