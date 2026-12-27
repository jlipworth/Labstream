import XCTest

/// Launch routes, the search keyboard, feedback and diagnostics on Apple TV, against the local fixture servers.
extension LabstreamTVLiveFixtureServerUITests {
    func testLinkedFilmOpensOnItsMainAction() throws {
        let app = try fixtureServerApp("plex", ["--ui-testing-open-item", "Drift Harbor"])
        app.launch()
        let resume = app.buttons["Resume"]
        XCTAssertTrue(resume.waitForExistence(timeout: 30))
        checkpoint("linked-film")
        // A launch route can open under the focused tab. One Down must reach the primary action.
        if tab("Home", in: app).hasFocus { remote.press(.down) }
        assertFocus(resume, in: app, "The primary action is directly reachable")
    }

    /// #345: Settings hides what the active server can't do. Apple TV has no downloads, so the skip
    /// options go too.
    func testSettingsShowOnlyWhatTheServerSupports() throws {
        let plexOnly: Set = ["Auto Play Up Next", "Up Next Countdown", "Skip Intro", "Skip Credits", "Burn Subtitles"]
        for backend in ["plex", "jellyfin"] {
            let app = try launch(fixtureServerApp(backend), backend)
            try openTab("Settings", in: app)
            // Rows below the screen can already be in the tree, so move focus to the first row after
            // Audio & Subtitles instead of stopping once it exists.
            let end = button("Clear image cache", in: app)
            var labels: Set<String> = []
            for step in 0..<40 {
                remote.press(.down)
                usleep(400_000)
                labels.formUnion(try allLabels(in: app))
                let reachedEnd = menuHasFocus(end, in: app)
                if step % 3 == 2 || reachedEnd { checkpoint(String(format: "settings-%@-%02d", backend, step)) }
                if reachedEnd { break }
            }
            assertMenuFocus(end, in: app, "\(backend) scrolls past Audio & Subtitles")
            let found = plexOnly.filter { title in labels.contains { $0.hasPrefix(title) } }
            XCTAssertEqual(found, backend == "plex" ? plexOnly : [], backend)
            XCTAssertTrue(labels.contains { $0.hasPrefix("Current ") }, "\(backend) Playback footer")
            XCTAssertFalse(labels.contains { $0.contains("Plex downloads") }, "no skip note without downloads")
            app.terminate()
        }
    }

    private func allLabels(in app: XCUIApplication) throws -> [String] {
        func labels(_ element: any XCUIElementSnapshot) -> [String] {
            [element.label] + element.children.flatMap(labels)
        }
        return try labels(app.snapshot())
    }

    /// Walks the real form. The diagnostics list is lazy, so this queries again after each step and
    /// presses Select only once the requested button itself has focus.
    private func openSupportScreen(_ label: String) throws -> (XCUIApplication, XCUIElement) {
        let app = try launch(fixtureServerApp("plex"), "plex")
        try openTab("Settings", in: app)
        let action = app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
        for _ in 0..<40 {
            if menuHasFocus(action, in: app) { break }
            remote.press(.down)
        }
        assertMenuFocus(action, in: app, "Navigate to \(label)")
        remote.press(.select)
        return (app, action)
    }

    /// Apple TV has no browser, clipboard or share sheet, so Report a problem is a full-screen
    /// note field beside a QR code for the prefilled report form; Menu returns to Settings.
    func testSendFeedbackShowsAQRCodeAndCloses() throws {
        let (app, action) = try openSupportScreen("Report a problem")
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
        let note = app.descendants(matching: .any)["feedback.note"].firstMatch
        if cancel.hasFocus { remote.press(.up) }
        assertMenuFocus(note, in: app, "The feedback note can take focus")
        remote.press(.down)
        XCTAssertTrue(waitForFocus(cancel))
        checkpoint("feedback")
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
        let (app, action) = try openSupportScreen("Send log to iPhone")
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
        XCTAssertTrue(fetched.body.hasPrefix("Labstream Diagnostic Report\n"), "the report itself")
        let events = fetch(page.appendingPathComponent("events.jsonl"))
        XCTAssertEqual(events.status, 200)
        XCTAssertTrue(app.staticTexts["Downloaded"].waitForExistence(timeout: 5))
        components.path = "/0000000000000000/report.txt"
        XCTAssertEqual(fetch(try XCTUnwrap(components.url)).status, 404, "wrong token")
        checkpoint("send-log")

        remote.press(.menu)
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: qr)
        wait(for: [gone], timeout: 5)
        assertMenuFocus(action, in: app, "Back to the Settings button")
        XCTAssertNil(fetch(report).status, "the link stops working when the screen closes")
    }

    /// `status` is nil when the connection fails.
    func fetch(_ url: URL, method: String? = nil, posting body: Data? = nil,
               headers: [String: String] = [:]) -> (status: Int?, body: String) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.httpMethod = method ?? (body == nil ? "GET" : "POST")
        request.allHTTPHeaderFields = headers
        request.httpBody = body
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

    /// TVUI-004 regression guard: drives the real Search tab with remote presses only: move down onto the system
    /// search keyboard, Select a letter, and require the letter to land in the query.
    func testSearchKeyboardInsertsALetter() throws {
        let app = try launch(fixtureServerApp("plex"), "plex")
        try openTab("Search", in: app)
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5),
                      "focusing the Search tab should mount the system search field")

        // tvOS reports focus on the keyboard as a whole, not on the highlighted key.
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        for _ in 0..<3 where !keyboard.hasFocus {
            remote.press(.down)
            usleep(600_000)
        }
        XCTAssertTrue(keyboard.hasFocus, "Down should reach the keyboard row")
        checkpoint("search-keyboard")

        remote.press(.select)
        let inserted = expectation(for: NSPredicate(format: "value.length > 0 AND value != %@",
                                                    "Movies, shows, music…"),
                                   evaluatedWith: field)
        XCTAssertEqual(XCTWaiter().wait(for: [inserted], timeout: 4), .completed,
                       "keyboard Select should insert a letter, value is \(String(describing: field.value))")
    }
}
