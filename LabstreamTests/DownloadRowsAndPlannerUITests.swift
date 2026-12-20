#if !os(tvOS)
import Foundation
import PMSKit
import Testing
@testable import Labstream

// MARK: - P7DownloadRowsTests

@Suite("P7 real sheet adapters", .downloadTestFiles, .serialized)
@MainActor
struct P7DownloadRowsTests {
    @Test(arguments: [DownloadBackendKind.plex, .emby])
    func deletionConfirmationDisclosesServerWork(backend: DownloadBackendKind) async throws {
        let f = try await P7PlaybackFixture(status: .paused)
        var row = f.record
        row.metadata?.backendKind = backend
        row.metadata?.embyConvertJobID = backend == .emby ? 42 : nil
        row.metadata?.downloadLane = .optimize
        row.metadata?.resumeMode = .serverPrepThenStatic
        row.metadata?.optimizeQueueTitle = "fixture-prep"
        #expect(DownloadDeletePolicy.deletionCancelsServerPrep(row))
        let copy = DownloadOptionsSheet.removalMessage(for: row)
        do {
            #expect(copy.localizedCaseInsensitiveContains("server"))
            #expect(copy.localizedCaseInsensitiveContains("finished"))
        }
        await f.finish()
    }

    @Test func staleSheetConfirmationCannotDeleteReplacement() async throws {
        let f = try await P7PlaybackFixture(status: .paused)
        let confirmation = DownloadOptionsModel.RemovalConfirmation(record: f.record)
        let replacement = f.files.record("b", status: .paused, filename: "replacement.mp4")
        _ = await f.store.resolve(f.store.submitAttemptOwnedRecord(replacement,
            attemptID: replacement.attemptID!, replacing: f.key.attemptID), deadline: .after(5))
        DownloadOptionsSheet.deleteExistingDownload(identity: confirmation.identity, manager: f.manager)
        await f.manager.drainManagerOperationsForTesting()
        do {
            #expect(f.store.ownsAttempt(.init(
                ratingKey: replacement.ratingKey, attemptID: replacement.attemptID!)))
        }
        await f.finish()
    }

    @Test func finalSourceVersionCoversAllTwelveConfigurations() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let project = try String(contentsOf: root.appendingPathComponent("Labstream.xcodeproj/project.pbxproj"),
                                 encoding: .utf8)
        let expression = try NSRegularExpression(pattern: #"MARKETING_VERSION = ([^;]+);"#)
        let versions = expression.matches(in: project, range: NSRange(project.startIndex..., in: project))
            .compactMap { match -> String? in
                guard let range = Range(match.range(at: 1), in: project) else { return nil }
                return String(project[range])
            }
        #expect(versions.count == 12)
        #expect(versions.allSatisfy { $0 == "1.8.0" })
    }

    @Test(arguments: [5_000, 30_000, 599_000])
    func libraryUsesFactoryRewindOnceAndPassesCapturedEvents(position: Int) async throws {
        let f = try await P7PlaybackFixture(status: .complete, position: position)
        let factory = P7LibraryStubFactory(f)
        let surface = OfflineLibraryPlaybackPresentation(factory: factory)
        let result = await surface.launch(for: .init(ratingKey: f.key.ratingKey, attemptID: f.key.attemptID),
            resumeRewindSeconds: 10, orientation: {})
        guard case .success(let launch) = result else { Issue.record("Library launch rejected"); return }
        let controller = OfflineLibraryView.makeOfflinePlayer(launch: launch, onClose: {})
            .makeControllerForP7Testing()
        let expected = DetailPlaybackLauncher.itemWithResumeRewind(
            f.record.metadata!.makeMediaItem(), resumeRewindSeconds: 10)
        #expect(controller.item.viewOffset == expected.viewOffset) // pin 06 library half
        #expect(factory.rewinds == [10])
        #expect(factory.identities == [.init(ratingKey: f.key.ratingKey, attemptID: f.key.attemptID)])
        controller.recordLocalPlaybackPosition(41_000)
        #expect(factory.sink.positions.last == 41_000)
        #expect(factory.sink.attemptKey == f.key)
        controller.stop()
        await f.finish()
    }

    @Test func libraryFinalAdmissionRunsAfterOrientation() async throws {
        let f = try await P7PlaybackFixture(status: .complete)
        let factory = P7LibraryStubFactory(f)
        let surface = OfflineLibraryPlaybackPresentation(factory: factory)
        let entered = P6Acknowledgement<Bool>()
        let release = P6Acknowledgement<Bool>()
        let request = Task { @MainActor in
            await surface.launch(for: .init(ratingKey: f.key.ratingKey, attemptID: f.key.attemptID),
                resumeRewindSeconds: 10, orientation: { entered.signal(true); _ = await release.wait() })
        }
        _ = await entered.wait()
        #expect(factory.identities.isEmpty)
        let replacement = f.files.record("b", status: .complete, filename: "replacement.mp4")
        _ = await f.store.resolve(f.store.submitAttemptOwnedRecord(replacement,
            attemptID: replacement.attemptID!, replacing: f.key.attemptID), deadline: .after(5))
        release.signal(true)
        guard case .failure(.staleAttempt) = await request.value else {
            Issue.record("Superseded attempt admitted after orientation"); return
        }
        await f.finish()
    }

    @Test(arguments: [false, true])
    func supersededLibraryPresentationCannotReturnAfterSuspension(inFactory: Bool) async throws {
        let f = try await P7PlaybackFixture(status: .complete)
        let factory = P7LibraryStubFactory(f)
        let surface = OfflineLibraryPlaybackPresentation(factory: factory)
        let entered = P6Acknowledgement<Bool>()
        let release = P6Acknowledgement<Bool>()
        let suspend = { entered.signal(true); _ = await release.wait() }
        if inFactory { factory.onMake = suspend }
        let identity = OfflineDownloadRowActionIdentity(ratingKey: f.key.ratingKey, attemptID: f.key.attemptID)
        let first = Task { @MainActor in
            await surface.launch(for: identity, resumeRewindSeconds: 0,
                orientation: { if !inFactory { await suspend() } })
        }
        _ = await entered.wait()
        factory.onMake = nil
        guard case .success = await surface.launch(for: identity, resumeRewindSeconds: 0, orientation: {}) else {
            Issue.record("Newer library presentation rejected"); return
        }
        release.signal(true)
        guard case .failure(.supersededPresentation) = await first.value else {
            Issue.record("Old library presentation escaped its generation"); return
        }
        await f.finish()
    }

    @Test(arguments: DownloadLifecycle.allCases)
    func sheetsConsumeTheExactLibraryPresentation(lifecycle: DownloadLifecycle) async throws {
        let f = try await P7PlaybackFixture(status: .paused)
        var row = f.record
        row.lifecycle = lifecycle
        row.status = lifecycle.derivedStatus
        row.admissionIntent = lifecycle == .planned ? .seasonPlanned : nil
        let libraryRow = DownloadOptionsModel.existingRow(row)
        let library = OfflineLibrarySnapshot(rows: [libraryRow], queueToolbarAction: nil,
            isQueuePaused: false, aggregateStats: .empty)
        let list = OfflineLibraryView.rowPresentation(libraryRow)
        let sheet = DownloadOptionsSheet.existingPresentation(row, library: library)
        #expect(sheet == list)
        if lifecycle == .complete || lifecycle == .unverified {
            #expect(libraryRow.qualityText == nil)
            #expect(sheet.statusText.hasPrefix(lifecycle == .complete ? "Downloaded" : "Not verified"))
            #expect(sheet.accessibleStatus.contains(sheet.statusText))
        }
        if lifecycle == .planned {
            #expect(libraryRow.statusCaption == DownloadRowStatusCaptionPolicy.admissionWaitingCaption(
                lifecycle: row.lifecycle, intent: row.admissionIntent,
                isQueuePaused: false, isExempt: false))
        }
        #expect(libraryRow.statusCaption.isEmpty || sheet.accessibleStatus.contains(libraryRow.statusCaption))
        for action in sheet.actions { #expect(sheet.actionLabel(action).contains(libraryRow.title)) }
        await f.finish()
    }

}

@MainActor
private final class P7LibraryStubFactory: OfflinePlaybackLaunchFactory {
    let fixture: P7PlaybackFixture
    let sink: P7LibraryStubSink
    var identities: [OfflineDownloadRowActionIdentity] = []
    var rewinds: [Int] = []
    var onMake: (() async -> Void)?
    private var generation: UInt64 = 0
    init(_ fixture: P7PlaybackFixture) {
        self.fixture = fixture
        sink = P7LibraryStubSink(key: fixture.key)
    }
    func beginPresentationRequest() -> OfflinePlaybackPresentationRequest {
        generation += 1
        return .init(generation: generation)
    }
    func makeLaunch(for identity: OfflineDownloadRowActionIdentity,
                    request: OfflinePlaybackPresentationRequest, resumeRewindSeconds: Int) async
        -> Result<OfflinePlaybackLaunch, OfflinePlaybackLaunchRejection> {
        identities.append(identity); rewinds.append(resumeRewindSeconds)
        await onMake?()
        guard let record = fixture.manager.currentRecord(for: identity), record.isComplete else {
            return .failure(.staleAttempt)
        }
        let item = DetailPlaybackLauncher.itemWithResumeRewind(
            record.metadata!.makeMediaItem(), resumeRewindSeconds: resumeRewindSeconds)
        // Intentionally permissive about request generation: the surface must fence its own tasks.
        return .success(.init(attemptKey: fixture.key, presentationRequest: request,
            fileURL: record.localURL, item: item, backend: .emby, posterURL: nil,
            preview: .embyBIF(nil), chapters: [], chapterImageURLs: [:], textSubtitles: [], events: sink))
    }
}

@MainActor
private final class P7LibraryStubSink: OfflinePlaybackEventSink {
    let attemptKey: DownloadAttemptKey
    let sessionGeneration = OfflinePlaybackSessionGeneration(rawValue: UUID())
    var positions: [Int] = []
    init(key: DownloadAttemptKey) { attemptKey = key }
    func progress(positionMs: Int, durationMs: Int?) { positions.append(positionMs) }
    func playbackObserved() {}
    func close(finalSample: OfflinePlaybackProgressSample) { positions.append(finalSample.positionMs) }
}

// MARK: - P7JoinedDownloadControlsTests

/// Exercise the enqueue adapter, not just the negotiator's decode/verdict helper.
@Suite(.downloadTestFiles, .serialized)
@MainActor
struct P7JoinedDownloadControlsTests {
    @Test(arguments: [false, true])
    func enqueuePreservesSelectedAudioAndRejectsMissingSource(missing: Bool) async throws {
        let f = try await P7PlaybackFixture(status: .complete)
        let requests = TestLockedBox<[URLRequest]>([])
        let stub = TestURLProtocolStub { request in
            var captured = request
            captured.httpBody = Self.bodyData(request)
            requests.withValue { $0.append(captured) }
            let body = #"{"PlaySessionId":"fixture-session","MediaSources":[{"Id":"selected","Container":"mp4","SupportsDirectPlay":true,"Size":64,"MediaStreams":[{"Type":"Audio","Index":1,"Codec":"aac"},{"Type":"Audio","Index":3,"Codec":"dts"}]}]}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: nil)!, Data(body.utf8))
        }
        let transport = URLSession(configuration: stub.configuration)
        defer { transport.invalidateAndCancel() }
        configure(f.manager, transport: transport)
        f.manager.setQueuePausedForTesting(true)
        let item = try JSONDecoder().decode(MediaItem.self, from: Data(
            #"{"ratingKey":"joined","title":"Fixture","type":"movie","Media":[{"id":1,"container":"mp4","Part":[{"id":1,"key":"/media/selected","container":"mp4","Stream":[]}]}]}"#.utf8))
        await f.manager.downloadEmby(item, choice: .original, audioStreamIndex: 3,
            mediaSourceIDOverride: missing ? "missing" : "selected", deferStaticStartWhenQueuePaused: true)
        let row = try #require(f.store.record(for: "emby:joined"))
        #expect(row.metadata?.audioStreamIndex == 3)
        if missing {
            #expect(row.status == .failed)
            #expect(f.manager.lastError[row.ratingKey] != nil)
        } else {
            #expect(row.status == .paused)
            #expect(row.metadata?.mediaSourceID == "selected")
            #expect(row.localURL.pathExtension == "mp4")
        }
        let negotiation = try #require(requests.value.first { $0.url?.path.hasSuffix("/PlaybackInfo") == true })
        let data = try #require(negotiation.httpBody)
        let payload = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(payload["AudioStreamIndex"] as? Int == 3)
        #expect(payload["MediaSourceId"] as? String == (missing ? "missing" : "selected"))
        #expect(!requests.value.contains { $0.url?.path.contains("/stream.") == true })
        await f.finish()
    }

    @Test func enqueueRetainsExistingStaticExtensionAcrossSeedReplacement() async throws {
        let f = try await P7PlaybackFixture(status: .complete)
        let negotiations = TestLockedBox(0)
        let stub = TestURLProtocolStub { request in
            if request.url?.path.hasSuffix("/PlaybackInfo") == true {
                negotiations.withValue { $0 += 1 }
            }
            let body = #"{"PlaySessionId":"fixture-session","MediaSources":[{"Id":"selected","Container":"mp4","SupportsDirectPlay":true,"Size":64,"MediaStreams":[]}]}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: nil)!, Data(body.utf8))
        }
        let transport = URLSession(configuration: stub.configuration)
        defer { transport.invalidateAndCancel() }
        configure(f.manager, transport: transport)
        f.manager.setQueuePausedForTesting(true)
        var previous = f.files.record("previous", status: .failed, ratingKey: "emby:joined", filename: "joined.m4v")
        previous.metadata?.backendKind = .emby
        previous.metadata?.backendBaseURLString = "https://media.invalid"
        previous.metadata?.backendServerID = "fixture-server"
        previous.metadata?.backendUserID = "fixture-user"
        previous.metadata?.downloadLane = .original
        previous.metadata?.mediaSourceID = "selected"
        #expect(await f.store.createAttemptOwnedRecordAsync(previous, attemptID: previous.attemptID!)
            == .committed(.init(ratingKey: previous.ratingKey, attemptID: previous.attemptID!)))
        let item = MediaItem(ratingKey: "joined", title: "Fixture", type: "movie")
        await f.manager.downloadEmby(item, choice: .original, mediaSourceIDOverride: "selected",
            deferStaticStartWhenQueuePaused: true)
        let retried = try #require(f.store.record(for: previous.ratingKey))
        #expect(negotiations.value == 1)
        #expect(retried.attemptID != previous.attemptID)
        #expect(retried.localURL.pathExtension == "m4v")
        #expect(retried.status == .paused)
        #expect(retried.metadata?.resolvedResumeMode(ratingKey: retried.ratingKey) == .staticByteRange)
        await f.finish()
    }

    nonisolated private static func bodyData(_ request: URLRequest) -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }

    private func configure(_ manager: DownloadManager, transport: URLSession) {
        manager.appModel.embyServerBaseURL = URL(string: "https://media.invalid")!
        manager.appModel.embyAccessToken = "fixture"
        manager.appModel.embyUserID = "fixture-user"
        manager.appModel.embyServerID = "fixture-server"
        manager.embyConvertSession = transport
    }
}

// MARK: - DownloadOptionsModelTests

struct DownloadOptionsModelTests {
    @Test func plexExistingVersionResolvesItsOwnMediaAndFirstPart() throws {
        var model = DownloadOptionsModel()
        model.selection = .existingVersion(3)
        let selection = try #require(model.resolvedSelection(
            baseMediaIndex: 1, basePartIndex: 2, audioStreamIndex: 9))
        #expect(selection.intent.choice == .existingVersion)
        #expect(selection.intent.audioStreamIndex == nil)
        #expect(selection.mediaIndex == 3)
        #expect(selection.partIndex == 0)
        #expect(selection.mediaSourceIDOverride == nil)
    }

    @Test(arguments: [42, nil] as [Int?])
    func embyExistingVersionCarriesExactSourceAndReportedSize(sizeBytes: Int?) throws {
        var model = DownloadOptionsModel()
        model.selection = .embyExistingVersion(mediaSourceId: "source-b", sizeBytes: sizeBytes)
        let selection = try #require(model.resolvedSelection(
            baseMediaIndex: 1, basePartIndex: 2, audioStreamIndex: 9))
        #expect(selection.intent.choice == .existingVersion)
        #expect(selection.mediaSourceIDOverride == "source-b")
        // An unknown size stays explicitly unknown rather than collapsing to a default.
        #expect(selection.sizing == .reported(sizeBytes))
    }

    @Test func remuxKeepsSelectedAudioAndSourceCoordinates() throws {
        var model = DownloadOptionsModel()
        model.selection = .optimizeCompatible
        let selection = try #require(model.resolvedSelection(
            baseMediaIndex: 4, basePartIndex: 5, audioStreamIndex: 6))
        #expect(selection.intent.choice == .optimizeCompatible)
        #expect(selection.intent.audioStreamIndex == 6)
        #expect(selection.mediaIndex == 4)
        #expect(selection.partIndex == 5)
    }
}

// MARK: - SeasonDownloadPlannerSheetTests

@Suite("Season download planner sheet")
struct SeasonDownloadPlannerSheetTests {
    /// B68: the planning state reports N-of-M instead of an indeterminate label.
    @Test func planningProgressTextCountsEpisodes() {
        #expect(SeasonDownloadPlannerSheet.planningProgressText(done: 0, total: 22)
                == "Planning episode 1 of 22…")
        #expect(SeasonDownloadPlannerSheet.planningProgressText(done: 21, total: 22)
                == "Planning episode 22 of 22…")
        #expect(SeasonDownloadPlannerSheet.planningProgressText(done: 22, total: 22)
                == "Planning episode 22 of 22…")
        #expect(SeasonDownloadPlannerSheet.planningProgressText(done: 0, total: 0)
                == "Planning each episode…")
    }

    /// B70: the sheet captures its backend once at presentation, like DownloadOptionsSheet, so a
    /// backend switch while it is mounted cannot mint rows under the new backend's identity.
    @Test func sheetCapturesBackendAtPresentation() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let sheet = try String(contentsOf: root.appendingPathComponent(
            "Labstream/Capabilities/Downloads/UI/SeasonDownloadPlannerSheet.swift"), encoding: .utf8)
        #expect(!sheet.contains("appModel.activeBackend"))
        #expect(sheet.contains("init(season: MediaItem, backend: DownloadBackendKind)"))
        let browser = try String(contentsOf: root.appendingPathComponent(
            "Labstream/Shared/UI/ContainerBrowserView.swift"), encoding: .utf8)
        #expect(browser.contains("SeasonDownloadPlannerSheet(season: container, backend:"))
    }

    /// B71: a payload returning one item id twice must not trap the sheet's keyed view state;
    /// the first entry wins.
    @Test func keyedPlannerStateKeepsFirstEntryForDuplicateRatingKey() {
        let keyed = SeasonDownloadPlannerSheet.firstEntryPerKey([
            ("episode-1", "first"), ("episode-2", "other"), ("episode-1", "duplicate"),
        ])
        #expect(keyed == ["episode-1": "first", "episode-2": "other"])
    }

    @Test func resolvedOptionsKeepOneRowPerRatingKey() {
        func option(_ id: String, title: String) -> DownloadItemPlanningOptions {
            DownloadItemPlanningOptions(
                item: MediaItem(ratingKey: id, title: title, type: "episode"),
                original: nil, compatibleRemux: nil, presets: [], probeFailed: false,
                originalStreamableButOfflineUnsupported: false, existingVersions: [])
        }
        let unique = SeasonDownloadPlannerSheet.firstOptionPerRatingKey([
            option("episode-1", title: "A"), option("episode-2", title: "B"),
            option("episode-1", title: "C"),
        ])
        #expect(unique.map(\.item.ratingKey) == ["episode-1", "episode-2"])
        #expect(unique.first?.item.title == "A")
    }
}

// MARK: - SeasonPlanDraftTests

@MainActor
struct SeasonPlanDraftTests {
    @Test func admissionRejectsDeletionReplacementAndPause() throws {
        let original = try #require(DownloadAttemptID(rawValue: "original"))
        let replacement = try #require(DownloadAttemptID(rawValue: "replacement"))
        #expect(SeasonPlanAdmissionAuthority.accepts(expected: original, current: original, status: .queued))
        #expect(!SeasonPlanAdmissionAuthority.accepts(expected: original, current: nil, status: nil))
        #expect(!SeasonPlanAdmissionAuthority.accepts(expected: original, current: replacement, status: .queued))
        #expect(!SeasonPlanAdmissionAuthority.accepts(expected: original, current: original, status: .paused))
        #expect(!SeasonPlanAdmissionAuthority.accepts(expected: nil, current: nil, status: .queued))
    }

    @Test func suspendedAdmissionRejectsDeletedRowAndSkipsDeletedBatchSuccessor() async {
        var exists = true
        var held: CheckedContinuation<Int, Never>?
        let first = Task { @MainActor in
            await SeasonPlanAdmissionAuthority.refresh(isCurrent: { exists }) {
                await withCheckedContinuation { held = $0 }
            }
        }
        while held == nil { await Task.yield() }
        exists = false // Completed deletion while metadata is held.
        held?.resume(returning: 1)
        #expect(await first.value == nil)
        var requestedSuccessor = false
        let next = await SeasonPlanAdmissionAuthority.refresh(isCurrent: { exists }) {
            requestedSuccessor = true
            return 2
        }
        #expect(next == nil)
        #expect(!requestedSuccessor)
        exists = true
        let unchanged = await SeasonPlanAdmissionAuthority.refresh(isCurrent: { exists }) { 3 }
        #expect(unchanged == 3)
    }

    @Test func cancelledResolutionDoesNotPublishPartialOutputOrStartNextEpisode() async {
        var visited: [Int] = []
        let resolution = Task { @MainActor in
            await SeasonPlanResolutionSequence.map(
                indices: [0, 1, 2], elements: [10, 20, 30]) { value in
                    visited.append(value)
                    if value == 20 {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                    return value * 2
                }
        }
        let result = await resolution.value

        #expect(result == nil)
        #expect(visited == [10, 20])
    }

    @Test func activeResolutionPublishesCompleteOrderedOutput() async {
        let result = await SeasonPlanResolutionSequence.map(
            indices: [2, 0], elements: [10, 20, 30]) { $0 * 2 }
        #expect(result == [60, 20])
    }
}
#endif
