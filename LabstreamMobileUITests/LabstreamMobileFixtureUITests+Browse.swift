import XCTest

/// Journeys through the real mobile shell. All items, sessions and media are local fixtures.
extension LabstreamMobileFixtureUITests {
    @MainActor
    private func browse(_ backend: String, _ route: String...) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
        app.launchArguments = ["--ui-testing", "--ui-testing-backend", backend,
                               "--ui-testing-fixture", "browse"] + route
        app.launch()
        return app
    }

    @MainActor
    func testServerSignInFormsRequireAnAddress() {
        continueAfterFailure = false
        for backend in ["jellyfin", "emby"] {
            let app = XCUIApplication()
            app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
            app.launchArguments = ["--ui-testing", "--ui-testing-backend", backend]
            app.launch()
            if backend == "emby" {
                XCTAssertTrue(app.buttons["Sign in with Emby Connect"].waitForExistence(timeout: 10))
                app.buttons["Sign in with server URL"].tap()
            }
            let address = app.textFields["https://\(backend).example.com"]
            XCTAssertTrue(address.waitForExistence(timeout: 10) && address.isHittable)
            let submit = app.buttons[backend == "emby" ? "Sign in with Emby" : "Quick Connect"]
            XCTAssertTrue(submit.exists)
            XCTAssertFalse(submit.isEnabled, "an empty address must not start authentication")
            checkpoint("sign-in-\(backend)")
            address.tap()
            let server = "https://fixture.invalid"
            address.typeText(server)
            XCTAssertEqual(address.value as? String, server)
            // Jellyfin can choose Quick Connect with just a server. Emby still needs a username.
            XCTAssertEqual(submit.isEnabled, backend == "jellyfin")
            XCTAssertFalse(app.buttons["Sign in with Plex"].exists)
            // Leave the URL field before changing methods. End each flow on the chooser,
            // without starting a PIN request or leaving a keyboard up for the next launch.
            address.typeText("\n")
            let back = app.buttons["Choose a different sign-in method"]
            if backend == "jellyfin" {
                // The local guard must reject even a syntactically valid .invalid URL.
                submit.tap()
                XCTAssertTrue(app.staticTexts["Sign-in is disabled in UI fixtures."].waitForExistence(timeout: 5))
                back.tap()
                app.buttons["Username / Password"].tap()
                XCTAssertTrue(app.buttons["Sign in with Jellyfin"].waitForExistence(timeout: 5))
                XCTAssertFalse(app.buttons["Sign in with Jellyfin"].isEnabled)
            }
            XCTAssertTrue(app.textFields["Username"].exists)
            XCTAssertTrue(app.secureTextFields["Password"].exists)
            checkpoint("credentials-\(backend)")
            back.tap()
            // Emby Connect uses a fixed external service. Leave it on the chooser.
            let chooser = backend == "emby" ? app.buttons["Sign in with Emby Connect"] : submit
            XCTAssertTrue(chooser.waitForExistence(timeout: 5))
            app.terminate()
        }
    }

    @MainActor
    func testMusicUsesTheVideoOnlyFixtureCatalog() {
        let app = browse("emby", "--ui-testing-initial-tab", "music")
        XCTAssertTrue(app.staticTexts["No Music Libraries"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Couldn’t load Music"].exists)
    }
}
