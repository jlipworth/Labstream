import XCTest

final class LabstreamMobileFixtureUITests: XCTestCase {
    @MainActor
    func testFixtureHomeOpensDetailSemantically() {
        assertFixtureHomeOpensDetail(backend: "plex")
    }

    @MainActor
    func testJellyfinFixtureHomeOpensDetailSemantically() {
        assertFixtureHomeOpensDetail(backend: "jellyfin")
    }

    @MainActor
    func testEmbyFixtureHomeOpensDetailSemantically() {
        assertFixtureHomeOpensDetail(backend: "emby")
    }

    @MainActor
    private func assertFixtureHomeOpensDetail(backend: String) {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
        app.launchArguments = ["--ui-testing", "--ui-testing-backend", backend,
                               "--ui-testing-fixture", "browse"]
        app.launch()
        defer { app.terminate() }

        let rail = backend == "plex" ? "fixture-resume" : "\(backend)-fixture-resume"
        let item = app.buttons["labstream.home.\(rail).\(backend)-orbit"]
        XCTAssertTrue(item.waitForExistence(timeout: 10), "\(backend) Continue Watching card")
        XCTAssertTrue(item.isHittable, "\(backend) card is reachable")
        item.tap()

        let detail = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@",
                                                          "A research crew follows a signal")).firstMatch
        XCTAssertTrue(detail.waitForExistence(timeout: 5), "\(backend) movie overview")
        let resume = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Resume")).firstMatch
        XCTAssertTrue(resume.waitForExistence(timeout: 5) && resume.isHittable, "\(backend) Resume action")
        // This typical five-badge row should show the entire chapter count without
        // horizontal scrolling. Longer formats and larger text can still scroll.
        let chapters = app.staticTexts["3 chapters"].firstMatch
        XCTAssertTrue(chapters.waitForExistence(timeout: 5))
        let containers = app.scrollViews.containing(.staticText, identifier: "3 chapters")
        for viewport in containers.allElementsBoundByIndex where viewport.frame.width > 0 {
            XCTAssertLessThanOrEqual(chapters.frame.maxX, viewport.frame.maxX + 0.5,
                                     "\(backend) chapters clipped at the end of the badge row")
        }
        checkpoint("fixture-detail-\(backend)")
    }

    /// Regular-width Settings (iPad, unfolded iPhone Duo) is two columns: categories on the left,
    /// the selected category's form on the right, with the selection marked on the row.
    /// A compact Settings sheet must actually open and dismiss before taking that branch.
    @MainActor
    func testRegularWidthSettingsShowsCategoriesBesideTheDetail() throws {
        let app = XCUIApplication()
        app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
        app.launchArguments = ["--ui-testing", "--ui-testing-backend", "plex",
                               "--ui-testing-fixture", "browse", "--ui-testing-initial-tab", "settings"]
        app.launch()
        continueAfterFailure = false
        XCTAssertTrue(app.staticTexts["Backend"].waitForExistence(timeout: 10), "Account & Server detail")
        let discover = app.buttons["Re-discover servers"]
        XCTAssertTrue(discover.waitForExistence(timeout: 5))
        XCTAssertFalse(discover.isEnabled, "Fixtures must not discover real Plex servers")
        let accountRow = app.buttons["labstream.settings.category.accountServer"]
        let close = app.buttons["Close"].firstMatch
        if close.exists && close.isHittable {
            XCTAssertFalse(accountRow.exists, "compact Settings uses a single form")
            checkpoint("settings-compact")
            close.tap()
            XCTAssertTrue(app.staticTexts["Continue Watching"].waitForExistence(timeout: 5))
            return
        }
        XCTAssertTrue(accountRow.waitForExistence(timeout: 5), "missing regular-width category list")
        XCTAssertTrue(accountRow.isSelected, "the first category is selected by default")

        let playbackRow = app.buttons["labstream.settings.category.playback"]
        playbackRow.tap()
        let quality = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Home / Local Quality")).firstMatch
        XCTAssertTrue(quality.waitForExistence(timeout: 5), "Playback detail")
        XCTAssertTrue(playbackRow.isSelected, "the tapped category is selected")
        XCTAssertFalse(accountRow.isSelected, "one selected category")
        XCTAssertFalse(app.staticTexts["Backend"].exists, "the detail shows only the selected category")
        XCTAssertGreaterThan(quality.frame.minX, playbackRow.frame.maxX, "detail sits right of the list")

        checkpoint("settings-two-columns")
    }

    /// Downloads has no detail page: a tap on an unfinished row opens its actions (Pause, Delete),
    /// and a long-press offers the same; nothing is pushed.
    @MainActor
    func testUnfinishedDownloadRowTapOpensItsActions() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
        app.launchArguments = ["--ui-testing", "--ui-testing-backend", "plex", "--ui-testing-fixture", "browse",
                               "--ui-testing-initial-tab", "offline", "--ui-testing-download-rows"]
        app.launch()
        let downloading = app.staticTexts["Atlas Station"].firstMatch
        XCTAssertTrue(downloading.waitForExistence(timeout: 15), "downloading row")
        let statuses = app.descendants(matching: .any).matching(identifier: "download.status")
        XCTAssertTrue(statuses.allElementsBoundByIndex.contains {
            $0.label == "Download status" && $0.value as? String == "Downloading. 42% • 6 min left"
        }, "the compact transfer row keeps its full status available to VoiceOver")
        downloading.tap()
        let pause = app.buttons["Pause"].firstMatch
        XCTAssertTrue(pause.waitForExistence(timeout: 5), "actions menu offers Pause")
        XCTAssertTrue(app.buttons["Delete Download"].exists, "actions menu offers Delete")
        XCTAssertFalse(app.descendants(matching: .any)["download.detail"].exists, "no detail page")
        checkpoint("downloads-row-actions")
        if app.buttons["Cancel"].exists { app.buttons["Cancel"].tap() } else { app.tap() }

        downloading.press(forDuration: 1.0)
        let delete = app.buttons["Delete Download"].firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 5), "context menu offers Delete")
        delete.tap()
        let confirmation = app.staticTexts["Delete download of “Atlas Station”?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        checkpoint("downloads-confirmation")
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 5) && cancel.isHittable)
        cancel.tap()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        XCTAssertTrue(downloading.isHittable)
    }

    /// #360: use the real Home LazyHStack with landscape-first mixed artwork. Test both
    /// visible cards and a later card after horizontal realization changes the lazy row.
    @MainActor
    func testHomeMixedArtworkShelvesHaveStableGeometry() {
        for backend in ["plex", "jellyfin", "emby"] {
            let app = XCUIApplication()
            app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
            app.launchArguments = ["--ui-testing", "--ui-testing-backend", backend,
                                   "--ui-testing-fixture", "browse"]
            app.launch()
            XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier CONTAINS %@", "-orbit"))
                .firstMatch.waitForExistence(timeout: 10))

            for (kind, title, nextTitle) in [
                ("movie", "Mixed Artwork Movies", "Mixed Artwork Shows"),
                ("show", "Mixed Artwork Shows", "Mixed Artwork Episodes"),
                ("episode", "Mixed Artwork Episodes", "")
            ] {
                let railID = backend == "plex" ? "fixture-shapes-\(kind)"
                    : "\(backend)-fixture-shapes-\(kind)"
                let first = app.buttons["labstream.home.\(railID).\(backend)-shapes-\(kind)-0"]
                let rail = app.scrollViews["labstream.home.rail.\(railID)"]
                let scene = app.sceneFrame
                let viewport = scene.insetBy(dx: 0, dy: 90)
                for _ in 0..<12 {
                    if rail.exists {
                        let frame = rail.frame
                        // The final shelf can end at the bottom of the scroll range, inside
                        // the 90-point margin. Keep the gesture center clear of the bar and
                        // the whole shelf on screen instead of dragging against that limit.
                        if first.exists, frame.minY >= viewport.minY, frame.midY <= viewport.maxY,
                           frame.maxY <= scene.maxY, first.isHittable,
                           nextTitle.isEmpty || app.staticTexts[nextTitle].isHittable { break }
                        let delta = frame.minY < viewport.minY
                            ? max(-220, frame.minY - viewport.minY - 20)
                            : min(220, max(80, frame.maxY - viewport.maxY + 20))
                        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
                        start.press(forDuration: 0.01,
                                    thenDragTo: start.withOffset(CGVector(dx: 0, dy: -delta)))
                    } else {
                        app.swipeUp()
                    }
                }
                XCTAssertTrue(first.isHittable, "\(backend) \(kind) shelf should be reachable")
                let second = app.buttons["labstream.home.\(railID).\(backend)-shapes-\(kind)-1"]
                XCTAssertTrue(second.exists)
                let firstFrame = first.frame
                XCTAssertGreaterThan(firstFrame.height, 0)
                XCTAssertEqual(firstFrame.height, second.frame.height, accuracy: 1)
                XCTAssertEqual(firstFrame.minY, second.frame.minY, accuracy: 1)
                XCTAssertTrue(app.staticTexts[title].exists)
                XCTAssertLessThanOrEqual(app.staticTexts[title].frame.maxY, firstFrame.minY,
                                         "Cards must start below their own header")
                if !nextTitle.isEmpty {
                    XCTAssertTrue(app.staticTexts[nextTitle].exists)
                    XCTAssertLessThanOrEqual(firstFrame.maxY, app.staticTexts[nextTitle].frame.minY,
                                             "Labels must finish before the next header")
                }
                XCTAssertTrue(rail.exists)
                let last = app.buttons["labstream.home.\(railID).\(backend)-shapes-\(kind)-7"]
                for _ in 0..<8 {
                    if last.exists, scene.contains(last.frame), !last.frame.isEmpty, last.isHittable { break }
                    rail.swipeLeft()
                }
                XCTAssertTrue(last.isHittable)
                XCTAssertEqual(firstFrame.height, last.frame.height, accuracy: 1,
                               "Realizing later artwork must not resize the shelf")
                XCTAssertEqual(firstFrame.minY, last.frame.minY, accuracy: 1)
                checkpoint("home-mixed-artwork-\(backend)-\(kind)")
            }
            app.terminate()
        }
    }

    /// #415: the restricted Offline surface keeps its status in navigation chrome. Reconnect,
    /// Sign In, and Settings must all be reachable (the old top inset covered the toolbar).
    @MainActor
    func testOfflineLaunchKeepsToolbarActionsReachable() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
        app.launchArguments = ["--ui-testing", "--ui-testing-fixture", "offline"]
        app.launch()

        let reconnect = app.buttons["labstream.offline-launch.reconnect"]
        XCTAssertTrue(reconnect.waitForExistence(timeout: 10))
        XCTAssertTrue(reconnect.isHittable)
        XCTAssertTrue(app.buttons["Sign In"].isHittable)
        XCTAssertTrue(app.buttons["Settings"].isHittable)
        checkpoint("offline-launch")
        app.buttons["Sign In"].tap()
        XCTAssertTrue(app.buttons["Sign in with Plex"].waitForExistence(timeout: 5))
        checkpoint("offline-sign-in")
    }

    /// Report a problem is reachable from Settings and opens the report screen with the note
    /// field, the GitHub handoff and a report that names the build and device.
    @MainActor
    func testReportAProblemOpensFromSettings() {
        let app = XCUIApplication()
        app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
        app.launchArguments = ["--ui-testing", "--ui-testing-backend", "plex",
                               "--ui-testing-fixture", "browse", "--ui-testing-initial-tab", "settings"]
        app.launch()

        // Regular width shows Settings in two columns; open the category that holds the row.
        XCTAssertTrue(app.staticTexts["Backend"].waitForExistence(timeout: 10))
        let about = app.buttons["labstream.settings.category.about"]
        if about.exists { about.tap() }
        let report = app.buttons["Report a problem"].firstMatch
        for _ in 0..<12 {
            if report.exists && report.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(report.exists && report.isHittable, "Settings has no reachable Report a problem row")
        report.tap()

        XCTAssertTrue(app.buttons["feedback.openIssue"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["feedback.note"].exists)
        let model = NSPredicate(format: "label CONTAINS %@", "- Device model: ")
        XCTAssertTrue(app.staticTexts.containing(model).firstMatch.waitForExistence(timeout: 5),
                      "the previewed report names the device model")
        checkpoint("report-a-problem")
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(app.buttons["feedback.openIssue"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(report.isHittable, "Cancel returns to the same Settings row")
    }

    /// #258: for a fixed device, orientation, and chrome state, the player chrome must occupy the
    /// same screen-relative frames whatever the source aspect (pillarboxed 4:3/16:9 or
    /// letterboxed 2.39:1) and whatever menu set the item offers.
    @MainActor
    func testPlayerChromeFramesAreStableAcrossSourceAspects() throws {
        // A phone-class player scene (slab iPhone, folded iPhone Duo) is locked to landscape; a
        // large scene (iPad, unfolded Duo) keeps the device orientation, so audit both there.
        let orientations = try playerAuditOrientations()
        defer { orientDevice(.portrait) }
        for (orientation, landscape) in orientations {
            orientDevice(orientation)
            try assertStableChrome(landscape: landscape)
        }
    }

    @MainActor
    private func assertStableChrome(landscape: Bool) throws {
        let orientationLabel = landscape ? "landscape" : "portrait"
        // One arrangement everywhere: the menu row and the transport never change with the
        // item's menu set (Quality is always present, dimmed when unavailable). On a large portrait scene (unfolded Duo upright,
        // iPad portrait) the chrome overlays the aspect-fit video rectangle, so frames follow the
        // source aspect there and are compared only across menu sets of one aspect.
        var references: [String: [String: CGRect]] = [:]
        for (aspect, allMenus) in [("16x9", false), ("239x100", false), ("4x3", false),
                                   ("16x9", true), ("239x100", true), ("4x3", true)] {
            let (frames, skips, followsVideoRect) = try chromeFrames(aspect: aspect, allMenus: allMenus,
                                                                    landscape: landscape)
            XCTAssertNotNil(skips["Skip back 10 seconds"], "−10 for \(aspect)")
            XCTAssertNotNil(skips["Skip forward 10 seconds"], "+10 for \(aspect)")
            XCTAssertTrue(skips.count == 2 || skips.count == 4, "±10, optionally ±30, for \(aspect)")
            let merged = frames.merging(skips) { first, _ in first }
            let key = followsVideoRect ? aspect : "all"
            if let reference = references[key] {
                try assertSameFrames(reference, merged,
                                     context: "\(orientationLabel) \(aspect) all-menus=\(allMenus)")
            } else {
                references[key] = merged
            }
        }
    }

    private func assertSameFrames(_ reference: [String: CGRect], _ frames: [String: CGRect],
                                  context: String) throws {
        XCTAssertEqual(Set(reference.keys), Set(frames.keys), "same controls for \(context)")
        for (label, frame) in reference {
            let other = try XCTUnwrap(frames[label], "\(label) missing for \(context)")
            XCTAssertEqual(frame.minX, other.minX, accuracy: 0.5, "\(label) x for \(context)")
            XCTAssertEqual(frame.minY, other.minY, accuracy: 0.5, "\(label) y for \(context)")
            XCTAssertEqual(frame.width, other.width, accuracy: 0.5, "\(label) width for \(context)")
            XCTAssertEqual(frame.height, other.height, accuracy: 0.5, "\(label) height for \(context)")
        }
    }

    /// The player's landscape lock is decided from the measured scene (short side below 500 pt
    /// is phone-class), never from the idiom. Started in portrait, a phone-class player scene
    /// must come up landscape; a large scene (iPad, the unfolded iPhone Duo) must not be rotated.
    /// On the Duo simulator this exercises whichever display it booted on (folded by default).
    @MainActor
    func testPlayerLandscapeLockFollowsMeasuredSceneClass() throws {
        orientDevice(.portrait)
        let app = launchPlayerFixture(aspect: "16x9", paused: true)
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 30), "player chrome")
        XCTAssertTrue(app.sliders["playback.timeline"].waitForExistence(timeout: 5), "timeline")

        let window = try windowAfterPortraitLaunch(app)
        assertControlsInside(window, app: app, context: "lock")
        checkpoint("player-lock-\(Int(window.width))x\(Int(window.height))")
    }

    /// Setting the current orientation again can stall for a minute waiting for an
    /// animation-complete notification from SpringBoard after the player terminates.
    @MainActor
    func orientDevice(_ orientation: UIDeviceOrientation) {
        if XCUIDevice.shared.orientation != orientation {
            XCUIDevice.shared.orientation = orientation
        }
    }

    /// Mirrors `MobilePlayerOrientationLockPolicy.phoneShortSideLimit`.
    private static let phoneShortSideLimit: CGFloat = 500

    @MainActor
    private func windowAfterPortraitLaunch(_ app: XCUIApplication) throws -> CGRect {
        let initial = try waitForWindow(app, context: "player scene size")
        let phone = min(initial.width, initial.height) < Self.phoneShortSideLimit
        if phone ? initial.width > initial.height : initial.height > initial.width { return initial }
        return try waitForWindow(app, landscape: phone, context: "player lock for \(initial.size)")
    }

    /// Orientations a player audit should cover, from the measured player scene: a large scene
    /// keeps the device orientation (audit portrait and landscape), a phone-class one is locked.
    @MainActor
    private func playerAuditOrientations() throws -> [(device: UIDeviceOrientation, landscape: Bool)] {
        orientDevice(.portrait)
        let app = launchPlayerFixture(aspect: "16x9", paused: true)
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 30), "player audit chrome")
        let window = try windowAfterPortraitLaunch(app)
        return min(window.width, window.height) >= Self.phoneShortSideLimit
            ? [(.portrait, false), (.landscapeLeft, true)] : [(.portrait, true)]
    }

    @MainActor
    private func assertControlsInside(_ window: CGRect, app: XCUIApplication, context: String) {
        for element in [app.buttons["Close"], app.sliders["playback.timeline"]] {
            XCTAssertTrue(element.exists)
            XCTAssertTrue(window.contains(element.frame),
                          "\(element.identifier.isEmpty ? element.label : element.identifier) inside window (\(context))")
        }
    }

    @MainActor
    private func launchPlayerFixture(aspect: String, paused: Bool, allMenus: Bool = false,
                                     pose: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
        if let pose { app.launchEnvironment["LABSTREAM_DEBUG_DUO_POSE"] = pose }
        app.launchArguments = ["--ui-testing", "--ui-testing-fixture", "player",
                               "--ui-testing-player-aspect", aspect, "--ui-testing-player-geometry"]
            + (paused ? ["--ui-testing-player-paused"] : [])
            + (allMenus ? ["--ui-testing-player-all-menus"] : [])
        app.launch()
        return app
    }

    @MainActor
    private func chromeFrames(aspect: String, allMenus: Bool, landscape: Bool) throws
        -> ([String: CGRect], [String: CGRect], Bool) {
        let app = launchPlayerFixture(aspect: aspect, paused: true, allMenus: allMenus)
        defer { app.terminate() }

        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 30), "player chrome for \(aspect)")
        let play = app.buttons["Play"]
        XCTAssertTrue(play.waitForExistence(timeout: 15), "paused chrome for \(aspect)")
        let window = try waitForWindow(app, landscape: landscape, context: "player \(aspect), all menus \(allMenus)")
        let timeline = app.sliders["playback.timeline"]
        XCTAssertTrue(timeline.exists || timeline.waitForExistence(timeout: 5))
        let displayMode = app.buttons["Zoom video to fill"]
        XCTAssertTrue(displayMode.exists || displayMode.waitForExistence(timeout: 5), "display-mode button for \(aspect)")
        let airPlay = app.descendants(matching: .any)["AirPlay"].firstMatch
        XCTAssertTrue(airPlay.exists || airPlay.waitForExistence(timeout: 5), "AirPlay button for \(aspect)")

        var frames = ["timeline": timeline.frame]
        for (key, control) in [("close", close), ("play", play), ("displayMode", displayMode), ("airPlay", airPlay)] {
            frames[key] = assertHitTarget(control, "\(key) for \(aspect)")
        }

        // One fixed menu set, Quality first and always present (dimmed when unavailable), so the
        // item's menu set never moves a button. There is no More overflow.
        for circle in ["Quality", "Subtitles", "Audio", "Chapters", "Speed", "Stats"] {
            let element = app.buttons.matching(NSPredicate(format: "label == %@", circle)).firstMatch
            XCTAssertTrue(element.exists || element.waitForExistence(timeout: 5), "\(circle) circle for \(aspect)")
            frames["circle.\(circle)"] = assertHitTarget(element, "\(circle) circle for \(aspect)")
        }
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label == %@", "More")).firstMatch.exists,
                       "no More overflow for \(aspect)")

        let followsVideoRect = window.height > window.width
            && min(window.width, window.height) >= Self.phoneShortSideLimit
        var skips: [String: CGRect] = [:]
        for label in ["Skip back 30 seconds", "Skip back 10 seconds",
                      "Skip forward 10 seconds", "Skip forward 30 seconds"] {
            // The zero-size hardware-keyboard shortcut buttons share these labels; skip them.
            guard let element = app.buttons.matching(identifier: label).allElementsBoundByIndex
                .first(where: { $0.frame.width > 0 && $0.isHittable }) else { continue }
            skips[label] = assertHitTarget(element, "\(label) for \(aspect)")
        }

        let orientationLabel = window.width > window.height ? "landscape" : "portrait"
        checkpoint("player-chrome-\(orientationLabel)-\(aspect)\(allMenus ? "-all-menus" : "")")
        return (frames, skips, followsVideoRect)
    }

    @MainActor
    func testPlaybackFailureOffersRecoveryAndClosesToTheFixture() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
        app.launchArguments = ["--ui-testing", "--ui-testing-fixture", "player", "--ui-testing-player-failed"]
        app.launch()
        let retry = app.buttons["playback.retry"]
        let close = app.buttons["playback.failure.close"]
        let report = app.buttons["playback.report"]
        XCTAssertTrue(retry.waitForExistence(timeout: 30))
        for action in [retry, close, report] {
            XCTAssertTrue(action.isHittable, "\(action.identifier) should be reachable on the failure card")
            XCTAssertTrue(app.sceneFrame.contains(action.frame))
        }
        checkpoint("player-failure")
        close.tap()
        XCTAssertTrue(app.buttons["mobile.fixture.player.reopen"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testSkipIntroDismissesTheMarker() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
        app.launchArguments = ["--ui-testing", "--ui-testing-fixture", "player",
                               "--ui-testing-player-skip-marker", "-playerSkipIntroMode", "manual"]
        app.launch()
        let skip = app.buttons["Skip Intro"]
        XCTAssertTrue(skip.waitForExistence(timeout: 30) && skip.isHittable)
        checkpoint("player-skip-intro")
        skip.tap()
        XCTAssertTrue(skip.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["playback.retry"].exists)
    }

    /// Buffering overlay staging: the held `.buffering` fixture shows the stage-1 spinner after
    /// the show delay, escalates to the stage-2 card, and a paused wait presents the card
    /// directly. With chrome visible each stage sits between the top bar and the scrubber.
    @MainActor
    func testBufferingStatusStagesSitBetweenChrome() throws {
        continueAfterFailure = false
        // Phone-class player scenes are locked to landscape; large scenes are audited both ways.
        let orientations = try playerAuditOrientations()
        defer { orientDevice(.portrait) }
        for (orientation, landscape) in orientations {
            orientDevice(orientation)
            let label = landscape ? "landscape" : "portrait"
            let app = XCUIApplication()
            app.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
            app.launchArguments = ["--ui-testing", "--ui-testing-fixture", "player",
                                   "--ui-testing-player-buffering"]
            app.launch()
            try waitForWindow(app, landscape: landscape, context: "buffering spinner")
            let spinner = app.descendants(matching: .any)["playback.transportStatus.spinner"]
            XCTAssertTrue(spinner.exists || spinner.waitForExistence(timeout: 30), "stage-1 spinner (\(label))")
            XCTAssertFalse(app.buttons["playback.buffer.playPause"].exists,
                           "stage 1 must not show the card action (\(label))")
            assertBetweenVisibleChrome(spinner.frame, in: app, context: "spinner \(label)")
            checkpoint("buffering-stage1-spinner-\(label)")
            let cardAction = app.buttons["playback.buffer.playPause"]
            XCTAssertTrue(cardAction.waitForExistence(timeout: 10), "stage-2 card (\(label))")
            // SwiftUI publishes the new button before the outgoing spinner has disappeared.
            XCTAssertTrue(spinner.waitForNonExistence(timeout: 5), "spinner retired (\(label))")
            XCTAssertEqual(cardAction.label, "Pause")
            // The card escalates shortly before the controls' five-second auto-hide.
            // Exercise the hidden state, then reveal the controls for a stable measurement.
            let close = app.buttons["Close"]
            XCTAssertTrue(close.waitForNonExistence(timeout: 10), "playing controls auto-hide (\(label))")
            XCTAssertTrue(cardAction.isHittable, "buffering action survives auto-hide (\(label))")
            let surface = app.descendants(matching: .any)["playback.surface"].firstMatch
            surface.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.3)).tap()
            XCTAssertTrue(close.waitForExistence(timeout: 5), "reveal while buffering (\(label))")
            XCTAssertTrue(cardAction.isHittable, "buffering action remains usable (\(label))")
            assertBetweenVisibleChrome(cardAction.frame, in: app, context: "card \(label)")
            checkpoint("buffering-stage2-card-\(label)")
            app.terminate()

            let paused = XCUIApplication()
            paused.launchEnvironment["LABSTREAM_UNIT_TEST_HOST"] = "0"
            paused.launchArguments = ["--ui-testing", "--ui-testing-fixture", "player",
                                      "--ui-testing-player-buffering", "--ui-testing-player-paused"]
            paused.launch()
            let resume = paused.buttons["playback.buffer.playPause"]
            XCTAssertTrue(resume.waitForExistence(timeout: 30), "paused card (\(label))")
            XCTAssertEqual(resume.label, "Resume when ready")
            XCTAssertTrue(paused.buttons["Close"].waitForExistence(timeout: 5))
            try waitForWindow(paused, landscape: landscape, context: "paused buffering card")
            assertBetweenVisibleChrome(resume.frame, in: paused, context: "paused card \(label)")
            checkpoint("buffering-paused-card-chrome-\(label)")
            paused.terminate()
        }
    }

    @MainActor
    private func assertBetweenVisibleChrome(_ frame: CGRect, in app: XCUIApplication, context: String) {
        let close = app.buttons["Close"]
        let timeline = app.sliders["playback.timeline"]
        XCTAssertTrue(close.exists && timeline.exists, "visible controls for \(context)")
        XCTAssertGreaterThan(frame.minY, close.frame.maxY, "\(context) clears the top bar")
        XCTAssertLessThan(frame.maxY, timeline.frame.minY, "\(context) clears the scrubber")
    }

    /// Book (Resolved decision 7), through the DEBUG pose override on a sideways player scene:
    /// the transport, title, scrubber and circles move together into the trailing half; the top
    /// row stays where it is. Runs on any landscape player scene (the folded Duo, a slab iPhone,
    /// iPad landscape); real-fold evidence stays a manual gate.
    @MainActor
    func testBookPoseMovesTheControlGroupIntoTheTrailingHalf() throws {
        let app = launchPlayerFixture(aspect: "16x9", paused: true, pose: "book")
        var rotated = false
        defer {
            if rotated { orientDevice(.portrait) }
            app.terminate()
        }
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 30), "player chrome")
        let timeline = app.sliders["playback.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        let initial = try waitForWindow(app, context: "initial book pose")
        if initial.height > initial.width {
            orientDevice(.landscapeLeft)
            rotated = true
        }
        let window = try waitForWindow(app, landscape: true, context: "book pose")
        let play = app.buttons["Play"]
        XCTAssertTrue(play.waitForExistence(timeout: 15))
        let stats = app.buttons.matching(NSPredicate(format: "label == %@", "Stats")).firstMatch
        XCTAssertTrue(stats.waitForExistence(timeout: 5))
        for element in [timeline, play, stats] {
            XCTAssertGreaterThan(element.frame.minX, window.midX,
                                 "\(element.label) sits after the hinge")
        }
        XCTAssertLessThan(close.frame.maxX, window.midX, "the top row does not move")
        checkpoint("player-book-\(Int(window.width))x\(Int(window.height))")
    }

    /// Unfolded upright (and any large portrait scene): no lock, and the chrome overlays the
    /// aspect-fit video rectangle rather than the black bands.
    @MainActor
    func testLargePortraitChromeOverlaysTheVideoRect() throws {
        orientDevice(.portrait)
        let app = launchPlayerFixture(aspect: "16x9", paused: true)
        defer { app.terminate() }
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 30), "player chrome")
        let window = try windowAfterPortraitLaunch(app)
        try XCTSkipUnless(min(window.width, window.height) >= Self.phoneShortSideLimit,
                          "needs a large portrait player scene")
        let videoHeight = max(window.width * 9 / 16, 300)
        let band = CGRect(x: window.minX, y: window.midY - videoHeight / 2,
                          width: window.width, height: videoHeight).insetBy(dx: 0, dy: -1)
        let timeline = app.sliders["playback.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        XCTAssertTrue(band.contains(close.frame), "Close inside the video rectangle")
        XCTAssertTrue(band.contains(timeline.frame), "scrubber inside the video rectangle")
        checkpoint("player-upright-\(Int(window.width))x\(Int(window.height))")
    }

    /// Tabletop through the DEBUG override on a large portrait scene: the picture takes the top
    /// half and the same controls form a deck below the hinge that does not auto-hide.
    @MainActor
    func testTabletopPoseBuildsAControlDeckBelowTheHinge() throws {
        orientDevice(.portrait)
        let app = launchPlayerFixture(aspect: "16x9", paused: false, pose: "tabletop")
        defer { app.terminate() }
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 30), "player chrome")
        let window = try windowAfterPortraitLaunch(app)
        try XCTSkipUnless(min(window.width, window.height) >= Self.phoneShortSideLimit,
                          "tabletop needs a large upright player scene")
        let timeline = app.sliders["playback.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(close.frame.minY, window.midY, "top row in the deck")
        XCTAssertGreaterThan(timeline.frame.minY, close.frame.maxY, "scrubber below the top row")
        // Playing chrome would auto-hide after 5 s; the deck stays.
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: close)
        XCTAssertEqual(XCTWaiter().wait(for: [gone], timeout: 8), .timedOut, "the deck does not auto-hide")
        checkpoint("player-tabletop-\(Int(window.width))x\(Int(window.height))")
    }

    /// #258 on iPad: the chrome shows/hides the status bar with itself. Hiding and revealing the
    /// chrome must not move the chrome envelope (and so must not move the top controls or the
    /// centered overlays) by the status-bar inset.
    @MainActor
    func testPlayerChromeEnvelopeIsStableAcrossRevealAndHide() throws {
        let app = launchPlayerFixture(aspect: "16x9", paused: false)
        defer { app.terminate() }

        let surface = app.descendants(matching: .any)["playback.debug.chromeEnvelope"]
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 30))
        XCTAssertTrue(surface.waitForExistence(timeout: 5))
        let revealedSurface = surface.frame
        let revealedClose = close.frame
        let revealedTimeline = app.sliders["playback.timeline"].frame

        // Playing chrome auto-hides after a few seconds.
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
                                               object: close)
        XCTAssertEqual(XCTWaiter().wait(for: [hidden], timeout: 20), .completed, "chrome auto-hide")
        let hiddenSurface = surface.frame
        XCTAssertEqual(hiddenSurface.minY, revealedSurface.minY, accuracy: 0.5, "envelope top while hidden")
        XCTAssertEqual(hiddenSurface.height, revealedSurface.height, accuracy: 0.5, "envelope height while hidden")
        XCTAssertEqual(hiddenSurface.minX, revealedSurface.minX, accuracy: 0.5, "envelope leading while hidden")
        XCTAssertEqual(hiddenSurface.width, revealedSurface.width, accuracy: 0.5, "envelope width while hidden")

        surface.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()
        XCTAssertTrue(close.waitForExistence(timeout: 5), "chrome reveal")
        XCTAssertEqual(close.frame.minY, revealedClose.minY, accuracy: 0.5, "close after reveal")
        XCTAssertEqual(close.frame.minX, revealedClose.minX, accuracy: 0.5, "close after reveal")
        XCTAssertEqual(app.sliders["playback.timeline"].frame.minY, revealedTimeline.minY,
                       accuracy: 0.5, "timeline after reveal")
    }
}
