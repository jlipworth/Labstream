import Foundation

// MARK: - PlexDownloadRouter

/// Pure Plex download-route decisions.
///
/// The app layer still owns AVFoundation preflight, metadata mutation, storage checks,
/// side-cache work, and URLSession startup. This helper only names the Plex-specific
/// route shape so `DownloadManager+Plex` does not encode every branch inline.
public enum PlexDownloadRouter {
    public enum Intent: Equatable, Sendable {
        case original
        case existingVersion
        case optimize(targetName: String)
        case optimizeCompatible
    }

    public enum MissingPartReason: String, Equatable, Sendable {
        case noMediaPart = "no_media_part"
        case noExistingVersionPart = "no_existing_version_part"
    }

    public enum InitialRoute: Equatable, Sendable {
        /// True original needs the app's AVFoundation source preflight before static transfer.
        case preflightOriginal
        /// User-selected Plex server version: static transfer, no original preflight, no optimizer.
        case staticExistingVersion
        /// Plex optimizer lane with the server's target name.
        case optimize(targetName: String)
        /// Static lanes need a concrete `Part`; report the legacy diagnostic reason when absent.
        case missingPart(reason: MissingPartReason)
    }

    public enum OriginalPreflightRoute: Equatable, Sendable {
        case staticOriginal
        case optimizeFallback(targetName: String)
    }

    public static func intent(for choice: DownloadIntentChoice) -> Intent {
        switch choice {
        case .original:
            return .original
        case .existingVersion:
            return .existingVersion
        case .optimize(let targetName):
            return .optimize(targetName: targetName)
        case .optimizeCompatible:
            return .optimizeCompatible
        }
    }

    public static func initialRoute(intent: Intent,
                                    hasPart: Bool,
                                    compatibleFallbackTarget: String) -> InitialRoute {
        switch intent {
        case .original:
            return hasPart ? .preflightOriginal : .missingPart(reason: .noMediaPart)
        case .existingVersion:
            return hasPart ? .staticExistingVersion : .missingPart(reason: .noExistingVersionPart)
        case .optimize(let targetName):
            return .optimize(targetName: targetName)
        case .optimizeCompatible:
            // Plex has no Jellyfin/Emby-style compatible-remux download lane. Its compatible
            // output is represented by the normal optimized-version target.
            return .optimize(targetName: compatibleFallbackTarget)
        }
    }

    public static func routeAfterOriginalPreflight(passed: Bool,
                                                   fallbackOptimizeTarget: String) -> OriginalPreflightRoute {
        passed ? .staticOriginal : .optimizeFallback(targetName: fallbackOptimizeTarget)
    }
}

// MARK: - JellyfinDownloadRouter

/// Pure route classifier for Jellyfin offline downloads.
///
/// Jellyfin differs from Emby: `.original` is a static stream request built directly from the item
/// and MediaSource id, while `.optimize` / `.optimizeCompatible` use a server-minted PlaybackInfo
/// session and a live-forward MP4 stream. Keep this router deliberately small so request building,
/// PlaySession keepalive, and fallback side effects stay in the Jellyfin backend adapter.
public enum JellyfinDownloadRouter {
    public enum Intent: Sendable, Equatable {
        /// Byte-for-byte static stream. `.existingVersion` is accepted as this same intent because
        /// Plex-only existing versions are not normally offered for Jellyfin, but retry code still
        /// needs an exhaustive mapping.
        case original
        /// Explicit bitrate/resolution preset.
        case transcode
        /// Original-quality compatible MP4 request: copy source video when safe, otherwise transcode.
        case compatible
    }

    public enum Route: String, Sendable, Equatable {
        /// Static original stream; range-resumable and network-bound.
        case staticOriginal
        /// Live remux stream that copies the source video into MP4; forward-only.
        case compatibleRemux
        /// Live h264/aac MP4 transcode; forward-only.
        case transcode

        public var isLiveForwardOnly: Bool {
            switch self {
            case .staticOriginal:
                return false
            case .compatibleRemux, .transcode:
                return true
            }
        }

        public var usesByteRangeCheckpoint: Bool {
            !isLiveForwardOnly
        }

        public var diagnosticLabel: String {
            switch self {
            case .staticOriginal:
                return "static_original"
            case .compatibleRemux:
                return "compatible_remux"
            case .transcode:
                return "transcode"
            }
        }
    }

    public struct CompatibleDecision: Sendable, Equatable {
        public let route: Route
        public let eligibility: CompatibleRemuxEligibility

        public var isRemux: Bool { route == .compatibleRemux }
    }

    public static func intent(for choice: DownloadIntentChoice) -> Intent {
        switch choice {
        case .original, .existingVersion:
            // `.existingVersion` is a Plex-only UI lane; retry code can still map it safely to
            // Jellyfin's static-original route if it reaches this backend.
            return .original
        case .optimize:
            return .transcode
        case .optimizeCompatible:
            return .compatible
        }
    }

    public static func route(intent: Intent,
                             videoCodec: String?,
                             audioCodec: String?,
                             container: String?) -> Route {
        switch intent {
        case .original:
            return .staticOriginal
        case .transcode:
            return .transcode
        case .compatible:
            return compatibleDecision(videoCodec: videoCodec,
                                      audioCodec: audioCodec,
                                      container: container).route
        }
    }

    public static func compatibleDecision(videoCodec: String?,
                                          audioCodec: String?,
                                          container: String?) -> CompatibleDecision {
        let eligibility = OfflineDownloadDecision.compatibleRemuxEligibility(
            videoCodec: videoCodec,
            audioCodec: audioCodec,
            sourceContainer: container)
        return CompatibleDecision(route: eligibility.isEligible ? .compatibleRemux : .transcode,
                                  eligibility: eligibility)
    }
}

// MARK: - EmbyDownloadRouter

/// Pure, testable route classifier for an Emby download (GH #135 Stage 5 enabler, extracted from
/// `DownloadManager.downloadEmby`). It maps the user's download *intent* and the server's
/// AUTHORITATIVE negotiated PlaybackInfo verdict onto one of three transfer routes. Privacy-safe —
/// it reads only codec/container tokens and the negotiated direct-play flag.
///
/// The #112 (`.existingVersion`) / #126 (Emby existing-version reuse) / #83 (compatible remux)
/// routing semantics are load-bearing and were previously inlined and untested; they are now pinned
/// by `EmbyDownloadRouterTests`.
public enum EmbyDownloadRouter {
    /// What the user asked for, collapsed to the three classes the router distinguishes. The app's
    /// `DownloadChoice` maps `.original` → `.original`, `.existingVersion` → `.existingVersion`,
    /// `.optimizeCompatible` → `.compatible`, and `.optimize` → `.transcode`.
    public enum Intent: Sendable, Equatable {
        /// A user/source `.original`: download byte-for-byte ONLY when Emby negotiates direct-play AND
        /// the container is locally playable. A user-original has no server-rendered guarantee, so the
        /// direct-play verdict is the safety net against silently downloading a non-playable source.
        case original
        /// A #126 existing-version / convert-reuse handoff: the source is a PRE-RENDERED file we GET
        /// byte-for-byte (static download), so eligibility is purely "can AVFoundation play this local
        /// container+codec" (mirrors Plex's `existingVersionPlayableOffline` / #125) — NOT Emby's
        /// streaming `supportsDirectPlay` verdict, which it returns false for even a clean mp4/h264
        /// converted file (observed live, Emby 4.9; that false verdict used to silently kill the
        /// convert→download handoff).
        case existingVersion
        /// #83 "Original quality (compatible)": honour the remux lane when the source video is
        /// stream-copy eligible, otherwise transcode.
        case compatible
        /// An explicit optimize preset always forces the transcode lane.
        case transcode
    }

    /// The chosen transfer route against the negotiated verdict.
    public enum Route: String, Sendable, Equatable {
        /// Byte-for-byte static download of a directly-playable file (range-resumable).
        case original
        /// #83 server-side remux that COPIES the original video into MP4 (forward-only).
        case compatibleRemux
        /// Forced h264/aac re-encode — a live, forward-only transcode. The caller reroutes this to
        /// the convert-then-download lane for `.optimize`/`.optimizeCompatible`, and fails it for
        /// `.original`/`.existingVersion` (those must stay byte-for-byte resumable).
        case transcode
    }

    public static func intent(for choice: DownloadIntentChoice) -> Intent {
        switch choice {
        case .original:
            return .original
        case .existingVersion:
            return .existingVersion
        case .optimizeCompatible:
            return .compatible
        case .optimize:
            return .transcode
        }
    }

    /// The negotiated-container gate: AVFoundation can open the downloaded result as a standalone
    /// local file when the raw source part is already locally playable OR the server negotiated an
    /// mp4-family container.
    public static func containerGate(part: Part?, negotiatedContainer: String?) -> Bool {
        OfflineDownloadDecision.isLocallyPlayableOriginal(part: part)
            || ["mp4", "m4v", "mov"].contains((negotiatedContainer ?? "").lowercased())
    }

    /// Classify the transfer route. The `supportsDirectPlay` / `container` / `videoCodec` /
    /// `audioCodec` inputs come straight from the Emby download PlaybackInfo decision; `part` is the
    /// in-memory source part (its container backstops the gate when the server omits one).
    public static func route(intent: Intent,
                             supportsDirectPlay: Bool,
                             container: String?,
                             videoCodec: String?,
                             audioCodec: String?,
                             part: Part?) -> Route {
        switch intent {
        case .original:
            return (supportsDirectPlay && containerGate(part: part, negotiatedContainer: container))
                ? .original : .transcode
        case .existingVersion:
            // Static GET of a pre-rendered file → gate on local playability (container + video codec,
            // fail-closed on unknown), independent of Emby's streaming direct-play verdict.
            return OfflineDownloadDecision.existingVersionPlayableOffline(
                container: container, videoCodec: videoCodec) ? .original : .transcode
        case .compatible:
            // The negotiated DirectStream flag may be false for audio-only transcode cases (e.g.
            // HEVC + DTS → MP4 + AAC) that still preserve original video quality, so gate on
            // stream-copy eligibility, not the flag.
            let remux = OfflineDownloadDecision.compatibleRemuxEligibility(
                videoCodec: videoCodec, audioCodec: audioCodec, sourceContainer: container)
            return remux.isEligible ? .compatibleRemux : .transcode
        case .transcode:
            return .transcode
        }
    }
}

// MARK: - JellyfinDownloadSourcePlan

/// Pure source/transfer plan after Jellyfin's request/PlaybackInfo facts are known.
///
/// Request construction and URLSession side effects stay in the app/backend adapter. This plan owns
/// the durable transfer semantics: static-vs-forward-only route, expected byte estimate,
/// negotiated MediaSource/PlaySession ids, and the metadata lane mutation needed when a compatible
/// remux request must safely fall back to a transcode.
public struct JellyfinDownloadSourcePlan: Sendable, Equatable {
    public let route: JellyfinDownloadRouter.Route
    public let expectedBytes: Int?
    public let mediaSourceID: String?
    public let playSessionID: String?
    public let metadataLaneOverride: DownloadLane?
    public let metadataOptimizeTargetNameOverride: String?
    public let compatibleEligibility: CompatibleRemuxEligibility?

    public var isCompatibleRemux: Bool { route == .compatibleRemux }

    public init(route: JellyfinDownloadRouter.Route,
                expectedBytes: Int?,
                mediaSourceID: String?,
                playSessionID: String?,
                metadataLaneOverride: DownloadLane? = nil,
                metadataOptimizeTargetNameOverride: String? = nil,
                compatibleEligibility: CompatibleRemuxEligibility? = nil) {
        self.route = route
        self.expectedBytes = expectedBytes
        self.mediaSourceID = mediaSourceID
        self.playSessionID = playSessionID
        self.metadataLaneOverride = metadataLaneOverride
        self.metadataOptimizeTargetNameOverride = metadataOptimizeTargetNameOverride
        self.compatibleEligibility = compatibleEligibility
    }

    public static func staticOriginal(sourcePartBytes: Int?) -> Self {
        JellyfinDownloadSourcePlan(route: .staticOriginal,
                                   expectedBytes: sourcePartBytes,
                                   mediaSourceID: nil,
                                   playSessionID: nil)
    }

    public static func transcode(decision: JellyfinDownloadPlaybackDecision,
                                 durationMs: Int?,
                                 profile: DownloadPresetPolicy.JellyfinTranscodeProfile) -> Self {
        JellyfinDownloadSourcePlan(route: .transcode,
                                   expectedBytes: TranscodeSizeEstimator.bytes(durationMs: durationMs,
                                                                               videoBitrateBps: profile.videoBitrateBps),
                                   mediaSourceID: decision.mediaSourceId,
                                   playSessionID: decision.playSessionId)
    }

    public static func compatible(decision: JellyfinDownloadPlaybackDecision,
                                  sourcePartBytes: Int?,
                                  durationMs: Int?,
                                  fallbackProfile: DownloadPresetPolicy.JellyfinTranscodeProfile,
                                  fallbackTargetName: String = DownloadPresetPolicy.jellyfinDefaultDownloadPreset) -> Self {
        let routeDecision = JellyfinDownloadRouter.compatibleDecision(videoCodec: decision.videoCodec,
                                                                      audioCodec: decision.audioCodec,
                                                                      container: decision.container)
        if routeDecision.isRemux {
            return JellyfinDownloadSourcePlan(route: .compatibleRemux,
                                              expectedBytes: decision.size ?? sourcePartBytes,
                                              mediaSourceID: decision.mediaSourceId,
                                              playSessionID: decision.playSessionId,
                                              compatibleEligibility: routeDecision.eligibility)
        }
        return JellyfinDownloadSourcePlan(route: .transcode,
                                          expectedBytes: TranscodeSizeEstimator.bytes(durationMs: durationMs,
                                                                                      videoBitrateBps: fallbackProfile.videoBitrateBps),
                                          mediaSourceID: decision.mediaSourceId,
                                          playSessionID: decision.playSessionId,
                                          metadataLaneOverride: .optimize,
                                          metadataOptimizeTargetNameOverride: fallbackTargetName,
                                          compatibleEligibility: routeDecision.eligibility)
    }
}

// MARK: - EmbyDownloadRoutePlan

/// Pure post-route action policy for Emby downloads.
///
/// `EmbyDownloadRouter` classifies the negotiated source. This plan decides whether the app should
/// start that transfer, redirect a live transcode into the persistent Convert-then-static lane, or
/// fail closed when a row that must remain byte-for-byte/static no longer negotiates a direct file.
public enum EmbyDownloadRoutePlan {
    public enum FailureReason: String, Sendable, Equatable {
        case convertedNotDirectlyDownloadable = "converted_not_directly_downloadable"
        case originalNotDirectlyDownloadable = "original_not_directly_downloadable"

        public var userMessage: String {
            switch self {
            case .convertedNotDirectlyDownloadable:
                return "Converted source not directly downloadable."
            case .originalNotDirectlyDownloadable:
                return "Original source no longer directly downloadable."
            }
        }
    }

    public enum Action: Sendable, Equatable {
        case startTransfer
        case rerouteConvert(targetName: String)
        case fail(FailureReason)
    }

    public static func action(route: EmbyDownloadRouter.Route,
                              choice: DownloadIntentChoice,
                              compatibleFallbackTargetName: String = DownloadPresetPolicy.jellyfinDefaultDownloadPreset) -> Action {
        guard route == .transcode else { return .startTransfer }
        switch choice {
        case .optimize(let targetName):
            return .rerouteConvert(targetName: targetName)
        case .optimizeCompatible:
            return .rerouteConvert(targetName: compatibleFallbackTargetName)
        case .existingVersion:
            return .fail(.convertedNotDirectlyDownloadable)
        case .original:
            return .fail(.originalNotDirectlyDownloadable)
        }
    }

    public static func useServerSession(for route: EmbyDownloadRouter.Route) -> Bool {
        route != .original
    }

    public static func usesByteRangeCheckpoint(for route: EmbyDownloadRouter.Route) -> Bool {
        route == .original
    }

    public static func diagnosticChoiceLabel(route: EmbyDownloadRouter.Route,
                                             choice: DownloadIntentChoice,
                                             choiceLabel: String) -> String {
        switch route {
        case .original:
            return "original"
        case .compatibleRemux:
            return "optimize_compatible"
        case .transcode:
            return choiceLabel
        }
    }
}

// MARK: - EmbyDownloadSourceIdentityPolicy

/// Identity gate for an explicitly selected Emby MediaSource.
///
/// PlaybackInfo may fall back to a different source when the requested converted/existing version
/// disappeared. That fallback is acceptable for ordinary item negotiation, but not when the caller
/// supplied a persisted `mediaSourceIDOverride`: silently downloading another source changes the
/// rendition behind the user's existing-version/retry intent.
public enum EmbyDownloadSourceIdentityPolicy {
    public static func accepts(explicitOverride: String?, decidedMediaSourceID: String) -> Bool {
        guard let explicitOverride, !explicitOverride.isEmpty else { return true }
        return decidedMediaSourceID == explicitOverride
    }
}

// MARK: - EmbyDownloadResolutionPolicy

/// Resolves the durable resolution label after Emby's authoritative PlaybackInfo negotiation.
///
/// A server-prepared/existing version can have different dimensions from the item's primary media.
/// Its negotiated dimensions therefore replace the queue-time label. Genuine originals retain the
/// source-derived label, and incomplete negotiated facts preserve the existing safe fallback.
public enum EmbyDownloadResolutionPolicy {
    public static func persistedLabel(
        choice: DownloadIntentChoice,
        currentLabel: String?,
        negotiatedWidth: Int?,
        negotiatedHeight: Int?
    ) -> String? {
        guard DownloadChoicePolicy.isServerPreparedVersion(for: choice),
              let negotiatedLabel = DownloadResolutionLabel.label(
                width: negotiatedWidth,
                height: negotiatedHeight
              ) else {
            return currentLabel
        }
        return negotiatedLabel
    }
}

// MARK: - MediaBrowserDownloadContainer

/// MediaBrowser lists aliases after the actual container. Never search later aliases for a
/// playable format; callers retain their own fallback when the first token is absent.
public enum MediaBrowserDownloadContainer {
    public static func token(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let first = raw.split(separator: ",", omittingEmptySubsequences: false).first ?? ""
        let token = first.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return token.isEmpty ? nil : token
    }
}

// MARK: - DownloadAudioCodecList

/// Builds the `audioCodec` request list for server-prepared downloads. Shared by the
/// Jellyfin and Emby compatible-remux builders so their copy semantics can't diverge.
enum DownloadAudioCodecList {

    /// Codec list for the "Original quality (compatible)" remux lane.
    ///
    /// Jellyfin/Emby only stream-copy an audio track whose codec appears in the requested
    /// `audioCodec` list (`AllowAudioStreamCopy` alone is not sufficient — the same rule the
    /// video side handles by listing the source video codec). So when the caller intends a
    /// copy, list the source codec first with `aac` kept as the re-encode fallback target.
    static func forRemux(sourceAudioCodec: String?, copyAudio: Bool) -> String {
        guard copyAudio,
              let codec = sourceAudioCodec?.lowercased(),
              !codec.isEmpty,
              codec != "aac" else {
            return "aac"
        }
        return "\(codec),aac"
    }
}
