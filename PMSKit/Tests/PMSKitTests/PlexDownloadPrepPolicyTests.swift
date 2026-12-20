import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import PMSKit

// MARK: - PlexDownloadRouterTests

@Suite("Plex download router")
struct PlexDownloadRouterTests {
    @Test("Download choices map to Plex intents")
    func choiceIntentMapping() {
        #expect(PlexDownloadRouter.intent(for: .original) == .original)
        #expect(PlexDownloadRouter.intent(for: .existingVersion) == .existingVersion)
        #expect(PlexDownloadRouter.intent(for: .optimize(targetName: "720p 4 Mbps")) ==
            .optimize(targetName: "720p 4 Mbps"))
        #expect(PlexDownloadRouter.intent(for: .optimizeCompatible) == .optimizeCompatible)
    }

    @Test("Original requires a concrete part and an AV preflight before static transfer")
    func originalRequiresPartAndPreflight() {
        #expect(PlexDownloadRouter.initialRoute(intent: .original,
                                                hasPart: false,
                                                compatibleFallbackTarget: "Original") ==
            .missingPart(reason: .noMediaPart))
        #expect(PlexDownloadRouter.initialRoute(intent: .original,
                                                hasPart: true,
                                                compatibleFallbackTarget: "Original") ==
            .preflightOriginal)
    }

    @Test("Existing Plex versions are static downloads that skip original preflight")
    func existingVersionIsStaticOrMissingPart() {
        #expect(PlexDownloadRouter.initialRoute(intent: .existingVersion,
                                                hasPart: false,
                                                compatibleFallbackTarget: "Original") ==
            .missingPart(reason: .noExistingVersionPart))
        #expect(PlexDownloadRouter.initialRoute(intent: .existingVersion,
                                                hasPart: true,
                                                compatibleFallbackTarget: "Original") ==
            .staticExistingVersion)
    }

    @Test("Plex optimize-compatible maps onto the regular optimizer target")
    func compatibleIntentUsesPlexOptimizerFallback() {
        #expect(PlexDownloadRouter.initialRoute(intent: .optimizeCompatible,
                                                hasPart: false,
                                                compatibleFallbackTarget: "Original quality compatible") ==
            .optimize(targetName: "Original quality compatible"))
    }

    @Test("Explicit optimize target is preserved")
    func explicitOptimizeTargetIsPreserved() {
        #expect(PlexDownloadRouter.initialRoute(intent: .optimize(targetName: "720p 4 Mbps"),
                                                hasPart: false,
                                                compatibleFallbackTarget: "Original") ==
            .optimize(targetName: "720p 4 Mbps"))
    }

    @Test("Original preflight failure falls back to optimizer")
    func originalPreflightFallback() {
        #expect(PlexDownloadRouter.routeAfterOriginalPreflight(passed: true,
                                                               fallbackOptimizeTarget: "Original") == .staticOriginal)
        #expect(PlexDownloadRouter.routeAfterOriginalPreflight(passed: false,
                                                               fallbackOptimizeTarget: "Original") == .optimizeFallback(targetName: "Original"))
    }
}

// MARK: - PlexOptimizeCompletionPolicyTests

@Suite("Plex optimize completion policy")
struct PlexOptimizeCompletionPolicyTests {
    @Test("Completed successful queue items are distinct from active and failed work")
    func outcomes() {
        #expect(PlexOptimizeCompletionPolicy.outcome(
            state: "running", successfulCount: 0, failedCount: 0) == .active)
        #expect(PlexOptimizeCompletionPolicy.outcome(
            state: "complete", successfulCount: 1, failedCount: 0) == .succeeded)
        #expect(PlexOptimizeCompletionPolicy.outcome(
            state: "Completed", successfulCount: nil, failedCount: nil) == .succeeded)
        #expect(PlexOptimizeCompletionPolicy.outcome(
            state: "complete", successfulCount: 0, failedCount: 1) == .failed)
    }

    @Test("B42: every state the queue cleanup preserves as completed also completes the poll")
    func sharedCompletedVocabulary() {
        // The cleanup/cancel paths preserve "done" items as completed; the poll must agree, or a
        // "done" job never arms the missing-output grace and waits for the 24 h deadline.
        #expect(PlexOptimizeCompletionPolicy.outcome(
            state: "done", successfulCount: 1, failedCount: 0) == .succeeded)
        for state in BackgroundProcessingItems.completedStates {
            #expect(PlexOptimizeCompletionPolicy.outcome(
                state: state.uppercased(), successfulCount: nil, failedCount: nil) == .succeeded)
            let items = BackgroundProcessingItems(items: [.init(id: "1", title: "t", state: state)])
            #expect(items.staleItemIDs(marker: "t", protectedTitles: []).isEmpty)
        }
        #expect(BackgroundProcessingItems.completedStates
            == PlexOptimizeCompletionPolicy.completedStates)
    }

    @Test("A successful job gets a bounded metadata indexing grace period")
    func indexingGrace() {
        let observed: TimeInterval = 1_000
        #expect(PlexOptimizeCompletionPolicy.missingPartAction(
            outcome: .succeeded,
            firstSuccessObservedAt: observed,
            now: observed + PlexOptimizeCompletionPolicy.metadataIndexingGraceSeconds - 1,
            metadataInspected: true
        ) == .keepPolling)
        #expect(PlexOptimizeCompletionPolicy.missingPartAction(
            outcome: .succeeded,
            firstSuccessObservedAt: observed,
            now: observed + PlexOptimizeCompletionPolicy.metadataIndexingGraceSeconds,
            metadataInspected: true
        ) == .failMissingOutput)
    }

    @Test("The deadline cannot fire on an iteration whose metadata fetch failed")
    func metadataFetchFailureKeepsPolling() {
        let observed: TimeInterval = 1_000
        #expect(PlexOptimizeCompletionPolicy.missingPartAction(
            outcome: .succeeded,
            firstSuccessObservedAt: observed,
            now: observed + PlexOptimizeCompletionPolicy.metadataIndexingGraceSeconds * 10,
            metadataInspected: false
        ) == .keepPolling)
    }

    @Test("Active and failed states do not use the successful indexing deadline")
    func nonSuccessStates() {
        for outcome in [PlexOptimizeCompletionPolicy.Outcome.active, .failed] {
            #expect(PlexOptimizeCompletionPolicy.missingPartAction(
                outcome: outcome, firstSuccessObservedAt: 0, now: 10_000,
                metadataInspected: true) == .keepPolling)
        }
    }
}

// MARK: - PlexOptimizeDeadlinePolicyTests

@Suite("Plex optimize deadline policy")
struct PlexOptimizeDeadlinePolicyTests {
    @Test("Deadline expires exactly at 24 hours and survives arbitrary relaunch checks")
    func deadlineBoundary() {
        let start: TimeInterval = 1_000
        #expect(!PlexOptimizeDeadlinePolicy.isExpired(
            startedAtEpochSeconds: start,
            nowEpochSeconds: start + PlexOptimizeDeadlinePolicy.maximumDurationSeconds - 1))
        #expect(PlexOptimizeDeadlinePolicy.isExpired(
            startedAtEpochSeconds: start,
            nowEpochSeconds: start + PlexOptimizeDeadlinePolicy.maximumDurationSeconds))
    }

    @Test("Future clock corrections do not immediately expire; invalid timestamps fail closed")
    func clockEdges() {
        #expect(!PlexOptimizeDeadlinePolicy.isExpired(
            startedAtEpochSeconds: 2_000, nowEpochSeconds: 1_000))
        #expect(PlexOptimizeDeadlinePolicy.isExpired(
            startedAtEpochSeconds: .nan, nowEpochSeconds: 1_000))
    }
}

// MARK: - PlexOptimizePollHealthPolicyTests

@Suite("Plex optimize poll health policy")
struct PlexOptimizePollHealthPolicyTests {

    @Test("Success resets counters and the emitted-bucket watermark")
    func successResets() {
        var state = PlexOptimizePollHealthPolicy.State(consecutiveFailures: 42,
                                                       consecutiveAuthRejections: 2,
                                                       lastEmittedBucket: "30-99")
        #expect(PlexOptimizePollHealthPolicy.register(.success, state: &state) == .none)
        #expect(state == PlexOptimizePollHealthPolicy.State())
    }

    @Test("Auth rejections go terminal only after the consecutive budget")
    func authBudget() {
        var state = PlexOptimizePollHealthPolicy.State()
        #expect(PlexOptimizePollHealthPolicy.register(.authRejected, state: &state) == .none)
        #expect(PlexOptimizePollHealthPolicy.register(.authRejected, state: &state) == .none)
        #expect(PlexOptimizePollHealthPolicy.register(.authRejected, state: &state) == .failAuthDead)
    }

    @Test("A success between auth rejections resets the auth budget")
    func authBudgetResetOnSuccess() {
        var state = PlexOptimizePollHealthPolicy.State()
        _ = PlexOptimizePollHealthPolicy.register(.authRejected, state: &state)
        _ = PlexOptimizePollHealthPolicy.register(.authRejected, state: &state)
        _ = PlexOptimizePollHealthPolicy.register(.success, state: &state)
        #expect(PlexOptimizePollHealthPolicy.register(.authRejected, state: &state) == .none)
        #expect(state.consecutiveAuthRejections == 1)
    }

    @Test("Generic failures never trip the auth budget")
    func genericFailuresDoNotTerminate() {
        var state = PlexOptimizePollHealthPolicy.State()
        for _ in 0..<50 {
            #expect(PlexOptimizePollHealthPolicy.register(.failure, state: &state) != .failAuthDead)
        }
        // A failure run also clears partial auth-rejection credit.
        _ = PlexOptimizePollHealthPolicy.register(.authRejected, state: &state)
        #expect(state.consecutiveAuthRejections == 1)
    }

    @Test("Unreachable diagnostic is emitted once per bucket, not every poll")
    func bucketedEmission() {
        var state = PlexOptimizePollHealthPolicy.State()
        var emissions: [(bucket: String, count: Int)] = []
        for _ in 0..<120 {
            if case .emitUnreachable(let bucket, let count) =
                PlexOptimizePollHealthPolicy.register(.failure, state: &state) {
                emissions.append((bucket, count))
            }
        }
        #expect(emissions.map(\.bucket) == ["3-9", "10-29", "30-99", "100-299"])
        #expect(emissions.map(\.count) == [3, 10, 30, 100])
    }

    @Test("Recovery then re-degradation re-emits from the first bucket")
    func reemitAfterRecovery() {
        var state = PlexOptimizePollHealthPolicy.State()
        for _ in 0..<5 { _ = PlexOptimizePollHealthPolicy.register(.failure, state: &state) }
        _ = PlexOptimizePollHealthPolicy.register(.success, state: &state)
        var reEmitted: String?
        for _ in 0..<3 {
            if case .emitUnreachable(let bucket, _) =
                PlexOptimizePollHealthPolicy.register(.failure, state: &state) {
                reEmitted = bucket
            }
        }
        #expect(reEmitted == "3-9")
    }

    @Test("Failure buckets are log-scaled with a floor of 3")
    func bucketBoundaries() {
        #expect(PlexOptimizePollHealthPolicy.failureBucket(0) == nil)
        #expect(PlexOptimizePollHealthPolicy.failureBucket(2) == nil)
        #expect(PlexOptimizePollHealthPolicy.failureBucket(3) == "3-9")
        #expect(PlexOptimizePollHealthPolicy.failureBucket(9) == "3-9")
        #expect(PlexOptimizePollHealthPolicy.failureBucket(10) == "10-29")
        #expect(PlexOptimizePollHealthPolicy.failureBucket(299) == "100-299")
        #expect(PlexOptimizePollHealthPolicy.failureBucket(1000) == "1000+")
    }
}

// MARK: - DecisionResponseDownloadTests

// `playsWholeFileDirectly` (offline-download redesign): STRICTER than `savesVideoEncode`.
// True only when PMS plays the WHOLE file as-is (so the original file can be downloaded).
// Direct Stream (copy video / transcode audio) is NOT enough — it would need a rendered file.

@Test func wholeFileDirectViaMdeCode1000() throws {
    // Live shape: mdeDecisionCode 1000 + Part decision "directplay", per-stream nil.
    let json = """
    {"MediaContainer":{"mdeDecisionCode":1000,"mdeDecisionText":"Direct play OK.",
       "Metadata":[{"Media":[{"Part":[{"decision":"directplay","Stream":[
         {"streamType":1},{"streamType":2}
       ]}]}]}]
    }}
    """.data(using: .utf8)!
    let r = try JSONDecoder().decode(DecisionResponse.self, from: json)
    #expect(r.playsWholeFileDirectly == true)
    #expect(r.savesVideoEncode == true)        // regression guard: unchanged
}

@Test func wholeFileDirectViaGeneralCode1000() throws {
    let json = """
    {"MediaContainer":{"generalDecisionCode":1000,"generalDecisionText":"Direct Play"}}
    """.data(using: .utf8)!
    let r = try JSONDecoder().decode(DecisionResponse.self, from: json)
    #expect(r.decision == .directPlay)
    #expect(r.playsWholeFileDirectly == true)
}

@Test func wholeFileDirectViaPartDirectplayWithSpaces() throws {
    let json = """
    {"MediaContainer":{"Metadata":[{"Media":[{"Part":[{"decision":"Direct Play"}]}]}]}}
    """.data(using: .utf8)!
    let r = try JSONDecoder().decode(DecisionResponse.self, from: json)
    #expect(r.playsWholeFileDirectly == true)
}

@Test func directStreamDoesNotPlayWholeFileDirectly() throws {
    // Copy video / transcode audio: savesVideoEncode true, but NOT a whole-file direct play,
    // so a download must render a file (optimizer), not pull the original.
    let json = """
    {"MediaContainer":{"generalDecisionCode":1001,
       "mdeDecisionText":"Convert to HLS, copy video, transcode audio",
       "Metadata":[{"Media":[{"Part":[{"decision":"transcode","Stream":[
         {"streamType":1,"decision":"copy"},
         {"streamType":2,"decision":"transcode"}
       ]}]}]}]
    }}
    """.data(using: .utf8)!
    let r = try JSONDecoder().decode(DecisionResponse.self, from: json)
    #expect(r.savesVideoEncode == true)            // unchanged
    #expect(r.playsWholeFileDirectly == false)     // stricter
}

@Test func partLevelCopyDoesNotPlayWholeFileDirectly() throws {
    // Remux (part "copy"): saves the video encode, but is NOT a byte-for-byte original.
    let json = """
    {"MediaContainer":{"generalDecisionCode":1001,
       "Metadata":[{"Media":[{"Part":[{"decision":"copy"}]}]}]}}
    """.data(using: .utf8)!
    let r = try JSONDecoder().decode(DecisionResponse.self, from: json)
    #expect(r.savesVideoEncode == true)
    #expect(r.playsWholeFileDirectly == false)
}

@Test func fullTranscodeDoesNotPlayWholeFileDirectly() throws {
    let json = """
    {"MediaContainer":{"generalDecisionCode":1001,
       "Metadata":[{"Media":[{"Part":[{"decision":"transcode","Stream":[
         {"streamType":1,"decision":"transcode"},
         {"streamType":2,"decision":"transcode"}
       ]}]}]}]
    }}
    """.data(using: .utf8)!
    let r = try JSONDecoder().decode(DecisionResponse.self, from: json)
    #expect(r.playsWholeFileDirectly == false)
    #expect(r.savesVideoEncode == false)
}

// MARK: - CompatibleRemuxRequestTests

// Request-shape tests for the #83 "Original quality (compatible)" remux download lane.

@Suite("Compatible-remux download requests")
struct CompatibleRemuxRequestTests {
    // Deliberately no `/emby` base path (differs from TestFixtures.embyServer).
    private let embyServer = URL(string: "https://emby.example.test")!

    @Test func jellyfinRemuxRequestEnablesVideoStreamCopyForHEVC() throws {
        let req = try JellyfinLibrary.compatibleRemuxDownloadRequest(
            server: TestFixtures.jellyfinServer, token: "tok", identity: TestFixtures.jellyfinIdentity,
            itemId: "item-1", mediaSourceId: "src-9",
            videoCodec: "hevc", copyAudio: false, playSessionId: "ps-1")
        let q = try queryMap(req)

        #expect(try #require(req.url).path == "/base/Videos/item-1/stream.mp4")
        #expect(q["static"] == "false")
        #expect(q["container"] == "mp4")
        #expect(q["videoCodec"] == "hevc,h264")       // source codec listed first → server can copy
        #expect(q["audioCodec"] == "aac")             // no copy intent → plain AAC target
        #expect(q["maxAudioChannels"] == nil)         // no cap — it forced 5.1 downmixes of copyable 7.1
        #expect(q["allowVideoStreamCopy"] == "true")
        #expect(q["allowAudioStreamCopy"] == "false") // DTS-class source → transcode audio
        #expect(q["enableAutoStreamCopy"] == "true")
        #expect(q["mediaSourceId"] == "src-9")
        #expect(q["playSessionId"] == "ps-1")
        // token rides in the Authorization header, never the stored URL
        #expect(req.value(forHTTPHeaderField: "Authorization")?.contains("Token=\"tok\"") == true)
        #expect(!(req.url?.absoluteString.contains("tok") ?? true))
    }

    @Test func jellyfinRemuxRequestCopiesAudioWhenCompatible() throws {
        let req = try JellyfinLibrary.compatibleRemuxDownloadRequest(
            server: TestFixtures.jellyfinServer, token: "tok", identity: TestFixtures.jellyfinIdentity,
            itemId: "item-1", mediaSourceId: nil,
            videoCodec: "h264", audioCodec: "eac3", copyAudio: true)
        let q = try queryMap(req)
        #expect(q["videoCodec"] == "h264")            // already h264 → no alias suffix
        // Source codec listed first — copy only engages when the source codec is in the
        // requested list (aac alone silently re-encoded ac3/eac3 to AAC).
        #expect(q["audioCodec"] == "eac3,aac")
        #expect(q["allowAudioStreamCopy"] == "true")
        #expect(q["mediaSourceId"] == nil)
    }

    @Test func jellyfinRemuxRequestKeepsPlainAACTargetWhenSourceCodecUnknown() throws {
        let req = try JellyfinLibrary.compatibleRemuxDownloadRequest(
            server: TestFixtures.jellyfinServer, token: "tok", identity: TestFixtures.jellyfinIdentity,
            itemId: "item-1", mediaSourceId: nil,
            videoCodec: "h264", audioCodec: nil, copyAudio: true)
        let q = try queryMap(req)
        #expect(q["audioCodec"] == "aac")
    }

    @Test func embyRemuxRequestEnablesVideoStreamCopyAndCarriesPlaySession() throws {
        let req = try EmbyLibrary.compatibleRemuxDownloadRequest(
            server: embyServer, token: "tok", identity: TestFixtures.embyIdentity, userId: "user-1",
            itemId: "item-1", mediaSourceId: "src-9", playSessionId: "ps-1",
            videoCodec: "hevc", audioCodec: "ac3", copyAudio: true, audioBitrate: 192_000)
        let q = try queryMap(req)

        #expect(try #require(req.url).path == "/videos/item-1/stream.mp4")
        #expect(q["Static"] == "false")
        #expect(q["VideoCodec"] == "hevc,h264")
        #expect(q["AudioCodec"] == "ac3,aac")         // source codec listed first → server can copy
        #expect(q["AllowVideoStreamCopy"] == "true")
        #expect(q["AllowAudioStreamCopy"] == "true")
        #expect(q["EnableAutoStreamCopy"] == "true")
        #expect(q["PlaySessionId"] == "ps-1")          // required — Emby 400s without it
        #expect(q["MediaSourceId"] == "src-9")
        #expect(q["api_key"] == "tok")
        #expect(req.value(forHTTPHeaderField: "Authorization") != nil)
    }
}
