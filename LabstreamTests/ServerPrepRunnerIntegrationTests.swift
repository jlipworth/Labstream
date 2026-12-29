#if !os(tvOS)
import Foundation
import PMSKit
import Testing
@testable import Labstream

@Suite(.downloadTestFiles, .serialized)
@MainActor
struct ServerPrepRunnerIntegrationTests {
    // Pins 18, 20: use the real Plex executor, including a duplicate's second metadata read.
    @Test(arguments: [false, true])
    func plexAdoptsWithoutCreatingAnotherRender(duplicate: Bool) async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue { $0.plexOutput = !duplicate; $0.createStatus = 400 }
        let key = try await fixture.seed(.plex)
        fixture.startPlex(key)
        try #require(await fixture.wait { fixture.store.metadata(for: key.ratingKey)?.serverPreparedVersion == true })
        #expect(fixture.wire.value.creates == (duplicate ? 1 : 0))
        #expect(fixture.store.metadata(for: key.ratingKey)?.sourcePartID == 2)
        #expect(fixture.store.metadata(for: key.ratingKey)?.sourcePartSize == 64)
        if duplicate { #expect(fixture.wire.value.dispatchWasDurable) }
    }

    // Pin 19 and amendment 11: unavailable must not become absence, even past the grace.
    @Test(arguments: [false, true])
    func plexUnavailableQueueKeepsInspecting(expired: Bool) async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue { $0.queueStatus = 503 }
        let key = try await fixture.seed(.plex, active: false, dispatchedAt: expired ? Date().timeIntervalSince1970 - 181 : nil)
        fixture.manager.resumePendingServerPrepDownloads()
        try #require(await fixture.wait { fixture.wire.value.queueReads >= 3 })
        #expect(fixture.wire.value.creates == 0)
        #expect(fixture.store.record(for: key)?.status == .queued)
    }

    @Test(arguments: [false, true])
    func plexUnavailableMetadataCannotCreateOrFailGrace(expired: Bool) async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue { $0.metadataStatus = 503 }
        let key = try await fixture.seed(.plex, active: false,
                                   dispatchedAt: expired ? Date().timeIntervalSince1970 - 181 : nil)
        fixture.manager.resumePendingServerPrepDownloads()
        try #require(await fixture.wait { fixture.wire.value.queueReads >= 3 })
        #expect(fixture.wire.value.creates == 0)
        #expect(fixture.store.record(for: key)?.status == .queued)
    }

    @Test func plexRelaunchInsideCreateGraceDoesNotPostOrResetClock() async throws {
        let fixture = try await PrepRunnerFixture()
        let dispatched = Date().timeIntervalSince1970 - 60
        let key = try await fixture.seed(.plex, active: false, dispatchedAt: dispatched)
        fixture.manager.resumePendingServerPrepDownloads()
        try #require(await fixture.wait { fixture.wire.value.queueReads >= 3 })
        #expect(fixture.wire.value.creates == 0)
        #expect(fixture.store.metadata(for: key.ratingKey)?.plexOptimizeCreateDispatchedAtEpochSeconds == dispatched)
        let poller = try #require(fixture.manager.serverPrepPollerTaskForTesting(for: key))
        poller.cancel()
        await poller.value
        let reopened = DownloadTestFiles.store(baseDirectory: fixture.directory)
        #expect(reopened.metadata(for: key.ratingKey)?.plexOptimizeCreateDispatchedAtEpochSeconds == dispatched)
    }

    @Test func plexProvenMissingCreateFailsAfterGrace() async throws {
        let fixture = try await PrepRunnerFixture()
        let key = try await fixture.seed(.plex, active: false, dispatchedAt: Date().timeIntervalSince1970 - 181)
        fixture.manager.resumePendingServerPrepDownloads()
        try #require(await fixture.wait { fixture.store.record(for: key)?.status == .failed })
        #expect(fixture.wire.value.creates == 0)
        #expect(fixture.store.lifecycleState(for: key)?.history.lastFailure == .server)
    }

    @Test func plexCreateFailureIsImmediateAndDispatchPrecedesRequest() async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue { $0.createStatus = 500 }
        let key = try await fixture.seed(.plex)
        fixture.startPlex(key)
        try #require(await fixture.wait { fixture.store.record(for: key)?.status == .failed })
        #expect(fixture.wire.value.creates == 1)
        #expect(fixture.wire.value.dispatchWasDurable)
        #expect(fixture.store.lifecycleState(for: key)?.history.lastFailure == .server)
    }

    // Pin 21: refresh the lane while a real poller is attached, then expose its rendered Part.
    @Test func plexHandoffUsesObservedLiveLane() async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue { $0.queuePresent = true }
        let key = try await fixture.seed(.plex)
        fixture.startPlex(key)
        try #require(await fixture.wait { fixture.wire.value.queueReads >= 1 })
        fixture.model.serverToken = "renewed-fixture"
        fixture.wire.withValue { $0.plexOutput = true }
        try #require(await fixture.wait { !fixture.transfers.value.isEmpty })
        let request = try #require(fixture.transfers.value.first)
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
        #expect(query?.first { $0.name == "X-Plex-Token" }?.value == "renewed-fixture")
        #expect(request.url?.path == "/library/parts/2/file.mp4")
    }

    // Pin 22: render stays pending; start must return while its registered task is still alive.
    @Test(arguments: [DownloadBackendKind.plex, .emby])
    func freshStartReturnsBeforeRendering(backend: DownloadBackendKind) async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue { $0.queuePresent = true }
        let key = try await fixture.seed(backend)
        let returned = TestLockedBox(false)
        let start = Task {
            if backend == .plex {
                await fixture.manager.triggerOptimizeAndDownload(item: fixture.item, targetName: fixture.target,
                    metadata: fixture.store.metadata(for: key.ratingKey)!, session: fixture.plexLane, attemptKey: key)
            } else {
                await fixture.manager.triggerConvertAndDownload(item: fixture.item, targetName: fixture.target,
                    metadata: fixture.store.metadata(for: key.ratingKey)!, session: fixture.embyLane, attemptKey: key)
            }
            returned.withValue { $0 = true }
            fixture.events.signal()
        }
        defer { start.cancel() }
        #expect(await fixture.wait { returned.value })
        #expect(fixture.manager.activeJobs.contains(key.ratingKey))
    }

    // Field report (1.8.0 build 1667): an admitted Plex prep row with no poller sat in limbo
    // because the scanner silently skipped it whenever the prep lane had no room. Even with
    // zero room, the scanner now reattaches it (grandfathered over the cap).
    @Test func orphanedPlexPrepRowReattachesEvenWithNoLaneRoom() async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.manager.admission.serverPreparationsPerServerOverride = 0
        defer { fixture.manager.admission.serverPreparationsPerServerOverride = nil }
        let key = try await fixture.seed(.plex, active: false,
                                         dispatchedAt: Date().timeIntervalSince1970 - 60)
        #expect(!fixture.manager.admissionHasRoom(for: key.ratingKey, lane: .serverPreparation))
        fixture.manager.resumePendingServerPrepDownloads()
        #expect(fixture.manager.serverPrepPollerTaskForTesting(for: key) != nil)
        try #require(await fixture.wait { fixture.wire.value.queueReads >= 1 })
        #expect(fixture.wire.value.creates == 0)
    }

    @Test func orphanedEmbyPrepRowReattachesEvenWithNoLaneRoom() async throws {
        let fixture = try await PrepRunnerFixture()
        let manager = fixture.manager
        manager.admission.serverPreparationsPerServerOverride = 0
        let key = try await fixture.seed(.emby, active: false, jobID: 7)
        #expect(!manager.admissionHasRoom(for: key.ratingKey, lane: .serverPreparation))
        await manager.resumePendingEmbyConvertDownloadsAsync()
        try #require(await fixture.wait { fixture.wire.value.jobReads >= 1 })
        #expect(manager.serverPrepPollerTaskForTesting(for: key) != nil)
        #expect(fixture.store.metadata(for: key.ratingKey)?.embyConvertJobID == 7)
    }

    // Field report: Emby Convert jobs on one server filled the shared prep lane, so a Plex row on
    // another server waited for a slot it never needed. Prep slots are per server now.
    @Test func anotherServersFullPrepLaneDoesNotBlockPlex() async throws {
        let fixture = try await PrepRunnerFixture()
        let manager = fixture.manager
        let cap = try #require(manager.admission.limits.maximumByLane[.serverPreparation])
        for index in 0..<cap {
            _ = manager.admission.beginSupervision("emby:fill-\(index)", lane: .serverPreparation,
                                                   origin: .user)
        }
        #expect(!manager.admissionHasRoom(for: "emby:another", lane: .serverPreparation))
        #expect(manager.admissionHasRoom(for: "plex-new", lane: .serverPreparation))
        let key = try await fixture.seed(.plex, active: false,
                                         dispatchedAt: Date().timeIntervalSince1970 - 60)
        #expect(manager.admissionHasRoom(for: key.ratingKey, lane: .serverPreparation))
        manager.resumePendingServerPrepDownloads()
        #expect(manager.serverPrepPollerTaskForTesting(for: key) != nil)
        for index in 0..<cap { manager.admission.invalidate("emby:fill-\(index)") }
    }

    /// S2. Run the real resumed poll before any create, and with a recent dispatch
    /// whose visibility grace has not expired. Neither fixture has a render.
    @Test(arguments: [false, true])
    func plexExpiredPollChecksThePersistedStart(dispatched: Bool) async throws {
        let fixture = try await PrepRunnerFixture()
        let now = Date().timeIntervalSince1970
        let key = try await fixture.seed(.plex, active: false, dispatchedAt: dispatched ? now - 5 : nil,
                                         startedAt: now - 48 * 3_600)
        fixture.manager.resumePendingServerPrepDownloads()
        try #require(await fixture.wait {
            fixture.store.record(for: key)?.status == .failed || fixture.wire.value.creates > 0
        })
        let timedOut = fixture.manager.lastError[key.ratingKey] == .optimizeTimedOut
        withKnownIssue("#500: the render clock expires before a create was dispatched") {
            #expect(timedOut == dispatched)
        } when: { !dispatched }
        if timedOut {
            #expect(fixture.wire.value.creates == 0)
            #expect(fixture.store.lifecycleState(for: key)?.history.lastFailure == .server)
            #expect(fixture.transfers.value.isEmpty)
        }
    }

    @Test func plexRenderedPartRefusedForStorageKeepsItsReason() async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue { $0.plexOutput = true }
        fixture.manager.storageLimitBytesOverrideForTesting = 1
        let key = try await fixture.seed(.plex, active: false)
        fixture.manager.resumePendingServerPrepDownloads()
        try #require(await fixture.wait { fixture.store.record(for: key)?.status == .failed })
        await fixture.manager.drainManagerOperationsForTesting()
        #expect(fixture.store.lifecycleState(for: key)?.history.lastFailure == .storage)
        #expect(fixture.transfers.value.isEmpty)
    }

    // #414: a finished render past the 24-hour render deadline (it waited for a transfer slot,
    // then the app relaunched) is adopted, not failed as timed out.
    @Test func plexRelaunchAdoptsAFinishedRenderPastTheDeadline() async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue { $0.plexOutput = true }
        let key = try await fixture.seed(.plex, active: false,
                                         startedAt: Date().timeIntervalSince1970 - 48 * 3_600)
        fixture.manager.resumePendingServerPrepDownloads()
        try #require(await fixture.wait { !fixture.transfers.value.isEmpty })
        #expect(fixture.store.record(for: key)?.status != .failed)
        #expect(fixture.store.metadata(for: key.ratingKey)?.serverPreparedVersion == true)
    }

    // #414: a finished render releases its prep slot as soon as it joins the static queue.
    // Its transfer waits for room, and deleting the row during the wait starts nothing.
    @Test(arguments: [DownloadBackendKind.plex, .emby], [false, true])
    func finishedRenderWaitsForATransferSlot(backend: DownloadBackendKind, deleteWhileWaiting: Bool) async throws {
        let fixture = try await PrepRunnerFixture()
        let staticCap = try #require(fixture.manager.admission.limits.maximumByLane[.staticFile])
        let generations = (0..<staticCap).map {
            ("static-\($0)", fixture.manager.admission.beginSupervision("static-\($0)", lane: .staticFile, origin: .user))
        }
        fixture.wire.withValue { $0.plexOutput = true; $0.completeConversion = true }
        let key = try await fixture.seed(backend)
        backend == .plex ? fixture.startPlex(key) : fixture.startEmby(key)
        try #require(await fixture.wait { fixture.manager.staticHandoffWaiters[key.ratingKey] != nil })
        #expect(fixture.manager.optimizeState[key.ratingKey] == DownloadRowStatusCaptionPolicy.serverPrepReadyState)
        let occupants = fixture.manager.admissionOccupants(fixture.store.records)
        #expect(!occupants.contains { $0.id == key.ratingKey })
        #expect(fixture.transfers.value.isEmpty)
        if deleteWhileWaiting {
            let poller = try #require(fixture.manager.serverPrepPollerTaskForTesting(for: key))
            fixture.manager.delete(ratingKey: key.ratingKey)
            try #require(await fixture.wait { fixture.store.record(for: key) == nil })
            for (id, generation) in generations { _ = fixture.manager.admission.endSupervision(id, generation: generation) }
            await poller.value // Join the cancelled producer before asserting no late transfer.
            #expect(fixture.manager.staticHandoffWaiters.isEmpty)
            #expect(fixture.transfers.value.isEmpty)
        } else {
            _ = fixture.manager.admission.endSupervision(generations[0].0, generation: generations[0].1)
            try #require(await fixture.wait { !fixture.transfers.value.isEmpty })
            #expect(fixture.manager.staticHandoffWaiters.isEmpty)
            try #require(await eventually(timeout: .seconds(5), interval: .milliseconds(10)) {
                fixture.manager.staticHandoffReservations.isEmpty
            })
            #expect(fixture.store.metadata(for: key.ratingKey)?.resolvedResumeMode(ratingKey: key.ratingKey) == .staticByteRange)
        }
        #expect(fixture.manager.optimizeState[key.ratingKey] != DownloadRowStatusCaptionPolicy.serverPrepReadyState)
    }

    enum Handoff: CaseIterable { case freshReuse, refreshedReuse, resumeReuse, completed }

    // Pin 23: each branch reaches an actual static background request from its registered task.
    @Test(arguments: Handoff.allCases)
    func embyHandoffsDoNotCancelThemselves(branch: Handoff) async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue {
            $0.embyReuseAfterRead = branch == .freshReuse || branch == .resumeReuse ? 1
                : (branch == .refreshedReuse ? 2 : Int.max)
            $0.completeConversion = branch == .completed
        }
        if branch == .freshReuse || branch == .refreshedReuse {
            // A start-time reuse has no persisted job to recover. DownloadsAdmission
            // permits that handoff even while all static slots are reserved.
            let admission = fixture.manager.admission
            let full = try #require(admission.limits.maximumByLane[.staticFile])
            for index in 0..<full {
                _ = admission.beginSupervision("other-\(index)", lane: .staticFile, origin: .user)
            }
            try #require(!fixture.manager.admissionHasRoom(for: "other", lane: .staticFile))
        }
        let key = try await fixture.seed(.emby, active: branch != .resumeReuse, jobID: branch == .resumeReuse ? 7 : nil)
        if branch == .resumeReuse {
            fixture.manager.resumePendingServerPrepDownloads()
        } else {
            fixture.startEmby(key)
        }
        try #require(await fixture.wait { !fixture.transfers.value.isEmpty })
        #expect(fixture.store.metadata(for: key.ratingKey)?.mediaSourceID == "converted")
        #expect(fixture.store.metadata(for: key.ratingKey)?.resolvedResumeMode(ratingKey: key.ratingKey) == .staticByteRange)
        #expect(fixture.wire.value.negotiations == 1)
        // #688: a download started before the sheet finds a copy still reuses it.
        #expect(fixture.wire.value.embyCreates == (branch == .completed ? 1 : 0))
    }

    @Test func embyStorageRefusalPersistsItsReason() async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.manager.storageLimitBytesOverrideForTesting = 1
        let key = try await fixture.seed(.emby)
        let poller = try #require(fixture.manager.beginEmbyConvertPoller(for: key))
        try #require(fixture.manager.embyConvertAttemptIsCurrent(ratingKey: key.ratingKey,
            attemptID: poller, targetName: fixture.target))
        await fixture.manager.handoffEmbyConvertedSource(item: fixture.item, sourceID: "converted",
            targetName: fixture.target, audioStreamIndex: nil, attemptKey: key,
            pollerID: poller, waitsForTransferSlot: false)
        guard case .storageLimitExceeded = fixture.manager.lastError[key.ratingKey] else {
            Issue.record("Handoff should reach the storage refusal"); return
        }
        let reopened = DownloadTestFiles.store(baseDirectory: fixture.directory)
        #expect(reopened.lifecycleState(for: key)?.history.lastFailure == .storage)
        #expect(fixture.store.lifecycleState(for: key)?.history.lastFailure == .storage)
        #expect(fixture.transfers.value.isEmpty)
    }

    @Test func reusedEmbyConversionReportsStorageFailure() async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue { $0.embyReuseAfterRead = 1 }
        fixture.manager.storageLimitBytesOverrideForTesting = 1
        let key = try await fixture.seed(.emby)
        fixture.startEmby(key)
        try #require(await fixture.wait { fixture.store.record(for: key)?.status == .failed })
        #expect(fixture.store.lifecycleState(for: key)?.history.lastFailure == .storage)
        #expect(fixture.transfers.value.isEmpty)
    }

    // Pins 24/25: cancellation fences the static handoff; global queue pause parks Convert too.
    @Test(arguments: [false, true])
    func embyDeleteAndPauseAllDuringFreshPolling(pauseAll: Bool) async throws {
        let fixture = try await PrepRunnerFixture()
        let key = try await fixture.seed(.emby)
        fixture.startEmby(key)
        try #require(await fixture.wait { fixture.wire.value.jobReads >= 1 })
        if pauseAll {
            fixture.manager.pauseQueue()
            #expect(fixture.manager.preferencesDefaults.bool(forKey: "downloads.queuePaused"))
            #expect(fixture.manager.isQueuePaused)
            #expect(fixture.store.record(for: key.ratingKey)?.status == .paused)
            #expect(fixture.manager.serverPrepPollerTaskForTesting(for: key) == nil)
            #expect(fixture.transfers.value.isEmpty)
        } else {
            let poller = try #require(fixture.manager.serverPrepPollerTaskForTesting(for: key))
            fixture.manager.delete(ratingKey: key.ratingKey)
            #expect(poller.isCancelled)
            try #require(await fixture.wait { fixture.store.record(for: key) == nil })
            let reads = fixture.wire.value.jobReads
            fixture.wire.withValue { $0.completeConversion = true }
            await poller.value // Join the cancelled producer before asserting no late request.
            #expect(fixture.wire.value.jobReads == reads)
            #expect(fixture.wire.value.negotiations == 0)
        }
        #expect(fixture.transfers.value.isEmpty)
    }

    // MARK: - #737: Emby fails one request because the app dropped another

    @Test func embyDownloadAsksOnceMoreAfterAServerError() async throws {
        let fixture = try await PrepRunnerFixture()
        let server = PlaybackInfoServer([.status(500), .session("second")])
        fixture.manager.embyConvertSession = server.session
        await fixture.downloadEmby()
        try #require(await fixture.wait { !fixture.transfers.value.isEmpty })
        #expect(server.playbackInfoCount == 2)
        #expect(fixture.store.record(for: "emby:item")?.status != .failed)
        #expect(try fixture.intents().isEmpty, "the failed answer opened nothing, so nothing is stopped")
    }

    /// A pause that lands during the second request still cleans up the session its answer carries.
    @Test func embyDownloadPausedDuringTheSecondRequestReleasesItsSession() async throws {
        let fixture = try await PrepRunnerFixture()
        let server = PlaybackInfoServer([.status(500), .hold])
        fixture.manager.embyConvertSession = server.session
        let download = Task { await fixture.downloadEmby() }
        try #require(await eventually { server.playbackInfoCount == 2 })
        let row = try #require(fixture.store.record(for: "emby:item"))
        #expect(fixture.manager.pause(.init(ratingKey: row.ratingKey, attemptID: row.attemptID)))
        server.answerHeld(session: "late")
        await download.value
        #expect(try fixture.intents().map(\.operation) == [.activeEncoding(playSessionID: "late")])
        #expect(fixture.transfers.value.isEmpty)
        #expect(server.playbackInfoCount == 2)
    }

    @Test func embyDownloadFailsAfterASecondServerError() async throws {
        let fixture = try await PrepRunnerFixture()
        let server = PlaybackInfoServer([.status(500), .status(500), .session("third")])
        fixture.manager.embyConvertSession = server.session
        await fixture.downloadEmby()
        #expect(server.playbackInfoCount == 2)
        #expect(fixture.store.record(for: "emby:item")?.status == .failed)
        #expect(fixture.manager.lastError["emby:item"] == .transferFailed("PlaybackInfo HTTP 500"))
        #expect(fixture.transfers.value.isEmpty)
    }

    @Test(arguments: [400, 401, 403, 404, 501, 502, 503, 504])
    func embyDownloadSendsOtherFailuresOnce(status: Int) async throws {
        let fixture = try await PrepRunnerFixture()
        let server = PlaybackInfoServer([.status(status), .session("second")])
        fixture.manager.embyConvertSession = server.session
        await fixture.downloadEmby()
        #expect(server.playbackInfoCount == 1)
        #expect(fixture.store.record(for: "emby:item")?.status == .failed)
    }

    enum LostRow: CaseIterable { case paused, deleted, signedInAgain }

    /// The row changes hands while the first answer is pending, so its 500 is not asked again.
    @Test(arguments: LostRow.allCases)
    func embyDownloadThatLostItsRowIsNotAskedAgain(change: LostRow) async throws {
        let fixture = try await PrepRunnerFixture()
        let server = PlaybackInfoServer([.hold, .session("second")])
        fixture.manager.embyConvertSession = server.session
        let download = Task { await fixture.downloadEmby() }
        try #require(await eventually { server.playbackInfoCount == 1 })
        let row = try #require(fixture.store.record(for: "emby:item"))
        let identity = OfflineDownloadRowActionIdentity(ratingKey: row.ratingKey, attemptID: row.attemptID)
        switch change {
        case .paused: #expect(fixture.manager.pause(identity))
        case .deleted: #expect(fixture.manager.delete(identity))
        case .signedInAgain: fixture.model.embyAccessToken = "second-fixture"
        }
        server.answerHeld(status: 500)
        await download.value
        #expect(server.playbackInfoCount == 1)
        #expect(fixture.transfers.value.isEmpty)
        #expect(fixture.store.record(for: "emby:item")?.status != .failed)
    }

    /// Only the replacement's own request follows. The older download's 500 changes nothing.
    @Test func embyDownloadThatWasReplacedIsNotAskedAgain() async throws {
        let fixture = try await PrepRunnerFixture()
        let server = PlaybackInfoServer([.hold, .session("replacement"), .session("unwanted")])
        fixture.manager.embyConvertSession = server.session
        let older = Task { await fixture.downloadEmby() }
        try #require(await eventually { server.playbackInfoCount == 1 })
        await fixture.downloadEmby(replacing: true)
        try #require(await fixture.wait { fixture.transfers.value.count == 1 })
        let owner = fixture.store.record(for: "emby:item")?.attemptID
        server.answerHeld(status: 500)
        await older.value
        #expect(server.playbackInfoCount == 2)
        #expect(fixture.store.record(for: "emby:item")?.attemptID == owner)
        #expect(fixture.store.record(for: "emby:item")?.status != .failed)
        #expect(fixture.transfers.value.count == 1)
    }

    /// A Retry goes through admission, which queues a failed start again by itself. This holds
    /// with or without the second request (#737).
    @Test func embyRetryIsQueuedAgainAfterServerErrors() async throws {
        let fixture = try await PrepRunnerFixture()
        let server = PlaybackInfoServer([.status(404), .status(500), .status(500), .session("later")])
        fixture.manager.embyConvertSession = server.session
        await fixture.downloadEmby()
        let row = try #require(fixture.store.record(for: "emby:item"))
        try #require(row.status == .failed)
        #expect(fixture.manager.retry(.init(ratingKey: row.ratingKey, attemptID: row.attemptID)))
        try #require(await fixture.wait { !fixture.transfers.value.isEmpty })
        #expect(server.playbackInfoCount == 4)
    }

    /// A finished conversion starts its download outside admission, so nothing queues it again.
    @Test(arguments: [1, 2])
    func embyFinishedConversionSurvivesOneServerError(failures: Int) async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue { $0.completeConversion = true; $0.embyNegotiationFailures = failures }
        let key = try await fixture.seed(.emby)
        fixture.startEmby(key)
        if failures == 1 {
            try #require(await fixture.wait {
                !fixture.transfers.value.isEmpty || fixture.store.record(for: key.ratingKey)?.status == .failed
            })
            #expect(fixture.transfers.value.count == 1)
        } else {
            try #require(await fixture.wait { fixture.store.record(for: key.ratingKey)?.status == .failed })
            await fixture.manager.drainManagerOperationsForTesting()
            #expect(fixture.manager.admission.requestStates[key.ratingKey] == nil, "nothing queues it again")
            #expect(fixture.store.record(for: key.ratingKey)?.admissionIntent == nil)
            #expect(fixture.transfers.value.isEmpty)
        }
        #expect(fixture.wire.value.negotiations == 2)
        #expect(fixture.wire.value.embyCreates == 1)
    }

    enum ConvertRead: CaseIterable { case sources, jobList }

    @Test(arguments: ConvertRead.allCases, [1, 2])
    func embyConvertReadsAreAskedAtMostTwice(read: ConvertRead, failures: Int) async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue {
            if read == .sources { $0.embyReadFailures = failures } else { $0.embyListFailures = failures }
        }
        let key = try await fixture.seed(.emby)
        fixture.startEmby(key)
        if failures == 1 {
            try #require(await fixture.wait { fixture.wire.value.jobReads >= 1 })
            #expect(fixture.wire.value.embyCreates == 1)
        } else {
            try #require(await fixture.wait { fixture.store.record(for: key)?.status == .failed })
            #expect(fixture.wire.value.embyCreates == 0)
            #expect((read == .sources ? fixture.wire.value.embyReads : fixture.wire.value.embyLists) == 2)
        }
    }

    /// Pausing cancels the read. Signing in again leaves it running, so its 500 arrives.
    @Test(arguments: [LostRow.paused, .signedInAgain])
    func embyConvertThatLostItsRowIsNotAskedAgain(change: LostRow) async throws {
        let fixture = try await PrepRunnerFixture()
        let server = PlaybackInfoServer([.hold, .session("second")])
        fixture.manager.embyConvertSession = server.session
        let key = try await fixture.seed(.emby)
        fixture.startEmby(key)
        try #require(await eventually { server.playbackInfoCount == 1 })
        let poller = try #require(fixture.manager.serverPrepPollerTaskForTesting(for: key))
        if change == .paused {
            #expect(fixture.manager.pause(.init(ratingKey: key.ratingKey, attemptID: key.attemptID)))
        } else {
            fixture.model.embyAccessToken = "second-fixture"
        }
        server.answerHeld(status: 500)
        await poller.value
        #expect(server.playbackInfoCount == 1)
        #expect(server.otherCount == 0)
    }

    /// Emby can answer 500 and still have created the job, so asking again could start a second one.
    @Test func embyConvertCreateIsNeverRepeated() async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue { $0.embyCreateStatus = 500 }
        let key = try await fixture.seed(.emby)
        fixture.startEmby(key)
        try #require(await fixture.wait { fixture.store.record(for: key)?.status == .failed })
        #expect(fixture.wire.value.embyCreates == 1)
        #expect(fixture.store.metadata(for: key.ratingKey)?.hasEmbyConvertRecoveryIdentity == true)
    }

    /// Retry after a create of unknown outcome reads the job list to find its job.
    @Test func embyConvertRecoveryListIsAskedOnceMore() async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue { $0.embyListFailures = 1 }
        let key = try await fixture.seed(.emby, active: false)
        let result = await fixture.store.updateMetadataAsync(for: key) {
            $0.embyConvertJobBaselineIDs = []
            $0.embyConvertRecoveryFingerprint = .init(itemId: "item", quality: "custom", profile: "tv",
                                                      bitrate: 8_000_000, userId: "fixture-user")
            $0.embyConvertRecoveryStartedAtEpochSeconds = Date().timeIntervalSince1970
            $0.embyConvertRecoveryPhase = .dispatchAmbiguous
        }
        guard case .applied = result else { Issue.record("Could not seed the recovery identity"); return }
        await fixture.manager.resumePendingEmbyConvertDownloadsAsync()
        try #require(await fixture.wait { fixture.store.record(for: key)?.status == .failed })
        #expect(fixture.wire.value.embyLists == 2)
        #expect(fixture.wire.value.embyCreates == 0)
    }

    @Test func jellyfinDownloadIsAskedOnce() async throws {
        let server = PlaybackInfoServer([.status(500), .session("second")])
        let fixture = try await PrepRunnerFixture(mediaBrowserSession: server.session)
        fixture.model.jellyfinServerBaseURL = fixture.embyLane.baseURL
        fixture.model.jellyfinAccessToken = "fixture"
        fixture.model.jellyfinUserID = "fixture-user"
        await fixture.manager.downloadJellyfin(fixture.item, choice: .optimize(targetName: fixture.target))
        #expect(server.playbackInfoCount == 1)
        #expect(fixture.store.record(for: "jellyfin:item")?.status == .failed)
    }

    // MARK: - #478: a failed Plex row's own job

    enum KeptJob: CaseIterable { case rendering, unreadableQueue, createJustSent }

    /// The credential died, or the create's answer was lost, while the server went on rendering.
    @Test(arguments: KeptJob.allCases)
    func plexRetryContinuesTheJobItAlreadyNames(job: KeptJob) async throws {
        let fixture = try await PrepRunnerFixture()
        let now = Date().timeIntervalSince1970
        fixture.wire.withValue {
            $0.queuePresent = job == .rendering
            $0.queueID = 7
            $0.queueStatus = job == .unreadableQueue ? 503 : 200
        }
        let key = try await fixture.seedFailedPlex(
            .auth, dispatchedAt: job == .createJustSent ? now - 30 : now - 600, startedAt: now - 48 * 3_600)
        fixture.manager.retry(ratingKey: key.ratingKey)
        // The Retry reads the queue once. More reads come from the reattached poller, which the
        // two-day-old start would have failed at once.
        try #require(await fixture.wait { fixture.wire.value.queueReads >= 3 })
        #expect(fixture.store.record(for: key)?.status == .queued)
        #expect(fixture.store.metadata(for: key.ratingKey)?.optimizeQueueTitle == "fixture-queue")
        #expect((fixture.store.metadata(for: key.ratingKey)?.plexOptimizeStartedAtEpochSeconds ?? 0) >= now)
        #expect(fixture.wire.value.creates == 0)
        #expect(fixture.wire.value.deletes.isEmpty)
        #expect(try fixture.intents().isEmpty)
    }

    /// The server stays down for longer than the poller's three playlist tries, then comes back.
    @Test func plexRetryFindsItsJobAfterALongOutage() async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue { $0.playlistStatus = 503; $0.queuePresent = true; $0.queueID = 7; $0.queueState = "complete"; $0.queueFailed = true }
        let key = try await fixture.seedFailedPlex(.network, dispatchedAt: Date().timeIntervalSince1970 - 600)
        fixture.manager.retry(ratingKey: key.ratingKey)
        try #require(await fixture.wait { fixture.wire.value.playlistReads >= 6 })
        #expect(fixture.store.record(for: key)?.status == .queued)
        fixture.wire.withValue { $0.playlistStatus = 200 }
        try #require(await fixture.wait { fixture.wire.value.queueReads >= 1 })
        #expect(fixture.wire.value.creates == 0)
    }

    /// `.server` also covers a lost create answer, so it does not prove a finished job's part missing.
    @Test(arguments: [false, true])
    func plexRetryReplacesAFinishedJobOnlyWhenItsPartIsMissing(provenMissing: Bool) async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue { $0.queuePresent = true; $0.queueID = 7; $0.queueState = "complete" }
        let key = try await fixture.seedFailedPlex(.server, dispatchedAt: Date().timeIntervalSince1970 - 600)
        if provenMissing { fixture.manager.plexPrepOutputMissing.insert(key) }
        fixture.manager.retry(ratingKey: key.ratingKey)
        if provenMissing {
            try #require(await fixture.wait { fixture.wire.value.creates == 1 })
            #expect(fixture.store.record(for: key) == nil)
        } else {
            try #require(await fixture.wait { fixture.wire.value.queueReads >= 3 })
            #expect(fixture.store.record(for: key)?.status == .queued)
            #expect(fixture.wire.value.creates == 0)
        }
        #expect(fixture.wire.value.deletes.isEmpty, "a finished render stays on the server")
        #expect(try fixture.intents().isEmpty)
    }

    @Test func plexRetryDownloadsTheRenderItsJobFinishedMeanwhile() async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue {
            $0.queuePresent = true; $0.queueID = 7; $0.queueState = "complete"
            $0.plexOutput = true; $0.outputFile = "/fixture/Plex Versions/Custom 7/output.mp4"
        }
        let key = try await fixture.seedFailedPlex(.auth, dispatchedAt: Date().timeIntervalSince1970 - 600)
        fixture.manager.retry(ratingKey: key.ratingKey)
        try #require(await fixture.wait { !fixture.transfers.value.isEmpty })
        #expect(fixture.store.record(for: key) != nil, "the same attempt")
        #expect(fixture.wire.value.creates == 0)
        #expect(try fixture.intents().isEmpty)
    }

    /// A job the server gave up on, and a create that never appeared, are replaced. Their cancel is
    /// on disk, so a restart at any point keeps it.
    @Test(arguments: [false, true])
    func plexRetryRecordsTheCancelOfAJobItReplaces(serverFailedIt: Bool) async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue { $0.queuePresent = serverFailedIt; $0.queueID = 7; $0.queueState = "complete"; $0.queueFailed = serverFailedIt }
        let key = try await fixture.seedFailedPlex(.server, dispatchedAt: Date().timeIntervalSince1970 - 600)
        fixture.manager.retry(ratingKey: key.ratingKey)
        try #require(await fixture.wait { fixture.wire.value.creates == 1 })
        let replacement = try #require(fixture.store.record(for: key.ratingKey))
        #expect(replacement.attemptID != key.attemptID)
        #expect(replacement.metadata?.optimizeQueueTitle != "fixture-queue")
        #expect(replacement.metadata?.optimizeTargetName == fixture.target)
        let intent = try #require(try fixture.intents().first)
        #expect(try fixture.intents().count == 1)
        #expect(intent.operation == .plexOptimize(queueTitle: "fixture-queue"))
        #expect(intent.provenance == .abandonment(originAttempt: key))
        #expect(intent.plexCreate == (serverFailedIt ? .confirmed : .unresolved))
        guard serverFailedIt else { return }
        // Plex lists a failed job as complete, so the cleanup leaves the dead entry alone.
        #expect(await fixture.manager.executeCleanupIntent(intent) == .retired)
        #expect(fixture.wire.value.deletes.isEmpty)
    }

    /// Plex can refuse a job right after accepting its create. The row fails at once instead of
    /// showing "Preparing" for a day, and Retry then clears the refused entry.
    @Test func plexRefusedJobFailsAtOnceAndRetryCancelsIt() async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue { $0.queuePresent = true; $0.queueID = 7; $0.queueState = "failed"; $0.queueFailureCode = "invalidPath" }
        let key = try await fixture.seed(.plex, active: false, dispatchedAt: Date().timeIntervalSince1970 - 5)
        fixture.manager.resumePendingServerPrepDownloads()
        // The row reads failed before its poller has let go of the slot; join it before Retry.
        let poller = try #require(fixture.manager.serverPrepPollerTaskForTesting(for: key))
        try #require(await fixture.wait { fixture.store.record(for: key)?.status == .failed })
        await poller.value
        #expect(fixture.manager.lastError[key.ratingKey]
            == .optimizeFailed("Plex could not use the conversion request."))
        let runner = try #require(fixture.cleanupRunner)
        fixture.manager.cleanupRunner = runner
        fixture.manager.retry(ratingKey: key.ratingKey)
        try #require(await fixture.wait { !fixture.wire.value.deletes.isEmpty })
        await runner.waitUntilIdle()
        #expect(fixture.wire.value.deletes == ["7"])
        #expect(try fixture.intents().isEmpty)
        #expect(fixture.store.record(for: key) == nil, "a new attempt took over")
    }

    /// The real runner: a create that shows up only after Retry replaced it is still cancelled.
    @Test func plexRetryCancelsAReplacedJobThatAppearsLate() async throws {
        let fixture = try await PrepRunnerFixture()
        let key = try await fixture.seedFailedPlex(.server, dispatchedAt: Date().timeIntervalSince1970 - 600)
        let runner = try #require(fixture.cleanupRunner)
        fixture.manager.cleanupRunner = runner
        fixture.manager.retry(ratingKey: key.ratingKey)
        try #require(await fixture.wait { fixture.wire.value.creates == 1 })
        await runner.waitUntilIdle()
        #expect(try fixture.intents().count == 1, "an absent job keeps its cancel")
        fixture.wire.withValue { $0.queuePresent = true; $0.queueID = 7 }
        runner.resetBackoff(reason: "fixture")
        try #require(await fixture.wait { !fixture.wire.value.deletes.isEmpty })
        await runner.waitUntilIdle()
        #expect(fixture.wire.value.deletes == ["7"])
        #expect(try fixture.intents().isEmpty)
    }

    @Test func plexHandoffStopsWhenTheCancelCannotBeSaved() async throws {
        let fixture = try await PrepRunnerFixture(failingJournal: true)
        fixture.wire.withValue {
            $0.queuePresent = true; $0.queueID = 7
            $0.plexOutput = true; $0.outputFile = "/fixture/Plex Versions/Custom 6/output.mp4"
        }
        let key = try await fixture.seed(.plex, active: false, dispatchedAt: Date().timeIntervalSince1970 - 600)
        fixture.manager.resumePendingServerPrepDownloads()
        try #require(await fixture.wait { fixture.store.record(for: key)?.status == .failed })
        #expect(fixture.store.metadata(for: key.ratingKey)?.optimizeQueueTitle == "fixture-queue")
        #expect(fixture.store.metadata(for: key.ratingKey)?.resolvedResumeMode(ratingKey: key.ratingKey)
            == .serverPrepThenStatic, "Delete still owes the cancel")
        #expect(fixture.transfers.value.isEmpty)
    }

    @Test func plexRetryKeepsTheRowWhenTheCancelCannotBeSaved() async throws {
        let fixture = try await PrepRunnerFixture(failingJournal: true)
        fixture.wire.withValue { $0.queuePresent = true; $0.queueID = 7; $0.queueState = "complete"; $0.queueFailed = true }
        let key = try await fixture.seedFailedPlex(.server, dispatchedAt: Date().timeIntervalSince1970 - 600)
        fixture.manager.retry(ratingKey: key.ratingKey)
        try #require(await fixture.wait { fixture.manager.lastError[key.ratingKey] != nil })
        await fixture.manager.drainManagerOperationsForTesting()
        #expect(fixture.store.record(for: key)?.status == .failed)
        #expect(fixture.store.metadata(for: key.ratingKey)?.optimizeQueueTitle == "fixture-queue")
        #expect(fixture.wire.value.creates == 0)
        #expect(fixture.wire.value.deletes.isEmpty)
    }

    @Test func plexRetryLeavesTheJobAloneOnAnotherServer() async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue { $0.queuePresent = true; $0.queueID = 7 }
        let key = try await fixture.seedFailedPlex(.auth, dispatchedAt: Date().timeIntervalSince1970 - 600)
        fixture.model.serverBaseURL = URL(string: "https://other.prep.test.invalid")!
        fixture.manager.retry(ratingKey: key.ratingKey)
        try #require(await fixture.wait { fixture.manager.lastError[key.ratingKey] != nil })
        await fixture.manager.drainManagerOperationsForTesting()
        #expect(fixture.store.record(for: key)?.status == .failed)
        #expect(fixture.store.metadata(for: key.ratingKey)?.optimizeQueueTitle == "fixture-queue")
        #expect(fixture.wire.value.queueReads == 0)
        #expect(try fixture.intents().isEmpty)
    }

    /// Another client made the version this row wanted. Only the row's own job is cancelled, and
    /// only when the render's folder proves it came from a different one.
    /// A row from an older build has no dispatch record, but its job is in the queue.
    @Test(arguments: [false, true], [false, true])
    func plexHandoffCancelsItsOwnUnusedJob(renderIsIdentified: Bool, dispatchRecorded: Bool) async throws {
        let fixture = try await PrepRunnerFixture()
        fixture.wire.withValue {
            $0.queuePresent = true; $0.queueID = 7; $0.plexOutput = true
            if renderIsIdentified { $0.outputFile = "/fixture/Plex Versions/Custom 6/output.mp4" }
        }
        let key = try await fixture.seed(.plex, active: false,
            dispatchedAt: dispatchRecorded ? Date().timeIntervalSince1970 - 600 : nil)
        fixture.manager.resumePendingServerPrepDownloads()
        try #require(await fixture.wait { !fixture.transfers.value.isEmpty })
        #expect(fixture.store.metadata(for: key.ratingKey)?.sourcePartID == 2)
        let intent = try #require(try fixture.intents().first)
        #expect(intent.operation == .plexOptimize(queueTitle: "fixture-queue"))
        #expect(fixture.store.metadata(for: key.ratingKey)?.optimizeQueueTitle
            == (renderIsIdentified ? nil : "fixture-queue"))
        #expect(await fixture.manager.executeCleanupIntent(intent) == (renderIsIdentified ? .retired : .waiting))
        #expect(fixture.wire.value.deletes == (renderIsIdentified ? ["7"] : []))
    }
}

@MainActor
private final class PrepRunnerFixture {
    struct Wire {
        var plexOutput = false
        var metadataStatus = 200
        var queuePresent = false
        var queueStatus = 200
        var queueID: Int?
        var playlistStatus = 200
        var playlistReads = 0
        // Plex says "pending" until the job ends, also while it converts, and then "complete" even
        // when the conversion failed (#478, checked against 1.43.6).
        var queueState = "pending"
        var queueFailed = false
        var queueFailureCode: String?
        var outputFile = "/fixture/Plex Versions/output.mp4"
        var deletes: [String] = []
        var createStatus = 200
        var creates = 0
        var queueReads = 0
        var dispatchWasDurable = false
        var embyReads = 0
        var embyCreates = 0
        var embyCreateStatus = 200
        var embyReadFailures = 0
        var embyNegotiationFailures = 0
        var embyLists = 0
        var embyListFailures = 0
        var embyReuseAfterRead = Int.max
        var completeConversion = false
        var jobReads = 0
        var negotiations = 0
    }
    let directory: URL
    let events = TestEvents()
    let wire: TestLockedBox<Wire>
    let transfers: TestLockedBox<[URLRequest]>
    let stub: TestURLProtocolStub
    let staticStub: TestURLProtocolStub
    let transport: URLSession
    let model: AppModel
    let store: DownloadStore
    let background: BackgroundDownloadSession
    let manager: DownloadManager
    /// Detached by default; a test that wants real cleanup execution puts it back.
    private(set) var cleanupRunner: DownloadCleanupIntentRunner?
    let item: MediaItem
    var entryTasks: [Task<Void, Never>] = []
    let target = "1080p 8 Mbps"
    let plexLane: BackendSession
    let embyLane: BackendSession

    init(failingJournal: Bool = false, mediaBrowserSession: URLSession = ServerSession.shared) async throws {
        let fixtureItem = try JSONDecoder().decode(MediaItem.self, from: Data(Self.plexItem(output: false).utf8))
        let events = self.events
        wire = TestLockedBox(Wire(), didChange: { events.signal() })
        transfers = TestLockedBox([], didChange: { events.signal() })
        directory = DownloadTestFiles.temporaryDirectory.appendingPathComponent(
            "prep-runner-\(UUID().uuidString)", isDirectory: true)
        let base = URL(string: "https://\(UUID().uuidString.lowercased()).prep.test.invalid")!
        plexLane = BackendSession(kind: .plex, baseURL: base, token: "initial-fixture", serverID: nil)
        embyLane = BackendSession(kind: .emby, baseURL: base, token: "fixture", userID: "fixture-user", serverID: "fixture-server")
        let wire = self.wire
        let directory = self.directory
        stub = TestURLProtocolStub { request in
            let path = request.url!.path
            let method = request.httpMethod ?? "GET"
            var status = 200
            var body = "{}"
            wire.withValue { state in
                if path == "/library/metadata/item" {
                    status = state.metadataStatus
                    body = Self.plexMetadata(output: state.plexOutput, file: state.outputFile)
                } else if path == "/playlists" {
                    state.playlistReads += 1
                    status = state.playlistStatus
                    body = #"{"MediaContainer":{"Metadata":[{"key":"/playlists/9/items","playlistType":"42"}]}}"#
                } else if path == "/playlists/9/items", method == "PUT" || method == "POST" {
                    state.creates += 1
                    state.dispatchWasDurable = DownloadTestFiles.store(baseDirectory: directory)
                        .metadata(for: "item")?.plexOptimizeCreateDispatchedAtEpochSeconds != nil
                    status = state.createStatus
                    if status == 400 { state.plexOutput = true }
                } else if path.hasPrefix("/playlists/9/items/"), method == "DELETE" {
                    state.deletes.append(request.url!.lastPathComponent)
                } else if path == "/playlists/9/items" {
                    state.queueReads += 1
                    status = state.queueStatus
                    let done = state.queueState == "complete"
                    body = state.queuePresent
                        ? #"{"MediaContainer":{"Item":[{"id":\#(state.queueID.map(String.init) ?? "null"),"title":"fixture-queue","Status":{"itemsCount":1,"itemsCompleteCount":\#(done ? 1 : 0),"itemsSuccessfulCount":\#(done && !state.queueFailed ? 1 : 0),"itemsFailedCount":\#(state.queueFailed ? 1 : 0),"failureCode":\#(state.queueFailureCode.map { "\"\($0)\"" } ?? "null"),"state":"\#(state.queueState)"}}]}}"#
                        : #"{"MediaContainer":{"size":0}}"# // As PMS answers: an empty queue has no list.
                } else if path.hasSuffix("/PlaybackInfo") {
                    let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
                    let payload = Self.requestBody(request)
                    let selected = (payload?["MediaSourceId"] as? String)
                        ?? query?.first { $0.name.lowercased() == "mediasourceid" }?.value
                    if selected == "converted" {
                        state.negotiations += 1
                        if state.negotiations <= state.embyNegotiationFailures { status = 500 }
                    }
                    state.embyReads += 1
                    if state.embyReads <= state.embyReadFailures { status = 500 }
                    body = Self.embyPlayback(output: selected == "converted" || state.embyReads >= state.embyReuseAfterRead
                        || (state.completeConversion && state.jobReads > 0))
                } else if path.hasSuffix("/Sync/Jobs"), method == "POST" {
                    state.embyCreates += 1
                    status = state.embyCreateStatus
                    body = #"{"Job":{"Id":7,"Status":"Queued"}}"#
                } else if path.hasSuffix("/Sync/Jobs") {
                    state.embyLists += 1
                    if state.embyLists <= state.embyListFailures { status = 500 }
                    body = #"{"Items":[],"TotalRecordCount":0}"#
                } else if path.hasSuffix("/Sync/Jobs/7") {
                    if method == "GET" { state.jobReads += 1 }
                    body = state.completeConversion ? #"{"Id":7,"Status":"Completed"}"# : #"{"Id":7,"Status":"Converting"}"#
                } else if path == "/library/sections" {
                    body = #"{"MediaContainer":{"Directory":[{"key":"1","uuid":"fixture-section","title":"Fixture","type":"movie","Location":[]}]}}"#
                } else {
                    body = #"{"MediaContainer":{}}"#
                }
            }
            return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                    headerFields: ["Content-Type": "application/json"])!, Data(body.utf8))
        }
        transport = URLSession(configuration: stub.configuration)
        let identity = PlatformClientIdentity.make(clientIdentifier: "prep-runner-fixture")
        model = AppModel(identity: identity, token: "fixture", client: PlexClient(session: transport, identity: identity),
                         mediaBrowserSession: mediaBrowserSession)
        model.serverBaseURL = base
        model.serverToken = plexLane.token
        model.embyServerBaseURL = base
        model.embyAccessToken = embyLane.token
        model.embyUserID = embyLane.userID
        model.embyServerID = embyLane.serverID
        store = DownloadTestFiles.store(baseDirectory: directory, indexPersistence: .init { data, url in
            try DownloadIndexFileCommitter().commit(data, to: url)
            events.signal()
        })
        let transfers = self.transfers
        staticStub = TestURLProtocolStub(route: .host(base.host!), onStart: { held in
            transfers.withValue { $0.append(held.request) }
        })
        background = BackgroundDownloadSession(store: store, protocolClasses: [TestURLProtocol.self])
        let journal: DownloadCleanupIntentJournal? = failingJournal ? DownloadCleanupIntentJournal(
            directory: directory.appendingPathComponent("failing-journal", isDirectory: true),
            persistence: .init(
                read: { _ in nil },
                encode: { try JSONEncoder().encode($0) },
                commit: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })) : nil
        manager = DownloadTestFiles.manager(appModel: model, store: store, session: background,
                                            cleanupIntentJournal: journal, registerForBackgroundEvents: false)
        manager.setQueuePausedForTesting(false)
        manager.optimizePollInterval = 0.01
        manager.embyConvertPollInterval = 0.01
        manager.staticHandoffCheckInterval = .milliseconds(20)
        manager.embyConvertSession = transport
        item = fixtureItem
        DownloadTestFiles.onCleanup { await self.close() }
        try #require(await manager.awaitStartupRecoveryForTesting())
        // Cleanup execution has its own integration suite; keep these prep pins off the network.
        await manager.cleanupRunner?.waitUntilIdle()
        cleanupRunner = manager.cleanupRunner
        manager.cleanupRunner = nil
    }

    func seed(_ backend: DownloadBackendKind, active: Bool = true,
              dispatchedAt: Double? = nil, jobID: Int? = nil,
              startedAt: Double? = nil) async throws -> DownloadAttemptKey {
        let lane = backend == .plex ? plexLane : embyLane
        let key = DownloadAttemptKey(ratingKey: backend == .plex ? "item" : "emby:item", attemptID: .init(uuid: UUID()))
        var metadata = DownloadOfflineMetadataBuilder.metadata(from: item, resolutionLabel: "1080p",
            mediaIndex: 0, partIndex: 0, optimizeTargetName: target,
            optimizeQueueTitle: backend == .plex ? "fixture-queue" : nil, session: lane,
            mediaSourceID: backend == .emby ? "source" : nil, downloadLane: .optimize)
        metadata.resumeMode = .serverPrepThenStatic
        metadata.optimizeBaselinePartIDs = [1]
        metadata.plexOptimizeCreateDispatchedAtEpochSeconds = dispatchedAt
        if let startedAt { metadata.plexOptimizeStartedAtEpochSeconds = startedAt }
        metadata.embyConvertJobID = jobID
        metadata.embyConvertSnapshotIDs = ["source"]
        let row = DownloadRecord(ratingKey: key.ratingKey, attemptID: key.attemptID, title: "Fixture",
            localURL: store.destinationURL(ratingKey: key.ratingKey, ext: "mp4"), bytes: 0,
            status: backend == .plex ? .queued : .preparing, metadata: metadata)
        try #require(await store.createAttemptOwnedRecordAsync(row, attemptID: key.attemptID) == .committed(key))
        if active { manager.activeJobs.insert(key.ratingKey); manager.inFlightAttempts.acquire(key) }
        return key
    }

    /// A prep row that a real poll failure left behind.
    func seedFailedPlex(_ reason: DownloadFailureReason, dispatchedAt: Double,
                        startedAt: Double? = nil) async throws -> DownloadAttemptKey {
        let key = try await seed(.plex, active: false, dispatchedAt: dispatchedAt, startedAt: startedAt)
        try #require(await manager.applyServerPrepFailure(reason, for: key, context: "fixture"))
        try #require(store.record(for: key)?.status == .failed)
        return key
    }

    /// The cleanup records on disk, as a relaunched app would read them.
    func intents() throws -> [DurableDownloadCleanupIntent] {
        let reopened = DownloadCleanupIntentJournal(directory: store.durableCleanupAuthorityDirectory)
        guard case .loaded(let intents) = reopened.load() else {
            Issue.record("Expected a readable journal")
            return []
        }
        return intents
    }

    func startPlex(_ key: DownloadAttemptKey) {
        entryTasks.append(Task {
            await manager.triggerOptimizeAndDownload(item: item, targetName: target,
                metadata: store.metadata(for: key.ratingKey)!, session: plexLane, attemptKey: key)
        })
    }

    func startEmby(_ key: DownloadAttemptKey) {
        entryTasks.append(Task {
            await manager.triggerConvertAndDownload(item: item, targetName: target,
                metadata: store.metadata(for: key.ratingKey)!, session: embyLane, attemptKey: key)
        })
    }

    /// Download an existing version by its source id, which `PlaybackInfoServer` answers.
    func downloadEmby(replacing: Bool = false) async {
        await manager.downloadEmby(item, choice: .existingVersion, mediaSourceIDOverride: "wanted",
                                   allowReplacingExistingActiveRow: replacing)
    }

    func wait(_ condition: () -> Bool) async -> Bool {
        await events.wait {
            _ = manager.records // Manager publication also acknowledges post-commit continuations.
            _ = manager.optimizeState
            return condition()
        }
    }

    func close() async {
        let pollers = store.records.compactMap { row -> Task<Void, Never>? in
            guard let id = row.attemptID else { return nil }
            return manager.serverPrepPollerTaskForTesting(for: .init(ratingKey: row.ratingKey, attemptID: id))
        }
        await manager.cleanupRunner?.waitUntilIdle()
        manager.cleanupRunner = nil
        model.serverToken = nil
        model.embyAccessToken = nil
        pollers.forEach { $0.cancel() }
        entryTasks.forEach { $0.cancel() }
        background.invalidateInjectedSessionForTesting()
        manager.setQueuePausedForTesting(true)
        for row in store.records {
            if let id = row.attemptID { manager.releaseInFlight(for: .init(ratingKey: row.ratingKey, attemptID: id)) }
        }
        // Do not invalidate the transport while a cancelled poller's tail still owns an await.
        for task in pollers + entryTasks { await task.value }
        await manager.drainManagerOperationsForTesting()
        await store.drainArtifactWorkerForP6Testing()
        _ = await store.flushPersistence(timeout: 5)
        transport.invalidateAndCancel()
        staticStub.invalidate()
        stub.invalidate()
    }

    nonisolated static func requestBody(_ request: URLRequest) -> [String: Any]? {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    nonisolated static func plexItem(output: Bool, file: String = "/fixture/Plex Versions/output.mp4") -> String {
        let rendered = output ? #",{"id":2,"width":1920,"height":1080,"container":"mp4","videoCodec":"h264","audioCodec":"aac","Part":[{"id":2,"key":"/library/parts/2/file.mp4","file":"\#(file)","container":"mp4","size":64}]}"# : ""
        return #"{"ratingKey":"item","title":"Fixture","type":"movie","librarySectionID":1,"Media":[{"id":1,"width":1920,"height":1080,"container":"mkv","Part":[{"id":1,"key":"/library/parts/1/file.mkv","container":"mkv","size":128}]}"# + rendered + "]}"
    }
    nonisolated static func plexMetadata(output: Bool, file: String) -> String {
        #"{"MediaContainer":{"Metadata":["# + plexItem(output: output, file: file) + "]}}"
    }
    nonisolated static func embyPlayback(output: Bool) -> String {
        let converted = output ? #",{"Id":"converted","Protocol":"File","Container":"mp4","VideoCodec":"h264","Width":1920,"Height":1080,"Size":64,"SupportsDirectPlay":true,"SupportsDirectStream":true,"MediaStreams":[]}"# : ""
        return #"{"PlaySessionId":"fixture-session","MediaSources":[{"Id":"source","Protocol":"File","Container":"mkv","Width":1920,"Height":1080,"MediaStreams":[]}"# + converted + "]}"
    }
}
#endif
