import XCTest

extension XCUIApplication {
    /// The app scene's frame: the largest window. On iPadOS 27 `windows.firstMatch` can be a
    /// zero-size auxiliary window, which made every measured-geometry check read 0×0.
    @MainActor
    var sceneFrame: CGRect {
        windows.allElementsBoundByIndex
            .map(\.frame)
            .max { $0.width * $0.height < $1.width * $1.height } ?? .zero
    }

    @MainActor
    var playbackRemainingTime: XCUIElement {
        staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Remaining ")).firstMatch
    }

    /// Read the visible scrubber without toggling controls during a transition.
    @MainActor
    func playbackRemainingSeconds() throws -> Int {
        let time = playbackRemainingTime
        let visible = time.exists || time.waitForExistence(timeout: 3)
        let label = try XCTUnwrap(visible ? time.label : nil, "remaining time")
        let components = label.dropFirst("Remaining ".count).split(separator: ":")
        XCTAssertTrue((2...3).contains(components.count), label)
        return try components.reduce(0) { try $0 * 60 + XCTUnwrap(Int($1), label) }
    }

    /// The time left on the player's clock, or nil while the controls are hidden. Reads one snapshot,
    /// so the controls can't hide between finding the clock and reading it.
    @MainActor
    var visiblePlaybackRemainingSeconds: Int? {
        guard let label = try? playbackRemainingTime.snapshot().label else { return nil }
        let parts = label.dropFirst("Remaining ".count).split(separator: ":").map { Int($0) }
        guard !parts.isEmpty, !parts.contains(nil) else { return nil }
        return parts.reduce(0) { $0 * 60 + ($1 ?? 0) }
    }

    /// Measure the vertical tab bar on either side of the scene. Horizontal tab bars
    /// don't take any of the content's width.
    @MainActor
    func verticalTabColumn(in window: CGRect) -> CGRect? {
        let frames = ["Home", "Libraries", "Music", "Offline", "Search"].compactMap { name in
            buttons.matching(NSPredicate(format: "label == %@", name))
                .allElementsBoundByIndex.first { $0.frame.width > 0 && $0.frame.width < 120 }?.frame
        }
        let union = frames.reduce(CGRect.null) { $0.union($1) }
        guard frames.count > 1, union.height > union.width else { return nil }
        return CGRect(x: union.minX - 2, y: window.minY, width: union.width + 4, height: window.height)
    }

    /// Player controls hide by themselves, even between finding one and tapping it, and a missing
    /// element fails the test. Tap where the control is, or bring the controls back.
    @MainActor
    func tapPlayerControl(_ name: String) {
        if let control = try? buttons[name].firstMatch.snapshot().frame, !control.isEmpty {
            coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: control.midX - frame.minX, dy: control.midY - frame.minY)).tap()
        } else {
            tapPicture()
        }
    }

    /// Bring hidden player controls back. Does nothing once the player has closed.
    @MainActor
    func revealPlayerControls() {
        if !sliders["playback.timeline"].firstMatch.exists,
           descendants(matching: .any)["playback.surface"].firstMatch.exists { tapPicture() }
    }

    @MainActor
    private func tapPicture() {
        // Above the centered transport controls. `windows.firstMatch` can be zero-size on iPad.
        coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
    }
}

@MainActor
private final class WindowSample {
    var frame = CGRect.zero
}

extension XCTestCase {
    /// One request to a fixture server or its fault proxy, finished before the test continues.
    @MainActor
    func fetch(_ url: URL, posting body: Data? = nil, headers: [String: String] = [:]) -> (status: Int?, body: Data) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.allHTTPHeaderFields = headers
        request.httpBody = body
        let done = expectation(description: "fetch \(url.lastPathComponent)")
        nonisolated(unsafe) var result: (status: Int?, body: Data) = (nil, Data())
        URLSession(configuration: .ephemeral).dataTask(with: request) { data, response, _ in
            result = ((response as? HTTPURLResponse)?.statusCode, data ?? Data())
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 10)
        return result
    }

    /// Waits for the player and its controls. XCTest can wait a minute for animations after the tap that
    /// opens the player, and the controls hide after five seconds, so bring them back (#704).
    @MainActor
    func assertPlayerControls(in app: XCUIApplication, _ context: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        let timeline = app.sliders["playback.timeline"].firstMatch
        var shown = false
        for _ in 0..<22 where !shown {
            shown = timeline.waitForExistence(timeout: 2)
            if !shown { app.revealPlayerControls() }
        }
        XCTAssertTrue(shown, context, file: file, line: line)
    }

    /// The film plays at least three seconds on, also if the controls hide in between. A clock that
    /// moves faster than real time is still loading or seeking, so start again from there.
    @MainActor
    func assertPlaybackAdvances(in app: XCUIApplication, _ context: String,
                                file: StaticString = #filePath, line: UInt = #line) {
        var first: (left: Int, at: Date)?, advanced = false
        for _ in 0..<60 where !advanced {
            if let left = app.visiblePlaybackRemainingSeconds {
                let now = Date()
                if let start = first, (0...Int(now.timeIntervalSince(start.at)) + 2).contains(start.left - left) {
                    advanced = start.left - left >= 3
                } else {
                    first = (left, now)
                }
            } else {
                app.revealPlayerControls()
            }
            if !advanced { usleep(500_000) }
        }
        XCTAssertTrue(advanced, context, file: file, line: line)
    }

    /// The clock shows a film resumed with `left` seconds to go. After a long wait it may be further
    /// on, but never by more than the time since `resumed`. Until the player has moved to the resume
    /// point, the clock can show the whole ten minutes. The first reading after that counts.
    @MainActor
    func assertClock(in app: XCUIApplication, left: Int, accuracy: Int, resumed: Date, _ context: String,
                     file: StaticString = #filePath, line: UInt = #line) {
        var shown: Int?, allowed = left - accuracy...left + accuracy
        for _ in 0..<20 {
            shown = app.visiblePlaybackRemainingSeconds
            let played = Int(Date().timeIntervalSince(resumed)) + 5
            allowed = min(left - accuracy, left - played)...left + accuracy
            if let shown, shown < 590 { break }
            if shown == nil { app.revealPlayerControls() }
            usleep(500_000)
        }
        XCTAssertTrue(shown.map(allowed.contains) == true,
                      "\(context): \(shown.map(String.init) ?? "no") seconds left, not \(allowed)", file: file, line: line)
    }

    /// Taps a player control on freshly shown controls, which stay for five seconds. If the reveal and
    /// the tap took less than that, the control was there and has to work. Otherwise XCTest waited for
    /// animations and the controls may have hidden first, so try again. `done` gets the seconds to wait.
    @MainActor
    func pressPlayerControl(_ name: String, in app: XCUIApplication, _ context: String,
                            file: StaticString = #filePath, line: UInt = #line, until done: (TimeInterval) -> Bool) {
        let timeline = app.sliders["playback.timeline"].firstMatch
        for _ in 0..<6 {
            _ = timeline.waitForNonExistence(timeout: 8)
            let revealed = Date()
            app.revealPlayerControls()
            guard app.buttons[name].firstMatch.waitForExistence(timeout: 2) else {
                if done(1) { return }
                continue
            }
            app.tapPlayerControl(name)
            let quick = Date().timeIntervalSince(revealed) < 5
            if done(quick ? 10 : 2) { return }
            XCTAssertFalse(quick, "\(name) ignores a tap (\(context))", file: file, line: line)
        }
        XCTFail("\(name) has no effect (\(context))", file: file, line: line)
    }

    /// Opens a player menu, picks one of its options and closes the menu.
    @MainActor
    func choosePlayerOption(_ option: XCUIElement, from menu: String, in app: XCUIApplication) {
        for _ in 0..<6 where !option.exists {
            app.tapPlayerControl(menu)
            _ = option.waitForExistence(timeout: 2)
        }
        XCTAssertTrue(option.exists, "\(menu) menu")
        option.tap()
        let close = app.buttons["playback.menu.close"].firstMatch
        if close.waitForExistence(timeout: 1) { close.tap() }
    }

    @MainActor
    @discardableResult
    func assertHitTarget(_ element: XCUIElement, _ context: String,
                         file: StaticString = #filePath, line: UInt = #line) -> CGRect {
        let frame = element.frame
        // The folded Duo can report a 44 pt frame as 43.99999999999994 after conversion.
        let tolerance: CGFloat = 1e-6
        XCTAssertGreaterThanOrEqual(frame.width + tolerance, 44, "hit width: \(context)", file: file, line: line)
        XCTAssertGreaterThanOrEqual(frame.height + tolerance, 44, "hit height: \(context)", file: file, line: line)
        return frame
    }

    /// UIKit can report the new device orientation while the scene is still rotating.
    /// Require two matching window measurements before comparing controls with the hinge.
    @MainActor
    @discardableResult
    func waitForWindow(_ app: XCUIApplication, landscape: Bool? = nil, context: String,
                       file: StaticString = #filePath, line: UInt = #line) throws -> CGRect {
        let sample = WindowSample()
        // Take the first reading immediately. Waiting for two XCTest polling intervals
        // can miss the buffering spinner before it escalates to the card at 3.5 seconds.
        sample.frame = app.sceneFrame
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let frame = app.sceneFrame
            let repeated = sample.frame == frame
            sample.frame = frame
            guard repeated, !frame.isEmpty else { return false }
            guard let landscape else { return true }
            return landscape ? frame.width > frame.height : frame.height > frame.width
        }, object: nil)
        let settled = XCTWaiter().wait(for: [expectation], timeout: 10) == .completed
        let expected = landscape.map { $0 ? "landscape" : "portrait" } ?? "stable"
        return try XCTUnwrap(settled ? sample.frame : nil,
                             "\(expected) scene (\(context)): \(sample.frame.size)",
                             file: file, line: line)
    }

    /// Fixed season columns can widen the whole show page beyond its scroll viewport.
    @MainActor
    func assertShowContentFits(in app: XCUIApplication, lastSeason: String = "Season 3", expectsVerticalBar: Bool = false) {
        let scene = app.sceneFrame
        let bar = app.verticalTabColumn(in: scene)
        if expectsVerticalBar { XCTAssertNotNil(bar, "expected a vertical tab bar") }
        let buttons = ["Resume", "Season 1", lastSeason].map {
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", $0)).firstMatch
        }
        for element in [app.staticTexts["Atlas Station"].firstMatch] + buttons {
            XCTAssertTrue(element.exists || element.waitForExistence(timeout: 5))
            let frame = element.frame
            XCTAssertGreaterThan(frame.width, 0, "empty frame for \(element.label)")
            XCTAssertGreaterThanOrEqual(frame.minX, scene.minX - 0.5, "\(element.label) clipped on the left")
            XCTAssertLessThanOrEqual(frame.maxX, scene.maxX + 0.5, "\(element.label) clipped on the right")
            if let bar {
                XCTAssertFalse(frame.intersects(bar), "\(element.label) overlaps the vertical tab bar")
            }
        }
    }
}
