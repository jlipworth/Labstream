#if !os(tvOS)
import Foundation
import PMSKit
import Synchronization
import Testing
@testable import Labstream

/// The recovery races an independent review found in the fixes for #472, #474, #475 and #476.
/// Each test drives the production session or store through the exact ordering the review
/// described, with the real delegate callbacks, leases and reconcile.
@Suite("Download recovery races", .downloadTestFiles, .serialized)
struct DownloadRecoveryRaceTests {
    private let body = Data(repeating: 7, count: 64 * 1_024)
    private let host = TestURLProtocolStub.uniqueHost("recovery-race")

    // MARK: 1. Duplicate publication of one captured body

    /// The delegate moves a finished forward-only body to its capture path. Launch recovery
    /// looks for a body there. Recovery arriving between the move and the delegate's claim used
    /// to claim the body itself and queue a publication; the delegate then queued a second one,
    /// which cleared the working path the first had just filled and failed the row.
    @Test("A recovery pass that arrives while the delegate captures a body queues no second publication", arguments: [false, true])
    func recoveryDuringCaptureDoesNotPublishTwice(redelivery: Bool) async throws {
        let fixture = try P6Fixture()
        let store = fixture.store()
        let key = try fixture.seed(store, mode: .liveForwardOnly, ratingKey: "jellyfin:fixture")
        let requests = TestHeldURLRequests()
        let stub = TestURLProtocolStub(route: .host(host), holding: requests)
        defer { stub.invalidate() }
        let session = BackgroundDownloadSession(store: store, protocolClasses: [TestURLProtocol.self])
        defer { session.invalidateInjectedSessionForTesting() }
        try prepare(session, fixture)
        await activate(session)
        let finalizers = FinalizerRequests()
        session.onFinalizerRequest = { finalizers.append($0) }
        defer { finalizers.all.forEach { session.abandonFinalizerRequest($0) } }

        let capture = try #require(store.forwardOnlyCapturedBodyURL(for: key))
        let survivingBody = Data(repeating: 42, count: body.count)
        let recovered = RecoveryResult()
        session.opaqueBodyDidReachStashForTesting = { [weak session] in
            // Launch recovery, exactly where the capture is visible and the delegate has not
            // queued its publication yet.
            if !redelivery, let row = store.record(for: key) {
                #expect(store.submitStallVerdict(for: key, observedBytes: row.bytes) == .rejected(.illegal))
            }
            recovered.set(session?.finalizeCompletedStaticRangeFile(
                ratingKey: key.ratingKey, validationLabel: "forward_only_recovered"))
        }
        try session.start(ratingKey: key.ratingKey,
                          with: URLRequest(url: URL(string: "https://\(host)/stream")!),
                          byteRangeCheckpoint: false)
        let request = try #require(await requests.waitForCount(1).first)
        if redelivery { try survivingBody.write(to: capture) }
        request.finish(status: 200, body: body, headers: [
            "Content-Type": "video/mp4", "Content-Length": "\(body.count)",
        ])

        try #require(await wait { finalizers.count >= 1 })
        await session.drainRangeIOForTesting()
        #expect(recovered.value == true, "recovery sees the body as already owned")
        #expect(finalizers.count == 1, "one publication, so one finalization")
        let working = try #require(store.attemptWorkingFileURL(for: key))
        #expect((try? Data(contentsOf: working)) == (redelivery ? survivingBody : body), "the published body is still there")
        #expect(store.lifecycleState(for: key)?.lifecycle == .finalizing)
        #expect(store.record(for: key)?.status != .failed)
        #expect(await wait { session.opaquePublicationOwnerForTesting(key) == nil })
        #expect(session.claimedRangeBodiesForTesting().isEmpty)
    }

    /// Two publications of one captured body, queued one behind the other. The working path's
    /// lease serializes them. The second finds the capture already moved; it used to clear the
    /// working path first and only then notice, deleting the only copy.
    @Test("A second publication of an already published body leaves it alone")
    func twoCompetingPublishersKeepTheBody() async throws {
        let fixture = try P6Fixture()
        let store = fixture.store()
        let key = try fixture.seed(store, mode: .liveForwardOnly, ratingKey: "jellyfin:fixture")
        let session = BackgroundDownloadSession(store: store, protocolClasses: [])
        defer { session.invalidateInjectedSessionForTesting() }
        try prepare(session, fixture)
        await activate(session)
        let finalizers = FinalizerRequests()
        session.onFinalizerRequest = { finalizers.append($0) }
        defer { finalizers.all.forEach { session.abandonFinalizerRequest($0) } }
        let capture = try #require(store.forwardOnlyCapturedBodyURL(for: key))
        try body.write(to: capture)
        let working = try #require(store.attemptWorkingFileURL(for: key))

        session.holdRangeIOForTesting()
        var held = true
        defer { if held { session.releaseRangeIOForTesting() } }
        #expect(session.finalizeCompletedStaticRangeFile(
            ratingKey: key.ratingKey, validationLabel: "forward_only_recovered"))
        session.queueCompetingOpaquePublicationForTesting(key)
        held = false
        session.releaseRangeIOForTesting()
        await session.drainRangeIOForTesting()

        #expect(!FileManager.default.fileExists(atPath: capture.path))
        #expect((try? Data(contentsOf: working)) == body, "the second publisher did not delete it")
        #expect(store.record(for: key)?.status != .failed)
        #expect(store.lifecycleState(for: key)?.lifecycle == .finalizing)
        #expect(finalizers.count == 1)
        #expect(session.opaquePublicationOwnerForTesting(key) == nil)
        #expect(session.claimedRangeBodiesForTesting().isEmpty)
    }

    @Test("A publication move error retains the capture for the next reconcile")
    func publicationMoveFailureCanRecover() async throws {
        let fixture = try P6Fixture()
        let store = fixture.store()
        let key = try fixture.seed(store, mode: .liveForwardOnly, ratingKey: "jellyfin:fixture")
        let session = BackgroundDownloadSession(store: store, protocolClasses: [])
        defer { session.invalidateInjectedSessionForTesting() }
        try prepare(session, fixture)
        await activate(session)
        let capture = try #require(store.forwardOnlyCapturedBodyURL(for: key))
        let working = try #require(store.attemptWorkingFileURL(for: key))
        try body.write(to: capture)
        try Data().write(to: working)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: working.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: working.path) }
        _ = store.submitLifecycleEvent(.bodyCaptured, for: key, facts: .init(route: .forwardOnly))
        #expect(session.finalizeCompletedStaticRangeFile(ratingKey: key.ratingKey, validationLabel: "recovery"))
        await session.drainRangeIOForTesting()
        try #require((try? Data(contentsOf: capture)) == body)
        #expect(store.lifecycleState(for: key)?.lifecycle == .finalizing)
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: working.path)
        #expect(session.finalizeCompletedStaticRangeFile(ratingKey: key.ratingKey, validationLabel: "recovery"))
        await session.drainRangeIOForTesting()
        #expect((try? Data(contentsOf: working)) == body)
    }

    // MARK: 2. A queued progress callback under a pause

    /// Every declared byte of the only segment has arrived and the task has not finished yet.
    /// The user pauses, which installs the halt. The task's last progress callback then runs
    /// before its finish callback. It used to drop the task's tracking and mark it superseded,
    /// so the finish callback dropped the body, also after the pause's task listing had
    /// already decided to leave the finished task tracked.
    @Test("A finished task survives a live pause or paused relaunch", arguments: [false, true])
    func finalProgressBetweenPauseAndFinishKeepsTheBody(relaunch: Bool) async throws {
        let bytes = 256 * 1_024
        let payload = Data(repeating: 9, count: bytes)
        let fixture = try P6Fixture()
        let store = fixture.store()
        var row = fixture.record()
        row.metadata?.sourcePartSize = bytes
        let key = DownloadAttemptKey(ratingKey: row.ratingKey, attemptID: try #require(row.attemptID))
        try #require(store.createAttemptOwnedRecord(row, attemptID: key.attemptID) == .committed(key))
        let requests = TestHeldURLRequests()
        let stub = TestURLProtocolStub(route: .host(host), holding: requests)
        defer { stub.invalidate() }
        let session = BackgroundDownloadSession(store: store, protocolClasses: [TestURLProtocol.self])
        defer { session.cancel(ratingKey: key.ratingKey); session.invalidateInjectedSessionForTesting() }
        try prepare(session, fixture)
        await activate(session)
        try session.start(ratingKey: key.ratingKey, from: URL(string: "https://\(host)/body")!,
                          expectedBytes: bytes, byteRangeCheckpoint: true)
        let request = try #require(await requests.waitForFirst())
        let task = try #require(await session.healthTasksForTesting().first as? URLSessionDownloadTask)

        // The whole response body arrives; the transfer is not finished yet.
        request.respond(status: 206, body: payload, headers: [
            "Content-Range": "bytes 0-\(bytes - 1)/\(bytes)", "Content-Length": "\(bytes)",
            "Content-Type": "video/mp4", "ETag": "\"v1\"",
        ])
        try #require(await wait { task.countOfBytesReceived >= Int64(bytes) })

        if relaunch {
            _ = store.submitLifecycleEvent(.pause(.user), for: key)
            session.forgetRangeTaskForTesting(task.taskIdentifier)
            _ = await withCheckedContinuation { continuation in
                session.reattach { continuation.resume(returning: $0) }
            }
        } else {
            session.pause(ratingKey: key.ratingKey)
        }
        // The last progress callback, after the halt and before the finish callback.
        session.urlSession(URLSession.shared, downloadTask: task, didWriteData: Int64(bytes),
                           totalBytesWritten: Int64(bytes), totalBytesExpectedToWrite: Int64(bytes))
        request.complete()

        let working = try #require(store.attemptWorkingFileURL(for: key))
        try #require(await wait {
            (try? FileManager.default.attributesOfItem(atPath: working.path)[.size] as? Int) == bytes
        }, "the finished body was written behind the pause")
        #expect((try? Data(contentsOf: working)) == payload)
        #expect(await wait { store.record(for: key)?.status == .paused })
        #expect(await wait { session.claimedRangeBodiesForTesting().isEmpty })
    }

    /// A redelivered partial 206 matching a saved pin can advance the
    /// checkpoint, but it has no authenticated request to extend. The
    /// same response on a tracked task can continue within the session.
    @Test(arguments: [true, false])
    func adoptedBodyRequestsARebuild(afterRelaunch: Bool) async throws {
        let fixture = try P6Fixture()
        let store = fixture.store()
        let size = min(body.count, StaticRangeTransferConfiguration.segmentBytes / 2)
        let offset = 3
        let total = offset + 2 * size
        var row = fixture.record()
        row.metadata?.sourcePartSize = total
        let key = DownloadAttemptKey(ratingKey: row.ratingKey, attemptID: try #require(row.attemptID))
        try #require(await store.createAttemptOwnedRecordAsync(row, attemptID: key.attemptID) == .committed(key))
        let working = try #require(store.attemptWorkingFileURL(for: key))
        let prefix = Data([1, 2, 3])
        try prefix.write(to: working)
        try #require(await store.resolve(store.submitRangeValidator(for: key, "\"v1\""),
                                         deadline: .after(30)) == .applied)
        let requests = TestHeldURLRequests()
        let stub = TestURLProtocolStub(route: .host(host), holding: requests)
        defer { stub.invalidate() }
        let session = BackgroundDownloadSession(store: store, protocolClasses: [TestURLProtocol.self])
        defer { session.cancel(attemptKey: key); session.invalidateInjectedSessionForTesting() }
        let rebuilds = TestLockedBox<[Bool]>([])
        session.onRangeRequestNeeded = { owner, reason, _ in
            rebuilds.withValue { $0.append(owner == key && reason == .requestRebuildNeeded) }
        }
        try prepare(session, fixture)
        await activate(session)
        try session.start(ratingKey: key.ratingKey, from: URL(string: "https://\(host)/body")!,
                          expectedBytes: total, byteRangeCheckpoint: true)
        let request = try #require(await requests.waitForFirst())
        let task = try #require(await session.healthTasksForTesting().first as? URLSessionDownloadTask)
        try #require(request.range == "bytes=\(offset)-\(total - 1)")
        request.respond(status: 206, body: body.prefix(size), headers: [
            "Content-Range": "bytes \(offset)-\(offset + size - 1)/\(total)", "Content-Length": "\(size)", "ETag": "\"v1\""])
        try #require(await wait { task.countOfBytesReceived == Int64(size) })
        if afterRelaunch { session.forgetRangeTaskForTesting(task.taskIdentifier) }
        request.complete()
        try #require(await wait { !rebuilds.value.isEmpty || requests.count > 1 })
        await session.drainRangeIOForTesting()
        #expect(rebuilds.value == (afterRelaunch ? [true] : []))
        #expect(requests.count == (afterRelaunch ? 1 : 2))
        #expect(try Data(contentsOf: working) == prefix + body.prefix(size))
    }

    enum RejectedHead: CaseIterable { case fullWithoutTag, shortWithoutTag, shortWithTag }

    /// The store rejects a file-size read if the row changed during the stat. Retry
    /// only that inconclusive observation. A nonzero size must fail immediately.
    @MainActor
    private func requireEmptyCheckpoint(_ store: DownloadStore, for key: DownloadAttemptKey) async throws {
        var observed: Int?
        try #require(await wait {
            observed = store.durableStaticRangeCheckpointSize(for: key)
            return observed != nil
        })
        try #require(observed == 0)
    }

    private func receiveUntrackedHead(_ response: RejectedHead, total: Int,
                                      session: BackgroundDownloadSession, request: TestHeldURLRequest) async throws {
        let task = try #require(await session.healthTasksForTesting().first as? URLSessionDownloadTask)
        try #require(request.range == "bytes=0-\(total - 1)")
        let returned = response == .fullWithoutTag ? total : total / 2
        var headers = ["Content-Range": "bytes 0-\(returned - 1)/\(total)", "Content-Length": "\(returned)"]
        if response == .shortWithTag { headers["ETag"] = "\"v1\"" }
        request.respond(status: 206, body: body.prefix(returned), headers: headers)
        try #require(await wait { task.countOfBytesReceived == Int64(returned) })
        session.forgetRangeTaskForTesting(task.taskIdentifier)
    }

    /// The delegate adopts an untracked first response just before a
    /// reconciliation. Its queued work protects the row until the
    /// validator check. A rejected body must leave a way to continue.
    @MainActor
    @Test(arguments: RejectedHead.allCases)
    func rejectedAdoptedHeadLeavesWork(_ response: RejectedHead) async throws {
        let total = min(body.count, StaticRangeTransferConfiguration.segmentBytes)
        let (manager, store, session, key, requests, _) = try await startManagedRange(total: total)
        let rebuilds = TestLockedBox<[Bool]>([])
        session.onRangeRequestNeeded = { owner, reason, currency in
            rebuilds.withValue { $0.append(owner == key && currency.attemptKey == key && reason == .requestRebuildNeeded) }
        }
        let dropped = P6Acknowledgement<Bool>()
        session.rangeTrackingDroppedForTesting = { dropped.signal($0 == key.ratingKey) }
        let recovered = P6Acknowledgement<Bool>()
        manager.foregroundRecoveryDidResolveForTesting = { recovered.signal($0) }
        let request = try #require(await requests.waitForFirst())
        try await receiveUntrackedHead(response, total: total, session: session, request: request)
        let reset = P6Acknowledgement<Bool>()
        session.checkpointDidResolveForTesting = { reset.signal(true) }
        session.holdRangeIOForTesting()
        do {
            defer { session.releaseRangeIOForTesting() }
            request.complete()
            try #require(await dropped.wait(seconds: 5) == true)
            try #require(await eventually { await session.healthTasksForTesting().isEmpty })
            try #require(session.ownsInProgressStaticRangeWork(ratingKey: key.ratingKey))
            manager.noteAppSceneRecovery(.aggregateSceneBecameActive)
            try #require(await recovered.wait(seconds: 10) == true)
            try #require(store.record(for: key)?.status == .downloading)
        }
        try #require(await reset.wait(seconds: 5) == true)
        await session.drainRangeIOForTesting()
        await manager.drainManagerOperationsForTesting()
        manager.refreshRecords()
        #expect(store.rangeValidator(for: key) == nil)
        try await requireEmptyCheckpoint(store, for: key)
        #expect(rebuilds.value == [true])
        #expect(session.ownsInProgressStaticRangeWork(ratingKey: key.ratingKey))
        #expect(session.claimedRangeBodiesForTesting().isEmpty)
        #expect(requests.count == 1)
    }

    enum HeadInterruption: CaseIterable { case pause, deletion, supersession }

    @MainActor
    @Test("Queued rejected heads respect the current owner", arguments: HeadInterruption.allCases)
    func rejectedHeadDoesNotDisplaceWork(_ interruption: HeadInterruption) async throws {
        let total = min(body.count, StaticRangeTransferConfiguration.segmentBytes)
        let (_, store, session, key, requests, finalizers) = try await startManagedRange(total: total)
        let rebuilds = TestLockedBox(0)
        session.onRangeRequestNeeded = { _, _, _ in rebuilds.withValue { $0 += 1 } }
        let dropped = P6Acknowledgement<Bool>()
        session.rangeTrackingDroppedForTesting = { dropped.signal($0 == key.ratingKey) }
        let reset = P6Acknowledgement<Bool>()
        session.checkpointDidResolveForTesting = { reset.signal(true) }
        let request = try #require(await requests.waitForFirst())
        try await receiveUntrackedHead(.shortWithTag, total: total, session: session, request: request)
        session.holdRangeIOForTesting()
        do {
            defer { session.releaseRangeIOForTesting() }
            request.complete()
            try #require(await dropped.wait(seconds: 5) == true)
            switch interruption {
            case .pause:
                _ = store.submitLifecycleEvent(.pause(.user), for: key)
            case .deletion:
                try #require(await store.resolveRowDeletion(store.submitRemove(for: key)) == .removed(key))
            case .supersession:
                var row = try #require(store.record(for: key))
                let successor = DownloadAttemptKey(ratingKey: key.ratingKey, attemptID: .init(uuid: UUID()))
                row.attemptID = successor.attemptID
                try #require(await store.createAttemptOwnedRecordAsync(row, attemptID: successor.attemptID,
                                                                       replacing: key.attemptID) == .committed(successor))
            }
        }
        if interruption == .pause {
            try #require(await reset.wait(seconds: 5) == true)
        }
        await session.drainRangeIOForTesting()
        #expect(rebuilds.value == 0)
        #expect(finalizers.count == 0)
        #expect(session.claimedRangeBodiesForTesting().isEmpty)
        #expect(store.record(for: key.ratingKey)?.metadata?.rangeValidator == nil)
        switch interruption {
        case .pause:
            #expect(store.lifecycleState(for: key)?.history.pauseCause == .user)
        case .deletion:
            #expect(store.record(for: key.ratingKey) == nil)
        case .supersession:
            #expect(store.record(for: key) == nil)
            #expect(store.record(for: key.ratingKey)?.status == .downloading)
        }
    }

    @MainActor
    @Test("An untrusted duplicate cannot displace a live task or its pending rebuild", arguments: [false, true])
    func rejectedHeadKeepsReplacement(rebuildPending: Bool) async throws {
        let total = min(body.count, StaticRangeTransferConfiguration.segmentBytes)
        let (_, store, session, key, requests, _) = try await startManagedRange(total: total)
        let rebuilds = TestLockedBox(0)
        session.onRangeRequestNeeded = { _, _, _ in rebuilds.withValue { $0 += 1 } }
        let request = try #require(await requests.waitForFirst())
        if rebuildPending {
            try await receiveUntrackedHead(.shortWithoutTag, total: total, session: session, request: request)
            let reset = P6Acknowledgement<Bool>()
            session.checkpointDidResolveForTesting = { reset.signal(true) }
            request.complete()
            try #require(await reset.wait(seconds: 5) == true)
            try #require(rebuilds.value == 1)
        }
        // The first request (or its replacement grace) already owns the head when
        // the daemon delivers another untracked body for that exact attempt.
        let working = try #require(store.attemptWorkingFileURL(for: key))
        let stash = working.deletingLastPathComponent().appendingPathComponent("duplicate.body")
        try body.prefix(total / 2).write(to: stash)
        let reset = P6Acknowledgement<Bool>()
        session.checkpointDidResolveForTesting = { reset.signal(true) }
        session.applyFinishedHeldRangeBodyForTesting(
            attemptKey: key, workingURL: working, expectedBytes: total, baseOffset: 0,
            segmentLength: total, stash: stash, contentRangeStart: 0, adopted: true,
            validator: "\"v1\"", contentRangeTotal: total)
        try #require(await reset.wait(seconds: 5) == true)
        await session.drainRangeIOForTesting()
        #expect(!FileManager.default.fileExists(atPath: stash.path))
        #expect(store.rangeValidator(for: key) == nil)
        #expect(rebuilds.value == (rebuildPending ? 1 : 0))
        #expect(session.isTrackingTransfer(ratingKey: key.ratingKey) == !rebuildPending)
        #expect(session.ownsInProgressStaticRangeWork(ratingKey: key.ratingKey))
        #expect(requests.count == 1)
    }

    @Test("A redelivered head rejected during the wake's persistence reserve leaves Resume available")
    func rejectedHeadDuringWakeWindDown() async throws {
        let fixture = try P6Fixture()
        let store = fixture.store()
        let key = try fixture.seed(store)
        let clock = P6WakeClock()
        let session = BackgroundDownloadSession(store: store, protocolClasses: [], wakeClockHooks: clock.hooks,
                                                releaseBackgroundCompletion: { _ in })
        defer { clock.advance(to: 25); session.invalidateInjectedSessionForTesting() }
        try prepare(session, fixture)
        await activate(session)
        session.noteBackgroundCompletionHandlerStored(identifier: BackgroundDownloadSession.identifier)
        try clock.requireWakeTimers()
        clock.advance(to: 21)
        let working = try #require(store.attemptWorkingFileURL(for: key))
        try Data().write(to: working)
        let stash = fixture.directory.appendingPathComponent("short.body")
        try Data([1]).write(to: stash)
        let reset = P6Acknowledgement<Bool>()
        session.checkpointDidResolveForTesting = { reset.signal(true) }
        session.onRangeRequestNeeded = { _, _, _ in Issue.record("Started a rebuild while winding down") }
        session.applyFinishedHeldRangeBodyForTesting(attemptKey: key, workingURL: working, expectedBytes: 2,
            baseOffset: 0, segmentLength: 2, stash: stash, contentRangeStart: 0,
            adopted: true, validator: "\"v1\"", contentRangeTotal: 2)
        try #require(await reset.wait(seconds: 5) == true)
        await session.drainRangeIOForTesting()
        #expect(store.rangeValidator(for: key) == nil)
        #expect(store.record(for: key)?.status == .paused)
        #expect(store.lifecycleState(for: key)?.history.pauseCause == .deferredResume)
        #expect(!session.ownsInProgressStaticRangeWork(ratingKey: key.ratingKey))
    }

    enum AdoptedSegment: CaseIterable {
        case first, missing, mismatched, matching, unpinnedTail, aheadOfHead
    }

    @Test("A finish adopted before reconcile needs a matching validator or a valid first pin",
          arguments: AdoptedSegment.allCases)
    func adoptedSegmentChecksValidator(_ segment: AdoptedSegment) async throws {
        let fixture = try P6Fixture()
        let store = fixture.store()
        let key = try fixture.seed(store)
        let session = BackgroundDownloadSession(store: store, protocolClasses: [])
        defer { session.invalidateInjectedSessionForTesting() }
        try prepare(session, fixture)
        await activate(session)

        let working = try #require(store.attemptWorkingFileURL(for: key))
        let empty = segment == .first || segment == .aheadOfHead
        let prefix = empty ? Data() : Data(repeating: 3, count: body.count)
        try prefix.write(to: working)
        let pinned = !empty && segment != .unpinnedTail
        if pinned { store.submitRangeValidator(for: key, "v1") }
        let validator = segment == .missing ? nil : (segment == .mismatched ? "v2" : "v1")
        let offset = segment == .first ? 0 : body.count
        let stash = fixture.directory.appendingPathComponent("segment.body")
        try body.write(to: stash)
        let total = body.count * 3
        session.applyFinishedHeldRangeBodyForTesting(
            attemptKey: key, workingURL: working, expectedBytes: total, baseOffset: offset,
            segmentLength: body.count, stash: stash, contentRangeStart: offset, adopted: true,
            validator: validator, contentRangeTotal: total)
        await session.drainRangeIOForTesting()

        let accepted = segment == .first || segment == .matching
        #expect((try? Data(contentsOf: working)) == (accepted ? prefix + body : prefix))
        #expect(store.rangeValidator(for: key) == (pinned || accepted ? "v1" : nil))
        #expect(store.metadata(for: key.ratingKey)?.heldRangeSegments?.isEmpty != false)
        #expect(store.record(for: key)?.status != .failed)
        #expect(!FileManager.default.fileExists(atPath: stash.path))
    }

    /// A different ETag at the same offset must not grant unlimited retries
    /// or keep the discarded prefix in the Downloads total. Exercise both a
    /// short first response and two requests issued before the first pin.
    @MainActor
    @Test("A validator restart discards old progress and bounds repeated prefix replays",
          arguments: [true, false], [true, false])
    func changedResourceRestart(stabilizes: Bool, overlap: Bool) async throws {
        let size = body.count
        let replacement = Data(repeating: 8, count: size)
        let total = 2 * size
        let (manager, store, session, key, requests, finalizers) = try await startManagedRange(
            total: total, segmentBytes: overlap ? size : max(total, StaticRangeTransferConfiguration.segmentBytes))
        let delivered = TestLockedBox<BackgroundDownloadSession.RangeProgress?>(nil)
        let publish = session.onRangeLiveProgress
        session.onRangeLiveProgress = { update in
            delivered.withValue { $0 = update }
            publish?(update)
        }
        let limit = StaticRangeRetryBudget().maxValidatorChangeRestarts
        for cycle in 0...limit {
            let pair = await requests.waitForCount(2 * cycle + (overlap ? 2 : 1))
            let head = try #require(pair.dropFirst(2 * cycle).first { $0.range?.hasPrefix("bytes=0-") == true })
            if overlap {
                try #require(pair.count == 2 * cycle + 2)
                try #require(pair.suffix(2).allSatisfy { $0.request.value(forHTTPHeaderField: "If-Range") == nil })
            }
            let recovered = stabilizes && cycle > 0
            let prior = delivered.value
            head.respond(status: 206, body: recovered ? replacement : body, headers: [
                "Content-Range": "bytes 0-\(size - 1)/\(total)", "Content-Length": "\(size)",
                "ETag": recovered ? "\"v2\"" : "\"v1\""])
            if recovered {
                // The replacement's first sample must also survive a late delivery from
                // the old train and a lower observation from its own segment handoff.
                try #require(await eventually { @MainActor in
                    manager.makeOfflineLibrarySnapshot(from: store.records).aggregateStats.downloadedBytes == size
                })
                let replacementSample = try #require(delivered.value)
                let stale = try #require(prior)
                #expect(replacementSample.trainEpoch != stale.trainEpoch)
                manager.receiveRangeProgress(stale)
                manager.receiveRangeProgress(.init(attemptKey: key, trainEpoch: replacementSample.trainEpoch,
                    liveBytes: size / 2, expectedBytes: total, rateBytes: size, time: Date()))
                #expect(manager.makeOfflineLibrarySnapshot(from: store.records).aggregateStats.downloadedBytes == size)
            }
            head.complete()
            try #require(await wait { store.record(for: key)?.bytes == size })
            try #require(store.rangeValidator(for: key) != nil)
            let sent = await requests.waitForCount(2 * cycle + 2)
            let tail = try #require(sent.suffix(2).first { $0.range == "bytes=\(size)-\(total - 1)" })
            if !overlap {
                #expect(tail.request.value(forHTTPHeaderField: "If-Range") == (recovered ? "\"v2\"" : "\"v1\""))
            }
            tail.respond(status: 206, body: replacement, headers: [
                "Content-Range": "bytes \(size)-\(total - 1)/\(total)", "Content-Length": "\(size)", "ETag": "\"v2\""])
            if stabilizes && cycle == 0 {
                // Before validation Swift clamps live bytes just below completion.
                try #require(await eventually { @MainActor in
                    manager.makeOfflineLibrarySnapshot(from: store.records).aggregateStats.downloadedBytes == total - 1
                })
                _ = store.submitMetadata(for: key) { $0.resumeDisplayBytes = total - 1 }
            }
            tail.complete()
            if recovered {
                try #require(await wait { finalizers.count == 1 })
                await session.drainRangeIOForTesting()
                let file = try #require(store.attemptWorkingFileURL(for: key))
                #expect(try Data(contentsOf: file) == replacement + replacement)
                #expect(store.lifecycleState(for: key)?.lifecycle == .finalizing)
                return
            }
            try #require(await wait {
                requests.count > 2 * cycle + 2 || store.record(for: key)?.status == .failed
            })
            await session.drainRangeIOForTesting()
            let current = try #require(store.record(for: key))
            try #require(current.bytes == 0)
            try await requireEmptyCheckpoint(store, for: key)
            try #require(store.rangeValidator(for: key) == nil)
            #expect(current.metadata?.resumeDisplayBytes == nil)
            if cycle < limit { try #require(current.status == .downloading) }
            if stabilizes {
                let snapshot = manager.makeOfflineLibrarySnapshot(from: store.records)
                #expect(snapshot.aggregateStats.downloadedBytes == 0)
                #expect(snapshot.activeTransferPercentage == 0)
                // Deliver the old callback again after the reset, before any new bytes.
                let stale = try #require(delivered.value)
                try #require(stale.liveBytes == total - 1)
                manager.receiveRangeProgress(stale)
                #expect(manager.makeOfflineLibrarySnapshot(from: store.records).aggregateStats.downloadedBytes == 0)
            }
        }
        #expect(store.record(for: key)?.status == .failed)
        #expect(store.lifecycleState(for: key)?.history.lastFailure == .server)
        #expect(requests.count == 2 * (limit + 1))
        #expect(!session.isTrackingTransfer(ratingKey: key.ratingKey))
        #expect(finalizers.count == 0)

        // Deliberate Retry is still available after exhaustion.
        guard case .accepted = store.submitLifecycleEvent(.retry(.freshAttempt), for: key) else {
            Issue.record("Exhausted download could not be retried"); return
        }
        let beforeRetry = requests.count
        try session.start(ratingKey: key.ratingKey, from: URL(string: "https://\(host)/body")!,
                          expectedBytes: total, byteRangeCheckpoint: true)
        let fresh = await requests.waitForCount(beforeRetry + (overlap ? 2 : 1))
        let head = try #require(fresh.dropFirst(beforeRetry).first { $0.range?.hasPrefix("bytes=0-") == true })
        head.finish(status: 206, body: replacement, headers: [
            "Content-Range": "bytes 0-\(size - 1)/\(total)", "Content-Length": "\(size)", "ETag": "\"v2\""])
        try #require(await wait { store.record(for: key)?.bytes == size })
        let sent = await requests.waitForCount(beforeRetry + 2)
        let tail = try #require(sent.suffix(2).first { $0.range == "bytes=\(size)-\(total - 1)" })
        tail.finish(status: 206, body: replacement, headers: [
            "Content-Range": "bytes \(size)-\(total - 1)/\(total)", "Content-Length": "\(size)", "ETag": "\"v2\""])
        try #require(await wait { finalizers.count == 1 })
        let file = try #require(store.attemptWorkingFileURL(for: key))
        #expect(try Data(contentsOf: file) == replacement + replacement)
    }

    @MainActor
    @Test("A failed discard cannot combine a retained prefix with the replacement")
    func changedResourceCannotRemovePrefix() async throws {
        let size = body.count
        let total = 2 * size
        let (_, store, session, key, requests, finalizers) = try await startManagedRange(
            total: total, segmentBytes: size)
        let pair = await requests.waitForCount(2)
        let head = try #require(pair.first { $0.range == "bytes=0-\(size - 1)" })
        let tail = try #require(pair.first { $0.range == "bytes=\(size)-\(total - 1)" })
        head.finish(status: 206, body: body, headers: [
            "Content-Range": "bytes 0-\(size - 1)/\(total)", "Content-Length": "\(size)", "ETag": "\"v1\""])
        try #require(await wait { store.record(for: key)?.bytes == size })
        let working = try #require(store.attemptWorkingFileURL(for: key))
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: working.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: working.path) }
        tail.finish(status: 206, body: Data(repeating: 8, count: size), headers: [
            "Content-Range": "bytes \(size)-\(total - 1)/\(total)", "Content-Length": "\(size)", "ETag": "\"v2\""])
        try #require(await wait { store.record(for: key)?.status == .failed })
        await session.drainRangeIOForTesting()
        #expect(try Data(contentsOf: working) == body)
        #expect(store.rangeValidator(for: key) == "\"v1\"")
        #expect(requests.count == 2)
        #expect(finalizers.count == 0)
    }

    // MARK: 3. A lease wait that runs out

    /// The working path stays leased past the publication's deadline. The publication used to
    /// leave with its claim and nothing queued: every later recovery pass saw the claim,
    /// reported success and scheduled nothing, so the row stayed finalizing until relaunch.
    /// Now the publication is parked, and each of three things runs it again.
    @Test("A publication that times out on the working path's lease runs again",
          arguments: ["lease_release", "recovery_pass", "backstop"])
    func leaseTimeoutDoesNotStrandTheBody(wake: String) async throws {
        let fixture = try P6Fixture()
        let store = fixture.store()
        let key = try fixture.seed(store, mode: .liveForwardOnly, ratingKey: "jellyfin:fixture")
        let session = BackgroundDownloadSession(
            store: store, protocolClasses: [],
            wakeBudget: .init(wholeWake: 25, operation: 1, persistenceReserve: 5))
        defer { session.invalidateInjectedSessionForTesting() }
        try prepare(session, fixture)
        session.parkedPublicationBackstop = wake == "backstop" ? 0.2 : 3_600
        if wake != "lease_release" {
            // No wake from the release: another reservation of the path ended without one.
            store.setPathLeaseReleaseHandler { _ in }
        }
        await activate(session)
        let finalizers = FinalizerRequests()
        session.onFinalizerRequest = { finalizers.append($0) }
        defer { finalizers.all.forEach { session.abandonFinalizerRequest($0) } }
        let capture = try #require(store.forwardOnlyCapturedBodyURL(for: key))
        try body.write(to: capture)
        let working = try #require(store.attemptWorkingFileURL(for: key))
        guard case .acquired(let lease) = store.tryAcquirePathLease(
            for: key, relativePaths: [working.lastPathComponent], purpose: .reconcile) else {
            Issue.record("The fixture could not lease the working path"); return
        }
        var leased = true
        defer { if leased { store.releasePathLease(lease) } }
        let parked = P6Acknowledgement<Bool>()
        session.publicationDidParkForTesting = { parked.signal(true) }

        #expect(session.finalizeCompletedStaticRangeFile(
            ratingKey: key.ratingKey, validationLabel: "forward_only_recovered"))
        try #require(await parked.wait(seconds: 10) == true, "the lease wait ran out")
        if wake != "backstop" {
            #expect(session.opaquePublicationOwnerForTesting(key) == .parkedRetry,
                    "the claim belongs to a retry, not to nobody")
        }
        #expect(FileManager.default.fileExists(atPath: capture.path))
        #expect(finalizers.count == 0)

        leased = false
        store.releasePathLease(lease)
        if wake == "recovery_pass" {
            #expect(session.finalizeCompletedStaticRangeFile(
                ratingKey: key.ratingKey, validationLabel: "forward_only_recovered"))
        }

        try #require(await wait { finalizers.count == 1 }, "the parked publication ran")
        await session.drainRangeIOForTesting()
        #expect((try? Data(contentsOf: working)) == body)
        #expect(!FileManager.default.fileExists(atPath: capture.path))
        #expect(store.lifecycleState(for: key)?.lifecycle == .finalizing)
        #expect(session.opaquePublicationOwnerForTesting(key) == nil)
        #expect(session.claimedRangeBodiesForTesting().isEmpty)
    }

    // MARK: 3b. The same timeout for a whole-file replacement (#516)

    /// The server answers a range request with the whole file (HTTP 200) while another writer
    /// holds the working path past the wait's deadline. The finished body used to keep its claim
    /// with nothing queued, so the release of the lease did nothing.
    @Test("A whole-file body whose lease wait runs out is written once the path is free",
          arguments: ["lease_release", "backstop"])
    func replacementLeaseTimeoutDoesNotStrandTheBody(wake: String) async throws {
        let parked = try await receiveReplacementBehindLease(backstop: wake == "backstop" ? 0.2 : 3_600)
        #expect(parked.finalizers.count == 0)
        #expect((try? Data(contentsOf: parked.working)) == Data())
        // Another reservation of the path can end without a release notification.
        if wake == "backstop" { parked.store.setPathLeaseReleaseHandler { _ in } }

        parked.releaseLease()

        try #require(await wait { parked.finalizers.count == 1 }, "the finished body was written")
        await parked.session.drainRangeIOForTesting()
        #expect((try? Data(contentsOf: parked.working)) == body)
        #expect(parked.store.lifecycleState(for: parked.key)?.lifecycle == .finalizing)
        #expect(parked.finalizers.count == 1)
        expectNothingLeftOver(parked)
        #expect(parked.requests.count == 1, "nothing was downloaded again")
    }

    /// The restart here is of the same attempt. A Resume in the app replaces the attempt, which
    /// needs the busy path too, so the store refuses it until the lease is free.
    @Test("Pausing keeps a parked whole-file body, and restarting its attempt sends no request",
          arguments: [false, true])
    func pausedReplacementIsKept(resumesWhileParked: Bool) async throws {
        let parked = try await receiveReplacementBehindLease()
        // A row with no live task: the manager records the pause, then halts the session.
        guard case .accepted = parked.store.submitLifecycleEvent(.pause(.user), for: parked.key) else {
            Issue.record("Expected Pause to apply"); return
        }
        parked.session.pause(ratingKey: parked.key.ratingKey)
        if resumesWhileParked {
            guard case .accepted = parked.store.submitLifecycleEvent(.retry(.freshAttempt), for: parked.key) else {
                Issue.record("Expected Resume to apply"); return
            }
            // The lease also keeps the start from reading its checkpoint, so it sends no request.
            #expect(throws: CancellationError.self) {
                try parked.session.start(
                    ratingKey: parked.key.ratingKey, from: URL(string: "https://\(host)/body")!,
                    expectedBytes: body.count, byteRangeCheckpoint: true)
            }
        }

        parked.releaseLease()

        try #require(await wait { (try? Data(contentsOf: parked.working)) == body })
        #expect(await wait { parked.finalizers.count == (resumesWhileParked ? 1 : 0) })
        await parked.session.drainRangeIOForTesting()
        if !resumesWhileParked {
            #expect(parked.store.record(for: parked.key)?.status == .paused)
            #expect(parked.store.lifecycleState(for: parked.key)?.history.pauseCause == .user)
        }
        expectNothingLeftOver(parked)
        #expect(parked.requests.count == 1)
    }

    enum ParkedReplacementEnd: CaseIterable { case signedOut, cancelled, deleted }

    /// None of these can use the body any more. Its file and claim go without waiting for a
    /// lease that something else may hold for a long time.
    @Test("A parked whole-file body that lost its download is dropped while the path is busy",
          arguments: ParkedReplacementEnd.allCases)
    func obsoleteReplacementIsDropped(_ end: ParkedReplacementEnd) async throws {
        let parked = try await receiveReplacementBehindLease(backstop: 0.2)
        switch end {
        case .signedOut:
            // A 401 on a sibling after sign-out retires the train. The row waits for a session.
            parked.session.quiesceStaticRangeForDeferredResume(attemptKey: parked.key)
        case .cancelled:
            parked.session.cancel(attemptKey: parked.key)
        case .deleted:
            parked.session.haltForDeletion(attemptKey: parked.key)
            _ = await parked.store.resolveRowDeletion(parked.store.submitRemove(for: parked.key))
        }

        try #require(await wait { parked.stashes.isEmpty })
        await parked.session.drainRangeIOForTesting()
        expectNothingLeftOver(parked)
        parked.releaseLease()
        await parked.session.drainRangeIOForTesting()
        #expect((try? Data(contentsOf: parked.working)) != body)
        #expect(parked.finalizers.count == 0)
        #expect(parked.requests.count == 1)
    }

    @Test("A parked whole-file body never reaches the attempt that replaced its own")
    func parkedReplacementCannotOverwriteANewerAttempt() async throws {
        let parked = try await receiveReplacementBehindLease()
        let newer = Data([1, 2, 3])
        // The release wakes the old body. Its retry runs only after the new attempt owns the row.
        parked.session.holdRangeIOForTesting()
        let successor: DownloadAttemptKey
        let working: URL
        do {
            defer { parked.session.releaseRangeIOForTesting() }
            parked.releaseLease()
            var row = try #require(parked.store.record(for: parked.key))
            successor = DownloadAttemptKey(ratingKey: parked.key.ratingKey, attemptID: .init(uuid: UUID()))
            row.attemptID = successor.attemptID
            try #require(await parked.store.createAttemptOwnedRecordAsync(
                row, attemptID: successor.attemptID, replacing: parked.key.attemptID) == .committed(successor))
            working = try #require(parked.store.attemptWorkingFileURL(for: successor))
            try newer.write(to: working)
            #expect(!parked.session.ownsInProgressStaticRangeWork(ratingKey: successor.ratingKey),
                    "the old body is not work for the new attempt")
        }
        try #require(await wait { parked.stashes.isEmpty })
        await parked.session.drainRangeIOForTesting()
        expectNothingLeftOver(parked)
        #expect(try Data(contentsOf: working) == newer)
        #expect(parked.store.record(for: successor)?.status == .downloading)
        #expect(parked.finalizers.count == 0)
    }

    @Test("A parked whole-file body still has to pass the length check")
    func parkedReplacementIsValidatedAgain() async throws {
        let short = body.prefix(body.count / 2)
        let parked = try await receiveReplacementBehindLease(payload: Data(short))
        parked.releaseLease()
        // The rejected body leaves the checkpoint alone and asks for the range again.
        try #require(await parked.requests.waitForCount(2).count == 2)
        await parked.session.drainRangeIOForTesting()
        #expect((try? Data(contentsOf: parked.working)) == Data())
        #expect(parked.finalizers.count == 0)
        expectNothingLeftOver(parked)
    }

    /// A `tmp/` body does not survive its process: the claim dies with it, launch sweeps the file
    /// and the row continues from its durable checkpoint.
    @Test("A relaunch sweeps the file of a parked whole-file body")
    func relaunchSweepsAParkedReplacement() async throws {
        let parked = try await receiveReplacementBehindLease()
        let relaunched = BackgroundDownloadSession(store: parked.fixture.store(), protocolClasses: [])
        defer { relaunched.invalidateInjectedSessionForTesting() }
        try prepare(relaunched, parked.fixture)
        await activate(relaunched)
        _ = await withCheckedContinuation { continuation in
            relaunched.reattach { continuation.resume(returning: $0) }
        }
        #expect(await wait { parked.stashes.isEmpty })
        #expect(relaunched.claimedRangeBodiesForTesting().isEmpty)
        #expect(!relaunched.ownsInProgressStaticRangeWork(ratingKey: parked.key.ratingKey))
        #expect((try? Data(contentsOf: parked.working)) == Data())
    }

    /// The row has no task and no queued work while the body is parked. Refresh and foreground
    /// recovery must still see that the session owns it, or they restart or fail the row.
    @MainActor
    @Test("Recovery leaves a row alone while its whole-file body is parked")
    func recoveryKeepsAParkedReplacement() async throws {
        let (manager, store, session, key, requests, finalizers) = try await startManagedRange(
            total: body.count, wakeBudget: Self.shortWait)
        let lease = try await parkReplacement(body, store: store, session: session, key: key,
                                              requests: requests, backstop: 3_600)
        defer { if let held = lease.value { store.releasePathLease(held) } }
        let recovered = P6Acknowledgement<Bool>()
        manager.foregroundRecoveryDidResolveForTesting = { recovered.signal($0) }
        manager.noteAppSceneRecovery(.aggregateSceneBecameActive)
        try #require(await recovered.wait(seconds: 10) == true)
        await manager.drainManagerOperationsForTesting()
        manager.refreshRecords()
        #expect(store.record(for: key)?.status == .downloading)
        #expect(session.ownsInProgressStaticRangeWork(ratingKey: key.ratingKey))
        #expect(session.claimedRangeBodiesForTesting().count == 1, "the sweep left the parked body")
        #expect(requests.count == 1)
        #expect(finalizers.count == 0)

        store.releasePathLease(try #require(lease.withValue { value in
            defer { value = nil }
            return value
        }))
        try #require(await wait { finalizers.count == 1 })
        await session.drainRangeIOForTesting()
        let working = try #require(store.attemptWorkingFileURL(for: key))
        #expect((try? Data(contentsOf: working)) == body)
        #expect(requests.count == 1)
    }

    // MARK: 4. A row that changes during the foreground task listing

    /// Foreground reconcile chooses its rows, then lists the tasks, then decides. A paused
    /// forward-only row with no retry request is in the snapshot. While the listing runs the
    /// user taps Resume: the retry is granted and the row is `admitted` before its task
    /// exists. Reconcile used to read that newer row and requeue it (`planned`,
    /// `seasonPlanned`) under its supervised start.
    @MainActor
    @Test("Foreground reconcile leaves rows changed during its task listing", arguments: [false, true])
    func foregroundReconcileSkipsChangedRows(aba: Bool) async throws {
        let f = try await P7PlaybackFixture(status: .complete)
        let resumed = try seedForwardOnly(f.files, f.store, "resumed", status: .paused)
        let untouched = try seedForwardOnly(f.files, f.store, "untouched", status: .downloading)
        if aba {
            guard case .accepted = f.store.submitLifecycleEvent(.retry(.freshAttempt), for: resumed) else {
                Issue.record("Expected retry to apply"); return
            }
        }
        f.manager.foregroundSnapshotDidFinishForTesting = {
            if aba { _ = f.store.submitLifecycleEvent(.pause(.user), for: resumed) }
            _ = f.store.submitLifecycleEvent(.retry(.freshAttempt), for: resumed)
        }
        let recovered = P6Acknowledgement<Bool>()
        f.manager.foregroundRecoveryDidResolveForTesting = { recovered.signal($0) }
        f.manager.noteAppSceneRecovery(.aggregateSceneBecameActive)
        try #require(await recovered.wait(seconds: 10) == true)
        #expect(f.store.lifecycleState(for: resumed)?.lifecycle == .admitted)
        #expect(f.store.record(for: untouched)?.status == .failed)
        f.manager.foregroundSnapshotDidFinishForTesting = nil
        await f.finish()
    }

    /// Admission A2 (#517). Hold a first start between its grant and creation of its
    /// task. The generation check alone cannot protect a row unchanged since the snapshot.
    @MainActor
    @Test("Foreground reconcile leaves an unchanged supervised static start alone", arguments: [0, 3])
    func foregroundReconcileKeepsSupervisedStaticStart(checkpointBytes: Int) async throws {
        let f = try await P7PlaybackFixture(status: .complete)
        let row = f.files.record("starting", status: .paused, mode: .staticByteRange,
                                 ratingKey: "plex:starting", filename: "starting.mp4")
        let key = DownloadAttemptKey(ratingKey: row.ratingKey, attemptID: try #require(row.attemptID))
        try #require(await f.store.createAttemptOwnedRecordAsync(row, attemptID: key.attemptID) == .committed(key))
        let generation = f.manager.admission.beginSupervision(key.ratingKey, lane: .staticFile, origin: .user)
        defer { f.manager.admission.endSupervision(key.ratingKey, generation: generation) }
        for event in [DownloadLifecycleEvent.admissionRequested(.seasonPlanned), .admissionGranted] {
            guard case .accepted = f.store.submitLifecycleEvent(event, for: key) else {
                Issue.record("Expected first start to apply")
                return
            }
        }
        try #require(f.store.lifecycleState(for: key)?.lifecycle == .admitted)
        let working = try #require(f.store.attemptWorkingFileURL(for: key))
        if checkpointBytes > 0 { try Data(count: checkpointBytes).write(to: working) }
        let recovered = P6Acknowledgement<Bool>()
        f.manager.foregroundRecoveryDidResolveForTesting = { recovered.signal($0) }
        f.manager.noteAppSceneRecovery(.aggregateSceneBecameActive)
        try #require(await recovered.wait(seconds: 10) == true)
        #expect(f.manager.admission.isCurrent(key.ratingKey, generation: generation))
        #expect(f.store.lifecycleState(for: key)?.lifecycle == .admitted)
        #expect(f.store.durableStaticRangeCheckpointSize(for: key) == checkpointBytes)
        #expect(!f.manager.hasPendingStaticRangeResumes)
        await f.finish()
    }

    // MARK: Fixture

    /// A lease wait of one second, so a test can outlast it.
    private static let shortWait = DownloadWakeBudget(wholeWake: 25, operation: 1, persistenceReserve: 5)

    /// A finished whole-file body whose wait for the working path has run out.
    private struct ReplacementBehindLease {
        let fixture: P6Fixture
        let store: DownloadStore
        let session: BackgroundDownloadSession
        let key: DownloadAttemptKey
        let working: URL
        let requests: TestHeldURLRequests
        let finalizers: FinalizerRequests
        let lease: TestLockedBox<DownloadPathLease?>

        /// Finished bodies still on disk outside the working path.
        var stashes: [String] {
            let directory = fixture.directory.appendingPathComponent("NetworkTemps").path
            return ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [])
                .filter { $0.hasPrefix("vp-range-body-") }
        }

        func releaseLease() {
            guard let held = lease.withValue({ value in
                defer { value = nil }
                return value
            }) else { return }
            store.releasePathLease(held)
        }
    }

    private func expectNothingLeftOver(_ parked: ReplacementBehindLease,
                                       sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(parked.stashes.isEmpty, sourceLocation: sourceLocation)
        #expect(parked.session.claimedRangeBodiesForTesting().isEmpty, sourceLocation: sourceLocation)
        #expect(parked.session.parkedPublicationCountForTesting == 0, sourceLocation: sourceLocation)
    }

    private func receiveReplacementBehindLease(
        payload: Data? = nil, backstop: TimeInterval = 3_600
    ) async throws -> ReplacementBehindLease {
        let fixture = try P6Fixture()
        let store = fixture.store()
        var row = fixture.record()
        row.metadata?.sourcePartSize = body.count
        let key = DownloadAttemptKey(ratingKey: row.ratingKey, attemptID: try #require(row.attemptID))
        try #require(await store.createAttemptOwnedRecordAsync(row, attemptID: key.attemptID) == .committed(key))
        let requests = TestHeldURLRequests()
        let stub = TestURLProtocolStub(route: .host(host), holding: requests)
        let session = BackgroundDownloadSession(
            store: store, protocolClasses: [TestURLProtocol.self], wakeBudget: Self.shortWait)
        try prepare(session, fixture)
        await activate(session)
        let finalizers = FinalizerRequests()
        session.onFinalizerRequest = { finalizers.append($0) }
        try session.start(ratingKey: key.ratingKey, from: URL(string: "https://\(host)/body")!,
                          expectedBytes: body.count, byteRangeCheckpoint: true)
        let lease = try await parkReplacement(payload ?? body, store: store, session: session, key: key,
                                              requests: requests, backstop: backstop)
        let result = ReplacementBehindLease(
            fixture: fixture, store: store, session: session, key: key,
            working: try #require(store.attemptWorkingFileURL(for: key)),
            requests: requests, finalizers: finalizers, lease: lease)
        DownloadTestFiles.onCleanup { @MainActor in
            result.releaseLease()
            finalizers.all.forEach { session.abandonFinalizerRequest($0) }
            session.cancel(ratingKey: key.ratingKey)
            await session.drainInjectedSessionForTesting()
            stub.invalidate()
        }
        try #require(result.stashes.count == 1)
        return result
    }

    /// Drives the production delegate: the row's range request is answered with HTTP 200 and the
    /// whole file, behind a lease another writer holds. Returns once the wait has run out.
    private func parkReplacement(
        isolation: isolated (any Actor)? = #isolation,
        _ payload: Data, store: DownloadStore, session: BackgroundDownloadSession,
        key: DownloadAttemptKey, requests: TestHeldURLRequests, backstop: TimeInterval
    ) async throws -> TestLockedBox<DownloadPathLease?> {
        session.parkedPublicationBackstop = backstop
        let parked = P6Acknowledgement<Bool>()
        session.publicationDidParkForTesting = { parked.signal(true) }
        let request = try #require(await requests.waitForFirst())
        let working = try #require(store.attemptWorkingFileURL(for: key))
        guard case .acquired(let lease) = store.tryAcquirePathLease(
            for: key, relativePaths: [working.lastPathComponent], purpose: .reconcile) else {
            throw CocoaError(.fileLocking)
        }
        request.finish(status: 200, body: payload, headers: [
            "Content-Type": "video/mp4", "Content-Length": "\(payload.count)",
        ])
        try #require(await parked.wait(seconds: 10) == true, "the lease wait ran out")
        #expect(session.claimedRangeBodiesForTesting().count == 1)
        return TestLockedBox(lease)
    }

    /// A real static request held at the test transport, with manager,
    /// store and session ready for recovery or validator responses.
    @MainActor
    private func startManagedRange(total: Int, segmentBytes: Int = StaticRangeTransferConfiguration.segmentBytes,
                                   wakeBudget: DownloadWakeBudget = .application) async throws
        -> (DownloadManager, DownloadStore, BackgroundDownloadSession, DownloadAttemptKey,
            TestHeldURLRequests, FinalizerRequests) {
        let fixture = try P6Fixture()
        let store = fixture.store()
        let requests = TestHeldURLRequests()
        let stub = TestURLProtocolStub(route: .host(host), holding: requests)
        let session = BackgroundDownloadSession(store: store, protocolClasses: [TestURLProtocol.self],
                                                rangeSegmentBytes: segmentBytes, wakeBudget: wakeBudget)
        try prepare(session, fixture)
        let manager = DownloadTestFiles.manager(appModel: AppModel(identity: PlatformClientIdentity.make(
            clientIdentifier: "range-recovery")), store: store, session: session,
            cleanupIntentJournal: DownloadCleanupIntentJournal(
                directory: store.durableCleanupAuthorityDirectory, persistence: .live),
            registerForBackgroundEvents: false)
        try #require(await manager.awaitStartupRecoveryForTesting())
        manager.setQueuePausedForTesting(false)
        let finalizers = FinalizerRequests()
        session.onFinalizerRequest = { finalizers.append($0) }

        var row = fixture.record()
        row.metadata?.sourcePartSize = total
        let key = DownloadAttemptKey(ratingKey: row.ratingKey, attemptID: try #require(row.attemptID))
        try #require(await store.createAttemptOwnedRecordAsync(row, attemptID: key.attemptID) == .committed(key))
        // Join cancellations before the directory and URLProtocol route go away.
        DownloadTestFiles.onCleanup { @MainActor in
            session.onChange = nil
            session.onError = nil
            finalizers.all.forEach { session.abandonFinalizerRequest($0) }
            session.cancel(attemptKey: key)
            _ = await eventually { await session.healthTasksForTesting().isEmpty }
            await session.drainRangeIOForTesting()
            await manager.scheduledRefreshTaskForTesting?.value
            await manager.drainManagerOperationsForTesting()
            stub.invalidate()
        }
        try session.start(ratingKey: key.ratingKey, from: URL(string: "https://\(host)/body")!,
                          expectedBytes: total, byteRangeCheckpoint: true)
        return (manager, store, session, key, requests, finalizers)
    }

    /// A forward-only row with its own attempt and file name, so one store can hold several.
    private func seedForwardOnly(_ fixture: P6Fixture, _ store: DownloadStore, _ name: String,
                                 status: DownloadStatus) throws -> DownloadAttemptKey {
        let record = fixture.record(name, status: status, mode: .liveForwardOnly,
                                    ratingKey: "jellyfin:\(name)", filename: "\(name).mp4")
        let key = DownloadAttemptKey(ratingKey: record.ratingKey,
                                     attemptID: try #require(record.attemptID))
        try #require(store.createAttemptOwnedRecord(record, attemptID: key.attemptID) == .committed(key))
        return key
    }

    private func prepare(_ session: BackgroundDownloadSession, _ fixture: P6Fixture) throws {
        let temps = fixture.directory.appendingPathComponent("NetworkTemps")
        try FileManager.default.createDirectory(at: temps, withIntermediateDirectories: true)
        session.rangeBodyDirectoryForTesting = temps
        session.availableStorageBytesForTesting = Int64.max
    }

    private func activate(_ session: BackgroundDownloadSession) async {
        _ = await withCheckedContinuation { continuation in
            session.activateCurrentStore { continuation.resume(returning: $0) }
        }
    }

    private func wait(isolation: isolated (any Actor)? = #isolation, _ predicate: () -> Bool) async -> Bool {
        await eventually(timeout: .seconds(5), predicate)
    }
}

private final class RecoveryResult: @unchecked Sendable {
    private let storage = Mutex<Bool?>(nil)
    func set(_ value: Bool?) { storage.withLock { $0 = value } }
    var value: Bool? { storage.withLock { $0 } }
}

private final class FinalizerRequests: @unchecked Sendable {
    private let requests = Mutex<[BackgroundDownloadSession.FinalizerRequest]>([])
    func append(_ request: BackgroundDownloadSession.FinalizerRequest) { requests.withLock { $0.append(request) } }
    var count: Int { requests.withLock { $0.count } }
    var all: [BackgroundDownloadSession.FinalizerRequest] { requests.withLock { $0 } }
}
#endif
