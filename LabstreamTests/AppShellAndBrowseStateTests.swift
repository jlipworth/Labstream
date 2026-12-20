import Foundation
import PMSKit
import Testing
@testable import Labstream

// MARK: - ArtworkShimmerClockTests

@Suite("Artwork shimmer clock")
@MainActor
struct ArtworkShimmerClockTests {
    @Test func visiblePlaceholdersShareExactlyOneAnimationTask() {
        let clock = ArtworkShimmerClock(tickInterval: .seconds(60))

        let first = clock.subscribe(reduceMotion: false)
        let second = clock.subscribe(reduceMotion: false)

        #expect(first != nil)
        #expect(second != nil)
        #expect(clock.subscriberCount == 2)
        #expect(clock.animationStartCount == 1)
        #expect(clock.hasAnimationTask)

        if let first { clock.unsubscribe(first) }
        #expect(clock.subscriberCount == 1)
        #expect(clock.hasAnimationTask)

        if let second { clock.unsubscribe(second) }
        #expect(clock.subscriberCount == 0)
        #expect(!clock.hasAnimationTask)
    }

    @Test func reduceMotionDoesNotStartAnimationWork() {
        let clock = ArtworkShimmerClock(tickInterval: .seconds(60))

        let subscription = clock.subscribe(reduceMotion: true)

        #expect(subscription == nil)
        #expect(clock.subscriberCount == 0)
        #expect(clock.animationStartCount == 0)
        #expect(!clock.hasAnimationTask)
        #expect(clock.phase == -1)
    }

    @Test func duplicateReleaseCannotStopAnotherPlaceholder() throws {
        let clock = ArtworkShimmerClock(tickInterval: .seconds(60))
        let first = try #require(clock.subscribe(reduceMotion: false))
        let second = try #require(clock.subscribe(reduceMotion: false))

        clock.unsubscribe(first)
        clock.unsubscribe(first)

        #expect(clock.subscriberCount == 1)
        #expect(clock.hasAnimationTask)
        clock.unsubscribe(second)
        #expect(!clock.hasAnimationTask)
    }
}

// MARK: - DebugUITestLaunchConfigurationTests

#if DEBUG
@MainActor
struct DebugUITestLaunchConfigurationTests {
    @Test func sharedProbeArgumentsPreserveFirstMatchAndRejectMissingNumbers() {
        let args = ["Labstream", "--count", "2", "--count", "5", "--name", "a b", "--missing"]
        #expect(DebugLaunchArguments.value(after: "--name", in: args) == "a b")
        #expect(DebugLaunchArguments.value(after: "--missing", in: args) == nil)
        #expect(DebugLaunchArguments.value(after: "--absent", in: args) == nil)
        #expect(DebugLaunchArguments.intValue(after: "--count", in: args) == 2)
        #expect(DebugLaunchArguments.intValue(after: "--name", in: args) == nil)
    }

    @Test func disabledArgumentsDoNotSelectFixtureState() {
        let arguments = ["Labstream", "--ui-testing-backend", "emby",
                         "--ui-testing-fixture", "browse"]

        #expect(!DebugUITestLaunchConfiguration.isEnabled(in: arguments))
        #expect(DebugUITestLaunchConfiguration.initialBackend(in: arguments) == nil)
        #expect(DebugUITestLaunchConfiguration.fixtureKind(in: arguments) == nil)
    }

    @Test func browseFixtureParsesForEveryBackend() {
        for backend in MediaBackendKind.allCases {
            let arguments = ["Labstream", "--ui-testing", "--ui-testing-backend",
                             backend.rawValue, "--ui-testing-fixture", "browse"]

            #expect(DebugUITestLaunchConfiguration.isEnabled(in: arguments))
            #expect(DebugUITestLaunchConfiguration.initialBackend(in: arguments) == backend)
            #expect(DebugUITestLaunchConfiguration.fixtureKind(in: arguments) == .browse)
        }
    }

    @Test func enabledArgumentsUseSafeDefaultsForMissingOrUnknownValues() {
        #expect(DebugUITestLaunchConfiguration.initialBackend(in: ["Labstream", "--ui-testing"]) == .plex)
        #expect(DebugUITestLaunchConfiguration.initialBackend(
            in: ["Labstream", "--ui-testing", "--ui-testing-backend", "unknown"]) == .plex)
        #expect(DebugUITestLaunchConfiguration.fixtureKind(
            in: ["Labstream", "--ui-testing", "--ui-testing-fixture", "unknown"]) == nil)
    }

    @Test func playerFixtureAspectParsesOnlyForThePlayerFixture() {
        let base = ["Labstream", "--ui-testing", "--ui-testing-fixture", "player"]
        #expect(DebugUITestLaunchConfiguration.playerFixtureAspect(in: base) == .widescreen)
        #expect(DebugUITestLaunchConfiguration.playerFixtureAspect(
            in: base + ["--ui-testing-player-aspect", "239x100"]) == .scope)
        #expect(DebugUITestLaunchConfiguration.playerFixtureAspect(
            in: base + ["--ui-testing-player-aspect", "4x3"]) == .academy)
        #expect(DebugUITestLaunchConfiguration.playerFixtureAspect(
            in: base + ["--ui-testing-player-aspect", "bogus"]) == .widescreen)
        #expect(DebugUITestLaunchConfiguration.playerFixtureAspect(
            in: ["Labstream", "--ui-testing", "--ui-testing-fixture", "browse",
                 "--ui-testing-player-aspect", "4x3"]) == .widescreen)
        for aspect in DebugUITestLaunchConfiguration.PlayerFixtureAspect.allCases {
            let size = aspect.encodedSize
            #expect(size.width % 2 == 0 && size.height % 2 == 0)
        }
    }
}
#endif

// MARK: - FeedbackReportTests

struct FeedbackReportTests {
    @MainActor @Test func reportNamesTheHardwareModelAndADevelopmentInstall() throws {
        let model = try #require(DeviceEnvironment.modelIdentifier)
        #if os(macOS)
        // The Mac host runs natively: a real model code such as "Mac15,6".
        #expect(model.hasPrefix("Mac") || model.contains("Mac"))
        #else
        // Hosted tests run in the simulator.
        #expect(model.hasSuffix("(simulator)"))
        #endif
        let os = FeedbackReport.operatingSystem
        #expect(!os.contains("Version") && !os.contains("Build"))
        #expect(os.first?.isLetter == true && os.contains("."))
        // Hosted tests are debug builds.
        #expect(DeviceEnvironment.installSource == "Development (debug build)")
    }
}

// MARK: - HomeShelfFixtureTests

#if DEBUG
@Suite("Home mixed artwork fixture")
@MainActor
struct HomeShelfFixtureTests {
    @Test("Every backend exercises landscape-first posters and mixed episode artwork")
    func mixedSources() throws {
        for backend in [MediaBackendKind.plex, .jellyfin, .emby] {
            let hubs = DebugUIFixtureCatalog.mixedShapeHubs(backend: backend)
            #expect(hubs.count == 3)
            for hub in hubs {
                #expect(hub.metadata.count == 8)
                #expect(hub.metadata.first?.primaryImageAspectRatio == 16.0 / 9.0)
                #expect(hub.metadata[1].primaryImageAspectRatio == 2.0 / 3.0)
                #expect(hub.metadata[1].year == nil)
                #expect(hub.metadata[0].year != nil)
                #expect(HomeShelfPresentationPolicy.presentation(for: hub) == .poster)
            }
        }
    }
}
#endif

// MARK: - LabstreamLinksTests

struct LabstreamLinksTests {
    @Test func publicLinksUseHTTPSAndTheSupportAddress() {
        #expect(LabstreamLinks.privacyPolicy.scheme == "https")
        #expect(LabstreamLinks.support.scheme == "https")
        #expect(LabstreamLinks.privacyPolicy.absoluteString.hasSuffix("/privacy/"))
        #expect(LabstreamLinks.support.absoluteString.hasSuffix("/support/"))
        #expect(LabstreamLinks.supportEmail.absoluteString == "mailto:support@labstream.app")
        #expect(LabstreamLinks.bugReport.query == "template=bug_report.yml")
    }

    @Test func displayStringDropsSchemeAndTrailingSlash() {
        #expect(LabstreamLinks.displayString(URL(string: "https://labstream.app/privacy/")!)
                == "labstream.app/privacy")
        #expect(LabstreamLinks.displayString(LabstreamLinks.supportEmail) == "support@labstream.app")
    }
}

// MARK: - PlatformFeaturePolicyTests

@Suite("Platform feature policy")
struct PlatformFeaturePolicyTests {
    @Test("Downloads are absent only from tvOS")
    func downloadsPolicyMatchesProductScope() {
        #if os(tvOS)
        #expect(!PlatformFeaturePolicy.supportsDownloads)
        #else
        #expect(PlatformFeaturePolicy.supportsDownloads)
        #endif
    }

    @Test("Season download action follows the platform product contract")
    func seasonDownloadActionMatchesProductScope() {
        let visible = ContainerBrowserFeaturePolicy.showsSeasonDownloadAction(
            supportsDownloads: PlatformFeaturePolicy.supportsDownloads,
            childrenAreEpisodes: true,
            hasLoadedChildren: true)
        #if os(tvOS)
        #expect(!visible)
        #else
        #expect(visible)
        #endif

        #expect(!ContainerBrowserFeaturePolicy.showsSeasonDownloadAction(
            supportsDownloads: true,
            childrenAreEpisodes: false,
            hasLoadedChildren: true))
        #expect(!ContainerBrowserFeaturePolicy.showsSeasonDownloadAction(
            supportsDownloads: true,
            childrenAreEpisodes: true,
            hasLoadedChildren: false))
    }
}

// MARK: - SearchDisplayStateTests

@Suite("Search publication identity")
@MainActor
struct SearchDisplayStateTests {
    private func model() -> AppModel {
        let model = AppModel(identity: ClientIdentity(clientIdentifier: "search-test", product: "Labstream",
                                                       version: "1", deviceName: "Test"), activeBackend: .plex)
        model.serverBaseURL = URL(string: "https://plex.example.test")!
        model.serverToken = "fixture-token"
        return model
    }

    private var results: SearchResults {
        SearchResults(groups: [SearchResultGroup(id: "library", libraryID: "1", title: "Movies",
            hubs: [Hub(title: "Movies", metadata: [MediaItem(ratingKey: "1", title: "Paper Moon", type: "movie")])])])
    }

    @Test func rapidTypingPinsDisplayedQueryUntilCurrentPublication() {
        let model = model()
        let a = SearchLoadIdentity(appModel: model, query: " paper ")
        let b = SearchLoadIdentity(appModel: model, query: "paper moon")
        var display = SearchDisplayState()
        display.publish(results, for: a, current: a, isCancelled: false)
        #expect(display.isVisible(in: b))
        #expect(display.identity?.query == "paper") // View All uses this, not b.
        display.publish(.empty, for: a, current: b, isCancelled: false)
        #expect(display.groups.count == 1)
        display.publish(.empty, for: b, current: b, isCancelled: false)
        #expect(display.identity == b)
        #expect(display.groups.isEmpty) // Empty-state copy also belongs to b.
        // An older backend completion arriving after the new result must not win.
        display.publish(results, for: a, current: b, isCancelled: false)
        #expect(display.identity == b)
        #expect(display.groups.isEmpty)
    }

    @Test func cancellationAndClearCannotResurrectOldResults() {
        let model = model()
        let a = SearchLoadIdentity(appModel: model, query: "paper")
        let empty = SearchLoadIdentity(appModel: model, query: " \n ")
        var display = SearchDisplayState()
        display.publish(results, for: a, current: a, isCancelled: false)
        #expect(!display.isVisible(in: empty))
        display.clear()
        display.publish(results, for: a, current: empty, isCancelled: false)
        display.publish(results, for: a, current: a, isCancelled: true)
        #expect(display.identity == nil)
        #expect(display.groups.isEmpty)
    }

    @Test func sessionAndBackendChangesHideAndRejectOldPublication() {
        let model = model()
        let a = SearchLoadIdentity(appModel: model, query: "paper")
        var display = SearchDisplayState()
        display.publish(results, for: a, current: a, isCancelled: false)
        model.serverToken = "replacement-fixture-token"
        let b = SearchLoadIdentity(appModel: model, query: "paper")
        #expect(!display.isVisible(in: b))
        display.publish(.empty, for: a, current: b, isCancelled: false)
        #expect(display.identity == a)
        model.activeBackend = .jellyfin
        let c = SearchLoadIdentity(appModel: model, query: "paper")
        #expect(!display.isVisible(in: c))
        display.publish(.empty, for: b, current: c, isCancelled: false)
        #expect(display.identity == a)
    }
}

// MARK: - SystemEntryRouterTests

struct SystemEntryRouterTests {
    private actor ReadinessSleeper {
        private var entryWaiters: [CheckedContinuation<Void, Never>] = []
        private(set) var callCount = 0
        private var hasEntered = false

        func waitUntilEntered() async {
            if hasEntered { return }
            await withCheckedContinuation { continuation in
                entryWaiters.append(continuation)
            }
        }

        func sleep(for _: Duration) async throws {
            callCount += 1
            if !hasEntered {
                hasEntered = true
                let waiters = entryWaiters
                entryWaiters.removeAll()
                for waiter in waiters {
                    waiter.resume()
                }
            }

            // Keep the first readiness wait suspended until the test cancels it. This is still
            // a real cancellable sleep, but it cannot naturally finish while a loaded executor
            // delays the test task after the entry handshake.
            try await Task.sleep(for: .seconds(30))
        }
    }

    @Test func cancellationEndsReadinessWaitWithoutSpinning() async {
        let sleeper = ReadinessSleeper()
        let router = await MainActor.run {
            SystemEntryRouter { duration in
                try await sleeper.sleep(for: duration)
            }
        }
        let wait = Task { @MainActor in
            await router.ensureBrowseReady(timeout: .seconds(10))
        }

        await sleeper.waitUntilEntered()
        wait.cancel()

        #expect(await wait.value == false)
        #expect(await sleeper.callCount == 1)
    }
}

#if os(macOS)
extension SystemEntryRouterTests {
    @Test @MainActor
    func macSystemEntriesActivateTheUniqueMainWindowExactlyOncePerRoute() {
        let router = SystemEntryRouter()
        var activationCount = 0
        router.registerMainWindowActivation { activationCount += 1 }

        router.open(ratingKey: "movie-1", autoPlay: false)
        #expect(activationCount == 1)

        let item = MediaItem(ratingKey: "movie-2", title: "Movie 2", type: "movie")
        router.open(item: item, autoPlay: true)
        #expect(activationCount == 2)
    }
}
#endif
