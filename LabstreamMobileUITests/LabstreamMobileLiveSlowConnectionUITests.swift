import XCTest

/// Five minutes of a converted film over a connection a little too slow for it (#685), on each real
/// fixture server. These run only when named, one server at a time:
///
///     scripts/fixture-simulator-check.py iphone --allow-simulator --only LabstreamMobileLiveSlowConnectionUITests/testPlexSlowConnection
///     scripts/playback-freezes.py build/fixture-simulator-check/iphone/app-diagnostics.jsonl
///
/// `scripts/fault_proxy.py` holds every response together to one speed, and the second command counts
/// the freezes. The test itself only checks that the film started, so it measures any version of the app.
final class LabstreamMobileLiveSlowConnectionUITests: XCTestCase {
    /// About 90% of what each server really sends for Drift Harbor at the 8 Mbps setting, measured over
    /// 60 seconds of segments: Plex 5.6 Mbps, Jellyfin 3.45, Emby 3.6. A synthetic picture needs less
    /// than the setting allows, so a limit just below 8 Mbps would never be reached.
    private static let slowMbps = ["plex": 5.0, "jellyfin": 3.1, "emby": 3.2]
    private static let watchSeconds: TimeInterval = 300

    @MainActor func testPlexSlowConnection() async throws { try await watch("plex", adaptive: true) }
    @MainActor func testJellyfinSlowConnection() async throws { try await watch("jellyfin", adaptive: true) }
    @MainActor func testEmbySlowConnection() async throws { try await watch("emby", adaptive: true) }

    @MainActor
    private func watch(_ backend: String, adaptive: Bool) async throws {
        try await setFaults([], for: backend)
        // Drift Harbor is MPEG-2, so the server always converts it, and it starts at 4:00 of 10:00.
        let app = try fixtureServerApp(backend, [
            "--ui-testing-capture", "--ui-testing-open-item", "Drift Harbor",
            "-homeMaxVideoBitrateKbps", "8000", "-remoteMaxVideoBitrateKbps", "8000",
            "-playerAdaptiveBitrateEnabled", adaptive ? "YES" : "NO", "-diagnosticLoggingEnabled", "YES"])
        let url = try XCTUnwrap(app.launchArguments.firstIndex(of: "--fixture-server-url")) + 1
        let direct = try XCTUnwrap(URL(string: app.launchArguments[url]))
        app.launchArguments[url] = try fixtureServerValue("FAULTS", backend) + direct.path
        app.launch()
        defer { app.terminate() }
        let resume = app.buttons["Resume"].firstMatch
        XCTAssertTrue(resume.waitForExistence(timeout: 45), "Drift Harbor opens partly watched")

        try await setFaults([["path": "", "mbps": try XCTUnwrap(Self.slowMbps[backend])]], for: backend)
        resume.tap()
        XCTAssertTrue(app.descendants(matching: .any)["playback.surface"].firstMatch.waitForExistence(timeout: 60))
        let end = Date().addingTimeInterval(Self.watchSeconds)
        let spinner = app.descendants(matching: .any)["playback.transportStatus.spinner"].firstMatch
        let card = app.buttons["playback.buffer.playPause"].firstMatch
        var seen: Set<String> = []
        while Date() < end {
            for (name, element) in [("spinner", spinner), ("card", card), ("failed", app.buttons["playback.retry"].firstMatch)]
            where !seen.contains(name) && element.exists {
                seen.insert(name)
                checkpoint("\(backend)-slow-\(name)")
            }
            if seen.contains("failed") { break } // The film has stopped, so there is nothing more to count.
            try await Task.sleep(for: .seconds(1))
        }
        checkpoint("\(backend)-slow-end")
        try await setFaults([], for: backend)
        // Leaving the app writes the rest of its log to disk.
        XCUIDevice.shared.press(.home)
        try await Task.sleep(for: .seconds(3))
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
