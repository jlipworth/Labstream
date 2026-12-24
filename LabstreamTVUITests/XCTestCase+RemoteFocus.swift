import XCTest

/// Siri Remote focus helpers shared by the Apple TV tests.
@MainActor
extension XCTestCase {
    func button(_ prefix: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }

    /// tvOS reports focus on an anonymous wrapper for certain native menus and form rows.
    /// Check the focused wrapper against the named control before ever pressing Select.
    func menuHasFocus(_ control: XCUIElement, in app: XCUIApplication) -> Bool {
        guard control.exists else { return false }
        if control.hasFocus { return true }
        let focused = app.descendants(matching: .any)
            .matching(NSPredicate(format: "hasFocus == true")).firstMatch
        guard focused.exists else { return false }
        let owner = focused.frame
        let target = control.frame
        return !target.isEmpty && owner.contains(CGPoint(x: target.midX, y: target.midY))
            && abs(owner.midY - target.midY) < 8 && owner.height < target.height * 2
    }

    func assertMenuFocus(_ control: XCUIElement, in app: XCUIApplication, _ context: String,
                         file: StaticString = #filePath, line: UInt = #line) {
        let focused = expectation(for: NSPredicate { _, _ in self.menuHasFocus(control, in: app) },
                                  evaluatedWith: nil)
        if XCTWaiter().wait(for: [focused], timeout: 4) != .completed {
            assertFocus(control, in: app, context, file: file, line: line)
        }
    }

    func assertFocus(_ element: XCUIElement, in app: XCUIApplication, _ context: String,
                     file: StaticString = #filePath, line: UInt = #line) {
        guard !waitForFocus(element) else { return }
        let focused = app.descendants(matching: .any)
            .matching(NSPredicate(format: "hasFocus == true")).firstMatch
        let actual = focused.exists
            ? "\(focused.elementType) \(focused.identifier) \(focused.label) \(focused.frame)"
            : "none"
        attachScreen(named: "Unexpected focus \(context)", app: app)
        XCTFail("\(context). Actual focus: \(actual)", file: file, line: line)
    }

    /// Focus settles asynchronously after a remote press.
    func waitForFocus(_ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let focused = expectation(for: NSPredicate(format: "exists == true AND hasFocus == true"),
                                  evaluatedWith: element)
        return XCTWaiter().wait(for: [focused], timeout: timeout) == .completed
    }

    func select(_ element: XCUIElement, in app: XCUIApplication) throws {
        try focus(element, in: app)
        XCUIRemote.shared.press(.select)
    }

    /// Move focus toward `element` one press at a time, choosing the direction from the currently
    /// focused element's frame. Bounded; fails rather than wandering.
    func focus(_ element: XCUIElement, in app: XCUIApplication, limit: Int = 30) throws {
        XCTAssertTrue(element.waitForExistence(timeout: 15), "\(element) never appeared")
        let remote = XCUIRemote.shared
        for _ in 0..<limit {
            if element.hasFocus { return }
            let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).firstMatch
            guard focused.exists else { remote.press(.down); continue }
            let from = focused.frame, to = element.frame
            let dx = to.midX - from.midX, dy = to.midY - from.midY
            if abs(dy) > from.height / 2, abs(dy) >= abs(dx) / 3 {
                remote.press(dy > 0 ? .down : .up)
            } else {
                remote.press(dx > 0 ? .right : .left)
            }
            usleep(300_000)
        }
        XCTAssertTrue(element.hasFocus, "Could not move focus to \(element)")
    }
}
