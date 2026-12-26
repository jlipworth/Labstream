import Foundation
import PMSKit
import Testing
@testable import Labstream

/// Jellyfin and Emby pick the Home or the Internet / Remote quality setting as Plex does (#691).
@MainActor
struct HomeNetworkQualityTests {
    private static let home = PlaybackPreferences.Keys.homeQualityKbps
    private static let remote = PlaybackPreferences.Keys.remoteQualityKbps

    @Test(arguments: [MediaBackendKind.jellyfin, .emby])
    func homeServerUsesTheHomeSetting(backend: MediaBackendKind) async throws {
        let checks = TestLockedBox(0)
        let model = makeModel(activeBackend: backend) { url in
            checks.withValue { $0 += 1 }
            return url.host() == "home.example.test"
        }
        #expect(model.activeStreamingQualityDefaultsKey == Self.remote)
        apply("home.example.test", backend, to: model)
        // Remote until the check answers.
        #expect(model.activeStreamingQualityDefaultsKey == Self.remote)
        try await eventually { model.activeStreamingQualityDefaultsKey == Self.home }
        #expect(model.activeStreamingQualityScopeLabel == "Home/Local")
        #expect(model.activeStreamingQuality == StreamingQualitySelection(
            kbps: PlaybackPreferences.qualityKbps(forDefaultsKey: Self.home), defaultsKey: Self.home))

        // Another server, elsewhere.
        apply("away.example.test", backend, to: model)
        #expect(model.activeStreamingQualityDefaultsKey == Self.remote)
        try await eventually { checks.value == 2 }
        await settle()
        #expect(model.activeStreamingQualityScopeLabel == "Internet/Remote")
    }

    @Test func signingOutForgetsTheAnswer() async throws {
        let model = makeModel(activeBackend: .jellyfin) { _ in true }
        apply("home.example.test", .jellyfin, to: model)
        try await eventually { model.activeStreamingQualityDefaultsKey == Self.home }
        model.clearBrowseSession(for: .jellyfin)
        #expect(model.homeNetworkBackends.isEmpty)
    }

    @Test func eachServerHasItsOwnAnswerAndSwitchingChecksAgain() async throws {
        let checks = TestLockedBox<[String]>([])
        let model = makeModel(activeBackend: .jellyfin) { url in
            checks.withValue { $0.append(url.host() ?? "") }
            return url.host() == "home.example.test"
        }
        apply("home.example.test", .jellyfin, to: model)
        apply("away.example.test", .emby, to: model)
        try await eventually { model.homeNetworkBackends == [.jellyfin] && checks.value.count == 2 }

        model.activeBackend = .emby
        #expect(model.activeStreamingQualityDefaultsKey == Self.remote)
        try await eventually { checks.value.count == 3 }
        model.activeBackend = .jellyfin
        try await eventually { model.activeStreamingQualityDefaultsKey == Self.home }
        #expect(checks.value.count == 4)
    }

    /// The first server's slow answer must not apply to the second.
    @Test func lateAnswerForAReplacedServerIsIgnored() async throws {
        // Like the real lookup, the held check ignores cancellation, so it really answers last.
        let held = TestLockedBox<CheckedContinuation<Void, Never>?>(nil)
        let answers = TestLockedBox<[String]>([])
        let model = makeModel(activeBackend: .emby) { url in
            let isHome = url.host() == "home.example.test"
            if isHome { await withCheckedContinuation { continuation in held.withValue { $0 = continuation } } }
            answers.withValue { $0.append(url.host() ?? "") }
            return isHome
        }
        apply("home.example.test", .emby, to: model)
        try await eventually { held.value != nil }
        apply("away.example.test", .emby, to: model)
        try await eventually { answers.value == ["away.example.test"] }
        await settle()
        held.value?.resume()
        try await eventually { answers.value.count == 2 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.homeNetworkBackends.isEmpty)
    }

    /// Play pressed while the check still runs must not silently get the Remote limit at home.
    @Test func playbackWaitsBrieflyForARunningCheck() async throws {
        let held = TestLockedBox<CheckedContinuation<Void, Never>?>(nil)
        let model = makeModel(activeBackend: .jellyfin) { _ in
            await withCheckedContinuation { continuation in held.withValue { $0 = continuation } }
            return true
        }
        apply("home.example.test", .jellyfin, to: model)
        try await eventually { held.value != nil }
        // A lookup that does not answer cannot hold playback up.
        #expect(await model.settledStreamingQuality(timeout: .milliseconds(20)).defaultsKey == Self.remote)
        let pending = Task { await model.settledStreamingQuality(timeout: .seconds(30)) }
        await settle()
        held.value?.resume()
        #expect(await pending.value.defaultsKey == Self.home)
    }

    @Test func plexNeverUsesTheCheck() async {
        let checks = TestLockedBox(0)
        let model = makeModel(activeBackend: .plex) { _ in checks.withValue { $0 += 1 }; return true }
        model.serverBaseURL = URL(string: "https://home.example.test")
        model.refreshHomeNetwork(for: .plex)
        await settle()
        #expect(checks.value == 0)
        #expect(model.activeStreamingQualityDefaultsKey == Self.remote)
        model.selectedServerConnectionIsLocal = true
        #expect(model.activeStreamingQualityDefaultsKey == Self.home)
        #expect(model.activeStreamingQualityScopeLabel == "Home/Local")
    }

    @Test(arguments: [
        ("http://127.0.0.1:8096", true), ("http://localhost:8096", true), ("http://[::1]:8096", true),
        ("https://198.51.100.7", false), ("https://media.invalid", false),
    ])
    func resolverAnswersForKnownHosts(url: String, isHome: Bool) async throws {
        #expect(await HomeNetworkResolver.isOnHomeNetwork(try #require(URL(string: url))) == isHome)
    }

    /// Exercises the real lookup, route and interface calls with this machine's own LAN address.
    @Test func resolverRecognizesThisMachinesOwnNetwork() async throws {
        let lan = PlaybackConnectionRouteResolver.currentInterfaces()
            .first { $0.isWiFiOrEthernet && $0.address.isV4 && $0.address.isPrivate && !$0.address.isLinkLocal }
        guard let lan else { return } // No private LAN on this host.
        let host = lan.address.bytes.map(String.init).joined(separator: ".")
        #expect(await HomeNetworkResolver.isOnHomeNetwork(try #require(URL(string: "http://\(host):8096"))))
    }

    private func makeModel(activeBackend: MediaBackendKind,
                           isOnHomeNetwork: @escaping @Sendable (URL) async -> Bool) -> AppModel {
        AppModel(identity: ClientIdentity(clientIdentifier: "device-1", product: "Labstream",
                                          version: "1", deviceName: "Test Device"),
                 activeBackend: activeBackend, isOnHomeNetwork: isOnHomeNetwork)
    }

    private func apply(_ host: String, _ backend: MediaBackendKind, to model: AppModel) {
        model.applyMediaBrowserSession(backend: backend, server: URL(string: "https://\(host)")!,
                                       token: "token-1", userID: "user-1", serverID: "server-1")
    }

    /// Polls, because the recorded checks are not observable.
    private func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }
}
