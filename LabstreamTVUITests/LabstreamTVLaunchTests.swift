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

    func testRemoteBrowsesFromFixtureHomeIntoDetailAndBack() throws {
        let (app, first) = openFixtureMovie(captureHome: true)
        attachScreen(named: "TV leaf detail", app: app)

        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(app.staticTexts["Continue Watching"].waitForExistence(timeout: 3))
        XCTAssertTrue(waitForFocus(first), "Back should return focus to the card that opened detail")

        let episode = app.buttons["labstream.home.fixture-resume.plex-atlas-s1e3"]
        XCUIRemote.shared.press(.right)
        XCTAssertTrue(waitForFocus(episode))
        XCUIRemote.shared.press(.up)
        XCTAssertTrue(waitForFocus(app.tabBars.buttons["Home"].firstMatch))
        XCUIRemote.shared.press(.down)
        XCTAssertTrue(waitForFocus(episode), "re-entering Home should restore the last focused card")
    }

    func openFixtureMovie(captureHome: Bool = false) -> (XCUIApplication, XCUIElement) {
        let app = makeApp(backend: "plex", fixture: "browse")
        app.launch()
        let first = app.buttons["labstream.home.fixture-resume.plex-orbit"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCUIRemote.shared.press(.down)
        XCTAssertTrue(waitForFocus(first), "one Down should focus the first Continue Watching card")
        if captureHome { attachScreen(named: "focused home card", app: app) }
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.staticTexts["Some signals should stay distant."].waitForExistence(timeout: 5))
        return (app, first)
    }

    func testRemoteCanEnterLinkedMovieDetailFromTabBar() {
        let app = makeApp(backend: "plex", fixture: "browse")
        app.launchArguments += ["--ui-testing-open-item", "plex-orbit"]
        app.launch()
        let resume = app.buttons["Resume"]
        XCTAssertTrue(resume.waitForExistence(timeout: 10))
        attachScreen(named: "TV direct detail", app: app)
        // A launch route can open under the focused tab. One Down must reach the primary action.
        if app.tabBars.buttons["Home"].firstMatch.hasFocus {
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(waitForFocus(resume), "the primary action should be directly reachable")
    }

    /// Apple TV has no browser, clipboard or share sheet, so Report a problem is a full-screen
    /// note field beside a QR code for the prefilled report form; Menu returns to Settings.
    func testSendFeedbackShowsAQRCodeAndCloses() throws {
        let (app, action) = openSupportScreen("Report a problem")
        let qr = app.descendants(matching: .any)["feedback.qr"]

        XCTAssertTrue(qr.waitForExistence(timeout: 15),
                      "feedback screen shows a QR code")
        XCTAssertTrue(app.staticTexts["Report a problem"].exists, "untruncated title")
        // The QR link carries this line: build, OS, device model, install source, server, scheme.
        let environment = app.staticTexts["feedback.environment"]
        XCTAssertTrue(environment.exists)
        XCTAssertTrue(environment.label.contains("tvOS"), environment.label)
        XCTAssertTrue(environment.label.contains("Plex Media Server"), environment.label)
        let cancel = app.buttons["feedback.cancel"]
        XCTAssertTrue(cancel.exists)
        let remote = XCUIRemote.shared
        let note = app.descendants(matching: .any)["feedback.note"].firstMatch
        if cancel.hasFocus { remote.press(.up) }
        assertMenuFocus(note, in: app, "The feedback note can take focus")
        remote.press(.down)
        XCTAssertTrue(waitForFocus(cancel))
        attachScreen(named: "tv feedback screen", app: app)
        remote.press(.select)
        XCTAssertTrue(qr.waitForNonExistence(timeout: 5))
        assertMenuFocus(action, in: app, "Return to the feedback button")
        remote.press(.select)
        XCTAssertTrue(qr.waitForExistence(timeout: 5))
        remote.press(.menu)
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: qr)
        wait(for: [gone], timeout: 5)
        assertMenuFocus(action, in: app, "Back to the Settings button")
    }

    /// Apple TV cannot copy or export a diagnostic report, so Settings serves it to a phone on the
    /// same network: a QR code for an address that works only while the screen is open.
    func testSendLogToIPhoneServesTheReportWhileOpen() throws {
        let (app, action) = openSupportScreen("Send log to iPhone")
        let qr = app.descendants(matching: .any)["logShare.qr"]

        XCTAssertTrue(qr.waitForExistence(timeout: 15), "log screen shows a QR code")
        XCTAssertTrue(app.staticTexts["Send log to iPhone"].exists, "untruncated title")
        XCTAssertTrue(waitForFocus(app.buttons["logShare.done"]))
        let address = app.staticTexts["logShare.address"].label
        var components = try XCTUnwrap(URLComponents(string: address))
        XCTAssertEqual(components.scheme, "http")
        XCTAssertEqual(components.path.count, 18, "a 16-character token between slashes")
        // The simulator shares the Mac's network stack, and the Mac's firewall drops inbound
        // connections on its LAN address, so the test fetches over loopback.
        components.host = "127.0.0.1"
        let page = try XCTUnwrap(components.url)
        let report = page.appendingPathComponent("report.txt")

        XCTAssertEqual(fetch(page).status, 200)
        XCTAssertFalse(app.staticTexts["Downloaded"].exists, "opening the page is not a download")
        let fetched = fetch(report)
        XCTAssertEqual(fetched.status, 200)
        XCTAssertTrue(fetched.body == "Labstream Diagnostic Report\nUI fixture\n")
        let events = fetch(page.appendingPathComponent("events.jsonl"))
        XCTAssertEqual(events.status, 200)
        XCTAssertTrue(events.body == "{\"event\":\"fixture\"}\n")
        XCTAssertTrue(app.staticTexts["Downloaded"].waitForExistence(timeout: 5))
        components.path = "/0000000000000000/report.txt"
        XCTAssertEqual(fetch(try XCTUnwrap(components.url)).status, 404, "wrong token")
        attachScreen(named: "tv send log screen", app: app)

        XCUIRemote.shared.press(.menu)
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: qr)
        wait(for: [gone], timeout: 5)
        assertMenuFocus(action, in: app, "Back to the Settings button")
        XCTAssertNil(fetch(report).status, "the link stops working when the screen closes")
    }

    /// `status` is nil when the connection fails.
    private func fetch(_ url: URL) -> (status: Int?, body: String) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.httpMethod = "GET"
        let done = expectation(description: "fetch \(url.lastPathComponent)")
        nonisolated(unsafe) var result: (status: Int?, body: String) = (nil, "")
        URLSession(configuration: .ephemeral).dataTask(with: request) { data, response, _ in
            result = ((response as? HTTPURLResponse)?.statusCode,
                      String(decoding: data ?? Data(), as: UTF8.self))
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 10)
        return result
    }

    func makeApp(backend: String? = nil, fixture: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing"]
        if let backend {
            app.launchArguments += ["--ui-testing-backend", backend]
        }
        if let fixture {
            app.launchArguments += ["--ui-testing-fixture", fixture]
        }
        app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
        return app
    }
}
