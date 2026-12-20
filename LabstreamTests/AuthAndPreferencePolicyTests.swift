import Foundation
import PMSKit
import Testing
@testable import Labstream

// MARK: - AuthorizationPollingCoordinatorTests

@MainActor
struct AuthorizationPollingCoordinatorTests {
    @Test func staleFinishAndCancelCannotClearReplacementPoll() {
        var coordinator = AuthorizationPollingCoordinator()
        let firstOwner = UUID()
        let secondOwner = UUID()
        let firstTask = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        let secondTask = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }

        coordinator.install(ownerID: firstOwner,
                            plexPINIDs: [1, 2],
                            task: firstTask)
        #expect(coordinator.ownsPlexPINs([1, 2], ownerID: firstOwner))

        coordinator.install(ownerID: secondOwner,
                            plexPINIDs: [3, 4],
                            task: secondTask)

        #expect(firstTask.isCancelled)
        let staleFinish = coordinator.finish(ownerID: firstOwner)
        let staleCancel = coordinator.cancel(ownerID: firstOwner)
        #expect(!staleFinish)
        #expect(!staleCancel)
        #expect(coordinator.ownsPlexPINs([3, 4], ownerID: secondOwner))
        #expect(!coordinator.isIdle)

        let replacementFinish = coordinator.finish(ownerID: secondOwner)
        #expect(replacementFinish)
        #expect(coordinator.isIdle)
        secondTask.cancel()
    }

    @Test func exactOwnerCancelCancelsTaskAndClearsPINMetadata() {
        var coordinator = AuthorizationPollingCoordinator()
        let owner = UUID()
        let task = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        coordinator.install(ownerID: owner, plexPINIDs: [7, 8], task: task)

        let didCancel = coordinator.cancel(ownerID: owner)
        #expect(didCancel)
        #expect(task.isCancelled)
        #expect(coordinator.isIdle)
        #expect(!coordinator.ownsPlexPINs([7, 8], ownerID: owner))
    }
}

// MARK: - BackendCredentialSignInPolicyTests

@Suite("Backend credential sign-in policy")
struct BackendCredentialSignInPolicyTests {
    @Test func jellyfinAllowsPasswordlessAccount() {
        #expect(BackendCredentialSignInPolicy.jellyfin.allowsSubmission(
            server: " https://jellyfin.example.test ",
            username: " viewer ",
            password: ""))
    }

    @Test func jellyfinStillRequiresServerAndUsername() {
        #expect(!BackendCredentialSignInPolicy.jellyfin.allowsSubmission(
            server: "   ", username: "viewer", password: ""))
        #expect(!BackendCredentialSignInPolicy.jellyfin.allowsSubmission(
            server: "https://jellyfin.example.test", username: "\n", password: ""))
    }

    @Test func embyStillRequiresPassword() {
        #expect(!BackendCredentialSignInPolicy.emby.allowsSubmission(
            server: "https://emby.example.test", username: "viewer", password: ""))
        #expect(!BackendCredentialSignInPolicy.emby.allowsSubmission(
            server: "https://emby.example.test", username: "viewer", password: " \n "))
        #expect(BackendCredentialSignInPolicy.emby.allowsSubmission(
            server: "https://emby.example.test", username: "viewer", password: "secret"))
    }
}

// MARK: - PairingCodeActionPolicyTests

struct PairingCodeActionPolicyTests {
    @Test func browserHandoffsAreBackendSpecific() {
        #expect(PairingCodeActionPolicy.browserHandoff(for: .jellyfin) == .copyOnly)
        #expect(PairingCodeActionPolicy.browserHandoff(for: .plex)
                == .copyAndOpen(URL(string: "https://plex.tv/link")!))
        #expect(PairingCodeActionPolicy.browserHandoff(for: .emby)
                == .copyAndOpen(URL(string: "https://emby.media/pin.html")!))
    }

    @Test func plexEmbeddedAuthURLDoesNotRequestDisplayCodeCopy() {
        let url = URL(string: "https://app.plex.tv/auth#?clientID=fixture")!
        #expect(PairingCodeActionPolicy.plexEmbeddedHandoff(url: url) == .openEmbeddedCodeURL(url))
    }
}

// MARK: - TypedPreferenceStoreTests

@Suite("Typed preference store")
struct TypedPreferenceStoreTests {
    @Test
    func returnsTypedDefaultsAndRoundTripsValuesWithoutChangingRawKeys() {
        let suiteName = "TypedPreferenceStoreTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = TypedPreferenceStore(defaults: defaults)
        let enabled = PreferenceKey<Bool>.bool("shipped.bool", default: true)
        let count = PreferenceKey<Int>.integer("shipped.int", default: 7)
        let label = PreferenceKey<String>.string("shipped.string", default: "original")

        #expect(store.value(for: enabled))
        #expect(store.value(for: count) == 7)
        #expect(store.value(for: label) == "original")
        #expect(!store.contains(enabled))

        store.set(false, for: enabled)
        store.set(11, for: count)
        store.set("saved", for: label)

        #expect(defaults.object(forKey: "shipped.bool") as? Bool == false)
        #expect(store.value(for: count) == 11)
        #expect(store.value(for: label) == "saved")
    }

    @Test func simultaneousDownloadsDefaultsRoundTripsAndBoundsStoredValues() throws {
        let suiteName = "DownloadConcurrencyPreferences-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        #expect(PlaybackPreferences.simultaneousDownloads(defaults: defaults) == 3)
        let key = PreferenceKey<Int>.integer(PlaybackPreferences.Keys.simultaneousDownloads,
                                             default: PlaybackPreferences.defaultSimultaneousDownloads)
        for total in 1...5 {
            TypedPreferenceStore(defaults: defaults).set(total, for: key)
            let reopened = try #require(UserDefaults(suiteName: suiteName))
            #expect(PlaybackPreferences.simultaneousDownloads(defaults: reopened) == total)
            #expect(reopened.integer(forKey: key.name) == total)
        }
        defaults.set(0, forKey: key.name)
        #expect(PlaybackPreferences.simultaneousDownloads(defaults: defaults) == 1)
        defaults.set(6, forKey: key.name)
        #expect(PlaybackPreferences.simultaneousDownloads(defaults: defaults) == 5)
    }

    @Test
    func playbackPreferenceDefaultsAndLegacyRemoteFallbackRemainStable() {
        let suiteName = "TypedPlaybackPreferenceTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(PlaybackPreferences.autoPlayUpNext(defaults: defaults))
        #expect(PlaybackPreferences.qualityKbps(
            forDefaultsKey: PlaybackPreferences.Keys.remoteQualityKbps,
            defaults: defaults
        ) == PlaybackPreferences.defaultRemoteQualityKbps)

        defaults.set(3_500, forKey: PlaybackPreferences.Keys.legacyQualityKbps)
        #expect(PlaybackPreferences.qualityKbps(
            forDefaultsKey: PlaybackPreferences.Keys.remoteQualityKbps,
            defaults: defaults
        ) == 3_500)
    }
}
