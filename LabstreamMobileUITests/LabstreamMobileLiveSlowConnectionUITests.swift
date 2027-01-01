import XCTest

/// Five minutes of a converted film over a connection too slow for it (#685), on each real
/// fixture server. These run only when named, one server at a time:
///
///     LABSTREAM_TEST_STALL_LIMIT=900 scripts/fixture-simulator-check.py iphone --allow-simulator --only LabstreamMobileLiveSlowConnectionUITests/testPlexSlowConnection
///     scripts/playback-freezes.py build/fixture-simulator-check/iphone/app-diagnostics.jsonl
///
/// `scripts/fault_proxy.py` holds every response together to one speed, and the second command counts
/// the freezes. The tests only check that the player opened, so they measure any version of the app. Those
/// with Adaptive Bitrate on also fail when the film ends with an error, or when its time never advances for
/// 30 seconds in a row. They don't check that the quality was lowered: the second command lists that.
final class LabstreamMobileLiveSlowConnectionUITests: XCTestCase {
    /// What each server really sends for Drift Harbor at the 8 Mbps setting, measured over 60 seconds of
    /// segments. A synthetic picture needs less than the setting allows, so a limit just below 8 Mbps
    /// would never be reached.
    private static let neededMbps = ["plex": 5.6, "jellyfin": 3.45, "emby": 3.6]
    private static let watchSeconds: TimeInterval = 300

    // A little too slow: 90% of what the film needs.
    @MainActor func testPlexSlowConnection() async throws { try await watch("plex", share: 0.9) }
    @MainActor func testJellyfinSlowConnection() async throws { try await watch("jellyfin", share: 0.9) }
    @MainActor func testEmbySlowConnection() async throws { try await watch("emby", share: 0.9) }

    // Clearly too slow: 75%.
    @MainActor func testPlexSlowerConnection() async throws { try await watch("plex", share: 0.75) }
    @MainActor func testJellyfinSlowerConnection() async throws { try await watch("jellyfin", share: 0.75) }
    @MainActor func testEmbySlowerConnection() async throws { try await watch("emby", share: 0.75) }

    /// Resumed at 4:00, where Emby plays through the app's local proxy, and slow from the first request.
    @MainActor func testEmbyResumesOnASlowConnection() async throws {
        try await watch("emby", share: 0.9, resumed: true)
    }

    // Adaptive Bitrate on and slow from the first request, as in #821. The app steps down and has to stay
    // there: it used to go back up after about three and a half minutes, and then the film failed. Jellyfin
    // and Emby may wait up to 90 s while data arrives, so only a much slower connection makes them step down.
    @MainActor func testPlexAdaptiveBitrate() async throws { try await watchAdapting("plex") }
    @MainActor func testJellyfinAdaptiveBitrate() async throws { try await watchAdapting("jellyfin") }
    @MainActor func testEmbyAdaptiveBitrate() async throws { try await watchAdapting("emby") }

    @MainActor
    private func watchAdapting(_ backend: String) async throws {
        try await watch(backend, share: backend == "plex" ? 0.9 : 0.5, slowFromTheStart: true, adaptive: true, seconds: 420)
    }

    /// The film starts with a fifth more speed than it needs. Slow from the first request, AVPlayer
    /// first buffers so much that five minutes are too short to run dry.
    @MainActor
    private func watch(_ backend: String, share: Double, resumed: Bool = false, slowFromTheStart: Bool = false,
                       adaptive: Bool = false, seconds: TimeInterval? = nil) async throws {
        // Waiting for the Mac can take four minutes, and that counts. The default is eight for the whole test.
        executionTimeAllowance = 14 * 60
        try await setFaults([], for: backend) // Skips the test at once without the fixture servers.
        try await waitForAQuietMac()
        // Drift Harbor is MPEG-2, so the server always converts it. It starts at 4:00 of 10:00.
        let app = try fixtureServerApp(backend, [
            "--ui-testing-capture", "--ui-testing-open-item", "Drift Harbor",
            "-homeMaxVideoBitrateKbps", "8000", "-remoteMaxVideoBitrateKbps", "8000",
            "-playerAdaptiveBitrateEnabled", adaptive ? "YES" : "NO", "-diagnosticLoggingEnabled", "YES"]
            + (adaptive ? [keepPlayerControls] : [])) // The film's time is among the controls.
        let url = try XCTUnwrap(app.launchArguments.firstIndex(of: "--fixture-server-url")) + 1
        let direct = try XCTUnwrap(URL(string: app.launchArguments[url]))
        app.launchArguments[url] = try fixtureServerValue("FAULTS", backend) + direct.path
        app.launch()
        defer { app.terminate() }
        var play = app.buttons["Resume"].firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 45), "Drift Harbor opens partly watched")
        if !resumed { // Forget the position, so there is enough film left. The runner puts it back.
            for label in ["Mark Watched", "Mark Unwatched"] {
                let button = app.buttons[label].firstMatch
                XCTAssertTrue(button.waitForExistence(timeout: 15), label)
                button.tap()
            }
            play = app.buttons["Play"].firstMatch
            XCTAssertTrue(play.waitForExistence(timeout: 15), "the film starts from the beginning")
        }

        let needed = try XCTUnwrap(Self.neededMbps[backend])
        func limit(_ share: Double) async throws {
            try await setFaults([["path": "", "mbps": needed * share]], for: backend)
        }
        let slowFromTheStart = resumed || slowFromTheStart
        try await limit(slowFromTheStart ? share : 1.2)
        play.tap()
        XCTAssertTrue(app.descendants(matching: .any)["playback.surface"].firstMatch.waitForExistence(timeout: 60))
        let spinner = app.descendants(matching: .any)["playback.transportStatus.spinner"].firstMatch
        let card = app.buttons["playback.buffer.playPause"].firstMatch
        if !slowFromTheStart {
            _ = spinner.waitForExistence(timeout: 5)
            let started = Date().addingTimeInterval(90)
            while spinner.exists || card.exists, Date() < started { try await Task.sleep(for: .milliseconds(500)) }
            try await Task.sleep(for: .seconds(15))
            checkpoint("\(backend)-before-slow")
            try await limit(share)
        }
        let end = Date().addingTimeInterval(seconds ?? Self.watchSeconds)
        var seen: Set<String> = []
        var played = PlayedTime()
        let surface = app.descendants(matching: .any)["playback.surface"].firstMatch
        while Date() < end {
            for (name, element) in [("spinner", spinner), ("card", card), ("failed", app.buttons["playback.retry"].firstMatch)]
            where !seen.contains(name) && element.exists {
                seen.insert(name)
                checkpoint("\(backend)-slow-\(name)")
            }
            if seen.contains("failed") { break } // The film has stopped, so there is nothing more to count.
            if adaptive {
                let remaining = surface.exists ? app.visiblePlaybackRemainingSeconds : nil
                played.look(at: Date(), remaining: remaining)
                if remaining == nil, surface.exists, !spinner.exists, !card.exists { surface.tap() } // Shows the controls.
            }
            try await Task.sleep(for: .seconds(1))
        }
        checkpoint("\(backend)-slow-end")
        try await setFaults([], for: backend)
        // Leaving the app writes the rest of its log to disk.
        XCUIDevice.shared.press(.home)
        try await Task.sleep(for: .seconds(3))
        if adaptive { // Lowering the quality has to save the film (#863).
            XCTAssertFalse(seen.contains("failed"), "the film ended with an error")
            XCTAssertGreaterThanOrEqual(played.longest, 30, "the film never really played")
        }
    }

    /// How long the film's time advanced together with the clock, without a break. A spinner that isn't
    /// there proves nothing: "Reconnecting…", a frozen picture and a closed player don't have one either.
    private struct PlayedTime {
        private(set) var longest: TimeInterval = 0
        private var first: (at: Date, remaining: Int)?
        private var last: (at: Date, remaining: Int)?

        /// `remaining` is nil when the player or its time isn't on screen. One missed look is not a break.
        mutating func look(at now: Date, remaining: Int?) {
            guard let remaining, let first, let last, now.timeIntervalSince(last.at) <= 5,
                  remaining <= last.remaining,
                  Double(last.remaining - remaining) <= now.timeIntervalSince(last.at) + 3 else {
                // Standing still or away for more than five seconds, or a jump: start again.
                if let remaining { first = (now, remaining); last = first }
                return
            }
            guard remaining < last.remaining else { return }
            self.last = (now, remaining)
            longest = max(longest, min(now.timeIntervalSince(first.at), Double(first.remaining - remaining)))
        }
    }

    /// Starting a simulator keeps the Mac busy for minutes, and that alone can stop a film. The simulator
    /// reports the Mac's own load.
    @MainActor
    private func waitForAQuietMac() async throws {
        let deadline = Date().addingTimeInterval(240)
        var load = 0.0
        while getloadavg(&load, 1) == 1, load > 15, Date() < deadline { try await Task.sleep(for: .seconds(5)) }
        print("Mac load before playing: \(load)")
    }

    @MainActor
    private func setFaults(_ rules: [[String: Any]], for backend: String) async throws {
        var request = URLRequest(url: try XCTUnwrap(URL(string: fixtureServerValue("FAULTS", backend) + "/__faults")),
                                 timeoutInterval: 5)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: rules)
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 204, "the proxy accepts the rules")
    }
}
