import CryptoKit
import Foundation
import PMSKit
import os

// GH #135 Stage 5c: the Plex server-side "Optimize" kickoff/render/queue-management half, split out
// of the DownloadManager god-object into its own file. Behavior-unchanged — the same @MainActor
// methods (an extension of a @MainActor class inherits its isolation), relocated verbatim:
//   triggerOptimizeAndDownload → triggerOptimize (POST the Item[...] optimize grammar) →
//   startOptimizedPartDownload, plus the background-queue hygiene helpers (prioritize / clean stale
//   / unpause) and optimizerSource resolution.
// The metadata-polling half (pollForOptimizedPart / pollOptimizeActivity / the ETA helpers) stays
// in DownloadManager.swift for now and is reached via the now-internal lane services.

extension DownloadManager {

    // MARK: - Optimize path (HIGH UNCERTAINTY — isolated; Phase 0 confirms the contract)

    /// Render a compatible MP4 server-side, poll for the rendered Part, then download it.
    ///
    /// Real contract (python-plexapi `Video.optimize`), implemented to the best-known shape:
    ///   1. GET /playlists?type=42  → read `backgroundProcessing.key` (e.g. /playlists/9/items)
    ///   2. GET /media/processing/targets → resolve the chosen preset NAME to its server
    ///      `targetTagID` (NOT a hardcoded 2/1/3; those are version-specific)
    ///   3. POST {key}  with the Item[...] grammar
    ///   4. poll item metadata for the new Part, then download it (static file, real size).
    ///
    /// // TODO(live, Phase 0): the background-processing key, the targets endpoint/shape, and
    /// the accepted POST grammar are confirmed by `scripts/live-optimize-probe.sh`. Until then
    /// this is the best-known contract and is NOT live-verified. Existing matching output is
    /// adopted before create; a duplicate response rechecks adoption and keeps its dispatch grace.
    /// Other create failures are surfaced immediately.
    func triggerOptimizeAndDownload(item: MediaItem, targetName: String,
                                            metadata: OfflineMetadata,
                                            session: BackendSession,
                                            attemptKey: DownloadAttemptKey) async {
        let ratingKey = item.ratingKey
        guard let pollerID = beginServerPrepPoller(for: attemptKey, source: "start") else { return }
        // Audit B.9: run the chain inside a Task registered in `serverPrepPollerTasks` (exactly
        // like the resume path) so a delete's `releaseInFlight` can CANCEL the fresh-start poll
        // loop too. Previously only the resume path stored a handle; a fresh start ran inline
        // with nothing to cancel, so after delete it kept polling the server every ~5s.
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.endServerPrepPoller(for: attemptKey, id: pollerID) }
            await self.runOptimizeAndDownload(item: item, targetName: targetName,
                                              metadata: metadata, session: session,
                                              ratingKey: ratingKey, pollerID: pollerID,
                                              attemptKey: attemptKey)
        }
        registerServerPrepPollerTask(task, for: attemptKey)
    }

    private func runOptimizeAndDownload(item: MediaItem, targetName: String,
                                        metadata: OfflineMetadata,
                                        session: BackendSession,
                                        ratingKey: String,
                                        pollerID: UUID,
                                        attemptKey: DownloadAttemptKey) async {
        // #84: the whole optimize/poll/download chain runs off the captured Plex session — the
        // server/token come from it, not from any `appModel.active*` re-read.
        let server = session.baseURL
        let token = session.token
        let identity = appModel.identity
        // Lens 6 F3: several callers reach this seed after a long await (notably the `.original`
        // preflight-fail fallback). If the in-flight slot is gone (delete/pause landed during that
        // await, or the caller's bookkeeping was already released), seeding the 0% `.queued` row
        // below would create a zombie prep row that the server-prep refresh kick reattaches a
        // poller to and REANIMATES as a full optimize job for a download nobody wants anymore.
        guard activeJobs.contains(ratingKey) else {
            recordDownloadDiagnostic("downloads.start_superseded_after_await", for: ratingKey,
                fields: DownloadDiagnostics.backend("Plex", phase: "optimize_seed", reason: "slot_released"))
            return
        }
        let queueTitle = metadata.optimizeQueueTitle
            ?? "\(item.title) [Labstream \(UUID().uuidString.prefix(8))]"
        var optimizeMetadata = metadata
        optimizeMetadata.optimizeTargetName = targetName
        optimizeMetadata.optimizeQueueTitle = queueTitle
        if optimizeMetadata.plexOptimizeStartedAtEpochSeconds == nil {
            optimizeMetadata.plexOptimizeStartedAtEpochSeconds = Date().timeIntervalSince1970
        }
        // The original→optimize fallback chains hand in metadata built for the `.original` lane
        // (`.staticByteRange`). Until the post-fetch rebuild below lands, that stale seed would
        // let a delete-time cancel miss the server-prep job and a crash/relaunch Retry re-download
        // the raw original (sourcePartID is the SOURCE part) that just failed preflight. Stamp the
        // optimize lane/resume class before the first upsert so the whole window is server-prep.
        optimizeMetadata.downloadLane = .optimize
        optimizeMetadata.resumeMode = .serverPrepThenStatic
        recordDownloadDiagnostic("downloads.optimize_start", for: ratingKey, fields: ["target": .label(targetName)])
        // Seed a 0% record so the UI shows the job immediately while we set up the optimize.
        do {
            try await replacePlexOptimizeRecord(
                DownloadRecord(ratingKey: ratingKey, attemptID: attemptKey.attemptID,
                               title: item.title,
                               localURL: store.destinationURL(ratingKey: ratingKey, ext: "mp4"),
                               bytes: 0, progress: 0, metadata: optimizeMetadata),
                for: attemptKey)
        } catch DownloadLifecycleCancellation.staleOptimizeAttempt {
            return
        } catch {
            lastError[ratingKey] = .transferFailed(
                "The download could not be saved safely. Check storage and try again.")
            let failureFence = managerActionGenerations[attemptKey.ratingKey, default: 0]
            _ = await applyServerPrepFailure(.internalError, for: attemptKey, context: "plex_optimize_seed")
            guard !Task.isCancelled, managerActionGenerations[attemptKey.ratingKey, default: 0] == failureFence, store.ownsAttempt(attemptKey) else { return }
            if store.ownsAttempt(attemptKey) {
                releaseInFlight(for: attemptKey)
            }
            refreshRecords()
            return
        }
        refreshRecords()

        do {
            // Protect this job's queue item from the stale-job cleanup (and any concurrent
            // download's), so cleanup only ever removes abandoned items. CRITICAL: do NOT
            // release this with a `defer` — that fired when this function returned, i.e. right
            // after `session.start` KICKS OFF the URLSession transfer (it does not await the
            // file finishing), leaving the rendered Part unprotected mid-download so a
            // concurrent job's `cleanStaleOptimizeJobs` could delete the very Part being
            // downloaded. Protection is instead released terminally (on `.complete`/`.failed`)
            // via `releaseInFlight`, driven from `refreshRecords`, plus the explicit
            // error-path release below.
            serverPrepAttempts.protectQueueTitle(queueTitle, for: attemptKey)
            let lookup = await fetchCurrentMediaItem(ratingKey: ratingKey, server: server,
                                                     token: token, identity: identity)
            let sourceItem = lookup.item ?? item
            // #741: a row's own snapshot lists no media. When the server gave no answer about the
            // item, keep the saved source and let the poll below wait for the server, which also
            // reports a sign-in that stays rejected.
            let awaitsSource: Bool = switch lookup {
            case .found, .gone: false
            case .authRejected, .unavailable: item.media?.isEmpty != false
            }
            try assertCurrentOptimizeAttempt(attemptKey: attemptKey,
                                             metadata: optimizeMetadata,
                                             targetName: targetName)
            let sourceMediaIndex = metadata.mediaIndex ?? 0
            let sourcePartIndex = metadata.partIndex ?? 0
            let refreshedResolutionLabel = DownloadPresetPolicy.displayResolutionLabel(
                choice: .optimize(targetName: targetName),
                chosenMedia: sourceItem.media?[safe: sourceMediaIndex])
            guard let existingRow = store.record(for: ratingKey),
                  existingRow.attemptID == attemptKey.attemptID else {
                throw DownloadLifecycleCancellation.staleOptimizeAttempt
            }
            let existingMetadata = existingRow.metadata
            optimizeMetadata = DownloadOfflineMetadataBuilder.metadata(from: sourceItem,
                                                    resolutionLabel: refreshedResolutionLabel,
                                                    requestedProfileLabel: metadata.requestedProfileLabel,
                                                    mediaIndex: sourceMediaIndex,
                                                    partIndex: sourcePartIndex,
                                                    optimizeTargetName: targetName,
                                                    optimizeQueueTitle: queueTitle,
                                                    session: session)
            optimizeMetadata.posterRelativePath = existingMetadata?.posterRelativePath
            optimizeMetadata.posterGeneration = existingMetadata?.posterGeneration ?? 0
            optimizeMetadata.plexBIFRelativePath = existingMetadata?.plexBIFRelativePath
            // #88: carry forward already-cached chapter images so an optimize re-fetch doesn't drop
            // the offline Chapters rail thumbnails.
            optimizeMetadata.chapterImageRelativePaths = existingMetadata?.chapterImageRelativePaths
            optimizeMetadata.sourceMediaHeight = sourceItem.media?[safe: sourceMediaIndex]?.height
                ?? metadata.sourceMediaHeight
            optimizeMetadata.plexOptimizeStartedAtEpochSeconds =
                existingMetadata?.plexOptimizeStartedAtEpochSeconds
                ?? metadata.plexOptimizeStartedAtEpochSeconds
                ?? Date().timeIntervalSince1970
            optimizeMetadata.optimizeBaselinePartIDs = DownloadOptimizeSourcePolicy.sourcePartIDs(
                item: sourceItem,
                fallbackItem: item,
                mediaIndex: sourceMediaIndex,
                partIndex: sourcePartIndex
            )
            if awaitsSource, let savedPartID = metadata.sourcePartID {
                optimizeMetadata.sourcePartID = savedPartID
                optimizeMetadata.sourcePartSize = metadata.sourcePartSize
                optimizeMetadata.optimizeBaselinePartIDs = [savedPartID]
            }
            try await replacePlexOptimizeRecord(
                DownloadRecord(ratingKey: ratingKey, attemptID: attemptKey.attemptID,
                               title: sourceItem.title,
                               localURL: store.destinationURL(ratingKey: ratingKey, ext: "mp4"),
                               bytes: 0, progress: 0, metadata: optimizeMetadata),
                for: attemptKey)
            refreshRecords()
            cacheChapterImages(for: attemptKey, item: sourceItem, backend: .plex,
                               server: server, token: token)
            if let sourcePart = sourceItem.media?[safe: sourceMediaIndex]?.part[safe: sourcePartIndex] {
                cachePlexTextSubtitles(for: attemptKey, part: sourcePart,
                                       server: server, token: token)
            }
            let originalPartIDs = Set(optimizeMetadata.optimizeBaselinePartIDs ?? [])
            guard awaitsSource || !originalPartIDs.isEmpty else {
                throw DownloadError.optimizeFailed("No source media parts found before optimize.")
            }
            let part = try await pollForOptimizedPart(
                ratingKey: ratingKey, originalPartIDs: originalPartIDs,
                targetName: targetName,
                sourceHeight: sourceItem.media?[safe: sourceMediaIndex]?.height ?? optimizeMetadata.sourceMediaHeight,
                backgroundProcessingKey: nil, queueTitle: queueTitle,
                startedAtEpochSeconds: optimizeMetadata.plexOptimizeStartedAtEpochSeconds!,
                mediaTitle: item.title, server: server, token: token, identity: identity)
            try assertCurrentOptimizeAttempt(attemptKey: attemptKey,
                                             metadata: optimizeMetadata,
                                             targetName: targetName)
            // #414: wait for a transfer slot, then start with the live session (a long wait can
            // outlast a token refresh or server change).
            guard let handoff = await awaitStaticHandoffRoom(for: attemptKey, backend: "Plex", isCurrent: {
                serverPrepAttempts.isCurrentPlexPoller(for: attemptKey, id: pollerID)
                    && (try? assertCurrentOptimizeAttempt(attemptKey: attemptKey, metadata: optimizeMetadata,
                                                          targetName: targetName)) != nil
            }) else {
                try Task.checkCancellation()
                throw DownloadLifecycleCancellation.staleOptimizeAttempt
            }
            defer { endStaticHandoff(ratingKey, token: handoff) }
            guard let live = appModel.backendSession(for: .plex),
                  live.matchesPersistedServer(optimizeMetadata) else {
                throw DownloadLifecycleCancellation.plexSessionUnavailable
            }
            try await startOptimizedPartDownload(attemptKey: attemptKey,
                                           title: item.title,
                                           part: part.part,
                                           metadata: optimizeMetadata,
                                           server: live.baseURL,
                                           token: live.token)
        } catch DownloadLifecycleCancellation.staleOptimizeAttempt {
            recordDownloadDiagnostic("downloads.optimize_stale", for: ratingKey,
                fields: ["target": .label(targetName)])
            // Lens 6 F3: if THIS attempt's freshly-seeded 0% `.queued` row outlived the attempt
            // (the slot was released mid-chain and nothing newer owns the row), remove it —
            // otherwise the server-prep refresh kick sees an unattached queued prep row and
            // reanimates the deleted download.
            await removeAbandonedServerPrepSeedIfAttemptDead(attemptKey: attemptKey,
                                                       queueTitle: queueTitle,
                                                       targetName: targetName)
        } catch DownloadLifecycleCancellation.plexSessionUnavailable {
            // A-1 (audit lens 8): park for deferred resume — keep the queued server-prep row, drop
            // the in-memory slot so the prep scanner reattaches once the matching lane returns.
            clearOptimizeProgress(ratingKey: ratingKey)
            releaseInFlight(for: attemptKey)
            refreshRecords()
            scheduleServerPrepResumeRetries()
        } catch let error as DownloadError {
            guard resumeOptimizePollerIsCurrent(for: attemptKey, pollerID: pollerID,
                                                phase: "start_error") else { return }
            recordDownloadDiagnostic("downloads.optimize_failed", for: ratingKey,
                fields: ["target": .label(targetName), "error": .error(error)])
            lastError[ratingKey] = error
            let failureFence = managerActionGenerations[attemptKey.ratingKey, default: 0]
            _ = await applyServerPrepFailure(Self.lifecycleFailureReason(for: error),
                                       for: attemptKey, context: "plex_optimize_start")
            guard !Task.isCancelled, managerActionGenerations[attemptKey.ratingKey, default: 0] == failureFence, store.ownsAttempt(attemptKey) else { return }
            clearOptimizeProgress(ratingKey: ratingKey)
            refreshRecords()
        } catch is CancellationError {
            // Same stale-poller race as the resume chain: pause/delete already released this
            // attempt, and a quick re-download may own a NEW attempt on this key by now —
            // never strip the new attempt's slot from a superseded chain's handler.
            guard resumeOptimizePollerIsCurrent(for: attemptKey, pollerID: pollerID,
                                                phase: "start_cancelled") else { return }
            releaseInFlight(for: attemptKey)
            clearOptimizeProgress(ratingKey: ratingKey)
            refreshRecords()
        } catch {
            guard resumeOptimizePollerIsCurrent(for: attemptKey, pollerID: pollerID,
                                                phase: "start_error") else { return }
            recordDownloadDiagnostic("downloads.optimize_failed", for: ratingKey,
                fields: ["target": .label(targetName), "error": .error(error)])
            lastError[ratingKey] = .transferFailed(
                DiagnosticRedactor.safeUserFacingErrorMessage(error, operation: "Transfer"))
            let failureFence = managerActionGenerations[attemptKey.ratingKey, default: 0]
            _ = await applyServerPrepFailure(.network, for: attemptKey, context: "plex_optimize_start")
            guard !Task.isCancelled, managerActionGenerations[attemptKey.ratingKey, default: 0] == failureFence, store.ownsAttempt(attemptKey) else { return }
            clearOptimizeProgress(ratingKey: ratingKey)
            refreshRecords()
        }
    }

    func startOptimizedPartDownload(attemptKey: DownloadAttemptKey,
                                            title: String,
                                            part: Part,
                                            metadata: OfflineMetadata,
                                            server: URL,
                                            token: String) async throws {
        let ratingKey = attemptKey.ratingKey
        guard store.ownsAttempt(attemptKey) else {
            throw DownloadLifecycleCancellation.staleOptimizeAttempt
        }
        let targetName = metadata.optimizeTargetName ?? "unknown"
        let ext = part.container ?? (part.file as NSString?)?.pathExtension ?? "mp4"
        let destination = store.destinationURL(ratingKey: ratingKey,
                                               ext: ext.isEmpty ? "mp4" : ext)
        if rejectIfOverStorageLimit(ratingKey: ratingKey, backend: "Plex", expectedBytes: part.size) {
            let failureFence = managerActionGenerations[attemptKey.ratingKey, default: 0]
            _ = await applyServerPrepFailure(.storage, for: attemptKey, context: "plex_optimize_storage")
            guard !Task.isCancelled, managerActionGenerations[attemptKey.ratingKey, default: 0] == failureFence, store.ownsAttempt(attemptKey) else { return }
            releaseInFlight(for: attemptKey)
            throw lastError[ratingKey] ?? DownloadError.storageLimitExceeded("Storage limit exceeded.")
        }
        try assertCurrentOptimizeAttempt(attemptKey: attemptKey,
                                         metadata: metadata,
                                         targetName: targetName)
        // #478: a render this row did not order leaves the row's own job running.
        let dropsQueueTitle = try await journalUnusedPlexPrepJob(for: attemptKey, adopted: part,
                                                             server: server, token: token)
        try Task.checkCancellation()
        try assertCurrentOptimizeAttempt(attemptKey: attemptKey,
                                         metadata: metadata,
                                         targetName: targetName)
        var downloadMetadata = metadata
        if dropsQueueTitle {
            // The recorded cancel runs once no row names the job.
            downloadMetadata.optimizeQueueTitle = nil
            downloadMetadata.plexOptimizeCreateDispatchedAtEpochSeconds = nil
            downloadMetadata.plexOptimizeCreateConfirmed = nil
        }
        // Once server prep has handed off to a concrete static Plex Part, retry/relaunch should
        // resume the file bytes with Range rather than restart the optimize workflow. Persist the
        // final Part id as the static retry target.
        downloadMetadata.sourcePartID = part.id
        downloadMetadata.resumeMode = .staticByteRange
        // The encoder phase is over: this is now a concrete, byte-range-resumable server artifact.
        // Stamp all three provenance facts in the same store replacement so the title badge/caption
        // atomically transitions from Transcode to Optimized before the static transfer starts.
        downloadMetadata.downloadLane = .original
        // From here on the transfer is the RENDERED part, so byte-completeness must be judged
        // against ITS size — the enqueue metadata still carries the SOURCE part size, and a
        // transfer that completes via an adopted whole-file 200 never gets a Content-Range total
        // to heal it, which made `demoteIncompleteCompletedStaticRows` fail genuinely complete
        // optimize downloads. (Merge-from-previous restores a nil, so only overwrite with a real
        // size.)
        if let renderedSize = part.size, renderedSize > 0 {
            downloadMetadata.sourcePartSize = renderedSize
        }
        downloadMetadata.serverPreparedVersion = true
        // If the #88 chapter-image cache landed while the Plex optimize job was rendering, preserve
        // it across this final "start the rendered Part" upsert instead of racing it back to nil.
        if downloadMetadata.chapterImageRelativePaths == nil {
            downloadMetadata.chapterImageRelativePaths = store.metadata(for: ratingKey)?
                .chapterImageRelativePaths
        }
        try await replacePlexOptimizeRecord(
            DownloadRecord(ratingKey: ratingKey, attemptID: attemptKey.attemptID,
                           title: title, localURL: destination, bytes: 0, progress: 0,
                           metadata: downloadMetadata),
            for: attemptKey)
        if dropsQueueTitle {
            serverPrepAttempts.releaseQueueTitle(for: attemptKey)
            cleanupRunner?.kick(reason: "plex_prep_handoff")
        }
        refreshRecords()
        try assertCurrentOptimizeAttempt(attemptKey: attemptKey,
                                         metadata: downloadMetadata,
                                         targetName: targetName)
        let url = OptimizeRequest.downloadURL(server: server, token: token, partKey: part.key)
        try startBackgroundTransfer(DownloadTransferStartPlan(
            attemptKey: attemptKey,
            backendLabel: "Plex",
            choiceLabel: "optimize",
            urlShape: url,
            expectedBytes: part.size,
            releaseInFlightOnFailure: false,
            extraDiagnosticFields: [
                "target": .label(targetName),
            ]
        )) {
            // Plex often exposes downloadable text subtitle streams only on the rendered optimized
            // Part, not on the original source Part (where subtitle `key` can be nil). Cache from the
            // exact Part we are downloading so optimized offline playback has the same sidecars.
            cachePlexTextSubtitles(for: attemptKey, part: part, server: server, token: token)
            // The rendered Part is a static file by this point (the poll waited for it to
            // appear), so a Plex optimize download is usually network-bound — but the server
            // can still be finalizing/serving it as it writes, so mark it transcode-sourced and
            // let `isDownloadTranscodeLimited` decide from the live rate.
            transcodeSourcedDownloads.insert(attemptKey)
            try session.start(ratingKey: ratingKey, from: url,
                              expectedBytes: part.size,
                              byteRangeCheckpoint: true,
                              resetRangeRestartCounters: !consumeRangeRestartCounterPreservation(ratingKey: ratingKey))
        }
    }

    // MARK: - A prep row's own job at Retry and hand-off (#478)

    func lookUpPlexPrepJob(queueTitle: String, server: URL, token: String) async -> PlexPrepJobPolicy.Job {
        let identity = appModel.identity
        guard let key = await bgKeyForPolling(server: server, token: token, identity: identity) else {
            return .unavailable
        }
        switch await optimizerQueueStatus(backgroundProcessingKey: key, queueTitle: queueTitle,
                                          server: server, token: token, identity: identity) {
        case .unavailable: return .unavailable
        case .inspectedAbsent: return .absent
        case .present(let status, let itemID):
            return .init(itemID: itemID, state: status?.state,
                         successfulCount: status?.itemsSuccessfulCount,
                         failedCount: status?.itemsFailedCount)
        }
    }

    /// The target to go on polling for when Retry should keep this row's job, else nil.
    func plexPrepRetryTarget(for key: DownloadAttemptKey, job: PlexPrepJobPolicy.Job,
                             item: MediaItem) -> String? {
        guard let row = store.record(for: key), let metadata = row.metadata,
              row.bytes == 0, row.progress == 0,
              let targetName = metadata.optimizeTargetName, !targetName.isEmpty,
              let state = store.lifecycleState(for: key),
              state.lifecycle == .failed || state.lifecycle == .planned else { return nil }
        var outputProvenMissing = plexPrepOutputMissing.contains(key)
        if outputProvenMissing, case .finished(let itemID?) = job {
            outputProvenMissing = OptimizedVersionMatch.ownJobCandidate(
                from: item.media ?? [],
                baselinePartIDs: DownloadOptimizeSourcePolicy.resumeBaselinePartIDs(metadata: metadata, item: item),
                jobID: itemID) == nil
        }
        let decision = PlexPrepJobPolicy.retry(
            job: job, outputProvenMissing: outputProvenMissing,
            createDispatchedAt: metadata.plexOptimizeCreateDispatchedAtEpochSeconds,
            now: Date().timeIntervalSince1970)
        recordDownloadDiagnostic("downloads.optimize_retry_job", for: key.ratingKey, fields: [
            "job": .label(Self.plexPrepJobLabel(job)),
            "decision": .label(decision == .reattach ? "reattach" : "replace"),
        ])
        return decision == .reattach ? targetName : nil
    }

    /// A Retry waits a full day again. Otherwise a job that outlived the first deadline would be
    /// failed by the first poll.
    func restartPlexPrepDeadline(for key: DownloadAttemptKey) async -> Bool {
        switch await store.updateMetadataAsync(for: key, mutate: { metadata in
            metadata.plexOptimizeStartedAtEpochSeconds = Date().timeIntervalSince1970
        }) {
        case .applied, .noChange: return true
        case .staleOrMissing, .persistenceFailed: return false
        }
    }

    /// Record the cancel of the job a replaced attempt leaves behind. The runner waits until the
    /// old row is gone and keeps a finished render. False only when the record is not durable.
    func journalReplacedPlexPrepJob(for key: DownloadAttemptKey, job: PlexPrepJobPolicy.Job) async -> Bool {
        guard let row = store.record(for: key), let metadata = row.metadata,
              DownloadDeletePolicy.plexOptimizeCleanupQueueTitle(for: row) != nil,
              PlexPrepJobPolicy.replacementOwesCancel(
                job: job, createWasDispatched: Self.plexPrepCreateWasSent(metadata)) else { return true }
        guard let intent = Self.abandonedPlexPrepIntent(for: key, metadata: metadata, job: job) else {
            // A legacy row without a server identity. Nothing can address its job safely.
            recordDownloadDiagnostic("downloads.optimize_abandon_unidentified", for: key.ratingKey)
            return true
        }
        return await journalCleanupAbandonments([intent], reason: "plex_prep_replaced",
                                                 kicksRunner: false)
    }

    /// Record the cancel of this row's own job when the hand-off uses another render. True when the
    /// row should give up its queue title so the cancel can run. Throws when a cancel is owed but
    /// not durable: the row then fails with its title, and Delete or Retry still finds the job.
    private func journalUnusedPlexPrepJob(for key: DownloadAttemptKey, adopted part: Part,
                                          server: URL, token: String) async throws -> Bool {
        guard let metadata = store.record(for: key)?.metadata,
              let queueTitle = metadata.optimizeQueueTitle, !queueTitle.isEmpty else { return false }
        let job = await lookUpPlexPrepJob(queueTitle: queueTitle, server: server, token: token)
        let decision = PlexPrepJobPolicy.handoff(
            job: job, createWasDispatched: Self.plexPrepCreateWasSent(metadata), adopted: part)
        guard decision != .nothingOwed, !Task.isCancelled, store.attemptAdmitsWork(key) else { return false }
        recordDownloadDiagnostic("downloads.optimize_handoff_job", for: key.ratingKey, fields: [
            "job": .label(Self.plexPrepJobLabel(job)),
            "decision": .label(decision == .cancel ? "cancel" : "cancel_after_row"),
        ])
        guard let intent = Self.abandonedPlexPrepIntent(for: key, metadata: metadata, job: job) else {
            recordDownloadDiagnostic("downloads.optimize_abandon_unidentified", for: key.ratingKey)
            return false
        }
        guard await journalCleanupAbandonments([intent], reason: "plex_prep_handoff",
                                               kicksRunner: false) else {
            throw DownloadError.transferFailed(
                "The download could not be saved safely. Check storage and try again.")
        }
        return decision == .cancel
    }

    private nonisolated static func plexPrepCreateWasSent(_ metadata: OfflineMetadata) -> Bool {
        metadata.plexOptimizeCreateDispatchedAtEpochSeconds != nil
            || metadata.plexOptimizeCreateConfirmed == true
    }

    private nonisolated static func abandonedPlexPrepIntent(
        for key: DownloadAttemptKey, metadata: OfflineMetadata, job: PlexPrepJobPolicy.Job
    ) -> DurableDownloadCleanupIntent? {
        makePlexOptimizeCleanupIntent(
            attemptKey: key, metadata: metadata,
            // `confirmed` lets an empty queue retire the cancel, so claim it only for a job this
            // account can see.
            create: job.wasSeen ? .confirmed : .unresolved,
            provenance: .abandonment(originAttempt: key))
    }

    private nonisolated static func plexPrepJobLabel(_ job: PlexPrepJobPolicy.Job) -> String {
        switch job {
        case .unavailable: return "unavailable"
        case .absent: return "absent"
        case .unfinished: return "unfinished"
        case .failed: return "failed"
        case .finished: return "finished"
        }
    }

    /// Lens 6 F3 cleanup: remove the zombie 0-progress `.queued` prep row a DEAD start attempt
    /// seeded before it noticed it was superseded. Scoped hard so a live or newer attempt is never
    /// touched: the slot must be gone, and the row must still be THIS attempt's seed (same queue
    /// title + target, `.queued`, zero bytes/progress). A row a pause parked is `.paused` and a row
    /// a newer attempt owns carries a different queue title — both are left alone.
    private func removeAbandonedServerPrepSeedIfAttemptDead(attemptKey: DownloadAttemptKey,
                                                            queueTitle: String,
                                                            targetName: String) async {
        let ratingKey = attemptKey.ratingKey
        guard !activeJobs.contains(ratingKey),
              let row = store.record(for: ratingKey),
              row.attemptID == attemptKey.attemptID,
              row.status == .queued, row.bytes == 0, row.progress == 0,
              row.metadata?.optimizeQueueTitle == queueTitle,
              row.metadata?.optimizeTargetName == targetName else { return }
        // P2.4: the seed may already own a queue item (its create PUT can land after the attempt
        // died), so journal the item's cleanup before the row goes. Without durable authority,
        // keep the row: it still carries the queue title.
        // Identity comes from the row's persisted server, never whichever Plex server is current.
        guard let metadata = row.metadata,
              let intent = Self.makePlexOptimizeCleanupIntent(
                attemptKey: attemptKey, metadata: metadata,
                create: metadata.plexOptimizeCreateConfirmed == true ? .confirmed : .unresolved,
                provenance: .abandonment(originAttempt: attemptKey)),
              await journalCleanupAbandonments([intent], reason: "server_prep_seed_abandoned") else {
            recordDownloadDiagnostic("downloads.server_prep_seed_kept", for: ratingKey,
                fields: ["reason": .label("cleanup_not_durable")])
            return
        }
        guard !Task.isCancelled, !activeJobs.contains(ratingKey),
              let current = store.record(for: attemptKey), current.status == .queued,
              current.bytes == 0, current.progress == 0, current.metadata == metadata,
              let live = appModel.backendSession(for: .plex), intent.matches(session: live) else { return }
        recordDownloadDiagnostic("downloads.server_prep_seed_removed", for: ratingKey,
            fields: ["target": .label(targetName)])
        let submission = store.submitRemove(for: attemptKey)
        if case .accepted = submission {
            _ = downloadWorkRegistry.cancelCancellableWork(for: attemptKey)
        }
        Task { [weak self] in
            guard let self,
                  case .removed = await store.resolveRowDeletion(submission) else { return }
            guard !Task.isCancelled, !store.contains(ratingKey: ratingKey),
                  let live = appModel.backendSession(for: .plex), intent.matches(session: live) else { return }
            // The runner skips the intent while the removal is still retiring; wake it now.
            cleanupRunner?.kick(reason: "server_prep_seed_removed")
            lastError[ratingKey] = nil
            clearOptimizeProgress(ratingKey: ratingKey)
            refreshRecords()
        }
    }

    /// Same-owner replacement for the successive Plex prep snapshots and rendered-Part handoff.
    /// The Store performs the owner comparison and full-row write under one lock, so checking A
    /// before this call can never turn into an upsert over B.
    private func replacePlexOptimizeRecord(_ record: DownloadRecord,
                                           for attemptKey: DownloadAttemptKey) async throws {
        guard record.ratingKey == attemptKey.ratingKey else {
            throw DownloadLifecycleCancellation.staleOptimizeAttempt
        }
        let fence = managerActionGenerations[attemptKey.ratingKey, default: 0]
        switch await store.createAttemptOwnedRecordAsync(record, attemptID: attemptKey.attemptID) {
        case .committed(let committed) where committed == attemptKey:
            guard managerContinuationIsCurrent(attemptKey, fence: fence), inFlightAttempts.owns(attemptKey) else {
                throw DownloadLifecycleCancellation.staleOptimizeAttempt
            }
            return
        case .committed, .rejectedOwnership:
            throw DownloadLifecycleCancellation.staleOptimizeAttempt
        case .failed:
            throw DownloadError.transferFailed(
                "The download could not be saved safely. Check storage and try again.")
        }
    }

    func assertCurrentOptimizeAttempt(attemptKey: DownloadAttemptKey,
                                              metadata: OfflineMetadata,
                                              targetName: String) throws {
        let ratingKey = attemptKey.ratingKey
        guard activeJobs.contains(ratingKey), inFlightAttempts.owns(attemptKey),
              store.attemptAdmitsWork(attemptKey) else {
            throw DownloadLifecycleCancellation.staleOptimizeAttempt
        }
        if let queueTitle = metadata.optimizeQueueTitle {
            guard serverPrepAttempts.queueTitle(for: attemptKey) == queueTitle else {
                throw DownloadLifecycleCancellation.staleOptimizeAttempt
            }
        }
        guard let current = store.record(for: attemptKey),
              current.status == .queued,
              current.bytes == 0,
              current.progress == 0 else {
            throw DownloadLifecycleCancellation.staleOptimizeAttempt
        }
        let currentMetadata = current.metadata
        let expectedMode = metadata.resolvedResumeMode(ratingKey: ratingKey)
        if expectedMode == .serverPrepThenStatic {
            guard DownloadRetryPolicy.isPlexServerPrepResumeCandidate(current) else {
                throw DownloadLifecycleCancellation.staleOptimizeAttempt
            }
        } else if currentMetadata?.resolvedResumeMode(ratingKey: ratingKey) != expectedMode {
            throw DownloadLifecycleCancellation.staleOptimizeAttempt
        }
        if let queueTitle = metadata.optimizeQueueTitle,
           currentMetadata?.optimizeQueueTitle != queueTitle {
            throw DownloadLifecycleCancellation.staleOptimizeAttempt
        }
        guard currentMetadata?.optimizeTargetName == targetName else {
            throw DownloadLifecycleCancellation.staleOptimizeAttempt
        }
    }

    /// Steps 1–3 of the optimize contract: fetch the background-processing key, resolve the
    /// target tag id from the server's targets, POST the optimize job. Isolated so the live
    /// (server-specific) path is the only thing Phase 0 needs to confirm.
    func triggerOptimize(item: MediaItem, targetName: String,
                                 queueTitle: String,
                                 server: URL, token: String,
                                 identity: ClientIdentity,
                                 isStillCurrent: () -> Bool = { true },
                                 willDispatch: () async throws -> Void = {}) async throws {
        // 1. Background-processing playlist key.
        let bgKey: String
        do {
            let pl = try await appModel.client.send(
                OptimizeRequest.backgroundProcessingRequest(server: server, token: token, identity: identity),
                as: BackgroundProcessingPlaylist.self)
            guard let key = pl.key else {
                throw DownloadError.optimizeFailed("No background-processing playlist key.")
            }
            bgKey = key
        } catch let e as DownloadError {
            throw e
        } catch {
            throw DownloadError.optimizeFailed(
                DiagnosticRedactor.safeUserFacingErrorMessage(error,
                                                              operation: "Background queue lookup"))
        }

        // Clear our own abandoned optimize jobs first so this new one isn't stuck waiting
        // behind a backlog of dead items in the server's background-processing queue.
        await cleanStaleOptimizeJobs(backgroundProcessingKey: bgKey, server: server,
                                     token: token, identity: identity)

        // The real candidate fix: if the server's background conversion queue is idle-PAUSED,
        // queued optimize jobs never run while the user is connected (the queue sits, no
        // `media.download` activity ever appears). Mirror python-plexapi `conversions(pause=False)`
        // and clear it — but only when a read confirms it IS paused (conditional write, so we
        // never needlessly mutate a server that's already fine).
        await unpauseBackgroundQueueIfNeeded(server: server, token: token, identity: identity)

        // 2. Resolve built-in PMS target tags from the server. Custom iPad-style
        //    quality rows intentionally leave targetTagID empty and instead send
        //    Item[Device][profile] + Item[MediaSettings], matching python-plexapi.
        let originalQuality = DownloadPresetPolicy.isPlexOriginalQualityTarget(targetName)
        let custom = originalQuality ? nil : DownloadPresetPolicy.customDownloadProfile(named: targetName)
        let serverTargetName = originalQuality ? DownloadPresetPolicy.plexOriginalQualityTargetName : targetName
        var targetTagID: Int? = custom == nil ? DownloadPresetPolicy.conventionalPlexTagID(forName: serverTargetName) : nil
        if custom == nil,
           let targets = try? await appModel.client.send(
            OptimizeRequest.mediaProcessingTargetsRequest(server: server, token: token, identity: identity),
            as: MediaProcessingTargets.self),
           let resolved = targets.tagID(forName: serverTargetName) {
            targetTagID = resolved
        }

        let source = await optimizerSource(for: item, server: server, token: token, identity: identity)

        // 3. PUT the optimize job to the background-processing playlist.
        let settings = custom?.settings ?? DownloadPresetPolicy.mediaSettings(forTargetName: serverTargetName)
        // B38: when the library source URI is unavailable, the fallback Location URI must name
        // the SERVER's machine identifier. Only trust the live Plex session's identity when it is
        // the same server this request targets.
        let serverMachineIdentifier = appModel.isServerAddress(server, for: .plex)
            ? appModel.backendSession(for: .plex)?.serverID : nil
        let create: PlexRequest
        do {
            create = try OptimizeRequest.createOnPlaylist(
                server: server, token: token, identity: identity,
                backgroundProcessingKey: bgKey, ratingKey: item.ratingKey,
                sourceURI: source?.uri, serverMachineIdentifier: serverMachineIdentifier,
                locationID: source?.locationID ?? -1,
                title: queueTitle, targetTagID: targetTagID,
                targetName: custom == nil ? serverTargetName : "Custom: \(custom!.deviceProfile)",
                deviceProfile: custom?.deviceProfile, mediaSettings: settings)
        } catch {
            throw DownloadError.optimizeFailed(
                "No server source location for the optimize request.")
        }
        // P3b: the steps above suspend repeatedly; a Delete or replacement in between must not
        // be followed by creating a server job nobody owns.
        guard isStillCurrent() else { throw DownloadLifecycleCancellation.staleOptimizeAttempt }
        try Task.checkCancellation()
        try await willDispatch()
        guard isStillCurrent() else { throw DownloadLifecycleCancellation.staleOptimizeAttempt }
        try Task.checkCancellation()
        // Preserve the typed HTTP error so a duplicate can re-run adoption.
        try await appModel.client.send(create)

        // 4. Optionally jump this just-enqueued conversion ahead of the PENDING items (but never
        //    the one currently transcoding). Opt-in via Settings; best-effort — never fails the
        //    download. The optimize POST above must have run first so our item already exists in
        //    the conversion queue when we re-fetch it.
        await prioritizeConversionIfEnabled(ratingKey: item.ratingKey, server: server,
                                            token: token, identity: identity)
    }

    /// When the "Prioritize quick downloads" setting is on, move OUR just-enqueued conversion to
    /// immediately AFTER the active conversion (so it is next up), never displacing the in-flight
    /// transcode — mirroring python-plexapi `Conversion.move(after:)`. If no conversion is active,
    /// move to the front (`after=-1`). Strictly scoped: only acts on the conversion whose
    /// `ratingKey` matches the item we just created; unrelated jobs are never reordered. Any
    /// failure (setting off, perms, shape mismatch, item not found) degrades to a no-op and is
    /// recorded via `downloads.conversion_prioritized`. NEVER throws.
    private func prioritizeConversionIfEnabled(ratingKey: String, server: URL, token: String,
                                               identity: ClientIdentity) async {
        guard PlaybackPreferences.prioritizeQuickDownloads() else {
            recordDownloadDiagnostic("downloads.conversion_prioritized", for: ratingKey,
                fields: ["moved": .bool(false), "reason": .label("disabled")])
            return
        }

        // Re-fetch the ordered conversion queue so our newly-created item is present.
        guard let queue = try? await appModel.client.send(
            BackgroundQueueRequest.conversionQueueRequest(server: server, token: token, identity: identity),
            as: ConversionQueue.self) else {
            recordDownloadDiagnostic("downloads.conversion_prioritized", for: ratingKey,
                fields: ["moved": .bool(false), "reason": .label("queue_fetch_failed")])
            return
        }

        let active = queue.activeItem
        let wasActivePresent = active != nil

        // Locate OUR item by ratingKey. Gate hard: only ever reorder this one.
        guard let mine = queue.items.first(where: { $0.ratingKey == ratingKey }),
              let mineItemID = mine.playQueueItemID else {
            recordDownloadDiagnostic("downloads.conversion_prioritized", for: ratingKey, fields: [
                "moved": .bool(false),
                "was_active_present": .bool(wasActivePresent),
                "queue_count": .int(queue.count),
                "reason": .label("item_not_found"),
            ])
            return
        }

        // If our item IS the active conversion, there is nothing to do — never preempt/restart it.
        if active?.playQueueItemID == mineItemID {
            recordDownloadDiagnostic("downloads.conversion_prioritized", for: ratingKey, fields: [
                "moved": .bool(false),
                "was_active_present": .bool(wasActivePresent),
                "queue_count": .int(queue.count),
                "reason": .label("already_active"),
            ])
            return
        }

        // Move target: immediately after the active conversion (next up, no preemption); if no
        // active conversion, move to absolute front via python-plexapi's `-1` marker.
        let afterItemID = active?.playQueueItemID ?? "-1"
        let ok = (try? await appModel.client.send(
            BackgroundQueueRequest.moveConversionRequest(
                server: server, token: token, identity: identity,
                playQueueItemID: mineItemID, afterItemID: afterItemID))) != nil

        recordDownloadDiagnostic("downloads.conversion_prioritized", for: ratingKey, fields: [
            "moved": .bool(ok),
            "was_active_present": .bool(wasActivePresent),
            "queue_count": .int(queue.count),
            "reason": .label(ok ? "moved" : "move_put_failed"),
        ])
    }

    /// Delete this client's abandoned, non-completed items from the server's type-42
    /// background-processing queue. Completed optimize items are server-side artifacts that may
    /// contain the rendered file a relaunched app still needs to discover/download; deleting the
    /// queue item deletes that optimized version in Plex. Scoped hard: only items carrying our
    /// `[Labstream …]` title marker, not currently in-flight (`serverPrepAttempts`), and not in a
    /// completed state are removed — never another client's jobs or completed server renders.
    private func cleanStaleOptimizeJobs(backgroundProcessingKey: String, server: URL,
                                        token: String, identity: ClientIdentity) async {
        let session = cleanupSession(kind: .plex, server: server, token: token, userID: nil)
        let trimmed = backgroundProcessingKey.hasPrefix("/")
            ? String(backgroundProcessingKey.dropFirst()) : backgroundProcessingKey
        let listReq = PlexRequest(url: server.appendingPathComponent(trimmed), method: "GET",
                                  queryItems: [],
                                  headers: PlexHeaders.standard(identity: identity, token: token))
        guard let queue = try? await appModel.client.send(listReq, as: BackgroundProcessingItems.self)
        else {
            recordDownloadDiagnostic("downloads.optimize_queue_cleaned", fields: [
                "queue_items": .int(-1), "fetch": .string("failed"),
            ])
            return
        }
        guard !Task.isCancelled, let live = appModel.backendSession(for: .plex),
              DurableDownloadCleanupIntent.ServerIdentity(baseURL: session.baseURL,
                serverID: session.serverID, userID: nil)?.matches(live) == true else { return }
        let marker = "[Labstream "
        let persistedProtectedTitles = Set(records.compactMap { record -> String? in
            guard record.status != .complete else { return nil }
            return record.metadata?.optimizeQueueTitle
        })
        let protectedTitles = serverPrepAttempts.allProtectedQueueTitles.union(persistedProtectedTitles)
        // Server-truth policy: remove only our marked pending/failed clutter. NEVER delete a
        // completed optimized item here — Plex removes the rendered server-side version when the
        // type-42 item is deleted, and a completed item may be the exact Part a relaunched app
        // still needs to discover and download. Also protect persisted queue titles so relaunches
        // do not briefly expose still-valid server work before serverPrepAttempts is rebuilt.
        let stale = queue.staleItemIDs(marker: marker, protectedTitles: protectedTitles)
        // P2.4: discoveries become durable abandonment intents (the item was seen, so its create
        // is confirmed) and the cleanup runner removes them with the same ownership recheck and
        // completed-render protection as every other cleanup.
        let staleTitles = Set(queue.items.compactMap { item -> String? in
            guard let id = item.id, stale.contains(id) else { return nil }
            return item.title
        })
        let removed = await journalStaleOptimizeTitles(staleTitles, session: session)
        // Always record — including the zero-match case — so we can tell "server didn't keep our
        // marker" (marked_count 0 while pending_count high) from "matched but all protected".
        recordDownloadDiagnostic("downloads.optimize_queue_cleaned", fields: [
            "queue_items": .int(queue.items.count),
            "marked_count": .int(queue.markedCount(marker: marker)),
            "pending_count": .int(queue.pendingCount),
            "protected": .int(protectedTitles.count),
            "stale_found": .int(stale.count),
            "journaled": .int(removed),
        ])
    }

    func journalStaleOptimizeTitles(_ titles: Set<String>, session: BackendSession) async -> Int {
        let intents = titles.compactMap { title in
            Self.cleanupAbandonmentIntent(.plexOptimize(queueTitle: title),
                originAttempt: Self.staleSweepAttemptKey(queueTitle: title),
                session: session, plexCreate: .confirmed)
        }
        guard intents.count == titles.count,
              await journalCleanupAbandonments(intents, reason: "stale_optimize_job") else { return 0 }
        return intents.count
    }

    /// Exact-attempt confirmation that the optimize create PUT landed (P2.2 create evidence).
    func markPlexOptimizeCreateConfirmed(for attemptKey: DownloadAttemptKey, queueTitle: String) async {
        _ = await store.updateMetadataAsync(for: attemptKey) { metadata in
            guard metadata.optimizeQueueTitle == queueTitle else { return }
            metadata.plexOptimizeCreateConfirmed = true
        }
    }

    /// Stable synthetic attempt for a stale queue item no row owns. Derived from a digest of the
    /// title so repeated sweeps deduplicate in the journal without putting the title in an id.
    nonisolated static func staleSweepAttemptKey(queueTitle: String) -> DownloadAttemptKey {
        let digest = SHA256.hash(data: Data(queueTitle.utf8))
            .prefix(16).map { String(format: "%02x", $0) }.joined()
        return DownloadAttemptKey(
            ratingKey: "plex:stale-optimize-sweep",
            attemptID: DownloadAttemptID(rawValue: "stale-sweep-\(digest)")!)
    }

    /// If the server's background conversion queue is idle-paused, clear it so queued optimize
    /// jobs actually run. Conditional write: reads `BackgroundQueueIdlePaused` via `GET /:/prefs`
    /// first and only issues the `PUT /:/prefs?BackgroundQueueIdlePaused=0` when it is truthy —
    /// an unknown/absent setting or an already-unpaused queue is left untouched. Mirrors
    /// python-plexapi `PlexServer.conversions(pause=False)`. Emits `downloads.background_queue_unpaused`
    /// only when we actually attempted the toggle (so the human can see was_paused + whether the
    /// PUT succeeded). Best-effort: a failed read or PUT never fails the download.
    private func unpauseBackgroundQueueIfNeeded(server: URL, token: String,
                                                identity: ClientIdentity) async {
        guard let prefs = try? await appModel.client.send(
            BackgroundQueueRequest.prefsRequest(server: server, token: token, identity: identity),
            as: ServerPrefs.self),
              prefs.backgroundQueueIdlePaused == true else {
            return
        }
        let ok = (try? await appModel.client.send(
            BackgroundQueueRequest.setBackgroundQueueIdlePausedRequest(
                server: server, token: token, identity: identity, paused: false))) != nil
        recordDownloadDiagnostic("downloads.background_queue_unpaused", fields: [
            "was_paused": .bool(true),
            "ok": .bool(ok),
        ])
    }

    private struct LibrarySectionsResponse: Decodable {
        struct Container: Decodable {
            let directory: [Directory]
            enum CodingKeys: String, CodingKey { case directory = "Directory" }
        }
        struct Directory: Decodable {
            struct Location: Decodable { let id: Int; let path: String }
            let key: String
            let uuid: String?
            let location: [Location]
            enum CodingKeys: String, CodingKey {
                case key
                case uuid
                case location = "Location"
            }
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                key = try container.decode(String.self, forKey: .key)
                uuid = try container.decodeIfPresent(String.self, forKey: .uuid)
                location = try container.decodeIfPresent([Location].self, forKey: .location) ?? []
            }
        }
        let mediaContainer: Container
        enum CodingKeys: String, CodingKey { case mediaContainer = "MediaContainer" }
    }

    private struct OptimizerSource {
        let uri: String
        let locationID: Int
    }

    private func optimizerSource(for item: MediaItem, server: URL, token: String,
                                 identity: ClientIdentity) async -> OptimizerSource? {
        let sectionID = item.librarySectionID.map(String.init)
            ?? item.librarySectionKey?.split(separator: "/").last.map(String.init)
        guard let sectionID else { return nil }
        let request = PlexRequest(url: server.appendingPathComponent("library/sections"),
                                  method: "GET", queryItems: [],
                                  headers: PlexHeaders.standard(identity: identity, token: token))
        guard let response = try? await appModel.client.send(request, as: LibrarySectionsResponse.self),
              let section = response.mediaContainer.directory.first(where: { $0.key == sectionID }),
              let uuid = section.uuid,
              let metadataKey = item.key ?? Optional("/library/metadata/\(item.ratingKey)")
        else { return nil }

        let sourceFiles = (item.media ?? []).flatMap { $0.part.compactMap(\.file) }
        let libraryLocations = section.location.map { (id: $0.id, path: $0.path) }
        // PlexAPI's `locationID = -1` means "beside the original file". If the library has
        // an extra location (for example a writable optimized-version mount), prefer that so
        // read-only media libraries do not force optimizer failures.
        let alternateLocationID = DownloadOptimizeSourcePolicy.alternateOptimizerLocationID(
            sourceFiles: sourceFiles,
            libraryLocations: libraryLocations)

        return OptimizerSource(uri: "library://\(uuid)/item/\(metadataKey.urlQueryEscapedForPlexPath)",
                               locationID: alternateLocationID ?? -1)
    }
}
