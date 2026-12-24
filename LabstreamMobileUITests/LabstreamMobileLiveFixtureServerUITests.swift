import XCTest

/// Plays a film from each local fixture server (`scripts/fixture-servers.py`) through the app's
/// normal session, networking and player code. Run with `scripts/fixture-simulator-check.py`, which
/// supplies the launch arguments. Without them every test skips.
final class LabstreamMobileLiveFixtureServerUITests: XCTestCase {
    @MainActor
    func testPlexPlaysAndCloses() throws { try playAndClose("plex") }

    @MainActor
    func testJellyfinPlaysAndCloses() throws { try playAndClose("jellyfin") }

    @MainActor
    func testEmbyPlaysAndCloses() throws { try playAndClose("emby") }

    @MainActor
    private func playAndClose(_ backend: String) throws {
        let key = "LABSTREAM_FIXTURE_ARGS_\(backend.uppercased())"
        guard let arguments = ProcessInfo.processInfo.environment[key], !arguments.isEmpty else {
            throw XCTSkip("Run scripts/fixture-simulator-check.py to test against the fixture servers.")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
        app.launchArguments = arguments.split(separator: " ").map(String.init)
        app.launch()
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

        let close = app.buttons["Close"].firstMatch
        // The controls hide by themselves, and a tap toggles them, so a tap can land as they go.
        for _ in 0..<4 where !(close.exists && close.isHittable) {
            app.windows.firstMatch.tap()
            _ = close.waitForExistence(timeout: 2)
        }
        XCTAssertTrue(close.exists, "\(backend) player controls return")
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10), "\(backend) player closes")
        XCTAssertTrue(play.waitForExistence(timeout: 10), "\(backend) returns to the film")
    }
}
