import XCTest

@MainActor
final class LabstreamTVLaunchTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testAppLaunches() throws {
        let app = makeApp()
        app.launch()

        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        XCTAssertTrue(app.buttons["Sign in with Plex"].waitForExistence(timeout: 5))
    }

    func testLaunchUsesStreamingOnlyComposition() throws {
        let app = makeApp()
        app.launchArguments.append("--ui-testing-download-composition-evidence")
        app.launch()

        XCTAssertTrue(app.staticTexts["tv.download-subsystem.absent"].waitForExistence(timeout: 5),
                      "tvOS must reach first render with DownloadManager's independent construction count still zero")
        XCTAssertFalse(app.staticTexts["tv.download-subsystem.present"].exists,
                       "the download subsystem must never be constructed by tvOS composition")
    }

    func testRemoteChoosesEveryBackendSignInSurface() throws {
        let app = makeApp()
        app.launch()

        XCTAssertTrue(app.buttons["Sign in with Plex"].waitForExistence(timeout: 5))
        attachScreen(named: "Plex sign-in", app: app)

        XCUIRemote.shared.press(.right)
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.textFields["https://jellyfin.example.com"].waitForExistence(timeout: 3))
        attachScreen(named: "Jellyfin sign-in methods", app: app)

        XCUIRemote.shared.press(.right)
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.buttons["Sign in with Emby Connect"].waitForExistence(timeout: 3))
        attachScreen(named: "Emby sign-in methods", app: app)
    }

    func testBackendLaunchFixturesAreDeterministic() throws {
        let jellyfin = makeApp(backend: "jellyfin")
        jellyfin.launch()
        XCTAssertTrue(jellyfin.textFields["https://jellyfin.example.com"].waitForExistence(timeout: 5))
        jellyfin.terminate()

        let emby = makeApp(backend: "emby")
        emby.launch()
        XCTAssertTrue(emby.buttons["Sign in with Emby Connect"].waitForExistence(timeout: 5))
    }

    private func makeApp(backend: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing"]
        if let backend {
            app.launchArguments += ["--ui-testing-backend", backend]
        }
        app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
        return app
    }
}
