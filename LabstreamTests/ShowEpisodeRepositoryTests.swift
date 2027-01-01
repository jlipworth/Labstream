import Foundation
import PMSKit
import Testing
@testable import Labstream

/// #690: one download per show, never at the cost of an old watched mark or another account's list.
@MainActor
@Suite("Kept show episodes", .timeLimit(.minutes(1)))
struct ShowEpisodeRepositoryTests {
    private typealias Reads = ControlledAsyncCall<Int, [MediaItem]>

    @MainActor
    private final class Fixture {
        let watchState = WatchStateRevision()
        let model: AppModel
        var instant = ContinuousClock.now
        var loads: [String] = []
        private(set) lazy var repository = ShowEpisodeRepository(watchState: watchState, now: { [unowned self] in instant })

        init() {
            model = AppModel(identity: ShowEpisodeRepositoryTests.identity, activeBackend: .jellyfin,
                             watchState: WatchStateRevision())
            signIn()
        }

        func changeWatchState() {
            watchState.beginChange()
            watchState.endChange()
        }

        func signIn(token: String = "token") {
            model.applyMediaBrowserSession(backend: .jellyfin, server: URL(string: "https://show.test.invalid")!,
                                           token: token, userID: "user", serverID: "server")
        }

        func open(_ show: String = "show", load: ShowEpisodeRepository.Load? = nil) async throws -> [MediaItem] {
            let context = try #require(model.authenticatedBrowseSession(for: .jellyfin))
            return try await repository.episodes(
                ofShow: show, context: context,
                isCurrent: { [model] in
                    model.authenticatedBrowseSession(for: .jellyfin)?.authority == context.authority
                },
                load: { @MainActor [self] in
                    loads.append(show)
                    return try await load?() ?? ShowEpisodeRepositoryTests.episodes(show, count: 3)
                })
        }
    }

    nonisolated static let identity = ClientIdentity(clientIdentifier: "show-episodes", product: "Labstream",
                                                     version: "1", deviceName: "Test")

    nonisolated static func episodes(_ show: String, count: Int, viewCount: Int = 0) -> [MediaItem] {
        (1...count).map {
            MediaItem(ratingKey: "\(show)-\($0)", title: "Episode", type: "episode",
                      viewCount: viewCount, parentIndex: 1, index: $0)
        }
    }

    @Test func returningToAShowDoesNotLoadItAgain() async throws {
        let fixture = Fixture()
        let first = try await fixture.open()
        #expect(try await fixture.open().map(\.ratingKey) == first.map(\.ratingKey))
        #expect(fixture.loads == ["show"])
    }

    @Test func anyWatchChangeLoadsAgain() async throws {
        let fixture = Fixture()
        _ = try await fixture.open()
        fixture.changeWatchState()
        let fresh = try await fixture.open(load: { Self.episodes("show", count: 3, viewCount: 1) })
        #expect(fresh.allSatisfy { $0.viewCount == 1 })
        #expect(fixture.loads.count == 2)
    }

    @Test func aListExpires() async throws {
        let fixture = Fixture()
        _ = try await fixture.open()
        fixture.instant += ShowEpisodeRepository.maximumAge - .seconds(1)
        _ = try await fixture.open()
        #expect(fixture.loads.count == 1)
        fixture.instant += .seconds(1)
        _ = try await fixture.open()
        #expect(fixture.loads.count == 2)
    }

    @Test func aChangeDuringALoadAsksOnceMore() async throws {
        let fixture = Fixture()
        let reads = Reads()
        let page = Task { try await fixture.open(load: { try await reads.call() }) }
        await reads.waitUntilStarted(count: 1)
        fixture.changeWatchState()
        await reads.succeed(at: 0, with: Self.episodes("show", count: 3))
        await reads.waitUntilStarted(count: 2)
        // A second change during the second load must not start a third, nor keep the list.
        fixture.changeWatchState()
        await reads.succeed(at: 1, with: Self.episodes("show", count: 3, viewCount: 1))
        #expect(try await page.value.first?.viewCount == 1)
        #expect(fixture.repository.keptEpisodeCounts.isEmpty)
        #expect(fixture.loads.count == 2)
    }

    /// Closing the player: the page must not ask before the server has the final reports.
    @Test func aLoadWaitsForUnfinishedChanges() async throws {
        let fixture = Fixture()
        fixture.watchState.beginChange()
        let page = Task { try await fixture.open() }
        try await Task.sleep(for: .milliseconds(150))
        #expect(fixture.loads.isEmpty)
        fixture.watchState.endChange()
        _ = try await page.value
        #expect(fixture.loads.count == 1)
        #expect(fixture.repository.keptEpisodeCounts == [3])
    }

    /// A report that never finishes must not hide Resume, and its list is not reused.
    @Test func aHangingChangeDoesNotBlockThePage() async throws {
        let fixture = Fixture()
        fixture.watchState.beginChange()
        #expect(try await fixture.open().count == 3)
        #expect(fixture.repository.keptEpisodeCounts.isEmpty)
    }

    @Test func aFailedSecondLoadKeepsTheFirstAnswer() async throws {
        let fixture = Fixture()
        let reads = Reads()
        let page = Task { try await fixture.open(load: { try await reads.call() }) }
        await reads.waitUntilStarted(count: 1)
        fixture.changeWatchState()
        await reads.succeed(at: 0, with: Self.episodes("show", count: 3))
        await reads.waitUntilStarted(count: 2)
        await reads.fail(at: 1)
        #expect(try await page.value.count == 3)
        #expect(fixture.repository.keptEpisodeCounts.isEmpty)
    }

    @Test func leavingThePageKeepsTheDownload() async throws {
        let fixture = Fixture()
        let reads = Reads()
        let page = Task { try await fixture.open(load: { try await reads.call() }) }
        await reads.waitUntilStarted(count: 1)
        page.cancel()
        await #expect(throws: CancellationError.self) { try await page.value }
        let returned = Task { try await fixture.open() }
        await reads.succeed(at: 0, with: Self.episodes("show", count: 4))
        #expect(try await returned.value.count == 4)
        #expect(fixture.loads.count == 1)
    }

    @Test func failuresAndEmptyListsAreNotKept() async throws {
        let fixture = Fixture()
        await #expect(throws: URLError.self) { try await fixture.open(load: { throw URLError(.timedOut) }) }
        #expect(try await fixture.open(load: { [] }).isEmpty)
        #expect(try await fixture.open().count == 3)
        #expect(fixture.loads.count == 3)
    }

    @Test func theLeastRecentlyUsedShowsAreDropped() async throws {
        let fixture = Fixture()
        let limit = ShowEpisodeRepository.maximumShows
        for index in 0..<limit { _ = try await fixture.open("\(index)") }
        _ = try await fixture.open("0")
        _ = try await fixture.open("new")
        #expect(fixture.repository.keptEpisodeCounts.count == limit)
        fixture.loads = []
        _ = try await fixture.open("0")
        _ = try await fixture.open("1")
        #expect(fixture.loads == ["1"])
    }

    @Test func theEpisodeLimitCountsEveryShow() async throws {
        let fixture = Fixture()
        let limit = ShowEpisodeRepository.maximumEpisodes
        _ = try await fixture.open("small")
        _ = try await fixture.open("large", load: { Self.episodes("large", count: limit - 1) })
        #expect(fixture.repository.keptEpisodeCounts == [limit - 1])
        #expect(try await fixture.open("huge", load: { Self.episodes("huge", count: limit + 1) }).count == limit + 1)
        #expect(fixture.repository.keptEpisodeCounts == [limit - 1])
    }

    /// A list requested before sign-out must be neither shown nor kept.
    @Test func aSessionChangeDuringALoadDiscardsIt() async throws {
        let fixture = Fixture()
        let reads = Reads()
        let page = Task { try await fixture.open(load: { try await reads.call() }) }
        await reads.waitUntilStarted(count: 1)
        fixture.signIn(token: "other")
        await reads.succeed(at: 0, with: Self.episodes("show", count: 3))
        await #expect(throws: CancellationError.self) { try await page.value }
        #expect(fixture.repository.keptEpisodeCounts.isEmpty)
    }

    /// The same through `AppModel`, whose sign-out also stops the request.
    @Test func signingOutStopsTheRequest() async throws {
        let fixture = Fixture()
        let reads = Reads(cancellationBehavior: .throwCancellation)
        let context = try #require(fixture.model.authenticatedBrowseSession(for: .jellyfin))
        let page = Task {
            try await fixture.model.showEpisodes.episodes(ofShow: "show", context: context, isCurrent: { true },
                                                          load: { try await reads.call() })
        }
        await reads.waitUntilStarted(count: 1)
        fixture.model.clearBrowseSession(for: .jellyfin)
        await reads.waitUntilCancelled(count: 1)
        await #expect(throws: CancellationError.self) { try await page.value }
        #expect(fixture.model.showEpisodes.keptEpisodeCounts.isEmpty)
    }

    // MARK: - Through the pages' loader

    private func plexModel(_ stub: TestURLProtocolStub) -> AppModel {
        let model = AppModel(identity: Self.identity, activeBackend: .plex,
                             client: PlexClient(session: URLSession(configuration: stub.configuration),
                                                identity: Self.identity),
                             watchState: WatchStateRevision())
        signInToPlex(model)
        return model
    }

    private func signInToPlex(_ model: AppModel, serverID: String = "server") {
        let server = PlexDevice(name: "Plex", clientIdentifier: serverID, provides: "server", connections: [])
        model.applyPlexBrowseSession(accountToken: "account", servers: [server], selectedServer: server,
                                     serverToken: "token", baseURL: URL(string: "https://show.test.invalid")!,
                                     isLocal: true, accountProfile: nil)
    }

    /// Request counts for the loader both pages use: 120 episodes, opened, returned to, stepped
    /// through, marked watched, and signed out.
    @Test func pagesDownloadALongShowOnce() async throws {
        let paths = TestLockedBox<[String]>([])
        let watched = TestLockedBox(false)
        let stub = TestURLProtocolStub { request in
            let path = request.url?.path ?? ""
            paths.withValue { $0.append(path) }
            var body = Data()
            if path.hasSuffix("/allLeaves") {
                let marks = watched.value ? #","viewCount":1"# : ""
                let rows = (1...120).map {
                    #"{"ratingKey":"e\#($0)","title":"E","type":"episode","parentIndex":1,"index":\#($0)\#($0 == 1 ? marks : "")}"#
                }
                body = Data(#"{"MediaContainer":{"Metadata":[\#(rows.joined(separator: ","))]}}"#.utf8)
            } else {
                watched.withValue { $0 = true }
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        defer { stub.invalidate() }
        let model = plexModel(stub)
        let show = MediaItem(ratingKey: "show", title: "Show", type: "show")
        func open() async -> [MediaItem] {
            await DetailRelatedContentLoader.episodes(ofShow: show, backend: .plex, appModel: model)
        }
        func downloads() -> Int { paths.value.count { $0.hasSuffix("/allLeaves") } }

        let opened = await open()
        #expect(ShowResumePlan.plan(episodes: opened)?.episode.ratingKey == "e1")
        // Next, from the first episode to the last.
        var current = try #require(opened.first)
        while let next = await open().episodeNeighbors(of: current).next { current = next }
        #expect(current.ratingKey == "e120")
        #expect(downloads() == 1)

        try await DetailWatchedUpdater.setPlayed(item: opened[0], backend: .plex, appModel: model, played: true)
        #expect(ShowResumePlan.plan(episodes: await open())?.episode.ratingKey == "e2")
        #expect(downloads() == 2)

        #expect(model.showEpisodes.keptEpisodeCounts == [120])
        model.clearBrowseSession(for: .plex)
        #expect(model.showEpisodes.keptEpisodeCounts.isEmpty)
        #expect(await open().isEmpty)
        #expect(downloads() == 2)
        signInToPlex(model)
        #expect(await open().count == 120)
        #expect(downloads() == 3)
    }

    /// #687: a server that moves to another address is still the same server, so its lists stay, even
    /// one that was requested at the old address. Another server never sees them, not even at that address.
    @Test func listsFollowAServerToAnotherAddressButNotToAnotherServer() async throws {
        let hosts = TestLockedBox<[String]>([])
        let stub = TestURLProtocolStub { request in
            let host = request.url?.host ?? ""
            hosts.withValue { $0.append(host) }
            let body = Data(#"{"MediaContainer":{"Metadata":[{"ratingKey":"\#(hosts.value.count)","title":"E","type":"episode","parentIndex":1,"index":1}]}}"#.utf8)
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        defer { stub.invalidate() }
        let model = plexModel(stub)
        let show = MediaItem(ratingKey: "show", title: "Show", type: "show")
        func open() async -> String? {
            await DetailRelatedContentLoader.episodes(ofShow: show, backend: .plex, appModel: model).first?.ratingKey
        }
        #expect(await open() == "1")
        model.movePlexServerAddress(to: URL(string: "https://away.test.invalid")!, isLocal: false)
        #expect(await open() == "1", "the list from the old address still counts")
        #expect(hosts.value == ["show.test.invalid"])

        // The server moves while a list is loading.
        let context = try #require(model.authenticatedBrowseSession(for: .plex))
        let reads = Reads()
        let page = Task {
            try await model.showEpisodes.episodes(
                ofShow: "other", context: context,
                isCurrent: { model.authenticatedBrowseSession(for: .plex)?.authority == context.authority },
                load: { try await reads.call() })
        }
        await reads.waitUntilStarted(count: 1)
        model.movePlexServerAddress(to: URL(string: "https://show.test.invalid")!, isLocal: true)
        await reads.succeed(at: 0, with: Self.episodes("other", count: 3))
        #expect(try await page.value.count == 3)
        #expect(model.showEpisodes.keptEpisodeCounts == [1, 3])

        signInToPlex(model, serverID: "another")
        #expect(model.showEpisodes.keptEpisodeCounts.isEmpty)
        #expect(await open() == "2", "another server with the same address and show ID asks again")
    }

    /// #687: a page opened after a move must not wait for a request that hangs at the old address.
    @Test func aPageOpenedAfterAMoveAsksTheNewAddress() async throws {
        let model = AppModel(identity: Self.identity, activeBackend: .plex, watchState: WatchStateRevision())
        signInToPlex(model)
        let reads = Reads()
        func open() throws -> Task<[MediaItem], Error> {
            let context = try #require(model.authenticatedBrowseSession(for: .plex))
            return Task {
                try await model.showEpisodes.episodes(ofShow: "show", context: context, isCurrent: { true },
                                                      load: { try await reads.call() })
            }
        }
        let before = try open()
        await reads.waitUntilStarted(count: 1)
        model.movePlexServerAddress(to: URL(string: "https://away.test.invalid")!, isLocal: false)
        let after = try open()
        await reads.waitUntilStarted(count: 2)
        await reads.succeed(at: 1, with: Self.episodes("show", count: 2))
        #expect(try await after.value.count == 2)
        // The old request ends later and must not replace the newer list.
        await reads.succeed(at: 0, with: Self.episodes("show", count: 1))
        #expect(try await before.value.count == 1)
        #expect(model.showEpisodes.keptEpisodeCounts == [2])
    }

    @Test func showPageRequestsRunTogetherAndFailAlone() async throws {
        let started = ControlledAsyncCall<String, [MediaItem]>()
        var arrived: [String] = []
        let page = Task {
            await DetailRelatedContentLoader.loadShowPage(
                seasons: { try await started.call("seasons") },
                details: { try? await started.call("details").first },
                episodes: { (try? await started.call("episodes")) ?? [] },
                apply: { update in
                    switch update {
                    case .seasons(.success(let items)): arrived.append("seasons \(items.count)")
                    case .seasons(.failure): arrived.append("seasons failed")
                    case .details(let item): arrived.append("details \(item?.ratingKey ?? "none")")
                    case .episodes(let items): arrived.append("episodes \(items.count)")
                    }
                })
        }
        // All three are asked before any answers.
        await started.waitUntilStarted(count: 3)
        await started.succeed("episodes", with: Self.episodes("show", count: 2))
        await yieldUntil("the episodes arrive") { !arrived.isEmpty }
        #expect(arrived == ["episodes 2"])
        await started.fail("seasons")
        await yieldUntil("the seasons arrive") { arrived.count >= 2 }
        await started.fail("details")
        await page.value
        #expect(arrived == ["episodes 2", "seasons failed", "details none"])
    }
}
