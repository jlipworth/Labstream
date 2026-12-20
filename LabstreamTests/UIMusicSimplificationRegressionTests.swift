import Foundation
import Observation
import os
import PMSKit
import Testing
@testable import Labstream

@MainActor
struct UIMusicSimplificationRegressionTests {
    private static let libraryA = MusicLibrary(id: "music-a", title: "Library A")
    private static let libraryB = MusicLibrary(id: "music-b", title: "Library B")
    private static let libraryC = MusicLibrary(id: "music-c", title: "Library C")

    // MARK: - Music library catalog & selection policy

    @Test func plexPreservesValidExternalSelection() {
        let model = makeModel(activeBackend: .plex)
        applyPlex(to: model)
        let initialIdentity = MusicCatalogLoadIdentity(appModel: model,
                                                       allowedLibraryIDs: ["music-a", "music-b"])

        // View recreation (`loadedIdentity == nil`): external selection B must survive.
        let afterRecreation = MusicLibraryCatalogPolicy.resolvedSelectedLibraryID(
            backend: .plex,
            currentSelection: Self.libraryB.id,
            fetchedLibraries: [Self.libraryA, Self.libraryB],
            loadedIdentity: nil,
            activeIdentity: initialIdentity)
        #expect(afterRecreation == Self.libraryB.id)

        // Visibility filter changes while keeping B visible: keep B and avoid tearing down
        // mounted Plex content via `.loading`.
        let expandedIdentity = MusicCatalogLoadIdentity(appModel: model,
                                                        allowedLibraryIDs: ["music-a", "music-b", "music-c"])
        #expect(!MusicLibraryCatalogPolicy.shouldTransitionToLoading(
            backend: .plex,
            loadedIdentity: initialIdentity,
            activeIdentity: expandedIdentity,
            loadState: .loaded))
        let afterKeepingB = MusicLibraryCatalogPolicy.resolvedSelectedLibraryID(
            backend: .plex,
            currentSelection: Self.libraryB.id,
            fetchedLibraries: [Self.libraryA, Self.libraryB, Self.libraryC],
            loadedIdentity: initialIdentity,
            activeIdentity: expandedIdentity)
        #expect(afterKeepingB == Self.libraryB.id)

        // Removing B from the visible libraries falls back to A.
        let narrowedIdentity = MusicCatalogLoadIdentity(appModel: model,
                                                        allowedLibraryIDs: ["music-a"])
        let afterRemovingB = MusicLibraryCatalogPolicy.resolvedSelectedLibraryID(
            backend: .plex,
            currentSelection: Self.libraryB.id,
            fetchedLibraries: [Self.libraryA],
            loadedIdentity: expandedIdentity,
            activeIdentity: narrowedIdentity)
        #expect(afterRemovingB == Self.libraryA.id)

        // Nil selection picks the first library; empty catalog clears selection.
        #expect(MusicLibraryCatalogPolicy.resolvedSelectedLibraryID(
            backend: .plex,
            currentSelection: nil,
            fetchedLibraries: [Self.libraryA, Self.libraryB],
            loadedIdentity: initialIdentity,
            activeIdentity: initialIdentity) == Self.libraryA.id)
        #expect(MusicLibraryCatalogPolicy.resolvedSelectedLibraryID(
            backend: .plex,
            currentSelection: Self.libraryA.id,
            fetchedLibraries: [],
            loadedIdentity: initialIdentity,
            activeIdentity: initialIdentity) == nil)
    }

    @Test(arguments: [MediaBackendKind.jellyfin, .emby])
    func mediaBrowserRechecksEmptyCatalogOnReturn(backend: MediaBackendKind) {
        let model = makeModel(activeBackend: backend)
        applyMediaBrowser(backend, to: model)
        let identity = MusicCatalogLoadIdentity(appModel: model, allowedLibraryIDs: nil)

        // Empty initial load must NOT suppress reload on return so newly available libraries
        // refreshed by another surface are picked up.
        #expect(!MusicLibraryCatalogPolicy.shouldSkipLoad(
            backend: backend,
            force: false,
            loadedIdentity: identity,
            activeIdentity: identity,
            loadState: .loaded,
            loadedLibraryCount: 0))

        // Populated catalog skips redundant reload when identity is unchanged.
        #expect(MusicLibraryCatalogPolicy.shouldSkipLoad(
            backend: backend,
            force: false,
            loadedIdentity: identity,
            activeIdentity: identity,
            loadState: .loaded,
            loadedLibraryCount: 2))

        // Explicit pull-to-refresh always reloads even when populated.
        #expect(!MusicLibraryCatalogPolicy.shouldSkipLoad(
            backend: backend,
            force: true,
            loadedIdentity: identity,
            activeIdentity: identity,
            loadState: .loaded,
            loadedLibraryCount: 2))

        // Non-loaded states never skip.
        #expect(!MusicLibraryCatalogPolicy.shouldSkipLoad(
            backend: backend,
            force: false,
            loadedIdentity: identity,
            activeIdentity: identity,
            loadState: .failed("offline"),
            loadedLibraryCount: 2))
    }

    @Test func plexKeepsEmptyCatalogSkipBehavior() {
        let model = makeModel(activeBackend: .plex)
        applyPlex(to: model)
        let identity = MusicCatalogLoadIdentity(appModel: model, allowedLibraryIDs: nil)

        #expect(MusicLibraryCatalogPolicy.shouldSkipLoad(
            backend: .plex,
            force: false,
            loadedIdentity: identity,
            activeIdentity: identity,
            loadState: .loaded,
            loadedLibraryCount: 0))
        #expect(!MusicLibraryCatalogPolicy.shouldSkipLoad(
            backend: .plex,
            force: true,
            loadedIdentity: identity,
            activeIdentity: identity,
            loadState: .loaded,
            loadedLibraryCount: 0))
    }

    @Test(arguments: [MediaBackendKind.jellyfin, .emby])
    func mediaBrowserResetsSelectionOnBrowseIdentitySwitch(backend: MediaBackendKind) {
        let model = makeModel(activeBackend: backend)
        applyMediaBrowser(backend, to: model, serverID: "server-1", userID: "user-1")
        let firstIdentity = MusicCatalogLoadIdentity(appModel: model, allowedLibraryIDs: nil)

        // Visibility-only change on the same server/user keeps B selected.
        let filteredIdentity = MusicCatalogLoadIdentity(appModel: model,
                                                        allowedLibraryIDs: ["music-a", "music-b"])
        #expect(MusicLibraryCatalogPolicy.resolvedSelectedLibraryID(
            backend: backend,
            currentSelection: Self.libraryB.id,
            fetchedLibraries: [Self.libraryA, Self.libraryB],
            loadedIdentity: firstIdentity,
            activeIdentity: filteredIdentity) == Self.libraryB.id)
        #expect(!MusicLibraryCatalogPolicy.shouldTransitionToLoading(
            backend: backend,
            loadedIdentity: firstIdentity,
            activeIdentity: filteredIdentity,
            loadState: .loaded))

        // Switching server/user resets selection to the new server's first library and
        // transitions to `.loading` so stale server content isn't shown during load.
        applyMediaBrowser(backend, to: model, serverID: "server-2", userID: "user-2")
        let switchedIdentity = MusicCatalogLoadIdentity(appModel: model, allowedLibraryIDs: nil)
        #expect(MusicLibraryCatalogPolicy.shouldTransitionToLoading(
            backend: backend,
            loadedIdentity: firstIdentity,
            activeIdentity: switchedIdentity,
            loadState: .loaded))
        #expect(MusicLibraryCatalogPolicy.resolvedSelectedLibraryID(
            backend: backend,
            currentSelection: Self.libraryB.id,
            fetchedLibraries: [Self.libraryA, Self.libraryB],
            loadedIdentity: firstIdentity,
            activeIdentity: switchedIdentity) == Self.libraryA.id)

        // When BrowseNavigationStack recreates the view on a backend/session switch
        // (`loadedIdentity == nil`), an external selection whose raw ID overlaps the new
        // catalog also resets to the new catalog's first library.
        #expect(MusicLibraryCatalogPolicy.resolvedSelectedLibraryID(
            backend: backend,
            currentSelection: Self.libraryB.id,
            fetchedLibraries: [Self.libraryA, Self.libraryB],
            loadedIdentity: nil,
            activeIdentity: switchedIdentity) == Self.libraryA.id)
    }

    @Test func supersededCatalogCannotPublish() {
        let model = makeModel(activeBackend: .jellyfin)
        applyMediaBrowser(.jellyfin, to: model, serverID: "server-1")
        let requestedIdentity = MusicCatalogLoadIdentity(appModel: model, allowedLibraryIDs: nil)

        #expect(MusicLibraryCatalogPolicy.canPublish(
            generation: 2,
            currentGeneration: 2,
            requestedIdentity: requestedIdentity,
            currentIdentity: requestedIdentity,
            isCancelled: false))

        // Newer generation supersedes older in-flight load.
        #expect(!MusicLibraryCatalogPolicy.canPublish(
            generation: 1,
            currentGeneration: 2,
            requestedIdentity: requestedIdentity,
            currentIdentity: requestedIdentity,
            isCancelled: false))

        // Superseded identity (backend/server/authority change) cannot publish.
        applyMediaBrowser(.jellyfin, to: model, serverID: "server-2")
        let newerIdentity = MusicCatalogLoadIdentity(appModel: model, allowedLibraryIDs: nil)
        #expect(!MusicLibraryCatalogPolicy.canPublish(
            generation: 2,
            currentGeneration: 2,
            requestedIdentity: requestedIdentity,
            currentIdentity: newerIdentity,
            isCancelled: false))

        // Cancelled task cannot publish even if generation and identity match.
        #expect(!MusicLibraryCatalogPolicy.canPublish(
            generation: 2,
            currentGeneration: 2,
            requestedIdentity: requestedIdentity,
            currentIdentity: requestedIdentity,
            isCancelled: true))
    }

    // MARK: - AppModel @Observable field-level isolation

    @Test func identicalMediaBrowserFieldWritesDoNotInvalidateObservers() {
        let model = makeModel(activeBackend: .jellyfin)
        applyMediaBrowser(.jellyfin, to: model)
        applyMediaBrowser(.emby, to: model)

        let jellyfinAuthorityBefore = model.authenticatedBrowseSession(for: .jellyfin)?.authority
        let jellyfinRevisionBefore = model.authSessionRevision(for: .jellyfin)
        let embyAuthorityBefore = model.authenticatedBrowseSession(for: .emby)?.authority
        let embyRevisionBefore = model.authSessionRevision(for: .emby)

        let jellyfinUserInvalidated = observeInvalidation { _ = model.jellyfinUserID }
        let jellyfinURLInvalidated = observeInvalidation { _ = model.jellyfinServerBaseURL }
        let jellyfinServerInvalidated = observeInvalidation { _ = model.jellyfinServerID }
        let jellyfinTokenInvalidated = observeInvalidation { _ = model.jellyfinAccessToken }
        let embyUserInvalidated = observeInvalidation { _ = model.embyUserID }
        let embyTokenInvalidated = observeInvalidation { _ = model.embyAccessToken }

        model.jellyfinUserID = model.jellyfinUserID
        model.jellyfinServerBaseURL = model.jellyfinServerBaseURL
        model.jellyfinServerID = model.jellyfinServerID
        model.jellyfinAccessToken = model.jellyfinAccessToken
        model.embyUserID = model.embyUserID
        model.embyAccessToken = model.embyAccessToken

        #expect(!jellyfinUserInvalidated.isSet)
        #expect(!jellyfinURLInvalidated.isSet)
        #expect(!jellyfinServerInvalidated.isSet)
        #expect(!jellyfinTokenInvalidated.isSet)
        #expect(!embyUserInvalidated.isSet)
        #expect(!embyTokenInvalidated.isSet)
        #expect(model.authenticatedBrowseSession(for: .jellyfin)?.authority == jellyfinAuthorityBefore)
        #expect(model.authSessionRevision(for: .jellyfin) == jellyfinRevisionBefore)
        #expect(model.authenticatedBrowseSession(for: .emby)?.authority == embyAuthorityBefore)
        #expect(model.authSessionRevision(for: .emby) == embyRevisionBefore)
    }

    @Test func rotatingJellyfinAccessTokenDoesNotInvalidateUserIDObserver() throws {
        let model = makeModel(activeBackend: .jellyfin)
        applyMediaBrowser(.jellyfin, to: model, token: "token-1")
        let authorityBefore = try #require(model.activeAuthenticatedBrowseSession?.authority)
        let revisionBefore = model.authSessionRevision(for: .jellyfin)

        let userIDInvalidated = observeInvalidation { _ = model.jellyfinUserID }
        let serverIDInvalidated = observeInvalidation { _ = model.jellyfinServerID }
        let serverURLInvalidated = observeInvalidation { _ = model.jellyfinServerBaseURL }
        let tokenInvalidated = observeInvalidation { _ = model.jellyfinAccessToken }
        let browseKeyInvalidated = observeInvalidation { _ = model.activeBrowseSessionKey }
        let browseContextInvalidated = observeInvalidation { _ = model.activeAuthenticatedBrowseSession }

        model.jellyfinAccessToken = "token-2"

        #expect(!userIDInvalidated.isSet)
        #expect(!serverIDInvalidated.isSet)
        #expect(!serverURLInvalidated.isSet)
        #expect(tokenInvalidated.isSet)
        #expect(browseKeyInvalidated.isSet)
        #expect(browseContextInvalidated.isSet)
        #expect(model.authSessionRevision(for: .jellyfin) == revisionBefore + 1)
        #expect(model.activeAuthenticatedBrowseSession?.authority != authorityBefore)
    }

    @Test func mutatingOneMediaBrowserLaneDoesNotInvalidateTheOther() {
        let model = makeModel(activeBackend: .jellyfin)
        applyMediaBrowser(.jellyfin, to: model, token: "jf-token-1")
        applyMediaBrowser(.emby, to: model, token: "emby-token-1")

        let jellyfinUserInvalidated = observeInvalidation { _ = model.jellyfinUserID }
        let jellyfinTokenInvalidated = observeInvalidation { _ = model.jellyfinAccessToken }
        let jellyfinContextInvalidated = observeInvalidation { _ = model.activeAuthenticatedBrowseSession }

        model.applyMediaBrowserSession(
            backend: .emby,
            server: URL(string: "https://emby-next.example.test")!,
            token: "emby-token-2",
            userID: "emby-user-2",
            serverID: "emby-server-2"
        )

        #expect(!jellyfinUserInvalidated.isSet)
        #expect(!jellyfinTokenInvalidated.isSet)
        #expect(!jellyfinContextInvalidated.isSet)

        let embyUserInvalidated = observeInvalidation { _ = model.embyUserID }
        let embyTokenInvalidated = observeInvalidation { _ = model.embyAccessToken }
        let embyContextInvalidated = observeInvalidation { _ = model.authenticatedBrowseSession(for: .emby) }

        model.applyMediaBrowserSession(
            backend: .jellyfin,
            server: URL(string: "https://jellyfin-next.example.test")!,
            token: "jf-token-2",
            userID: "jf-user-2",
            serverID: "jf-server-2"
        )

        #expect(!embyUserInvalidated.isSet)
        #expect(!embyTokenInvalidated.isSet)
        #expect(!embyContextInvalidated.isSet)
    }

    @Test func mediaBrowserApplyClearAndReauthUpdateRevisionAndAuthorityAtomically() throws {
        let model = makeModel(activeBackend: .jellyfin)
        let initialRevision = model.authSessionRevision(for: .jellyfin)

        // Apply new session: advances revision once and mints an authenticated context.
        applyMediaBrowser(.jellyfin, to: model, serverID: "server-1", userID: "user-1", token: "token-1")
        let firstContext = try #require(model.activeAuthenticatedBrowseSession)
        #expect(model.authSessionRevision(for: .jellyfin) == initialRevision + 1)
        #expect(model.isBrowseReady)

        // Clear session once: removes context and advances revision once.
        model.clearBrowseSession(for: .jellyfin)
        let revisionAfterFirstClear = model.authSessionRevision(for: .jellyfin)
        #expect(model.activeAuthenticatedBrowseSession == nil)
        #expect(!model.isBrowseReady)
        #expect(revisionAfterFirstClear == initialRevision + 2)

        // Repeated clear is completely idempotent: no observation invalidation or revision churn.
        let userInvalidated = observeInvalidation { _ = model.jellyfinUserID }
        let tokenInvalidated = observeInvalidation { _ = model.jellyfinAccessToken }
        let keyInvalidated = observeInvalidation { _ = model.activeBrowseSessionKey }
        model.clearBrowseSession(for: .jellyfin)
        #expect(!userInvalidated.isSet)
        #expect(!tokenInvalidated.isSet)
        #expect(!keyInvalidated.isSet)
        #expect(model.authSessionRevision(for: .jellyfin) == revisionAfterFirstClear)

        // Reauthentication with identical credentials mints a fresh authority and advances revision.
        applyMediaBrowser(.jellyfin, to: model, serverID: "server-1", userID: "user-1", token: "token-1")
        let reauthContext = try #require(model.activeAuthenticatedBrowseSession)
        #expect(model.authSessionRevision(for: .jellyfin) == revisionAfterFirstClear + 1)
        #expect(reauthContext.authority != firstContext.authority)
        #expect(reauthContext.session == firstContext.session)
        #expect(model.isBrowseReady)
    }

    // MARK: - SignOutConfirmationCopy

    @Test func signOutConfirmationCopyMatchesSingleAndMultiBackendMessages() {
        #expect(SignOutConfirmationCopy.singleBackendMessage(for: .plex)
                == "Signing back in requires authorizing this device with plex.tv again.")
        #expect(SignOutConfirmationCopy.singleBackendMessage(for: .jellyfin)
                == "Signing back in requires connecting to your Jellyfin server again.")
        #expect(SignOutConfirmationCopy.singleBackendMessage(for: .emby)
                == "Signing back in requires connecting to your Emby server again.")

        #expect(SignOutConfirmationCopy.allBackendsMessage(for: [])
                == "This signs out of saved backends. Downloaded media will remain on this device and can be used again after signing back in.")
        #expect(SignOutConfirmationCopy.allBackendsMessage(for: [.jellyfin])
                == "This signs out of Jellyfin. Downloaded media will remain on this device and can be used again after signing back in.")
        #expect(SignOutConfirmationCopy.allBackendsMessage(for: [.emby, .plex])
                == "This signs out of Plex and Emby. Downloaded media will remain on this device and can be used again after signing back in.")
        #expect(SignOutConfirmationCopy.allBackendsMessage(for: [.emby, .jellyfin])
                == "This signs out of Jellyfin and Emby. Downloaded media will remain on this device and can be used again after signing back in.")
        #expect(SignOutConfirmationCopy.allBackendsMessage(for: [.emby, .plex, .jellyfin, .plex])
                == "This signs out of Plex, Jellyfin, and Emby. Downloaded media will remain on this device and can be used again after signing back in.")
    }

    // MARK: - PairingCodeActionPolicy & navigable music links

    @Test func pairingCodeActionPolicyCoversJellyfinPlexAndEmbyHandoffs() {
        // Jellyfin is copy-only and performs no browser handoff.
        var jellyfinEvents: [String] = []
        let jellyfinPlacement = PairingCodeActionPolicy.performBrowserHandoff(
            for: .jellyfin,
            copy: { jellyfinEvents.append("copy") },
            open: { jellyfinEvents.append("open:\($0.absoluteString)") }
        )
        #expect(PairingCodeActionPolicy.browserHandoff(for: .jellyfin) == .copyOnly)
        #expect(jellyfinPlacement == .none)
        #expect(jellyfinEvents.isEmpty)

        // Plex copies before opening plex.tv/link and updates the Copy button.
        var plexEvents: [String] = []
        let plexPlacement = PairingCodeActionPolicy.performBrowserHandoff(
            for: .plex,
            copy: { plexEvents.append("copy") },
            open: { plexEvents.append("open:\($0.absoluteString)") }
        )
        #expect(PairingCodeActionPolicy.browserHandoff(for: .plex)
                == .copyAndOpen(URL(string: "https://plex.tv/link")!))
        #expect(plexPlacement == .copyButton)
        #expect(plexEvents == ["copy", "open:https://plex.tv/link"])

        // Emby copies before opening emby.media/pin.html and shows inline feedback below instructions.
        var embyEvents: [String] = []
        let embyPlacement = PairingCodeActionPolicy.performBrowserHandoff(
            for: .emby,
            copy: { embyEvents.append("copy") },
            open: { embyEvents.append("open:\($0.absoluteString)") }
        )
        #expect(PairingCodeActionPolicy.browserHandoff(for: .emby)
                == .copyAndOpen(URL(string: "https://emby.media/pin.html")!))
        #expect(embyPlacement == .inlineBelowInstructions)
        #expect(embyEvents == ["copy", "open:https://emby.media/pin.html"])
    }

    @Test func navigableMusicArtistAndAlbumHandleValidNilEmptyAndNonMusicItems() throws {
        // Album -> parent artist.
        let validAlbum = MediaItem(ratingKey: "album-1",
                                   title: "Sample Album",
                                   type: "album",
                                   parentTitle: "Sample Artist",
                                   parentRatingKey: "artist-1",
                                   parentThumb: "/library/metadata/artist-1/thumb")
        let albumArtist = try #require(validAlbum.navigableMusicArtist)
        #expect(albumArtist.ratingKey == "artist-1")
        #expect(albumArtist.title == "Sample Artist")
        #expect(albumArtist.kind == .artist)
        #expect(albumArtist.thumb == "/library/metadata/artist-1/thumb")
        #expect(validAlbum.navigableMusicAlbum() == nil)

        // Track -> grandparent artist and parent album.
        let validTrack = MediaItem(ratingKey: "track-1",
                                   title: "Sample Track",
                                   type: "track",
                                   grandparentTitle: "Sample Artist",
                                   grandparentRatingKey: "artist-1",
                                   grandparentThumb: "/library/metadata/artist-1/thumb",
                                   parentTitle: "Sample Album",
                                   parentRatingKey: "album-1",
                                   parentThumb: "/library/metadata/album-1/thumb")
        let trackArtist = try #require(validTrack.navigableMusicArtist)
        #expect(trackArtist.ratingKey == "artist-1")
        #expect(trackArtist.title == "Sample Artist")
        #expect(trackArtist.kind == .artist)
        #expect(trackArtist.thumb == "/library/metadata/artist-1/thumb")

        let trackAlbum = try #require(validTrack.navigableMusicAlbum())
        #expect(trackAlbum.ratingKey == "album-1")
        #expect(trackAlbum.title == "Sample Album")
        #expect(trackAlbum.kind == .album)
        #expect(trackAlbum.thumb == "/library/metadata/album-1/thumb")

        // Track with nil/empty parentTitle falls back to fallbackTitle when non-empty.
        let trackWithoutAlbumTitle = MediaItem(ratingKey: "track-2",
                                               title: "Track 2",
                                               type: "track",
                                               parentTitle: nil,
                                               parentRatingKey: "album-2")
        #expect(trackWithoutAlbumTitle.navigableMusicAlbum() == nil)
        #expect(trackWithoutAlbumTitle.navigableMusicAlbum(fallbackTitle: "") == nil)
        let fallbackAlbum = try #require(trackWithoutAlbumTitle.navigableMusicAlbum(fallbackTitle: "Album"))
        #expect(fallbackAlbum.ratingKey == "album-2")
        #expect(fallbackAlbum.title == "Album")

        let trackWithEmptyAlbumTitle = MediaItem(ratingKey: "track-3",
                                                 title: "Track 3",
                                                 type: "track",
                                                 parentTitle: "",
                                                 parentRatingKey: "album-3")
        #expect(trackWithEmptyAlbumTitle.navigableMusicAlbum() == nil)
        #expect(trackWithEmptyAlbumTitle.navigableMusicAlbum(fallbackTitle: "Album")?.title == "Album")

        // Empty or nil keys/titles return nil rather than broken navigation targets.
        let emptyKeyAlbum = MediaItem(ratingKey: "album-empty",
                                      title: "Album",
                                      type: "album",
                                      parentTitle: "Artist",
                                      parentRatingKey: "")
        #expect(emptyKeyAlbum.navigableMusicArtist == nil)

        let emptyTitleAlbum = MediaItem(ratingKey: "album-empty-title",
                                        title: "Album",
                                        type: "album",
                                        parentTitle: "",
                                        parentRatingKey: "artist-1")
        #expect(emptyTitleAlbum.navigableMusicArtist == nil)

        let nilKeyTrack = MediaItem(ratingKey: "track-nil",
                                    title: "Track",
                                    type: "track",
                                    grandparentTitle: "Artist",
                                    grandparentRatingKey: nil,
                                    parentTitle: "Album",
                                    parentRatingKey: nil)
        #expect(nilKeyTrack.navigableMusicArtist == nil)
        #expect(nilKeyTrack.navigableMusicAlbum(fallbackTitle: "Album") == nil)

        let emptyKeyTrack = MediaItem(ratingKey: "track-empty",
                                      title: "Track",
                                      type: "track",
                                      grandparentTitle: "Artist",
                                      grandparentRatingKey: "",
                                      parentTitle: "Album",
                                      parentRatingKey: "")
        #expect(emptyKeyTrack.navigableMusicArtist == nil)
        #expect(emptyKeyTrack.navigableMusicAlbum(fallbackTitle: "Album") == nil)

        // Non-music kinds never synthesize music navigation targets.
        let movie = MediaItem(ratingKey: "movie-1",
                              title: "Movie",
                              type: "movie",
                              grandparentTitle: "Grandparent",
                              grandparentRatingKey: "gp-1",
                              parentTitle: "Parent",
                              parentRatingKey: "p-1")
        #expect(movie.navigableMusicArtist == nil)
        #expect(movie.navigableMusicAlbum(fallbackTitle: "Album") == nil)
    }

    // MARK: - AppRuntime.make non-optional construction

    @Test func appRuntimeMakeAlwaysProducesValidRuntime() {
        // Even when secure storage refuses to persist a client identifier, AppRuntime.make
        // returns a non-optional AppRuntime with a non-empty process-local identity and
        // preserves the injected bootstrap and service wiring.
        let failingStore = KeychainStore(
            service: "com.labstream.tests.runtime-fallback.\(UUID().uuidString)",
            synchronizesPlexToken: false,
            writeInterceptor: { _, _ in false }
        )
        let bootstrap = SessionBootstrap()
        let runtime: AppRuntime = AppRuntime.make(keychain: failingStore,
                                                  bootstrap: bootstrap)
        #expect(!runtime.appModel.identity.clientIdentifier.isEmpty)
        #expect(runtime.bootstrap === bootstrap)
        #expect(runtime.musicPlayer.queue.isEmpty)
        #if !os(tvOS)
        #expect(runtime.downloadManager.appModel === runtime.appModel)
        #expect(runtime.authManager.onBackendWillSignOut != nil)
        #else
        #expect(runtime.authManager.onBackendWillSignOut == nil)
        #endif
    }

    // MARK: - Helpers

    private final class ObservationFlag: @unchecked Sendable {
        private let state = OSAllocatedUnfairLock(initialState: false)

        var isSet: Bool {
            state.withLock { $0 }
        }

        func mark() {
            state.withLock { $0 = true }
        }
    }

    private func observeInvalidation(_ read: () -> Void) -> ObservationFlag {
        let flag = ObservationFlag()
        withObservationTracking {
            read()
        } onChange: {
            flag.mark()
        }
        return flag
    }

    private func makeModel(activeBackend: MediaBackendKind) -> AppModel {
        AppModel(identity: ClientIdentity(clientIdentifier: "device-1",
                                          product: "Labstream",
                                          version: "1",
                                          deviceName: "Test Device"),
                 activeBackend: activeBackend)
    }

    private func applyMediaBrowser(_ backend: MediaBackendKind,
                                   to model: AppModel,
                                   serverID: String = "server-1",
                                   userID: String = "user-1",
                                   token: String = "token-1") {
        model.applyMediaBrowserSession(
            backend: backend,
            server: URL(string: "https://\(backend.rawValue).example.test")!,
            token: token,
            userID: userID,
            serverID: serverID
        )
    }

    private func applyPlex(to model: AppModel) {
        let server = PlexDevice(name: "Plex",
                                clientIdentifier: "plex-server-1",
                                provides: "server",
                                connections: [])
        model.applyPlexBrowseSession(accountToken: "plex-account-token",
                                     servers: [server],
                                     selectedServer: server,
                                     serverToken: "plex-server-token",
                                     baseURL: URL(string: "https://plex.example.test")!,
                                     isLocal: false,
                                     accountProfile: PlexAccountProfile(uuid: "plex-user-1"))
    }
}
