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
    @Test func fixtureSignInStateIsLocalToOneLaunch() throws {
        let store = KeychainStore.uiFixture()
        let client = try #require(store.clientIdentifier())
        #expect(store.saveSelectedBackend(.emby))
        #expect(store.selectedBackend == .emby)
        #expect(store.saveToken("fixture-only"))
        #expect(store.clientIdentifier() == client)
        let nextLaunch = KeychainStore.uiFixture()
        #expect(nextLaunch.selectedBackend == .plex)
        #expect(nextLaunch.token == nil)
        #expect(nextLaunch.clientIdentifier() != client)
        #expect(store.token == "fixture-only")
        #expect(store.resetSelectedBackend())
        #expect(store.selectedBackend == .plex)
    }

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

// MARK: - PlexHomeProjectionTests

@Suite("Plex Home rails")
@MainActor
struct PlexHomeProjectionTests {
    private let track = MediaItem(ratingKey: "song", title: "Song", type: "track")

    @Test func emptyAndTrackOnlyRailsLeaveHomeEmpty() {
        let hubs = [Hub(title: "Empty"), Hub(title: "Songs", metadata: [track])]
        #expect(hubs.hidingMusicTracks.isEmpty)
    }

    @Test func visibleRailsKeepFocusOrderAndViewAllDestination() throws {
        let path = "/library/sections/1/recentlyAdded"
        let album = MediaItem(ratingKey: "album", title: "Album", type: "album")
        let movie = MediaItem(ratingKey: "movie", title: "Movie", type: "movie")
        let hubs = [
            Hub(title: "Songs", metadata: [track]),
            Hub(key: path, title: "Recently Added", hubIdentifier: "latest",
                metadata: [track, album, movie]),
            Hub(title: "Movies", hubIdentifier: "movies", metadata: [movie]),
        ]
        let visible = hubs.hidingMusicTracks
        #expect(visible.map(\.id) == ["latest", "movies"])
        let first = try #require(visible.first)
        #expect(first.metadata.map(\.id) == ["album", "movie"])
        let destination = RailViewAllEligibility.plexRecentlyAdded(hub: first, sessionIdentity: "session")
        #expect(destination?.query == .plexRecentlyAdded(path: path, type: nil))
    }
}

// MARK: - BrowseFixtureTests

#if DEBUG
@Suite("Server-free browse fixtures")
@MainActor
struct BrowseFixtureTests {
    @Test(arguments: MediaBackendKind.allCases)
    func moviePagingAndAlphabetAgree(_ backend: MediaBackendKind) async throws {
        let libraries = DebugUIFixtureCatalog.libraries(for: backend)
        #expect(libraries.map(\.sourceID) == (backend == .plex ? ["1", "2"] : ["movies", "shows"]))
        #expect(libraries.allSatisfy { $0.backend == backend })
        let movies = try #require(libraries.first)
        let source = LibraryGridSource(catalog: movies)
        let grid = DebugUIFixtureCatalog.gridSource(source, query: .default)
        let counts = await grid.fetchAlphabetCounts()
        let last = try #require(counts.last)
        #expect(last.display == "Z")
        let offset = counts.dropLast().reduce(0) { $0 + $1.count }
        let page = try await grid.fetchPage(offset, 10)
        #expect(page.total == offset + last.count)
        #expect(page.items.map(\.title) == ["Zephyr", "Zephyr 2", "Zephyr 3"])
        #expect(page.items.allSatisfy { $0.ratingKey.hasPrefix(backend.rawValue + "-") })
        #expect(grid.collapsesMovieVersions == backend.isMediaBrowser)

        let filtered = DebugUIFixtureCatalog.gridSource(source, query: .init(sort: .titleDescending,
                                                                             filter: .inProgress))
        #expect(filtered.identity != grid.identity)
        #expect(!filtered.supportsAlphabetRail)
        let filteredCounts = await filtered.fetchAlphabetCounts()
        #expect(filteredCounts.isEmpty)
        let started = try await filtered.fetchPage(0, 3)
        #expect(started.items.map(\.title) == ["Zephyr 2", "Yarrow 2", "Xenon 2"])
        let recent = DebugUIFixtureCatalog.gridSource(source, query: .init(sort: .recentlyAdded))
        let imported = try await recent.fetchPage(0, 2)
        #expect(imported.items.map(\.title) == ["Atlas 3", "Beacon 3"])
    }

    @Test(arguments: [MediaBackendKind.jellyfin, .emby])
    func viewAllPreservesTheQueryAndNativeLibrary(_ backend: MediaBackendKind) throws {
        let results = DebugUIFixtureCatalog.searchResults(query: "aTlAs", backend: backend)
        let shows = try #require(results.groups.first)
        #expect(results.groups.count == 1)
        #expect(shows.libraryID == "shows")
        func matches(parentID: String) -> [String] {
            let destination = RailViewAllDestination(title: "TV Shows", backend: backend,
                sessionIdentity: "fixture", query: .mediaBrowserSearch(text: "Atlas",
                parentID: parentID, itemTypes: "Series"))
            return DebugUIFixtureCatalog.railItems(for: destination).map(\.ratingKey)
        }
        #expect(matches(parentID: "shows") == ["\(backend.rawValue)-atlas"])
        #expect(matches(parentID: "movies").isEmpty)
        #expect(DebugUIFixtureCatalog.searchResults(query: "unknown name", backend: backend).groups.isEmpty)
    }

    @Test func collectionAndLocalResumeUseTheSelectedItem() async throws {
        let library = try #require(DebugUIFixtureCatalog.libraries(for: .plex).first?.plexSection)
        let grid = DebugUIFixtureCatalog.gridSource(.plexCollections(library), query: .default)
        #expect(!grid.supportsAlphabetRail)
        let page = try await grid.fetchPage(0, 1)
        let collection = try #require(page.items.first)
        let movies = DebugUIFixtureCatalog.collectionItems(for: collection)
        #expect(movies.allSatisfy { $0.kind == .movie })
        let movie = try #require(movies.first)
        let clip = DebugPlayerFixtureMedia.browseItem(movie)
        #expect(clip.ratingKey == movie.ratingKey)
        #expect(clip.title == movie.title)
        let duration = try #require(clip.duration)
        let offset = try #require(clip.viewOffset)
        #expect(offset > 0 && offset < duration)
        #expect(offset == duration * 36 / 119)
        let unstarted = try #require(movies.last)
        #expect(DebugPlayerFixtureMedia.browseItem(unstarted).viewOffset == nil)
    }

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

// MARK: - RailPagingModelTests

@Suite("View All paging")
@MainActor
struct RailPagingModelTests {
    @Test(arguments: [0, 1])
    func cancelledPageReturningDataCanRetryTheSameOffset(offset: Int) async throws {
        let model = RailPagingModel()
        let release = TestGate()
        let source = RailPagingSource(identity: "rail", pageSize: 1) { start, _ in
            if start < offset { return Self.page("first", total: 2) }
            await release.wait() // Simulate a transport that ignores cancellation.
            return Self.page("cancelled", total: offset + 1)
        }

        let pending = Task {
            await model.loadInitial(source: source)
            if offset > 0 { await model.loadNext(source: source) }
        }
        try await waitForObservedState { offset == 0 ? model.isInitialLoading : model.isLoadingNext }
        pending.cancel()
        await release.open()
        await pending.value

        let prefix: [String] = offset == 0 ? [] : ["first"]
        #expect(model.items.map(\.ratingKey) == prefix)
        #expect(!model.isInitialLoading && !model.isLoadingNext)
        #expect(model.initialError == nil && model.nextError == nil)
        #expect(model.canLoadMore)

        let retry = RailPagingSource(identity: "rail", pageSize: 1) { start, _ in
            #expect(start == offset)
            return Self.page("retry", total: offset + 1)
        }
        if offset == 0 { await model.loadInitial(source: retry) }
        else { await model.loadNext(source: retry) }
        #expect(model.items.map(\.ratingKey) == prefix + ["retry"])
        #expect(!model.canLoadMore)
    }

    @Test(arguments: [0, 1], [false, true])
    func latePageCannotEndRefreshOrPublishAnError(offset: Int, fails: Bool) async throws {
        let model = RailPagingModel()
        let releasePage = TestGate()
        let source = RailPagingSource(identity: "rail", pageSize: 1) { start, _ in
            if start < offset { return Self.page("first", total: 2) }
            await releasePage.wait()
            if fails { throw URLError(.notConnectedToInternet) }
            return Self.page("stale", total: 2)
        }
        let oldPage = Task {
            await model.loadInitial(source: source)
            if offset > 0 { await model.loadNext(source: source) }
        }
        try await waitForObservedState { offset == 0 ? model.isInitialLoading : model.isLoadingNext }

        // Settle the old transport inside the replacement fetch, even when both requests
        // have the same session and offset. Only the generation distinguishes them.
        let replacement = RailPagingSource(identity: "rail", pageSize: 1) { _, _ in
            #expect(!model.isLoadingNext)
            await releasePage.open()
            await oldPage.value
            #expect(model.isInitialLoading)
            #expect(model.items.isEmpty)
            #expect(model.initialError == nil && model.nextError == nil)
            return Self.page("fresh", total: 1)
        }

        await model.refresh(source: replacement)
        #expect(model.items.map(\.ratingKey) == ["fresh"])
        #expect(!model.isInitialLoading && !model.isLoadingNext)
    }

    @Test func switchingRailsInOneSessionReplacesLoadedAndPendingPages() async throws {
        let model = RailPagingModel()
        let app = AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "rail-navigation"))
        func source(_ text: String) -> RailPagingSource {
            let destination = RailViewAllDestination(title: "Movies", backend: .jellyfin,
                                                     sessionIdentity: "same-session",
                                                     query: .mediaBrowserSearch(text: text, parentID: "1", itemTypes: "Movie"))
            return RailPagingSource(destination: destination, appModel: app)
        }
        let gate = TestGate()
        let before = RailPagingSource(identity: source("before").identity, pageSize: 1) { start, _ in
            if start == 0 { return Self.page("old", total: 2) }
            await gate.wait()
            return Self.page("stale", total: 2)
        }
        let after = RailPagingSource(identity: source("after").identity, pageSize: 1) { _, _ in
            Self.page("new", total: 1)
        }
        await model.loadInitial(source: before)
        let pending = Task { await model.loadNext(source: before) }
        try await waitForObservedState { model.isLoadingNext }
        await model.loadInitial(source: after)
        await gate.open()
        await pending.value
        #expect(model.items.map(\.ratingKey) == ["new"])
        #expect(!model.canLoadMore && !model.isLoadingNext)
    }

    @Test func duplicateRowsKeepFirstOccurrenceWithoutChangingServerOffsets() async {
        let model = RailPagingModel()
        let source = RailPagingSource(identity: "overlap", pageSize: 3) { start, limit in
            #expect(limit == 3)
            #expect(start == 0 || start == 3)
            let keys = start == 0 ? ["a", "b", "a"] : ["b", "c", "c"]
            let items = keys.enumerated().map {
                MediaItem(ratingKey: $1, title: "row-\(start + $0)", type: "movie")
            }
            return RailPage(items: items, reportedTotal: 6)
        }
        await model.loadInitial(source: source)
        #expect(model.canLoadMore)
        await model.loadNext(source: source)
        #expect(model.items.map(\.title) == ["row-0", "row-1", "row-4"])
        #expect(!model.canLoadMore)
    }

    @Test func returningToAnEmptyTerminalRailDoesNotStartASpinner() async {
        let model = RailPagingModel()
        let source = RailPagingSource(identity: "empty", pageSize: 1) { _, _ in
            RailPage(items: [], reportedTotal: 0)
        }
        await model.loadInitial(source: source)
        await model.loadInitial(source: source)
        #expect(!model.isInitialLoading)
        #expect(!model.canLoadMore)
    }

    private static func page(_ key: String, total: Int) -> RailPage {
        RailPage(items: [MediaItem(ratingKey: key, title: key, type: "movie")], reportedTotal: total)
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
