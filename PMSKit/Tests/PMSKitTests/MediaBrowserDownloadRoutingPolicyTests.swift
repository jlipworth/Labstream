import Foundation
import Testing
@testable import PMSKit

// MARK: - JellyfinDownloadRouterTests

@Suite("Jellyfin download router")
struct JellyfinDownloadRouterTests {
    @Test("Download choices map to Jellyfin intents")
    func choiceIntentMapping() {
        #expect(JellyfinDownloadRouter.intent(for: .original) == .original)
        #expect(JellyfinDownloadRouter.intent(for: .existingVersion) == .original)
        #expect(JellyfinDownloadRouter.intent(for: .optimize(targetName: "720p 4 Mbps")) == .transcode)
        #expect(JellyfinDownloadRouter.intent(for: .optimizeCompatible) == .compatible)
    }

    @Test("Intents route with the expected transfer semantics", arguments: [
        // Original and existing-version intents stay static/range-resumable.
        (.original, "hevc", "truehd", "mkv", .staticOriginal, false, true),
        // Explicit transcode preset is live-forward.
        (.transcode, "h264", "aac", "mp4", .transcode, true, false),
        // Compatible intent uses remux when source video can be copied.
        (.compatible, "hevc", "aac", "mkv", .compatibleRemux, true, false),
        // Compatible intent falls back to transcode when video cannot be copied.
        (.compatible, "mpeg2video", "aac", "mpeg", .transcode, true, false),
    ] as [(JellyfinDownloadRouter.Intent, String, String, String,
           JellyfinDownloadRouter.Route, Bool, Bool)])
    func routeSemantics(intent: JellyfinDownloadRouter.Intent,
                        videoCodec: String,
                        audioCodec: String,
                        container: String,
                        expectedRoute: JellyfinDownloadRouter.Route,
                        isLiveForwardOnly: Bool,
                        usesByteRangeCheckpoint: Bool) {
        let route = JellyfinDownloadRouter.route(intent: intent,
                                                 videoCodec: videoCodec,
                                                 audioCodec: audioCodec,
                                                 container: container)
        #expect(route == expectedRoute)
        #expect(route.isLiveForwardOnly == isLiveForwardOnly)
        #expect(route.usesByteRangeCheckpoint == usesByteRangeCheckpoint)
    }

    @Test("Routes expose stable diagnostic labels")
    func diagnosticLabels() {
        #expect(JellyfinDownloadRouter.Route.staticOriginal.diagnosticLabel == "static_original")
        #expect(JellyfinDownloadRouter.Route.compatibleRemux.diagnosticLabel == "compatible_remux")
        #expect(JellyfinDownloadRouter.Route.transcode.diagnosticLabel == "transcode")
    }

    @Test("Compatible decision carries stream-copy eligibility for request building")
    func compatibleDecisionCarriesEligibility() {
        let decision = JellyfinDownloadRouter.compatibleDecision(videoCodec: "h265",
                                                                 audioCodec: "truehd",
                                                                 container: "mkv")
        #expect(decision.route == .compatibleRemux)
        #expect(decision.isRemux)
        #expect(decision.eligibility.videoCodec == "hevc")
        #expect(decision.eligibility.copiesVideo)
        #expect(!decision.eligibility.copiesAudio)
    }
}

// MARK: - JellyfinDownloadSourcePlanTests

@Suite("Jellyfin download source plan")
struct JellyfinDownloadSourcePlanTests {
    @Test("Static originals are range resumable and source-sized")
    func staticOriginal() {
        let plan = JellyfinDownloadSourcePlan.staticOriginal(sourcePartBytes: 1_234)
        #expect(plan.route == .staticOriginal)
        #expect(plan.expectedBytes == 1_234)
        #expect(plan.playSessionID == nil)
        #expect(plan.mediaSourceID == nil)
        #expect(plan.metadataLaneOverride == nil)
        #expect(plan.route.usesByteRangeCheckpoint)
    }

    @Test("Bitrate transcodes are forward-only and estimated from profile")
    func transcode() {
        let profile = DownloadPresetPolicy.jellyfinTranscodeProfile(named: "720p 4 Mbps")
        let plan = JellyfinDownloadSourcePlan.transcode(decision: decision(videoCodec: "hevc", audioCodec: "dts", container: "mkv"),
                                                        durationMs: 10_000,
                                                        profile: profile)
        #expect(plan.route == .transcode)
        #expect(plan.route.isLiveForwardOnly)
        #expect(plan.expectedBytes == TranscodeSizeEstimator.bytes(durationMs: 10_000,
                                                                   videoBitrateBps: 4_000_000))
        #expect(plan.mediaSourceID == "source-1")
        #expect(plan.playSessionID == "play-1")
        #expect(plan.metadataLaneOverride == nil)
    }

    @Test("Compatible copyable sources stay remux and source-sized")
    func compatibleRemux() throws {
        let plan = JellyfinDownloadSourcePlan.compatible(decision: decision(videoCodec: "hevc",
                                                                            audioCodec: "aac",
                                                                            container: "mkv",
                                                                            size: 4_321),
                                                         sourcePartBytes: 1_234,
                                                         durationMs: 10_000,
                                                         fallbackProfile: DownloadPresetPolicy.jellyfinTranscodeProfile(named: "1080p 8 Mbps"))
        #expect(plan.route == .compatibleRemux)
        #expect(plan.isCompatibleRemux)
        #expect(plan.expectedBytes == 4_321)
        #expect(plan.metadataLaneOverride == nil)
        let eligibility = try #require(plan.compatibleEligibility)
        #expect(eligibility.videoCodec == "hevc")
        #expect(eligibility.copiesAudio)
    }

    @Test("Compatible unsafe sources fall back to transcode and restamp metadata lane")
    func compatibleFallbackTranscode() {
        let plan = JellyfinDownloadSourcePlan.compatible(decision: decision(videoCodec: "mpeg2video",
                                                                            audioCodec: "aac",
                                                                            container: "mpeg"),
                                                         sourcePartBytes: 1_234,
                                                         durationMs: 10_000,
                                                         fallbackProfile: DownloadPresetPolicy.jellyfinTranscodeProfile(named: "1080p 8 Mbps"))
        #expect(plan.route == .transcode)
        #expect(plan.expectedBytes == TranscodeSizeEstimator.bytes(durationMs: 10_000,
                                                                   videoBitrateBps: 8_000_000))
        #expect(plan.metadataLaneOverride == .optimize)
        #expect(plan.metadataOptimizeTargetNameOverride == DownloadPresetPolicy.jellyfinDefaultDownloadPreset)
        #expect(plan.compatibleEligibility?.isEligible == false)
    }

    private func decision(videoCodec: String?,
                          audioCodec: String?,
                          container: String?,
                          size: Int? = nil) -> JellyfinDownloadPlaybackDecision {
        JellyfinDownloadPlaybackDecision(playSessionId: "play-1",
                                         mediaSourceId: "source-1",
                                         supportsDirectPlay: false,
                                         supportsDirectStream: true,
                                         transcodingURL: nil,
                                         size: size,
                                         container: container,
                                         bitrate: nil,
                                         videoCodec: videoCodec,
                                         audioCodec: audioCodec,
                                         transcodeReasons: [])
    }
}

// MARK: - EmbyConvertPollHealthPolicyTests

@Suite("Emby convert poll health policy")
struct EmbyConvertPollHealthPolicyTests {
    @Test("Persistent failures become terminal only at the consecutive budget")
    func persistentBudget() {
        var state = EmbyConvertPollHealthPolicy.State()
        for _ in 1..<EmbyConvertPollHealthPolicy.consecutiveFailureBudget {
            #expect(EmbyConvertPollHealthPolicy.registerFailure(state: &state) == .keepPolling)
        }
        #expect(EmbyConvertPollHealthPolicy.registerFailure(state: &state) == .failPersistent)
        #expect(state.consecutiveFailures == EmbyConvertPollHealthPolicy.consecutiveFailureBudget)
    }

    @Test("One successful status response resets the consecutive failure run")
    func successResets() {
        var state = EmbyConvertPollHealthPolicy.State(consecutiveFailures: 59)
        EmbyConvertPollHealthPolicy.registerSuccess(state: &state)
        #expect(state == EmbyConvertPollHealthPolicy.State())
        #expect(EmbyConvertPollHealthPolicy.registerFailure(state: &state) == .keepPolling)
    }
}

// MARK: - EmbyDownloadKeepalivePolicyTests

@Suite("Emby download keepalive policy")
struct EmbyDownloadKeepalivePolicyTests {
    private func record(backend: DownloadBackendKind = .emby,
                        lane: DownloadLane = .compatibleRemux,
                        status: DownloadStatus = .downloading,
                        playSessionID: String? = " psid ",
                        mediaSourceID: String? = " source ") -> DownloadRecord {
        TestDownloadFixtures.record(
            ratingKey: "\(backend.rawValue):item-1", title: "Title", status: status,
            metadata: TestDownloadFixtures.metadata(
                ratingKey: "item-1", title: "Title", duration: 12_000,
                backendKind: backend, mediaSourceID: mediaSourceID,
                playSessionID: playSessionID, downloadLane: lane,
                resumeMode: lane == .original ? .staticByteRange : .liveForwardOnly))
    }

    @Test("Only active Emby compatible remux rows are candidates")
    func eligibility() throws {
        let candidate = try #require(EmbyDownloadKeepalivePolicy.candidate(
            for: record(), hasExistingTask: false))
        #expect(candidate.ratingKey == "emby:item-1")
        #expect(candidate.playSessionID == "psid")

        #expect(EmbyDownloadKeepalivePolicy.candidate(
            for: record(lane: .original), hasExistingTask: false) == nil)
        #expect(EmbyDownloadKeepalivePolicy.candidate(
            for: record(lane: .optimize), hasExistingTask: false) == nil)
        #expect(EmbyDownloadKeepalivePolicy.candidate(
            for: record(backend: .jellyfin), hasExistingTask: false) == nil)
        #expect(EmbyDownloadKeepalivePolicy.candidate(
            for: record(status: .complete), hasExistingTask: false) == nil)
        #expect(EmbyDownloadKeepalivePolicy.candidate(
            for: record(), hasExistingTask: true) == nil)
    }

    @Test("Missing persisted session identity fails closed")
    func missingIdentity() {
        #expect(EmbyDownloadKeepalivePolicy.candidate(
            for: record(playSessionID: " "), hasExistingTask: false) == nil)
        // Ping-only keepalive does not require source identity; this keeps pre-migration/relaunch
        // rows alive without inventing a media source or changing playback position.
        #expect(EmbyDownloadKeepalivePolicy.candidate(
            for: record(mediaSourceID: nil), hasExistingTask: false) != nil)
    }

    @Test("Only the current keepalive generation removes its dictionary slot")
    func generationSafeRemoval() {
        let old = UUID()
        let replacement = UUID()
        #expect(EmbyDownloadKeepalivePolicy.shouldRemoveTask(
            completingGeneration: replacement, currentGeneration: replacement))
        #expect(!EmbyDownloadKeepalivePolicy.shouldRemoveTask(
            completingGeneration: old, currentGeneration: replacement))
        #expect(!EmbyDownloadKeepalivePolicy.shouldRemoveTask(
            completingGeneration: old, currentGeneration: nil))
    }

    @Test("Auth quarantine suppresses only the rejected session generation")
    func authQuarantine() {
        #expect(EmbyDownloadKeepalivePolicy.authQuarantineAction(
            quarantinedGeneration: nil, currentGeneration: "session-a") == .none)
        #expect(EmbyDownloadKeepalivePolicy.authQuarantineAction(
            quarantinedGeneration: "session-a", currentGeneration: "session-a") == .suppress)
        #expect(EmbyDownloadKeepalivePolicy.authQuarantineAction(
            quarantinedGeneration: "session-a", currentGeneration: "session-b") == .clear)
    }

    @Test("Known persisted user must match; legacy missing user remains best effort")
    func persistedUserOwnership() {
        #expect(EmbyDownloadKeepalivePolicy.matchesPersistedUser(nil, currentUserID: "new-user"))
        #expect(EmbyDownloadKeepalivePolicy.matchesPersistedUser(" ", currentUserID: nil))
        #expect(EmbyDownloadKeepalivePolicy.matchesPersistedUser(
            " user-a ", currentUserID: "user-a"))
        #expect(!EmbyDownloadKeepalivePolicy.matchesPersistedUser(
            "user-a", currentUserID: "user-b"))
        #expect(!EmbyDownloadKeepalivePolicy.matchesPersistedUser(
            "user-a", currentUserID: nil))
    }
}

// MARK: - EmbyDownloadRoutePlanTests

@Suite("Emby download route plan")
struct EmbyDownloadRoutePlanTests {
    @Test("Non-transcode routes start transfer with correct session and range semantics")
    func transferRoutes() {
        #expect(EmbyDownloadRoutePlan.action(route: .original, choice: .optimize(targetName: "720p 4 Mbps")) == .startTransfer)
        #expect(EmbyDownloadRoutePlan.action(route: .compatibleRemux, choice: .optimizeCompatible) == .startTransfer)
        #expect(!EmbyDownloadRoutePlan.useServerSession(for: .original))
        #expect(EmbyDownloadRoutePlan.usesByteRangeCheckpoint(for: .original))
        #expect(EmbyDownloadRoutePlan.useServerSession(for: .compatibleRemux))
        #expect(!EmbyDownloadRoutePlan.usesByteRangeCheckpoint(for: .compatibleRemux))
    }

    @Test("Live transcode routes reroute optimizer choices into persistent convert jobs")
    func transcodeReroutesConvert() {
        #expect(EmbyDownloadRoutePlan.action(route: .transcode,
                                            choice: .optimize(targetName: "720p 4 Mbps"))
            == .rerouteConvert(targetName: "720p 4 Mbps"))
        #expect(EmbyDownloadRoutePlan.action(route: .transcode,
                                            choice: .optimizeCompatible)
            == .rerouteConvert(targetName: DownloadPresetPolicy.jellyfinDefaultDownloadPreset))
    }

    @Test("Static-only choices fail closed when they negotiate live transcode")
    func staticOnlyFailures() {
        #expect(EmbyDownloadRoutePlan.action(route: .transcode,
                                            choice: .existingVersion)
            == .fail(.convertedNotDirectlyDownloadable))
        #expect(EmbyDownloadRoutePlan.action(route: .transcode,
                                            choice: .original)
            == .fail(.originalNotDirectlyDownloadable))
        #expect(EmbyDownloadRoutePlan.FailureReason.convertedNotDirectlyDownloadable.userMessage
            == "Converted source not directly downloadable.")
        #expect(EmbyDownloadRoutePlan.FailureReason.originalNotDirectlyDownloadable.userMessage
            == "Original source no longer directly downloadable.")
    }

    @Test("Choice labels preserve route-specific user-visible semantics")
    func choiceLabels() {
        #expect(EmbyDownloadRoutePlan.diagnosticChoiceLabel(route: .original,
                                                           choice: .existingVersion,
                                                           choiceLabel: "existing_version") == "original")
        #expect(EmbyDownloadRoutePlan.diagnosticChoiceLabel(route: .compatibleRemux,
                                                           choice: .optimizeCompatible,
                                                           choiceLabel: "optimize_compatible") == "optimize_compatible")
        #expect(EmbyDownloadRoutePlan.diagnosticChoiceLabel(route: .transcode,
                                                           choice: .optimize(targetName: "720p 4 Mbps"),
                                                           choiceLabel: "optimize:720p 4 Mbps") == "optimize:720p 4 Mbps")
    }
}

// MARK: - EmbyDownloadSourceIdentityPolicyTests

@Suite("Emby download source identity policy")
struct EmbyDownloadSourceIdentityPolicyTests {
    @Test("Explicit source overrides require an exact PlaybackInfo decision match")
    func explicitOverride() {
        #expect(EmbyDownloadSourceIdentityPolicy.accepts(
            explicitOverride: "converted-v2", decidedMediaSourceID: "converted-v2"))
        #expect(!EmbyDownloadSourceIdentityPolicy.accepts(
            explicitOverride: "converted-v2", decidedMediaSourceID: "original"))
        #expect(!EmbyDownloadSourceIdentityPolicy.accepts(
            explicitOverride: "converted-v2", decidedMediaSourceID: ""))
    }

    @Test("Ordinary negotiation may use the server-selected source")
    func ordinaryNegotiation() {
        #expect(EmbyDownloadSourceIdentityPolicy.accepts(
            explicitOverride: nil, decidedMediaSourceID: "server-choice"))
        #expect(EmbyDownloadSourceIdentityPolicy.accepts(
            explicitOverride: "", decidedMediaSourceID: "server-choice"))
    }
}
