import Foundation
import Testing
@testable import Labstream
@testable import PMSKit

@Suite("MediaBrowser Home provider routing")
@MainActor
struct MediaBrowserHomeProviderTests {
    @Test func plexCannotCreateMediaBrowserProvider() {
        let model = AppModel(
            identity: PlatformClientIdentity.make(clientIdentifier: "home-provider-plex"),
            activeBackend: .plex
        )

        if let _ = MediaBrowserHomeProvider(appModel: model,
                                            catalogRepository: LibraryCatalogRepository()) {
            Issue.record("Plex must use its native Home provider")
        }
    }

    @Test func providerKeepsOriginalMediaBrowserLaneAfterActiveBackendChanges() throws {
        let model = AppModel(
            identity: PlatformClientIdentity.make(clientIdentifier: "home-provider-snapshot"),
            activeBackend: .emby
        )
        let provider = try #require(MediaBrowserHomeProvider(
            appModel: model,
            catalogRepository: LibraryCatalogRepository()))

        model.activeBackend = .plex

        #expect(provider.backend == .emby)
    }

    @Test func railPlanHasStableCanonicalOrderAndCurrentRequestShape() {
        let libraries = (1...10).map {
            MediaBrowserHomeLibraryLink(id: "library-\($0)",
                                        title: "Library \($0)",
                                        collectionType: $0 == 2 ? "tvshows" : "movies")
        }
        let plan = MediaBrowserHomeRailPlan(libraries: libraries,
                                            backend: .jellyfin,
                                            sessionIdentity: "session")

        #expect(plan.entries.map(\.key) == [
            .continueWatching,
            .nextUp,
            .latest(libraryID: "library-1"),
            .latest(libraryID: "library-2"),
            .latest(libraryID: "library-3"),
            .latest(libraryID: "library-4"),
            .latest(libraryID: "library-5"),
            .latest(libraryID: "library-6"),
            .latest(libraryID: "library-7"),
            .latest(libraryID: "library-8"),
        ])
        #expect(plan.entries.map { $0.key.stableID } == [
            "continue-watching", "next-up", "latest-library-1", "latest-library-2",
            "latest-library-3", "latest-library-4", "latest-library-5", "latest-library-6",
            "latest-library-7", "latest-library-8",
        ])
        #expect(plan.entries.map(\.request) == [
            .resume(limit: 20),
            .nextUp(limit: 20),
            .latest(parentID: "library-1", itemTypes: "Movie", limit: 20),
            .latest(parentID: "library-2", itemTypes: "Episode", limit: 20),
            .latest(parentID: "library-3", itemTypes: "Movie", limit: 20),
            .latest(parentID: "library-4", itemTypes: "Movie", limit: 20),
            .latest(parentID: "library-5", itemTypes: "Movie", limit: 20),
            .latest(parentID: "library-6", itemTypes: "Movie", limit: 20),
            .latest(parentID: "library-7", itemTypes: "Movie", limit: 20),
            .latest(parentID: "library-8", itemTypes: "Movie", limit: 20),
        ])
        #expect(plan.entries[3].title == "Recently Added TV Shows")
        #expect(plan.entries[3].destination.title == "Recently Added TV Shows")
        #expect(plan.entries[3].destination.query.usesHomeEpisodeArtworkPolicy)
        #expect(!plan.entries[2].destination.query.usesHomeEpisodeArtworkPolicy)
        #expect(!RailViewAllQuery.mediaBrowserSearch(
            text: "episode",
            parentID: "library-2",
            itemTypes: "Episode"
        ).usesHomeEpisodeArtworkPolicy)
    }

    @Test func duplicateLibraryIDsDoNotConsumeLatestRailCap() {
        let libraries = [
            library("one"), library("one", title: "Duplicate One"),
            library("two"), library("three"), library("four"), library("five"),
            library("six"), library("seven"), library("eight"), library("nine"),
        ]
        let plan = MediaBrowserHomeRailPlan(libraries: libraries,
                                            backend: .jellyfin,
                                            sessionIdentity: "session")

        #expect(plan.latestEntries.map(\.key) == [
            .latest(libraryID: "one"), .latest(libraryID: "two"),
            .latest(libraryID: "three"), .latest(libraryID: "four"),
            .latest(libraryID: "five"), .latest(libraryID: "six"),
            .latest(libraryID: "seven"), .latest(libraryID: "eight"),
        ])
        #expect(plan.latestEntries.first?.title == "Recently Added one")
        #expect(!plan.latestEntries.contains { $0.key == .latest(libraryID: "nine") })
    }

    @Test func reverseCompletionStillReducesToCanonicalRailOrder() {
        let plan = makePlan()
        let attempt = makeAttempt()
        var reducer = MediaBrowserHomeRailReducer(plan: plan, attempt: attempt)

        for entry in plan.entries.reversed() {
            reducer.record(.success([item(entry.key.stableID)]),
                           for: entry.key,
                           attempt: attempt)
        }

        #expect(reducer.load.rails.map(\.id) == plan.entries.map { $0.key.stableID })
        #expect(reducer.load.rails.flatMap(\.items).map(\.ratingKey)
                == plan.entries.map { $0.key.stableID })
        #expect(reducer.load.isComplete)
        #expect(!reducer.load.isDegraded)
        #expect(reducer.load.isAuthoritative)
    }

    @Test func emptySuccessAndFailureRemainDistinct() {
        let plan = makePlan()
        let attempt = makeAttempt()
        var reducer = MediaBrowserHomeRailReducer(plan: plan, attempt: attempt)
        reducer.record(.success([]), for: .continueWatching, attempt: attempt)
        reducer.record(.failure(TestFailure.expected), for: .nextUp, attempt: attempt)

        if case .success(let items) = reducer.resolution(for: .continueWatching) {
            #expect(items.isEmpty)
        } else {
            Issue.record("Empty response must remain a successful resolution")
        }
        if case .failure = reducer.resolution(for: .nextUp) {
            // Expected.
        } else {
            Issue.record("Thrown request must remain a failed resolution")
        }
        if case .pending = reducer.resolution(for: .latest(libraryID: "movies")) {
            // Expected.
        } else {
            Issue.record("Unresolved request must remain pending")
        }
        #expect(reducer.load.rails.isEmpty)
        #expect(reducer.load.pendingKeys == [
            .latest(libraryID: "movies"),
            .latest(libraryID: "shows"),
        ])
        #expect(reducer.load.failedKeys == [.nextUp])
        #expect(!reducer.load.isComplete)
        #expect(reducer.load.isDegraded)
        #expect(!reducer.load.isAuthoritative)
    }

    @Test func staleAttemptOrAuthorityCannotOverwriteCurrentReduction() {
        let plan = makePlan()
        let current = makeAttempt()
        let olderSameAuthority = MediaBrowserHomeRailAttempt(authority: current.authority)
        let retiredAuthority = makeAttempt()
        var reducer = MediaBrowserHomeRailReducer(plan: plan, attempt: current)

        let acceptedOldGeneration = reducer.record(.success([item("old-generation")]),
                                                    for: .continueWatching,
                                                    attempt: olderSameAuthority)
        let acceptedRetiredAuthority = reducer.record(.success([item("retired-authority")]),
                                                       for: .continueWatching,
                                                       attempt: retiredAuthority)
        let acceptedCurrent = reducer.record(.success([item("current")]),
                                             for: .continueWatching,
                                             attempt: current)
        #expect(!acceptedOldGeneration)
        #expect(!acceptedRetiredAuthority)
        #expect(acceptedCurrent)
        #expect(reducer.load.rails.first?.items.first?.ratingKey == "current")
        #expect(reducer.load.pendingKeys.contains(.nextUp))

        reducer.record(.failure(TestFailure.expected), for: .nextUp, attempt: current)
        reducer.record(.success([]),
                       for: .latest(libraryID: "movies"),
                       attempt: current)
        reducer.record(.success([]),
                       for: .latest(libraryID: "shows"),
                       attempt: current)
        let retry = MediaBrowserHomeRailAttempt(authority: current.authority)
        #expect(reducer.beginFailedKeyRetry(attempt: retry) == [.nextUp])
        let acceptedLateInitial = reducer.record(.success([item("late-initial")]),
                                                 for: .nextUp,
                                                 attempt: current)
        let acceptedRetry = reducer.record(.success([item("retry")]),
                                           for: .nextUp,
                                           attempt: retry)
        #expect(!acceptedLateInitial)
        #expect(acceptedRetry)
        #expect(reducer.load.rails.map(\.id) == ["continue-watching", "next-up"])
    }

    @Test func failedKeyRetryCanBeginOnlyAfterInitialCompletionAndOnlyOnce() {
        let plan = makePlan()
        let initial = makeAttempt()
        var reducer = MediaBrowserHomeRailReducer(plan: plan, attempt: initial)
        reducer.record(.failure(TestFailure.expected), for: .nextUp, attempt: initial)
        let earlyRetry = MediaBrowserHomeRailAttempt(authority: initial.authority)
        let earlyLoad = reducer.load

        #expect(reducer.beginFailedKeyRetry(attempt: earlyRetry).isEmpty)
        #expect(reducer.attempt == initial)
        #expect(reducer.load.failedKeys == earlyLoad.failedKeys)
        #expect(reducer.load.pendingKeys == earlyLoad.pendingKeys)

        reducer.record(.success([]), for: .continueWatching, attempt: initial)
        reducer.record(.success([]),
                       for: .latest(libraryID: "movies"),
                       attempt: initial)
        reducer.record(.success([]),
                       for: .latest(libraryID: "shows"),
                       attempt: initial)
        let retry = MediaBrowserHomeRailAttempt(authority: initial.authority)
        #expect(reducer.beginFailedKeyRetry(attempt: retry) == [.nextUp])
        reducer.record(.failure(TestFailure.expected), for: .nextUp, attempt: retry)

        let forbiddenThirdPass = MediaBrowserHomeRailAttempt(authority: initial.authority)
        #expect(reducer.beginFailedKeyRetry(attempt: forbiddenThirdPass).isEmpty)
        #expect(reducer.attempt == retry)
        #expect(reducer.load.failedKeys == [.nextUp])
        #expect(reducer.load.isTerminal)
    }

    @Test func allAtOnceReductionMatchesExistingHomeOutputContract() throws {
        let plan = makePlan()
        let attempt = makeAttempt()
        var reducer = MediaBrowserHomeRailReducer(plan: plan, attempt: attempt)
        let resume = item("resume")
        let latestShows = item("latest-shows")

        reducer.record(.success([resume]), for: .continueWatching, attempt: attempt)
        reducer.record(.success([]), for: .nextUp, attempt: attempt)
        reducer.record(.failure(TestFailure.expected),
                       for: .latest(libraryID: "movies"),
                       attempt: attempt)
        reducer.record(.success([latestShows]),
                       for: .latest(libraryID: "shows"),
                       attempt: attempt)

        let load = reducer.load
        #expect(load.isComplete)
        #expect(load.isDegraded)
        #expect(!load.isAuthoritative)
        #expect(load.pendingKeys.isEmpty)
        #expect(load.failedKeys == [.latest(libraryID: "movies")])
        #expect(load.rails.map(\.id) == ["continue-watching", "latest-shows"])
        #expect(load.rails.map(\.title) == ["Continue Watching", "Recently Added TV Shows"])
        #expect(load.rails.map { $0.items.map(\.ratingKey) } == [["resume"], ["latest-shows"]])

        let resumeDestination = try #require(load.rails[0].destination)
        #expect(resumeDestination.title == "Continue Watching")
        #expect(resumeDestination.backend == .emby)
        #expect(resumeDestination.sessionIdentity == "session")
        #expect(resumeDestination.query == .mediaBrowserResume(parentID: nil))

        let latestDestination = try #require(load.rails[1].destination)
        #expect(latestDestination.title == "Recently Added TV Shows")
        #expect(latestDestination.backend == .emby)
        #expect(latestDestination.sessionIdentity == "session")
        #expect(latestDestination.query == .mediaBrowserRecentlyAdded(parentID: "shows",
                                                                      itemTypes: "Episode"))
    }

    @Test func providerPublishesEveryResolutionProgressivelyInCanonicalOrderAtOneTotalBound() async throws {
        let harness = try makeProviderHarness()
        defer { harness.removeDefaults() }
        let recorder = HomeSnapshotRecorder()
        let load = Task {
            try await harness.provider.loadHome { recorder.record($0) }
        }

        await harness.catalog.waitUntilStarted(count: 1, description: "catalog request")
        #expect(await harness.browser.started.isEmpty)
        await harness.catalog.succeed(with: providerCatalogDescriptors())

        await harness.browser.waitUntilStarted(count: 4, description: "initial total rail window")
        #expect(Set(await harness.browser.started) == Set([
            .resume, .nextUp, .latest("one"), .latest("two"),
        ]))
        #expect(await harness.browser.maximumTotalInFlight
                == MediaBrowserHomeProvider.maximumConcurrentRailRequests)

        // Keep the first/global work slow while later Latest work finishes quickly. Every
        // completion opens one slot and emits one ordered snapshot.
        for (snapshotIndex, id) in ["two", "three", "four", "five", "six", "seven"].enumerated() {
            let previousStarted = await harness.browser.started.count
            await harness.browser.succeed(.latest(id), with: [item("latest-\(id)")])
            await recorder.waitUntilCount(snapshotIndex + 1,
                                          description: "progressive snapshot \(snapshotIndex + 1)")
            await harness.browser.waitUntilStarted(count: previousStarted + 1,
                                                   description: "replacement rail request")
        }

        let expectedLatest = Set(["one", "two", "three", "four",
                                  "five", "six", "seven", "eight"])
        #expect(Set(await harness.browser.latestStarted) == expectedLatest)
        #expect(await harness.browser.maximumTotalInFlight == 4)
        #expect(!Set(await harness.browser.latestStarted).contains("hidden"))
        #expect(!Set(await harness.browser.latestStarted).contains("nine"))

        for (completionIndex, request) in [
            HomeControlledBrowser.Request.latest("eight"),
            .latest("one"),
            .nextUp,
            .resume,
        ].enumerated() {
            switch request {
            case .resume:
                await harness.browser.succeed(request, with: [item("resume")])
            case .nextUp:
                await harness.browser.succeed(request, with: [])
            case .latest(let id):
                await harness.browser.succeed(request, with: [item("latest-\(id)")])
            }
            // Resuming a transport continuation does not order task-group consumption.
            // Observe this publication before releasing the next controlled result, as in
            // the earlier progressive loop; the indexed assertions below require that order.
            await recorder.waitUntilCount(completionIndex + 7,
                                          description: "final progressive snapshot \(completionIndex + 7)")
        }

        let content = try await load.value
        #expect(recorder.snapshots.count == 10)
        #expect(recorder.snapshots.map { $0.pendingRailKeys.count } == Array(stride(from: 9,
                                                                                    through: 0,
                                                                                    by: -1)))
        #expect(Set(recorder.snapshots.map { Set($0.pendingRailKeys) }).count == 10)
        let canonicalIDs = [
            "continue-watching", "next-up", "latest-one", "latest-two", "latest-three",
            "latest-four", "latest-five", "latest-six", "latest-seven", "latest-eight",
        ]
        let canonicalIndex = Dictionary(uniqueKeysWithValues: canonicalIDs.enumerated().map {
            ($0.element, $0.offset)
        })
        for snapshot in recorder.snapshots {
            let indexes = snapshot.rails.compactMap { canonicalIndex[$0.id] }
            #expect(indexes == indexes.sorted())
        }
        #expect(recorder.snapshots.first?.rails.map(\.id) == ["latest-two"])
        #expect(recorder.snapshots[6].rails.map(\.id) == [
            "latest-two", "latest-three", "latest-four", "latest-five", "latest-six",
            "latest-seven", "latest-eight",
        ])
        #expect(recorder.snapshots[7].rails.map(\.id) == [
            "latest-one", "latest-two", "latest-three", "latest-four", "latest-five",
            "latest-six", "latest-seven", "latest-eight",
        ])
        #expect(await harness.catalog.startedCount == 1)
        #expect(await harness.browser.count(of: .resume) == 1)
        #expect(await harness.browser.count(of: .nextUp) == 1)
        #expect(content.isComplete)
        #expect(!content.isDegraded)
        #expect(content.isAuthoritative)
        #expect(content.pendingRailKeys.isEmpty)
        #expect(content.failedRailKeys.isEmpty)
        #expect(content.rails.map(\.id) == [
            "continue-watching", "latest-one", "latest-two", "latest-three", "latest-four",
            "latest-five", "latest-six", "latest-seven", "latest-eight",
        ])
        #expect(content.rails.flatMap(\.items).map(\.ratingKey) == [
            "resume", "latest-one", "latest-two", "latest-three", "latest-four",
            "latest-five", "latest-six", "latest-seven", "latest-eight",
        ])
    }

    @Test func failedKeyRetryRequestsOnlyFailuresAndRetainsSuccessfulRails() async throws {
        let harness = try makeProviderHarness(catalogDescriptors: [descriptor("one")])
        defer { harness.removeDefaults() }
        let recorder = HomeSnapshotRecorder()
        let load = Task { try await harness.provider.loadHome { recorder.record($0) } }
        await harness.browser.waitUntilStarted(count: 3, description: "three planned requests")

        await harness.browser.fail(.latest("one"))
        await recorder.waitUntilCount(1, description: "failed snapshot")
        await harness.browser.succeed(.resume, with: [item("resume")])
        await recorder.waitUntilCount(2, description: "successful snapshot")
        await harness.browser.succeed(.nextUp, with: [])

        await harness.browser.waitUntilCount(of: .latest("one"), equals: 2,
                                             description: "failed-key retry")
        #expect(recorder.snapshots.count == 4)
        #expect(await harness.browser.count(of: .resume) == 1)
        #expect(await harness.browser.count(of: .nextUp) == 1)
        #expect(recorder.snapshots[2].rails.map(\.id) == ["continue-watching"])
        #expect(recorder.snapshots[2].failedRailKeys == [.latest(libraryID: "one")])
        #expect(recorder.snapshots[2].hasFailedKeyRetryRemaining)
        #expect(recorder.snapshots[3].rails.map(\.id) == ["continue-watching"])
        #expect(recorder.snapshots[3].pendingRailKeys == [.latest(libraryID: "one")])
        #expect(!recorder.snapshots[3].hasFailedKeyRetryRemaining)
        await harness.browser.succeed(.latest("one"), with: [item("retry-one")])

        let content = try await load.value
        #expect(recorder.snapshots.count == 5)
        #expect(recorder.snapshots[0].failedRailKeys == [.latest(libraryID: "one")])
        #expect(recorder.snapshots[0].pendingRailKeys == [.continueWatching, .nextUp])
        #expect(recorder.snapshots[1].rails.map(\.id) == ["continue-watching"])
        #expect(recorder.snapshots[1].failedRailKeys == [.latest(libraryID: "one")])
        #expect(recorder.snapshots[3].attempt != recorder.snapshots[2].attempt)
        #expect(recorder.snapshots[4].attempt == recorder.snapshots[3].attempt)
        #expect(content.rails.map(\.id) == ["continue-watching", "latest-one"])
        #expect(content.isComplete)
        #expect(!content.isDegraded)
        #expect(content.isAuthoritative)
    }

    @Test func failedKeyRetryRetainsSiblingSuccessWhenRetryStillFails() async throws {
        let harness = try makeProviderHarness(catalogDescriptors: [descriptor("one"),
                                                                   descriptor("two")])
        defer { harness.removeDefaults() }
        let recorder = HomeSnapshotRecorder()
        let load = Task { try await harness.provider.loadHome { recorder.record($0) } }
        await harness.browser.waitUntilStarted(count: 4, description: "four initial requests")

        await harness.browser.succeed(.resume, with: [item("resume")])
        await harness.browser.succeed(.nextUp, with: [])
        await harness.browser.fail(.latest("one"))
        await harness.browser.succeed(.latest("two"), with: [item("two")])
        await harness.browser.waitUntilCount(of: .latest("one"), equals: 2,
                                             description: "only failed key retried")
        #expect(await harness.browser.count(of: .latest("two")) == 1)
        await harness.browser.fail(.latest("one"))

        let content = try await load.value
        #expect(content.rails.map(\.id) == ["continue-watching", "latest-two"])
        #expect(content.failedRailKeys == [.latest(libraryID: "one")])
        #expect(content.isComplete)
        #expect(content.isDegraded)
        #expect(!content.isAuthoritative)
        #expect(recorder.snapshots.last?.rails.map(\.id)
                == ["continue-watching", "latest-two"])
    }

    @Test func failedKeyRetryRejectsRetiredAuthorityWithoutPublishing() async throws {
        let harness = try makeProviderHarness(catalogDescriptors: [descriptor("one")])
        defer { harness.removeDefaults() }
        let recorder = HomeSnapshotRecorder()
        let load = Task { try await harness.provider.loadHome { recorder.record($0) } }
        await harness.browser.waitUntilStarted(count: 3, description: "initial requests")
        await harness.browser.succeed(.resume, with: [item("resume")])
        await harness.browser.succeed(.nextUp, with: [])
        await harness.browser.fail(.latest("one"))
        await harness.browser.waitUntilCount(of: .latest("one"), equals: 2,
                                             description: "failed-key retry")
        #expect(recorder.snapshots.count == 4)

        harness.model.identity = PlatformClientIdentity.make(
            clientIdentifier: "retry-retired-identity"
        )
        await harness.browser.succeed(.latest("one"), with: [item("stale-retry")])

        do {
            _ = try await load.value
            Issue.record("Retired authority must reject failed-key retry publication")
        } catch is CancellationError {
            // Expected.
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }
        #expect(recorder.snapshots.count == 4)
        #expect(recorder.snapshots.last?.pendingRailKeys == [.latest(libraryID: "one")])
        #expect(recorder.snapshots.last?.failedRailKeys.isEmpty == true)
    }

    @Test func allInitialFailuresKeepSkeletonWhileRetryIsHeldThenPublishTerminalFailure() async throws {
        let harness = try makeProviderHarness(catalogDescriptors: [])
        defer { harness.removeDefaults() }
        let recorder = HomeSnapshotRecorder()
        let load = Task { try await harness.provider.loadHome { recorder.record($0) } }
        await harness.browser.waitUntilStarted(count: 2, description: "two initial global rails")

        await harness.browser.fail(.resume)
        await harness.browser.fail(.nextUp)
        await harness.browser.waitUntil(description: "held retry phase") { started, _ in
            started.count { $0 == .resume } == 2 && started.count { $0 == .nextUp } == 2
        }

        let retryPending = try #require(recorder.snapshots.last)
        #expect(retryPending.rails.isEmpty)
        #expect(retryPending.pendingRailKeys == [.continueWatching, .nextUp])
        #expect(retryPending.failedRailKeys.isEmpty)
        #expect(!retryPending.hasFailedKeyRetryRemaining)
        #expect(!retryPending.isTerminal)
        #expect(!MediaBrowserHomePublicationPolicy.shouldShowLoadedState(retryPending))

        await harness.browser.fail(.resume)
        await harness.browser.fail(.nextUp)
        let terminal = try await load.value
        #expect(terminal.rails.isEmpty)
        #expect(terminal.failedRailKeys == [.continueWatching, .nextUp])
        #expect(terminal.isTerminal)
        #expect(MediaBrowserHomePublicationPolicy.shouldShowLoadedState(terminal))
    }

    @Test func forceRefreshReloadsCatalogAndEveryPlannedRail() async throws {
        let harness = try makeProviderHarness(catalogDescriptors: [descriptor("one")])
        defer { harness.removeDefaults() }

        let first = Task { try await harness.provider.loadHome() }
        await harness.browser.waitUntilStarted(count: 3, description: "first full rail plan")
        await harness.browser.succeed(.resume, with: [item("resume-first")])
        await harness.browser.succeed(.nextUp, with: [])
        await harness.browser.succeed(.latest("one"), with: [item("latest-first")])
        _ = try await first.value
        #expect(await harness.catalog.startedCount == 1)

        let forced = Task { try await harness.provider.loadHome(forceRefresh: true) }
        await harness.catalog.waitUntilStarted(count: 2, description: "forced catalog read")
        #expect(await harness.browser.started.count == 3)
        await harness.catalog.succeed(with: [descriptor("one")])
        await harness.browser.waitUntilStarted(count: 6, description: "forced full rail plan")
        #expect(await harness.browser.count(of: .resume) == 2)
        #expect(await harness.browser.count(of: .nextUp) == 2)
        #expect(await harness.browser.count(of: .latest("one")) == 2)

        await harness.browser.succeed(.resume, with: [item("resume-forced")])
        await harness.browser.succeed(.nextUp, with: [])
        await harness.browser.succeed(.latest("one"), with: [item("latest-forced")])
        let content = try await forced.value
        #expect(content.rails.flatMap(\.items).map(\.ratingKey)
                == ["resume-forced", "latest-forced"])
        #expect(content.isAuthoritative)
    }

    @Test func failedKeyRetryUsesSameFourRequestWindowForMoreThanFourFailures() async throws {
        let harness = try makeProviderHarness(catalogDescriptors: providerCatalogDescriptors())
        defer { harness.removeDefaults() }
        let load = Task { try await harness.provider.loadHome() }
        let plannedCount = 10
        await harness.browser.waitUntilStarted(count: 4, description: "initial rail window")

        // Advance the initial pass one failure at a time until all ten planned keys have started.
        for expectedStartedCount in 5...plannedCount {
            let activeRequests = await harness.browser.activeRequests
            let request = try #require(activeRequests.first)
            await harness.browser.fail(request)
            await harness.browser.waitUntilStarted(count: expectedStartedCount,
                                                   description: "initial request \(expectedStartedCount)")
        }
        let finalInitialWindow = await harness.browser.activeRequests
        for request in finalInitialWindow.dropLast() {
            await harness.browser.fail(request)
        }
        await harness.browser.fail(try #require(finalInitialWindow.last))

        await harness.browser.waitUntil(description: "retry four-request window") { started, active in
            started.count == plannedCount + 4 && active.count == 4
        }
        #expect(await harness.browser.maximumTotalInFlight
                == MediaBrowserHomeProvider.maximumConcurrentRailRequests)

        // Completing one retry opens exactly one slot until the full failed-key set has run.
        for expectedStartedCount in (plannedCount + 5)...(plannedCount * 2) {
            let activeRequests = await harness.browser.activeRequests
            let request = try #require(activeRequests.first)
            await harness.browser.succeed(request, with: [item("retried")])
            await harness.browser.waitUntilStarted(count: expectedStartedCount,
                                                   description: "retry request \(expectedStartedCount)")
        }
        for request in await harness.browser.activeRequests {
            await harness.browser.succeed(request, with: [item("retried")])
        }
        let content = try await load.value
        #expect(await harness.browser.started.count == plannedCount * 2)
        #expect(await harness.browser.maximumTotalInFlight == 4)
        #expect(content.isAuthoritative)
    }

    @Test func cancellationDuringFailedKeyRetryPublishesNoRetryCompletion() async throws {
        let harness = try makeProviderHarness(catalogDescriptors: [descriptor("one")])
        defer { harness.removeDefaults() }
        let recorder = HomeSnapshotRecorder()
        let load = Task { try await harness.provider.loadHome { recorder.record($0) } }
        await harness.browser.waitUntilStarted(count: 3, description: "initial plan")
        await harness.browser.fail(.resume)
        await harness.browser.fail(.nextUp)
        await harness.browser.fail(.latest("one"))
        await harness.browser.waitUntilStarted(count: 6, description: "retry plan")
        let snapshotCountBeforeCancellation = recorder.snapshots.count

        load.cancel()
        for request in await harness.browser.activeRequests {
            await harness.browser.succeed(request, with: [item("cancelled-retry")])
        }
        do {
            _ = try await load.value
            Issue.record("Cancellation during retry must not return Home content")
        } catch is CancellationError {
            // Expected.
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }
        #expect(recorder.snapshots.count == snapshotCountBeforeCancellation)
    }

    @Test func providerDiscardsCompletionAfterClientIdentityRetiresOpaqueAuthority() async throws {
        let harness = try makeProviderHarness(catalogDescriptors: [descriptor("one")])
        defer { harness.removeDefaults() }
        let recorder = HomeSnapshotRecorder()
        let load = Task { try await harness.provider.loadHome { recorder.record($0) } }
        await harness.browser.waitUntilStarted(count: 3, description: "planned requests")

        let oldSessionKey = harness.model.activeBrowseSessionKey
        let oldLoadIdentity = AuthenticatedBrowseLoadIdentity(appModel: harness.model)
        harness.model.identity = PlatformClientIdentity.make(
            clientIdentifier: "home-provider-replacement-identity"
        )
        let replacementLoadIdentity = AuthenticatedBrowseLoadIdentity(appModel: harness.model)
        #expect(harness.model.activeBrowseSessionKey == oldSessionKey)
        #expect(replacementLoadIdentity != oldLoadIdentity)
        for request in await harness.browser.activeRequests {
            await harness.browser.succeed(request, with: [item("stale")])
        }

        do {
            _ = try await load.value
            Issue.record("Retired authority must not publish Home content")
        } catch is CancellationError {
            // Expected final authority fence.
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }
        #expect(recorder.snapshots.isEmpty)
    }

    @Test func providerCancellationCannotReturnPartialContent() async throws {
        let harness = try makeProviderHarness(catalogDescriptors: providerCatalogDescriptors())
        defer { harness.removeDefaults() }
        let recorder = HomeSnapshotRecorder()
        let load = Task { try await harness.provider.loadHome { recorder.record($0) } }
        await harness.browser.waitUntilStarted(count: 4, description: "bounded requests")
        load.cancel()
        for request in await harness.browser.activeRequests {
            await harness.browser.succeed(request, with: [item("cancelled")])
        }

        do {
            _ = try await load.value
            Issue.record("Cancelled Home load must not return partial content")
        } catch is CancellationError {
            // Expected; cancelled queued work is never submitted or published.
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }
        #expect(recorder.snapshots.isEmpty)
        #expect(await harness.browser.started.count == 4)
    }

    @Test func homePublicationPolicyPreservesSkeletonUntilVisibleOrCompleteAndPinsOnlyAuthoritative() throws {
        let plan = MediaBrowserHomeRailPlan(libraries: [], backend: .emby,
                                            sessionIdentity: "session")
        let attempt = makeAttempt()
        var reducer = MediaBrowserHomeRailReducer(plan: plan, attempt: attempt)

        let pending = content(from: reducer.load)
        #expect(!MediaBrowserHomePublicationPolicy.shouldShowLoadedState(pending))
        #expect(!MediaBrowserHomePublicationPolicy.shouldPin(pending))

        var emptyPendingReducer = MediaBrowserHomeRailReducer(plan: plan, attempt: attempt)
        emptyPendingReducer.record(.success([]), for: .continueWatching, attempt: attempt)
        let emptyPending = content(from: emptyPendingReducer.load)
        #expect(!MediaBrowserHomePublicationPolicy.shouldShowLoadedState(emptyPending))
        #expect(!MediaBrowserHomePublicationPolicy.shouldPin(emptyPending))

        var failedPendingReducer = MediaBrowserHomeRailReducer(plan: plan, attempt: attempt)
        failedPendingReducer.record(.failure(TestFailure.expected),
                                    for: .continueWatching,
                                    attempt: attempt)
        let failedPending = content(from: failedPendingReducer.load)
        #expect(!MediaBrowserHomePublicationPolicy.shouldShowLoadedState(failedPending))
        #expect(!MediaBrowserHomePublicationPolicy.shouldPin(failedPending))

        reducer.record(.success([item("visible")]),
                       for: .continueWatching,
                       attempt: attempt)
        let partialVisible = content(from: reducer.load)
        #expect(MediaBrowserHomePublicationPolicy.shouldShowLoadedState(partialVisible))
        #expect(!MediaBrowserHomePublicationPolicy.shouldPin(partialVisible))

        var failedReducer = MediaBrowserHomeRailReducer(plan: plan, attempt: attempt)
        failedReducer.record(.success([]), for: .continueWatching, attempt: attempt)
        failedReducer.record(.failure(TestFailure.expected), for: .nextUp, attempt: attempt)
        let recoverableFailure = content(from: failedReducer.load)
        #expect(!MediaBrowserHomePublicationPolicy.shouldShowLoadedState(recoverableFailure))
        #expect(!MediaBrowserHomePublicationPolicy.shouldPin(recoverableFailure))
        let retry = MediaBrowserHomeRailAttempt(authority: attempt.authority)
        #expect(failedReducer.beginFailedKeyRetry(attempt: retry) == [.nextUp])
        let retryPending = content(from: failedReducer.load)
        #expect(!MediaBrowserHomePublicationPolicy.shouldShowLoadedState(retryPending))
        failedReducer.record(.failure(TestFailure.expected), for: .nextUp, attempt: retry)
        let persistentFailure = content(from: failedReducer.load)
        #expect(MediaBrowserHomePublicationPolicy.shouldShowLoadedState(persistentFailure))
        #expect(!MediaBrowserHomePublicationPolicy.shouldPin(persistentFailure))

        var cleanReducer = MediaBrowserHomeRailReducer(plan: plan, attempt: attempt)
        cleanReducer.record(.success([]), for: .continueWatching, attempt: attempt)
        cleanReducer.record(.success([]), for: .nextUp, attempt: attempt)
        let clean = content(from: cleanReducer.load)
        #expect(MediaBrowserHomePublicationPolicy.shouldShowLoadedState(clean))
        #expect(MediaBrowserHomePublicationPolicy.shouldPin(clean))

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent(
            "Labstream/Shared/UI/HomeView.swift"), encoding: .utf8)
        #expect(source.contains("loadHome(forceRefresh: inPlace ? false : force) { snapshot in"))
        #expect(source.contains("MediaBrowserHomePublicationPolicy.shouldShowLoadedState"))
        #expect(source.contains("? .loaded : .loading"))
        #expect(source.contains("MediaBrowserHomePublicationPolicy.shouldPin"))
        #expect(source.contains(".task(id: loadIdentity)"))
    }

    private func makePlan() -> MediaBrowserHomeRailPlan {
        MediaBrowserHomeRailPlan(
            libraries: [
                MediaBrowserHomeLibraryLink(id: "movies", title: "Movies",
                                            collectionType: "movies"),
                MediaBrowserHomeLibraryLink(id: "shows", title: "Shows",
                                            collectionType: "tvshows"),
            ],
            backend: .emby,
            sessionIdentity: "session"
        )
    }

    private func item(_ id: String) -> MediaItem {
        MediaItem(ratingKey: id, title: id, type: "movie")
    }

    private func library(_ id: String, title: String? = nil) -> MediaBrowserHomeLibraryLink {
        MediaBrowserHomeLibraryLink(id: id, title: title ?? id, collectionType: "movies")
    }

    private func makeAttempt() -> MediaBrowserHomeRailAttempt {
        MediaBrowserHomeRailAttempt(authority: BrowseSessionAuthority())
    }

    private func content(from load: MediaBrowserHomeRailLoad) -> MediaBrowserHomeContent {
        MediaBrowserHomeContent(libraries: [],
                                rails: load.rails,
                                attempt: load.attempt,
                                pendingRailKeys: load.pendingKeys,
                                failedRailKeys: load.failedKeys,
                                hasFailedKeyRetryRemaining: load.hasFailedKeyRetryRemaining)
    }

    private func makeProviderHarness(
        catalogDescriptors: [LibraryCatalogDescriptor]? = nil
    ) throws -> HomeProviderHarness {
        let model = AppModel(
            identity: PlatformClientIdentity.make(clientIdentifier: "home-provider-execution"),
            activeBackend: .jellyfin
        )
        model.applyMediaBrowserSession(
            backend: .jellyfin,
            server: URL(string: "https://jellyfin.example.test")!,
            token: "token",
            userID: "user",
            serverID: "server"
        )
        let context = try #require(model.activeAuthenticatedBrowseSession)
        let catalog = HomeControlledCatalog()
        let repository = LibraryCatalogRepository()
        let loader = LibraryCatalogLoader(backend: context.backend,
                                          authority: context.authority) {
            try await catalog.fetch()
        }
        let request = repository.request(appModel: model, context: context, loader: loader)
        let browser = HomeControlledBrowser()

        let defaultsSuiteName = "MediaBrowserHomeProviderTests.\(UUID())"
        let defaults = UserDefaults(suiteName: defaultsSuiteName)!
        let visibilityStore = LibraryVisibilityStore(defaults: defaults)
        visibilityStore.setHiddenIDs(["hidden"],
                                     forBackendKey: model.libraryVisibilityBackendKey)
        let provider = MediaBrowserHomeProvider(appModel: model,
                                                browser: browser,
                                                catalogRepository: repository,
                                                catalogRequest: request,
                                                visibilityStore: visibilityStore)
        let harness = HomeProviderHarness(model: model,
                                          provider: provider,
                                          catalog: catalog,
                                          browser: browser,
                                          defaultsSuiteName: defaultsSuiteName)
        if let catalogDescriptors {
            Task { await catalog.succeedWhenStarted(with: catalogDescriptors) }
        }
        return harness
    }

    private func providerCatalogDescriptors() -> [LibraryCatalogDescriptor] {
        [
            descriptor("hidden"), descriptor("one"),
            descriptor("one", title: "Duplicate One"),
            descriptor("two"), descriptor("three"), descriptor("four"),
            descriptor("five"), descriptor("six"), descriptor("seven"),
            descriptor("eight"), descriptor("nine"),
        ]
    }

    private func descriptor(_ id: String, title: String? = nil) -> LibraryCatalogDescriptor {
        LibraryCatalogDescriptor(
            mediaBrowser: MediaBrowserLibraryLink(id: id,
                                                  title: title ?? id,
                                                  collectionType: "movies"),
            backend: .jellyfin
        )
    }

    private enum TestFailure: Error {
        case expected
    }
}

@MainActor
private struct HomeProviderHarness {
    let model: AppModel
    let provider: MediaBrowserHomeProvider
    let catalog: HomeControlledCatalog
    let browser: HomeControlledBrowser
    let defaultsSuiteName: String

    func removeDefaults() {
        UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName)
    }
}

@MainActor
private final class HomeSnapshotRecorder {
    private(set) var snapshots: [MediaBrowserHomeContent] = []
    private var subscribers: [UUID: AsyncStream<Void>.Continuation] = [:]

    func record(_ content: MediaBrowserHomeContent) {
        snapshots.append(content)
        for subscriber in subscribers.values {
            subscriber.yield(())
        }
    }

    func waitUntilCount(_ target: Int,
                        description: String,
                        timeout: Duration = .seconds(10)) async {
        if snapshots.count >= target {
            if snapshots.count != target {
                Issue.record("Expected \(target) snapshots for \(description), got \(snapshots.count)")
            }
            return
        }
        let id = UUID()
        let stream = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        subscribers[id] = stream.continuation
        let guardTask = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            stream.continuation.finish()
        }
        defer {
            guardTask.cancel()
            subscribers.removeValue(forKey: id)
            stream.continuation.finish()
        }
        if snapshots.count < target {
            for await _ in stream.stream {
                if snapshots.count >= target { break }
            }
        }
        if snapshots.count != target {
            Issue.record("Expected \(target) snapshots for \(description), got \(snapshots.count)")
        }
    }
}

private final class HomeControlledCatalog: Sendable {
    private let call = ControlledAsyncCall<Int, [LibraryCatalogDescriptor]>()

    var startedCount: Int { get async { await call.startedCount } }

    func waitUntilStarted(count: Int, description: String, timeout: Duration = .seconds(10)) async {
        let satisfied = await call.waitUntilStarted(count: count, timeout: timeout)
        if !satisfied {
            let actual = await call.startedCount
            Issue.record("Expected \(count) catalog starts for \(description), got \(actual)")
        }
    }

    func fetch() async throws -> [LibraryCatalogDescriptor] {
        try await call.call()
    }

    func succeed(with descriptors: [LibraryCatalogDescriptor]) async {
        let index = max(0, await call.startedCount - 1)
        await call.succeed(at: index, with: descriptors)
    }

    func succeedWhenStarted(with descriptors: [LibraryCatalogDescriptor]) async {
        await call.waitUntilStarted(count: 1)
        await succeed(with: descriptors)
    }
}

@MainActor
private final class HomeControlledBrowser: MediaBrowserHomeBrowsing {
    enum Request: Hashable, Sendable {
        case resume
        case nextUp
        case latest(String)
    }

    private let state = ControlledAsyncCall<Request, [MediaItem]>()

    var started: [Request] { get async { await state.startedKeys } }
    var latestStarted: [String] {
        get async {
            await state.startedKeys.compactMap {
                if case .latest(let id) = $0 { return id }
                return nil
            }
        }
    }
    var activeRequests: [Request] { get async { await state.activeKeys } }
    var maximumTotalInFlight: Int { get async { await state.maximumActiveCount } }

    func waitUntilStarted(count: Int, description: String, timeout: Duration = .seconds(10)) async {
        let satisfied = await state.waitUntilStarted(count: count, timeout: timeout)
        if !satisfied {
            let actual = await state.startedCount
            Issue.record("Expected \(count) started requests for \(description), got \(actual)")
        }
    }

    func waitUntilCount(of request: Request,
                        equals count: Int,
                        description: String,
                        timeout: Duration = .seconds(10)) async {
        let satisfied = await state.waitUntilCount(of: request, equals: count, timeout: timeout)
        if !satisfied {
            let actual = await state.count(of: request)
            Issue.record("Expected \(count) starts of \(request) for \(description), got \(actual)")
        }
    }

    func waitUntil(description: String,
                   timeout: Duration = .seconds(10),
                   _ predicate: @Sendable ([Request], [Request]) -> Bool) async {
        let satisfied = await state.waitUntil(timeout: timeout, predicate)
        if !satisfied {
            Issue.record("Timed out waiting for \(description)")
        }
    }

    func count(of request: Request) async -> Int {
        await state.count(of: request)
    }

    func succeed(_ request: Request, with items: [MediaItem]) async {
        await state.succeed(request, with: items)
    }

    func fail(_ request: Request) async {
        await state.fail(request)
    }

    func homeResumeItems(limit: Int) async throws -> [MediaItem] {
        #expect(limit == 20)
        return try await state.call(.resume)
    }

    func homeNextUp(limit: Int) async throws -> [MediaItem] {
        #expect(limit == 20)
        return try await state.call(.nextUp)
    }

    func homeLatestItems(parentId: String,
                         includeItemTypes: String,
                         limit: Int) async throws -> [MediaItem] {
        #expect(includeItemTypes == "Movie")
        #expect(limit == 20)
        return try await state.call(.latest(parentId))
    }
}
