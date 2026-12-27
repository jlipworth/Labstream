import XCTest

/// Library and music journeys against the local servers from `scripts/fixture-servers.py`, using
/// semantic elements only. Run with `scripts/fixture-simulator-check.py visionos`, which supplies
/// the launch arguments. Without them every test skips.
@MainActor
final class LabstreamVisionLiveFixtureServerUITests: XCTestCase {
    private func launch(_ backend: String, _ route: String...) throws -> XCUIApplication {
        let app = try fixtureServerApp(backend, route)
        app.launch()
        // The ornament's tab buttons carry their SF Symbol names as identifiers.
        XCTAssertTrue(app.buttons["house"].firstMatch.waitForExistence(timeout: 30), "\(backend) reaches the browse UI")
        return app
    }

    func testHomeOpensAFilmPlaysAndReturns() throws {
        let app = try launch("plex")
        XCTAssertTrue(app.buttons["house"].isSelected, "Home tab is selected at launch")
        // This episode plays without conversion and starts four minutes in.
        let film = titleButton(app, "Atlas Station")
        XCTAssertTrue(film.waitForExistence(timeout: 20))
        checkpoint("home")
        film.tap()
        let episode = app.staticTexts["S1E3"].firstMatch
        XCTAssertTrue(episode.waitForExistence(timeout: 10), "detail page for the tapped film")
        let play = app.buttons.matching(NSPredicate(format: "label IN %@", ["Play", "Resume"])).firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 10))
        checkpoint("detail")
        play.tap()

        let pause = app.buttons["Pause"].firstMatch
        XCTAssertTrue(pause.waitForExistence(timeout: 45), "the film started")
        let clock = app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", "4:(0[1-9]|[1-5][0-9])")).firstMatch
        XCTAssertTrue(clock.waitForExistence(timeout: 30), "the clock moves on from the resume point")
        pause.tap()
        XCTAssertTrue(app.buttons["Play"].firstMatch.waitForExistence(timeout: 5))
        let close = app.buttons["Close"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        checkpoint("paused-film")
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10))
        XCTAssertTrue(episode.waitForExistence(timeout: 10))
        XCTAssertTrue(play.isHittable, "returned to the same film")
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

    /// #345: Vision Pro has no cellular, so the switch names what it does control.
    func testDownloadSettingsNameTheHotspotSwitch() throws {
        let app = try launch("jellyfin")
        app.buttons["gearshape"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Backend"].waitForExistence(timeout: 10))
        let form = app.collectionViews.firstMatch
        XCTAssertTrue(form.exists, "the Settings form scrolls")
        let toggle = app.switches["Allow downloads on hotspots and in Low Data Mode"].firstMatch
        for _ in 0..<20 where !(toggle.exists && toggle.isHittable) { form.swipeUp(velocity: .slow) }
        XCTAssertTrue(toggle.exists && toggle.isHittable, "the hotspot switch is reachable")
        checkpoint("settings-downloads-switch")
        let footer = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Download quality is the default")).firstMatch
        for _ in 0..<10 where !(footer.exists && footer.isHittable) { form.swipeUp(velocity: .slow) }
        XCTAssertTrue(footer.label.contains("personal hotspots"), "the footer explains the switch")
        XCTAssertFalse(footer.label.localizedCaseInsensitiveContains("cellular"))
        checkpoint("settings-downloads-footer")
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
