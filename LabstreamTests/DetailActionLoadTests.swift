import Foundation
import PMSKit
import Testing
@testable import Labstream

/// #736: Play and the other detail actions must report details that can't be loaded, and stay
/// silent when the request was cancelled or outdated.
@MainActor
struct DetailActionLoadTests {
    nonisolated static let backends: [MediaBackendKind] = [.plex, .jellyfin, .emby]

    @Test(arguments: backends)
    func serverFailureIsReportedAndTheNextAttemptWorks(backend: MediaBackendKind) async throws {
        let page = try Page(backend: backend)

        let failed = await page.load { throw Self.http(503, from: backend) }
        let failure = try #require(failed.failure)
        #expect(failure.code == .serverHTTP)
        #expect(failure.httpStatus == 503)
        #expect(failure.detailsMessage.contains("details couldn’t be loaded"))
        #expect(failure.detailsMessage.contains("[LS-PB-002 · HTTP 503]"))

        let retried = await page.load { page.item }
        #expect(retried.item?.ratingKey == page.item.ratingKey)
    }

    @Test(arguments: backends)
    func lateFailureIsSilentOnceThePageShowsAnotherItem(backend: MediaBackendKind) async throws {
        let page = try Page(backend: backend)
        let result = await page.load {
            page.isCurrent = false
            throw Self.http(503, from: backend)
        }
        #expect(result.isSuperseded)
    }

    @Test(arguments: backends)
    func lateFailureIsSilentAfterTheSignInChanges(backend: MediaBackendKind) async throws {
        let page = try Page(backend: backend)
        let result = await page.load {
            page.signIn(token: "second")
            throw Self.http(503, from: backend)
        }
        #expect(result.isSuperseded)
    }

    @Test func cancelledRequestsAreSilent() async throws {
        let page = try Page(backend: .jellyfin)
        let cancelled = await page.load { throw CancellationError() }
        #expect(cancelled.isSuperseded)
        let cancelledTransport = await page.load { throw URLError(.cancelled) }
        #expect(cancelledTransport.isSuperseded)

        let action = Task { await page.load { throw Self.http(503, from: .jellyfin) } }
        action.cancel()
        let result = await action.value
        #expect(result.isSuperseded)
    }

    /// The page still shows the item, so silence would leave the button looking broken.
    @Test func detailsThatCannotBeUsedAreReported() async throws {
        let page = try Page(backend: .jellyfin)
        let result = await page.load { MediaItem(ratingKey: "another", title: "Another", type: "movie") }
        #expect(result.failure != nil)
    }

    @Test func missingSessionIsReported() async {
        let model = AppModel(identity: Page.identity, activeBackend: .jellyfin)
        let result = await DetailMetadataLoader.loadForAction(ratingKey: "item",
                                                              backend: .jellyfin,
                                                              appModel: model,
                                                              repository: MetadataRepository(),
                                                              isCurrent: { true })
        #expect(result.failure != nil)
    }

    nonisolated private static func http(_ status: Int, from backend: MediaBackendKind) -> any Error {
        switch backend {
        case .plex: PlexError.http(status)
        case .jellyfin: JellyfinBrowseService.ServiceError.http(status)
        case .emby: EmbyBrowseService.ServiceError.http(status)
        }
    }

    /// One detail page signed in to one server, with a real metadata repository.
    @MainActor
    private final class Page {
        static let identity = ClientIdentity(clientIdentifier: "detail-action-test", product: "Labstream",
                                             version: "1", deviceName: "Test")
        let item = MediaItem(ratingKey: "item", title: "Item", type: "movie")
        let model: AppModel
        let backend: MediaBackendKind
        let repository = MetadataRepository()
        var isCurrent = true

        init(backend: MediaBackendKind) throws {
            self.backend = backend
            model = AppModel(identity: Self.identity, activeBackend: backend)
            signIn(token: "first")
            _ = try #require(model.authenticatedBrowseSession(for: backend))
        }

        func signIn(token: String) {
            let server = URL(string: "https://\(backend.rawValue).example.test")!
            if backend == .plex {
                model.token = token
                model.serverToken = token
                model.serverBaseURL = server
            } else {
                model.applyMediaBrowserSession(backend: backend, server: server, token: token,
                                               userID: "user", serverID: "server")
            }
        }

        func load(_ fetch: @escaping @MainActor @Sendable () async throws -> MediaItem) async
            -> DetailMetadataLoader.ActionResult {
            await DetailMetadataLoader.loadForAction(
                ratingKey: item.ratingKey,
                backend: backend,
                appModel: model,
                repository: repository,
                isCurrent: { self.isCurrent },
                read: {
                    let context = try #require(self.model.authenticatedBrowseSession(for: self.backend))
                    let request = self.repository.request(context: context, itemID: self.item.ratingKey, load: fetch)
                    return try await self.repository.metadata(for: request, policy: .authoritative)
                })
        }
    }
}

private extension DetailMetadataLoader.ActionResult {
    var item: MediaItem? {
        if case .ready(let item, _) = self { item } else { nil }
    }

    var failure: PlaybackFailure? {
        if case .failed(let failure) = self { failure } else { nil }
    }

    var isSuperseded: Bool {
        if case .superseded = self { true } else { false }
    }
}
