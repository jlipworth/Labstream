import Foundation
import Testing
@testable import PMSKit

/// Swift policy checks and the remaining integration assumptions of
/// `DownloadsSideAssets.tla`. The app tests in `P7SideAssetOrderingTests`
/// and `SideAssetRefreshReviewTests` exercise the coordinator, real store,
/// launch repair and publication races.
@Suite("Downloads formal-model side assets")
struct DownloadsFormalModelSideAssetsTests {
    private static let managerPath = "Labstream/Capabilities/Downloads/Core/DownloadManager.swift"
    private static let sideCachePath = "Labstream/Capabilities/Downloads/Core/DownloadManager+SideCache.swift"
    private static let plexPath = "Labstream/Capabilities/Downloads/Core/DownloadManager+Plex.swift"
    private static let storePath = "Labstream/Capabilities/Downloads/Core/DownloadStore.swift"
    private static let contentViewPath = "Labstream/Shared/App/ContentView.swift"

    /// F3 (#474) on this model (`Faithful-F3-finish-off-Chapters.cfg`). A user pause parks the
    /// attempt's owner and keeps its tasks registered. A forward-only transfer that finishes as
    /// the pause lands still finalizes and completes. A finished row has no Resume, and the
    /// repair pass starts nothing for a registered kind, so nothing unparked the owner until
    /// relaunch. The publishing finalizer's admission now does.
    @Test("F3: a body that finishes behind a user pause unparks its side assets")
    func finishedBodyUnparksSideAssets() {
        #expect(DownloadSideAssetParkPolicy.finishedBodyUnparks(
            isQueuePaused: false, isExemptFromQueuePause: false))
        #expect(DownloadSideAssetParkPolicy.finishedBodyUnparks(
            isQueuePaused: true, isExemptFromQueuePause: true))
        // Pause All still holds the row; Resume All unparks it (S2).
        #expect(!DownloadSideAssetParkPolicy.finishedBodyUnparks(
            isQueuePaused: true, isExemptFromQueuePause: false))
        // The reducer lets the paused row finalize.
        let paused = DownloadLifecycleState(
            lifecycle: .paused, history: DownloadAttemptHistory(pauseCause: .user))
        #expect(DownloadLifecycleReducer.reduce(
            paused, .bodyCaptured, facts: DownloadRowFacts(route: .forwardOnly))
            .state?.lifecycle == .finalizing)
    }

    /// S6 (#494, fixed). Launch restores the selected backend's session, then used to hydrate
    /// only the other backends that own active work or journaled server cleanup. A completed row
    /// on a backend that is not selected had no session: `rehydrateMissingOptionalSideAssets`
    /// looks the session up, finds none and returns, so its missing assets stayed missing through
    /// every launch. Launch now also hydrates the backends of completed rows missing an asset.
    @Test("S6: launch gives a completed row that misses side assets its backend session")
    func launchHydratesBackendsOfCompletedRowsMissingAssets() throws {
        // The pure half: a completed row is not active work, so it never asks for hydration.
        #expect(!DownloadStatus.complete.isActiveWork)
        #expect(!DownloadStatus.unverified.isActiveWork)

        let rehydrate = try #require(Self.appSource(
            from: "    func rehydrateMissingOptionalSideAssets(record:", to: "\n        let item = ",
            in: Self.sideCachePath))
        // What the model relies on: the repair needs a hydrated session that matches the server
        // and user the row was downloaded from, and does nothing to obtain one.
        #expect(rehydrate.contains("appModel.backendSession(for:"))
        #expect(rehydrate.contains("backendSession.matchesPersistedServer(metadata) else { return false }"))

        let hydration = try #require(Self.appSource(
            from: "    private func runLaunchDownloadRecovery(", to: "\n        for backend in inactiveDownloadBackends",
            in: Self.contentViewPath))
        #expect(hydration.contains(".filter { $0.status.isActiveWork }"))
        #expect(hydration.contains("downloadManager.backendsOwingCompletedSideAssets()"),
                "launch hydration ignores completed rows whose side assets are missing")
        #expect(hydration.contains(".union(sideAssetBackends)"))
        let owing = try #require(Self.appSource(
            from: "    func backendsOwingCompletedSideAssets(", to: "\n    /// Reuse the pass inventory",
            in: Self.sideCachePath))
        // The same durable observation the repair pass uses decides which backends are owed.
        #expect(owing.contains("records.filter(\\.isComplete)"))
        #expect(owing.contains("CompletedSideAssetInventory.observe(record: record, store: store)"))
        #expect(owing.contains("!inventory.missing.isEmpty"))

        // #494 review (`side-assets/Current-494-PausedLaunchNoHydration`;
        // `Faithful-494-off-PausedLaunchHydrates`): under Pause All launch restores no session that
        // only side assets need, and Resume All's pass hydrates them from its own inventory.
        #expect(owing.contains("guard !isQueuePaused else { return [] }"))
        let resumeQueue = try #require(Self.appSource(
            from: "    public func resumeQueue() {", to: "\n    /// Auth restore", in: Self.managerPath))
        #expect(resumeQueue.contains("completedSideAssetHydrationOwed = true"))
        let pass = try #require(Self.appSource(
            from: "    func rehydrateMissingOptionalSideAssetsForCompletedRows(",
            to: "\n    /// #494 (TLA+ S6)", in: Self.sideCachePath))
        #expect(pass.contains("await self.hydrateBackendsOwingSideAssets(Self.backendsOwingSideAssets(inventories))"))
    }

    /// S7 (#495, fixed). A Plex download transfers the part the user chose (`part[partIndex]`).
    /// The BIF request, in the initial pass and in the completed-row repair alike, used to be built
    /// from the media's first part, so for a multi-part item downloaded from its second part the
    /// trick-play index was never requested when only that part had one, and the first part's
    /// index was cached for the wrong file when the first part had one. Both call sites now pass
    /// the chosen part index and the policy selects `part[partIndex]`
    /// (`side-assets/Current-S7-BifChosenPart`; `Faithful-S7-off-*` keep the old behaviour).
    @Test("S7: the Plex BIF comes from the downloaded part")
    func plexBIFComesFromTheDownloadedPart() throws {
        func part(_ id: Int, _ indexes: String?) -> Part {
            Part(id: id, key: "/library/parts/\(id)", indexes: indexes)
        }
        // The user downloads the second part (part index 1) of the only media.
        let onlyChosenHasBIF = MediaItem(ratingKey: "item", title: "Title", type: "movie", media: [
            Media(id: 1, part: [part(10, nil), part(11, "sd")]),
        ])
        let onlyFirstHasBIF = MediaItem(ratingKey: "item", title: "Title", type: "movie", media: [
            Media(id: 1, part: [part(10, "sd"), part(11, nil)]),
        ])

        // Check which Part the initial transfer selects. The native manager test
        // completedRepairDispatchesOnlyForTheSavedPart observes the actual repair URLs.
        let initial = try #require(Self.appSource(
            from: "        cachePlexBIF(for: attemptKey, item: item, mediaIndex: mediaIndex,",
            to: "\n        let initialRoute", in: Self.plexPath))
        #expect(initial.contains("partIndex: partIndex, sourcePartID: chosenMedia?.part[safe: partIndex]?.id"))
        #expect(initial.contains("let staticPart = chosenMedia?.part[safe: partIndex]"))

        #expect(DownloadSideAssetPolicy.selectedPlexBIFPart(from: onlyChosenHasBIF, mediaIndex: 0, partIndex: 1)?.id == 11,
                "the downloaded part's BIF is requested")
        #expect(DownloadSideAssetPolicy.selectedPlexBIFPart(from: onlyFirstHasBIF, mediaIndex: 0, partIndex: 1) == nil,
                "the first part's BIF is not cached for a download of the second part")
        // Downloading the first part still selects the first part's BIF.
        #expect(DownloadSideAssetPolicy.selectedPlexBIFPart(from: onlyFirstHasBIF, mediaIndex: 0, partIndex: 0)?.id == 10)
    }

    /// #503 (fixed). The completed-row repair refreshes the Plex item and used to look the
    /// downloaded part up by media and part index. After Plex reorders the item's media another
    /// part sits at that index, so the repair fetched that part's subtitles and BIF, or none, on
    /// every launch, although the row persists the downloaded part's `sourcePartID`. Both repairs
    /// now resolve the part by that ID. A legacy row without a saved ID and an ID
    /// the refreshed item no longer has selects nothing
    /// (`side-assets/Current-503-RepairByPartID`; `Faithful-503-off-*` keep the old behaviour).
    @Test("#503: the Plex repair resolves the downloaded part by its persisted ID")
    func plexRepairResolvesThePartByItsPersistedID() {
        func part(_ id: Int, _ indexes: String?) -> Part {
            Part(id: id, key: "/library/parts/\(id)", indexes: indexes)
        }
        // Downloaded: media 0, part 0, part ID 10. Plex then put another version first.
        let reordered = MediaItem(ratingKey: "item", title: "Title", type: "movie", media: [
            Media(id: 2, part: [part(20, "sd")]),
            Media(id: 1, part: [part(10, "sd")]),
        ])
        #expect(DownloadSideAssetPolicy.plexRepairPart(
            from: reordered, mediaIndex: 0, partIndex: 0, sourcePartID: 10)?.id == 10,
            "the subtitle repair asks the downloaded part, wherever it moved")
        #expect(DownloadSideAssetPolicy.selectedPlexBIFPart(
            from: reordered, mediaIndex: 0, partIndex: 0, sourcePartID: 10)?.id == 10,
            "the BIF repair asks the downloaded part, wherever it moved")
        // The downloaded part is gone: nothing, never another part's asset.
        let gone = MediaItem(ratingKey: "item", title: "Title", type: "movie", media: [
            Media(id: 2, part: [part(20, "sd")]),
        ])
        #expect(DownloadSideAssetPolicy.plexRepairPart(
            from: gone, mediaIndex: 0, partIndex: 0, sourcePartID: 10) == nil)
        #expect(DownloadSideAssetPolicy.selectedPlexBIFPart(
            from: gone, mediaIndex: 0, partIndex: 0, sourcePartID: 10) == nil)

        // Legacy metadata still has valid indices. They cannot prove identity.
        #expect(DownloadSideAssetPolicy.plexRepairPart(
            from: reordered, mediaIndex: 0, partIndex: 0, sourcePartID: nil) == nil)
        #expect(DownloadSideAssetPolicy.selectedPlexBIFPart(
            from: reordered, mediaIndex: 0, partIndex: 0, sourcePartID: nil) == nil)
    }

    /// #504 case 1 (fixed). The completed-row inventory is derived from the saved chapters, so a
    /// row saved before the server had chapter thumbnails never offered `.chapterImages`, and the
    /// source refresh that did return them skipped the chapter cache call, on every launch. Each
    /// backend's successful refresh now persists the chapters it learns and fetches their images,
    /// so every later inventory owes them (`side-assets/Current-504-LateChapters`;
    /// `Faithful-504-off-LateChapters`).
    @Test("#504: a source refresh that has chapter thumbnails puts them in the row's inventory")
    func refreshedChapterThumbnailsJoinTheInventory() throws {
        let refreshed = [Chapter(tag: "One", startTimeOffset: 0, thumb: "/thumb/1"),
                         Chapter(tag: "Two", startTimeOffset: 60_000, thumb: "/thumb/2")]
        let savedBare = [OfflineChapter(tag: "One", startTimeOffset: 0),
                         OfflineChapter(tag: "Two", startTimeOffset: 60_000)]
        let learned = try #require(DownloadSideAssetPolicy.learnedOfflineChapters(
            saved: savedBare, current: refreshed))
        #expect(learned.map(\.thumb) == ["/thumb/1", "/thumb/2"])
        #expect(DownloadSideAssetPolicy.learnedOfflineChapters(saved: nil, current: refreshed)?.count == 2)

        let adopt = "await self.adoptRefreshedChapterImages("
        let plex = try #require(Self.appSource(
            from: "            let sourcePartID = metadata.sourcePartID",
            to: "\n        case .jellyfin:", in: Self.sideCachePath))
        #expect(plex.contains(adopt))
        let jellyfin = try #require(Self.appSource(
            from: "        case .jellyfin:", to: "\n        case .emby:", in: Self.sideCachePath))
        #expect(jellyfin.contains(adopt))
        let emby = try #require(Self.appSource(
            from: "        case .emby:", to: "\n        return true", in: Self.sideCachePath))
        #expect(emby.contains(adopt))
        let helper = try #require(Self.appSource(
            from: "    func adoptRefreshedChapterImages(", to: "\n    /// Production subtitle-repair",
            in: Self.sideCachePath))
        #expect(helper.contains("$0.chapters = learned"), "the learned chapters are persisted")
        #expect(helper.contains("cacheChapterImages(for: attemptKey, item: persisted.makeMediaItem()"),
                "the images are fetched against the persisted chapter indexes")
        // No refresh fetches chapter images from the raw refreshed list, whose indexes need not
        // match the saved ones.
        #expect(!Self.appSource(from: "    func rehydrateMissingOptionalSideAssets(record:",
                                to: "\n    /// #504: a successful source refresh", in: Self.sideCachePath)!
            .contains("cacheChapterImages(for: attemptKey, item: currentItem"))
    }

    /// #504 case 2 (fixed). A Plex movie with `thumb == ""` and a valid `art`: the artwork
    /// selector returned the empty string, the initial fetch declined it and the repair inventory,
    /// which asks the same selector, omitted the poster. An empty or blank field is now absent
    /// (`side-assets/Current-504-EmptyThumb`; `Faithful-504-off-EmptyThumb`).
    @Test("#504: an empty artwork field falls back to the next valid one")
    func emptyArtworkFieldFallsBack() {
        #expect(DownloadSideAssetPolicy.offlinePosterRef(for: MediaItem(
            ratingKey: "m", title: "Movie", type: "movie", thumb: "", art: "/art")) == "/art")
    }

    /// The store facts the model's Delete relies on: the deletion intent lists the paths a rename
    /// has published but metadata has not recorded, a promotion re-checks the row under the lock
    /// after its rename and removes an unreferenced file, and a metadata update is refused while
    /// the deletion is pending (`Mutant-DeleteSkipsPublished`, `Mutant-PromoteConfirmUnfenced`).
    @Test("The store fences the model's Delete assumes")
    func deleteFencesTheModelAssumes() throws {
        let referenced = try #require(Self.appSource(
            from: "    private func artifactPathsReferenced(by row: Row)", to: "\n    private static func hasPendingRowDeletion",
            in: Self.storePath))
        #expect(referenced.contains("for (path, owner) in sideAssetPublicationOwners"))
        #expect(referenced.contains("case .rowDeletion(let paths, _, _):"))

        let stage = try #require(Self.appSource(
            from: "    private func stageRowDeletionLocked(", to: "\n    func resolveRowDeletionSynchronously",
            in: Self.storePath))
        #expect(stage.contains("var paths = artifactPathsReferenced(by: row)"))

        let promote = try #require(Self.appSource(
            from: "    private func promoteAttemptStagingFile(", to: "\n    /// Retire an obsolete private side-cache staging",
            in: Self.storePath))
        #expect(promote.contains("!Self.hasPendingRowDeletion(row), row.sideAssetGeneration == snapshot.1"))
        #expect(promote.contains("try? storeFilesystem.removeItem(at: stableURL, using: fileManager)"))

        let submit = try #require(Self.appSource(
            from: "    func submitMetadata(", to: "\n        let previous = metadata", in: Self.storePath))
        #expect(submit.contains("!Self.hasPendingRowDeletion(row)"))
    }

    /// The shapes the model gives Jellyfin trickplay: the playlist first, then every missing tile
    /// in one task group whose payloads are prepared one at a time (#394), one batch recorded only
    /// with the local playlist, and a completed-row offer gated by the playlist's budget alone.
    @Test("The trickplay shape the model abstracts")
    func trickplayShapeTheModelAbstracts() throws {
        let trickplay = try #require(Self.appSource(
            from: "    func cacheJellyfinTrickPlay(", to: "\n            } catch {",
            in: "Labstream/Capabilities/Downloads/Core/DownloadManager+Jellyfin.swift"))
        #expect(trickplay.contains("kind: .jellyfinTrickPlay, resource: \"playlist\")"))
        #expect(trickplay.contains("await withTaskGroup(of: (Int, String, URL, Data)?.self)"))
        #expect(trickplay.contains("guard !tileRelatives.isEmpty else { return }"))
        #expect(trickplay.contains("jellyfinPlaylist: playlistURL.lastPathComponent)"))

        // A tile that failed keeps a line in the local playlist, so the inventory still sees it.
        let sanitized = JellyfinTrickPlayOfflineCachePlanner.sanitizedPlaylist(
            "#EXTM3U\n0.jpg?ApiKey=secret\n1.jpg?ApiKey=secret",
            tileFilenamesByURI: ["0.jpg?ApiKey=secret": "local.tile.0.jpg"])
        #expect(sanitized == "#EXTM3U\nlocal.tile.0.jpg\n1.jpg")
    }

    private static func appSource(from start: String, to end: String, in relativePath: String) -> String? {
        RepositorySourceReader.slice(from: start, to: end, in: relativePath)
    }
}
