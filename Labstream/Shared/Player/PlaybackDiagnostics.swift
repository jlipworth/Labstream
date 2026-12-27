import Foundation
import AVFoundation
import PMSKit

/// Live, observable diagnostics for the "Stats for Nerds" overlay (Emby-style).
///
/// This separates the *static* facts about a playback session (resolution, codecs,
/// container, transcode-vs-directplay, the target bitrate cap, connection host) from
/// the *dynamic* numbers AVFoundation reports over time (observed/indicated bitrate,
/// dropped frames, stall count, buffer health). The static facts come from the Plex
/// `MediaItem`/transcode `DecisionResponse`; the dynamic numbers are scraped from
/// `AVPlayerItem.accessLog()`/`errorLog()` on a ~1s cadence.
///
/// `@Observable` so the SwiftUI glass panel re-renders as the numbers tick. `@MainActor`
/// because the player and its logs are main-actor bound and the panel reads it from the UI.
@Observable
@MainActor
final class PlaybackDiagnostics {
    // MARK: Static session facts

    /// Source resolution string, e.g. "1920×1080" (from the chosen `Media`).
    var sourceResolution: String = "—"
    /// Source video codec (e.g. "hevc"), from the chosen `Media`.
    var videoCodec: String = "—"
    /// Source audio codec (e.g. "eac3"), from the chosen `Media`.
    var audioCodec: String = "—"
    /// Source container (e.g. "mkv"), from the chosen `Media`.
    var container: String = "—"
    /// Friendly video format row, e.g. "HEVC" (#195). Falls back to the raw codec.
    var videoFormatText: String = "—"
    /// Friendly audio format row, e.g. "Dolby Digital Plus (E-AC-3) 5.1" (#195).
    var audioFormatText: String = "—"
    /// Source HDR row, e.g. "Dolby Vision P8 (HDR10 fallback)"; nil hides the row (#195).
    var sourceHDRLabel: String?
    /// Source HDR format for tone-map inference; mirrors `sourceHDRLabel`. (#195)
    var sourceHDRFormat: VideoHDRFormat?
    /// Structured source facts behind the Stats signal chain (#331). These mirror the string
    /// rows above; they add no new source of truth.
    var sourceWidth: Int?
    var sourceHeight: Int?
    var sourceHDR: VideoHDRMetadata?
    var sourceAudioProfile: String?
    var sourceAudioChannels: Int?
    /// Plex's per-stream audio decision ("copy" / "transcode" / "directplay"), lowercased. Nil
    /// on MediaBrowser lanes, where only the explanation's reasons describe audio work.
    var plexAudioDecision: String?
    /// The decoded picture size AVFoundation reports for the current item
    /// (`AVPlayerItem.presentationSize`) — the delivered resolution, sampled with the other
    /// dynamic numbers. Nil until the item has a non-zero size.
    var deliveredWidth: Int?
    var deliveredHeight: Int?
    /// Runtime audio format of the delivered stream, when the asset probe could read it.
    private(set) var runtimeAudioCodecFourCC: String?
    private(set) var runtimeAudioChannels: Int?
    /// Runtime AVFoundation HDR facts, published only once the probe has seen real video
    /// format descriptions (#195/#196 panel rework). Before segments load HLS items expose
    /// nothing, and a premature "SDR" reading is exactly the confusion the old
    /// "Runtime HDR: SDR · eligible" row caused while a stream was still buffering.
    private(set) var runtimeContainsHDR: Bool?
    private(set) var runtimeTransferFunction: String?
    private(set) var runtimeVideoCodecFourCC: String?
    /// Display capability (`AVPlayer.eligibleForHDRPlayback`); recorded even when the
    /// stream probe is inconclusive.
    private(set) var runtimeEligibleForHDR: Bool?

    /// The screen containing the Mac player window, not the main/primary screen.
    private(set) var displayPotentialEDR: Double?
    private(set) var displayCurrentEDR: Double?

    /// GH #196: true when the experimental DV-signalling lane is active for this session
    /// (playlist injection proxy or dvh1 direct play under the experimental setting).
    var dvSignallingActive: Bool = false

    /// Whether this session came from a Jellyfin/Emby PlaybackInfo lane, where a
    /// "Transcoding" verdict may still VIDEO-COPY (remux) — the server decides per-stream
    /// at ffmpeg spawn time, so the runtime codec can provide an additional signal (#196).
    private var isMediaBrowserLane = false

    /// Source media bitrate (kbps), when PMS exposes it on the chosen Media row.
    var sourceBitrateKbps: Int = 0
    /// Whether PMS decided to transcode (vs direct play / direct stream).
    var isTranscoding: Bool = false
    /// Human-readable playback mode for the Stats panel. This is deliberately separate from
    /// `decisionText`: MDE direct-play probe responses often omit `generalDecisionCode`, so the
    /// old enum-only mode row could say "Transcoding" while the structured part decision said
    /// "direct play".
    var modeText: String = "—"
    /// Human-readable PMS decision text, when provided.
    var decisionText: String = "—"
    /// Compact, normalized reason model used by the player and privacy-safe diagnostics.
    /// `.notChosen` until a start path picks a delivery method, and again after `clearDelivery()`.
    var playbackExplanation = PlaybackExplanation.notChosen
    /// The "Allow video transcoding?" question, held here so Stats can say what it waits for.
    let videoTranscodeConsent = VideoTranscodeConsentState()
    /// GH #196: non-nil when the DV P5 guard forced this session onto a tone-map transcode
    /// (e.g. "DV P5 guard (no fallback layer)"). Suffixes the Stats Decision row.
    var dvGuardReason: String?
    /// The host:port we are streaming from (no token, ever).
    var connectionHost: String = "—"
    /// True when AVFoundation is reading through the app's loopback HLS proxy. In that mode
    /// AVPlayer's observed bitrate measures localhost/proxy burst rate, not server/network
    /// throughput, so the Stats panel should not present it as real bandwidth.
    var usesLocalMediaProxy: Bool = false

    // MARK: Dynamic numbers

    /// The requested hard cap (kbps). 0 means "Original (Direct Stream)" (no cap).
    var targetBitrateKbps: Int = 0
    /// Last active observed throughput sample (kbps), from the access log. This is empirical
    /// transfer throughput while AVFoundation is downloading, not encoded stream bitrate.
    var observedBitrateKbps: Double = 0
    /// Whether the Observed row is current, stale because downloads are idle, unavailable, or hidden
    /// because the app's local HLS proxy would make it a localhost/proxy number.
    var observedBitrateState: ObservedBitrateState = .unavailable
    /// The variant peak bitrate AVFoundation indicates it is playing (kbps).
    var indicatedBitrateKbps: Double = 0
    /// The variant average bitrate AVFoundation indicates, when the playlist advertises one (kbps).
    var indicatedAverageBitrateKbps: Double = 0
    /// The media average video bitrate AVFoundation reports for the current event (kbps).
    var averageVideoBitrateKbps: Double = 0
    /// Cumulative bytes transferred in the current access-log event.
    var transferredBytes: Int64 = 0
    /// Cumulative dropped video frames reported by the access log.
    var droppedFrames: Int = 0
    /// Cumulative stall count reported by the access log.
    var stalls: Int = 0
    /// Whether the player currently expects to keep up without stalling.
    var likelyToKeepUp: Bool = false
    /// Seconds of media buffered ahead of the playhead (loaded time range).
    var bufferedAheadSeconds: Double = 0

    #if DEBUG
    /// UI-test fixtures seed synthetic Stats scenarios (#331); freezing keeps the 1 s sampler
    /// and the asynchronous HDR/display probes from overwriting them with the local fixture
    /// clip's facts.
    var isFixtureFrozen = false
    #endif

    @ObservationIgnored private var lastAccessLogProgress: AccessLogProgressSignature?
    @ObservationIgnored private var lastAccessLogSampleUptime: TimeInterval?
    @ObservationIgnored private var lastObservedProgressUptime: TimeInterval?
    /// Reference count of currently mounted Stats for Nerds views. `@ObservationIgnored` so
    /// opening/closing the panel never causes spurious observable invalidations.
    @ObservationIgnored private var statsPanelVisibilityCount = 0

    var isStatsPanelVisible: Bool { statsPanelVisibilityCount > 0 }

    func setStatsPanelVisible(_ visible: Bool) {
        if visible {
            statsPanelVisibilityCount += 1
        } else {
            statsPanelVisibilityCount = max(0, statsPanelVisibilityCount - 1)
        }
    }
}

extension PlaybackDiagnostics {
    /// Compute seconds of media buffered ahead of `nowSeconds` across all loaded time ranges,
    /// including discontinuous ranges produced by forward or backward seeks.
    nonisolated static func bufferedAheadSeconds(
        at nowSeconds: Double,
        loadedTimeRanges: [CMTimeRange]
    ) -> Double {
        guard nowSeconds.isFinite, nowSeconds >= 0 else { return 0 }
        var bestAhead = 0.0
        for range in loadedTimeRanges {
            let start = range.start.seconds
            let duration = range.duration.seconds
            let end = (range.start + range.duration).seconds
            guard start.isFinite, duration.isFinite, duration > 0,
                  end.isFinite, end > nowSeconds else { continue }
            if nowSeconds >= start - 1 {
                bestAhead = max(bestAhead, end - nowSeconds)
            }
        }
        return bestAhead
    }

    nonisolated static func bufferedAheadSeconds(
        at nowSeconds: Double,
        loadedTimeRangeValues: [NSValue]
    ) -> Double {
        bufferedAheadSeconds(at: nowSeconds, loadedTimeRanges: loadedTimeRangeValues.map(\.timeRangeValue))
    }

    func applyHDRDisplayEligibility(_ eligible: Bool) {
        #if DEBUG
        guard !isFixtureFrozen else { return }
        #endif
        if runtimeEligibleForHDR != eligible {
            runtimeEligibleForHDR = eligible
        }
    }

    func applyHDRDisplayScreen(potentialEDR: Double?, currentEDR: Double?) {
        let nextPotential = potentialEDR.flatMap { $0.isFinite && $0 >= 1 ? $0 : nil }
        let nextCurrent = currentEDR.flatMap { $0.isFinite && $0 >= 1 ? $0 : nil }
        if displayPotentialEDR != nextPotential {
            displayPotentialEDR = nextPotential
        }
        if displayCurrentEDR != nextCurrent {
            displayCurrentEDR = nextCurrent
        }
    }

    /// Prefer the player window's screen over a device-wide positive answer. Before
    /// the view attaches, only the AVFoundation capability is available.
    var playerDisplayHDREligible: Bool {
        runtimeEligibleForHDR == true && (displayPotentialEDR.map { $0 > 1 } ?? true)
    }

    /// Capability is not proof that the current stream is being displayed in HDR.
    var displayCapabilityLabel: String {
        let eligibility = runtimeEligibleForHDR.map { $0 ? "AVPlayer HDR eligible" : "AVPlayer HDR unavailable" }
            ?? "AVPlayer HDR eligibility unknown"
        #if os(macOS)
        guard let potential = displayPotentialEDR else { return "Player display unknown · " + eligibility }
        let capability = potential > 1 ? "HDR-capable player display" : "SDR player display"
        let headroom = displayCurrentEDR.map { String(format: " · EDR headroom %.1f×", $0) } ?? ""
        return capability + " · " + eligibility + headroom
        #else
        return eligibility
        #endif
    }

    /// Codec-family agreement is a useful copy signal, but not encoder proof: a server can
    /// re-encode to the same codec. The explanation keeps this refinement explicitly inferred.
    private var runtimeSuggestsVideoCopy: Bool {
        guard let fourCC = runtimeVideoCodecFourCC else { return false }
        let source = videoCodec.lowercased()
        switch fourCC.lowercased() {
        case "hvc1", "hev1", "dvh1", "dvhe": return source == "hevc" || source == "h265"
        case "avc1", "avc3": return source == "h264" || source == "avc"
        default: return false
        }
    }

    /// Stream signaling is not proof of HDR light output. Do not promote source metadata,
    /// a copy decision, or a tone-map request into an observed rendering claim.
    var renderedLabel: String? {
        guard sourceHDRFormat != nil || runtimeContainsHDR != nil else { return nil }
        let displayIsSDROnly = displayPotentialEDR.map { $0 <= 1 } ?? false
        let suffix = runtimeEligibleForHDR == false || displayIsSDROnly
            ? " · display not HDR-eligible" : ""
        if let runtimeContainsHDR {
            guard runtimeContainsHDR else { return "SDR stream (observed)" + suffix }
            // containsHDRVideo cannot establish preservation/application of DV or HDR10+
            // dynamic metadata. Report only the transfer function actually observed.
            let transfer = runtimeTransferFunction.map { " · " + $0 } ?? ""
            return "HDR stream (observed)" + transfer + suffix
        }
        guard sourceHDRFormat != .sdr, playbackExplanation.lane != .notChosen else { return nil }
        return (isTranscoding || dvGuardReason != nil
            ? "Unverified (video encoding requested)"
            : "Unverified (video copy requested)") + suffix
    }

    /// Decision row text with the DV-guard reason appended when the guard fired.
    var decisionDisplayText: String {
        guard let dvGuardReason else { return decisionText }
        return decisionText == "—" ? "video transcode · \(dvGuardReason)"
                                   : "\(decisionText) · \(dvGuardReason)"
    }

    /// Keep Observed active briefly between bursty HLS segment downloads. Without this, a player
    /// that fetches one segment every other sampling tick flips between a real bitrate and `idle`,
    /// even though the current access-log event is healthy and actively loading.
    private static let observedIdleGraceSeconds: TimeInterval = 3.0

    /// A friendly label for the active bitrate cap. The two ladder maxima get named
    /// choices; numeric caps render as "<N> Mbps".
    var targetBitrateLabel: String {
        switch targetBitrateKbps {
        case ...0: "Original (Direct Stream)"
        case StreamingQuality.maxTranscodedKbps: "Maximum (Transcode)"
        default: "\(targetBitrateKbps / 1000) Mbps"
        }
    }

    /// Best estimate of the bitrate the network must sustain for the active stream.
    /// For Original/Direct Play, the source bitrate is the useful comparison. For capped
    /// transcodes, the requested cap is what PMS should be trying not to exceed. Fall back to
    /// AVFoundation's indicated variant bitrate when Plex metadata has no bitrate.
    var requiredBitrateKbps: Double {
        if targetBitrateKbps > 0 { return Double(targetBitrateKbps) }
        if sourceBitrateKbps > 0 { return Double(sourceBitrateKbps) }
        return indicatedBitrateKbps
    }

    /// Observed throughput value that is safe for adaptation logic. Stale/idle samples are
    /// intentionally treated as missing: a full buffer is healthy, not evidence that bandwidth is
    /// too low to upshift. This adaptation-only accessor returns active samples so they can gate
    /// healthy-playback upshifts. AVFoundation can report paced segment delivery or partial startup
    /// throughput, so these samples must not produce user-facing "cannot sustain" warnings.
    var currentObservedBitrateForAdaptationKbps: Double {
        observedBitrateState == .active ? observedBitrateKbps : 0
    }

    /// Human-readable Observed row for Stats for Nerds.
    var observedBitrateLabel: String {
        switch observedBitrateState {
        case .unavailable:
            return "—"
        case .localProxy:
            return "Unavailable (local proxy)"
        case .active:
            return Self.bitrateLabel(observedBitrateKbps)
        case .idle:
            guard observedBitrateKbps > 0 else { return "idle" }
            return "idle (last \(Self.bitrateLabel(observedBitrateKbps)))"
        }
    }

    // MARK: Updates

    /// Seed the static facts from the Plex item + transcode decision. Token is never read.
    func applyStatic(item: MediaItem,
                     mediaIndex: Int = 0,
                     decision: DecisionResponse?,
                     server: URL?,
                     targetBitrateKbps: Int,
                     subtitleBurnRequested: Bool = false,
                     dolbyVisionGuardActive: Bool = false,
                     decisionUnavailableMeansTranscode: Bool = false) {
        resetDynamicAccessLogFacts()
        isMediaBrowserLane = false
        applySourceSummary(PlaybackSourceSummary.plex(item: item, mediaIndex: mediaIndex))
        plexAudioDecision = decision?.audioDecision?.lowercased()
        if let decision {
            if decision.playsWholeFileDirectly {
                isTranscoding = false
                modeText = "Direct Play"
            } else if decision.savesVideoEncode {
                isTranscoding = false
                modeText = "Direct Stream"
            } else {
                switch decision.decision {
                case .transcode:
                    isTranscoding = true
                    modeText = "Transcoding"
                case .directPlay:
                    isTranscoding = false
                    modeText = "Direct Play"
                case .unsupported:
                    isTranscoding = true
                    modeText = "Transcoding"
                }
            }
            decisionText = Self.composeDecisionText(decision)
        } else {
            modeText = isTranscoding ? "Transcoding" : "Direct"
        }
        // host:port only — deliberately omit any query/token material.
        if let host = server?.host {
            connectionHost = server?.port.map { "\(host):\($0)" } ?? host
        }
        usesLocalMediaProxy = false
        self.targetBitrateKbps = targetBitrateKbps
        playbackExplanation = .plex(decision: decision,
                                    maxVideoBitrateKbps: targetBitrateKbps,
                                    subtitleBurnRequested: subtitleBurnRequested,
                                    dolbyVisionGuardActive: dolbyVisionGuardActive,
                                    decisionUnavailableMeansTranscode: decisionUnavailableMeansTranscode)
    }

    /// Forget how the last stream was delivered once it no longer applies (#654): a failure, the
    /// transcoding prompt, or a restart that may choose another method. The source file, the display
    /// and `isTranscoding` (which the subtitle burn-in warning reads) stay.
    func clearDelivery() {
        let eligibleForHDR = runtimeEligibleForHDR
        resetDynamicAccessLogFacts()
        runtimeEligibleForHDR = eligibleForHDR
        isMediaBrowserLane = false
        plexAudioDecision = nil
        modeText = "—"
        decisionText = "—"
        dvGuardReason = nil
        playbackExplanation = .notChosen
    }

    /// Overlay backend-resolved source facts, used by MediaBrowser PlaybackInfo results when
    /// the browse/detail item did not carry enough `MediaSources` data for `applyStatic`.
    func applyMediaBrowserSource(_ source: MediaBrowserPlaybackSourceMetadata,
                                 playMethod: MediaBrowserPlayMethod,
                                 transcodeReasons: [String] = [],
                                 dolbyVisionGuardActive: Bool = false) {
        if let summary = PlaybackSourceSummary.mediaBrowser(source) {
            applySourceSummary(summary, overwriteOnlyKnownValues: true)
        }
        isMediaBrowserLane = true
        plexAudioDecision = nil
        switch playMethod {
        case .directPlay:
            isTranscoding = false
            modeText = "Direct Play"
            decisionText = "direct play"
        case .directStream:
            isTranscoding = false
            modeText = "Direct Stream"
            decisionText = "direct stream"
        case .transcode:
            isTranscoding = true
            modeText = "Transcoding"
            decisionText = "transcode"
        }
        playbackExplanation = .mediaBrowser(playMethod: playMethod,
                                            transcodeReasons: transcodeReasons,
                                            maxVideoBitrateKbps: targetBitrateKbps,
                                            dolbyVisionGuardActive: dolbyVisionGuardActive)
    }

    /// Publish the runtime HDR/codec probe (#195, reworked #196). Eligibility is always
    /// recorded; stream facts only when the probe actually saw format descriptions.
    /// On a Jellyfin/Emby "transcode" session, a runtime codec matching the source proves
    /// the server is remuxing (video copy) — upgrade the Mode/Decision rows accordingly.
    func applyRuntimeHDRProbe(_ result: PlaybackHDRProbeResult) {
        #if DEBUG
        guard !isFixtureFrozen else { return }
        #endif
        // A suspended asset probe must not overwrite a newer live display sample.
        if runtimeEligibleForHDR == nil {
            runtimeEligibleForHDR = result.eligibleForHDRPlayback
        }
        if let audioFourCC = result.audioCodecFourCC {
            if runtimeAudioCodecFourCC != audioFourCC { runtimeAudioCodecFourCC = audioFourCC }
            if runtimeAudioChannels != result.audioChannels { runtimeAudioChannels = result.audioChannels }
            if isMediaBrowserLane,
               PlaybackAudioCodecFamily.runtimeDiffersFromSource(sourceCodec: audioCodec,
                                                                 runtimeFourCC: audioFourCC) == true {
                let refined = playbackExplanation.refinedWithRuntimeAudioConversion()
                if playbackExplanation != refined { playbackExplanation = refined }
            }
        }
        guard result.sawVideoFormatDescriptions else { return }
        if runtimeContainsHDR != result.containsHDRVideo { runtimeContainsHDR = result.containsHDRVideo }
        if runtimeTransferFunction != result.transferFunction { runtimeTransferFunction = result.transferFunction }
        if runtimeVideoCodecFourCC != result.videoCodecFourCC { runtimeVideoCodecFourCC = result.videoCodecFourCC }
        if isMediaBrowserLane, isTranscoding, runtimeSuggestsVideoCopy {
            let refined = playbackExplanation.refinedWithRuntimeVideoCopy()
            if playbackExplanation != refined { playbackExplanation = refined }
            if playbackExplanation.lane == .audioOnlyTranscode {
                if modeText != "Direct Stream" { modeText = "Direct Stream" }
                if decisionText != "video copy · audio transcode" { decisionText = "video copy · audio transcode" }
            } else {
                if modeText != "Likely Direct Stream" { modeText = "Likely Direct Stream" }
                if decisionText != "rendered video codec matches source" {
                    decisionText = "rendered video codec matches source"
                }
            }
        }
    }

    private func applySourceSummary(_ summary: PlaybackSourceSummary,
                                    overwriteOnlyKnownValues: Bool = false) {
        if let resolution = summary.statsResolution {
            sourceResolution = resolution
            sourceWidth = summary.width
            sourceHeight = summary.height
        } else if !overwriteOnlyKnownValues {
            sourceResolution = "—"
            sourceWidth = nil
            sourceHeight = nil
        }
        if let videoCodec = summary.videoCodec, !videoCodec.isEmpty {
            self.videoCodec = videoCodec
        } else if !overwriteOnlyKnownValues {
            self.videoCodec = "—"
        }
        if let audioCodec = summary.audioCodec, !audioCodec.isEmpty {
            self.audioCodec = audioCodec
        } else if !overwriteOnlyKnownValues {
            self.audioCodec = "—"
        }
        if let container = summary.container, !container.isEmpty {
            self.container = container
        } else if !overwriteOnlyKnownValues {
            self.container = "—"
        }
        if summary.bitrateKbps > 0 || !overwriteOnlyKnownValues {
            sourceBitrateKbps = summary.bitrateKbps
        }
        if let videoText = AVFormatLabels.videoDisplayName(codec: summary.videoCodec, hdr: nil) {
            videoFormatText = videoText
        } else if !overwriteOnlyKnownValues {
            videoFormatText = "—"
        }
        if let audioText = AVFormatLabels.audioDisplayName(codec: summary.audioCodec,
                                                           channels: summary.audioChannels,
                                                           profile: summary.audioProfile) {
            audioFormatText = audioText
            sourceAudioProfile = summary.audioProfile
            sourceAudioChannels = summary.audioChannels
        } else if !overwriteOnlyKnownValues {
            audioFormatText = "—"
            sourceAudioProfile = nil
            sourceAudioChannels = nil
        }
        if let hdr = summary.hdr {
            sourceHDRLabel = hdr.displayLabel
            sourceHDRFormat = hdr.format
            sourceHDR = hdr
        } else if !overwriteOnlyKnownValues {
            sourceHDRLabel = nil
            sourceHDRFormat = nil
            sourceHDR = nil
        }
    }

    /// A concise, human-readable decision string for the Stats panel.
    ///
    /// PMS's `generalDecisionText` ("Direct play not available. Conversion OK.") just
    /// restates the Mode row and reads as two jammed-together clauses — confusing, and
    /// long enough to get middle-truncated. The genuinely useful detail is what PMS does
    /// to each stream — copy (remux) vs transcode (re-encode) — which the decision
    /// response carries per stream. Prefer that; fall back to the part decision, then "—".
    /// Raw server prose is intentionally excluded from the normal player surface.
    private static func composeDecisionText(_ decision: DecisionResponse) -> String {
        func friendly(_ s: String?) -> String? {
            guard let s = s?.lowercased(), !s.isEmpty else { return nil }
            switch s {
            case "copy": return "copy"
            case "transcode": return "transcode"
            case "directplay", "direct play", "direct": return "direct play"
            default: return s
            }
        }
        if let video = friendly(decision.videoDecision) {
            if let audio = friendly(decision.audioDecision) {
                return "video \(video) · audio \(audio)"
            }
            return "video \(video)"
        }
        if let part = friendly(decision.partDecision) {
            return part
        }
        return "—"
    }

    private func resetDynamicAccessLogFacts() {
        runtimeContainsHDR = nil
        runtimeTransferFunction = nil
        runtimeVideoCodecFourCC = nil
        runtimeEligibleForHDR = nil
        runtimeAudioCodecFourCC = nil
        runtimeAudioChannels = nil
        deliveredWidth = nil
        deliveredHeight = nil
        observedBitrateKbps = 0
        observedBitrateState = .unavailable
        indicatedBitrateKbps = 0
        indicatedAverageBitrateKbps = 0
        averageVideoBitrateKbps = 0
        transferredBytes = 0
        droppedFrames = 0
        stalls = 0
        likelyToKeepUp = false
        bufferedAheadSeconds = 0
        lastAccessLogProgress = nil
        lastAccessLogSampleUptime = nil
        lastObservedProgressUptime = nil
    }

    /// Reset throughput authority whenever the actual player asset changes.
    func prepareTransport(url: URL?) {
        let host = url?.host?.lowercased()
        usesLocalMediaProxy = ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host ?? "")
        observedBitrateKbps = 0
        observedBitrateState = usesLocalMediaProxy ? .localProxy : .unavailable
        lastAccessLogProgress = nil
        lastAccessLogSampleUptime = nil
        lastObservedProgressUptime = nil
    }

    /// Scrape the dynamic numbers from the current player item (call ~1s).
    /// Pass `includeAccessLog: false` to skip allocating `AVPlayerItem.accessLog()` when neither
    /// the Stats panel nor adaptive bitrate nor diagnostic snapshots need access-log numbers.
    func sample(player: AVPlayer, includeAccessLog: Bool = true) {
        // A Plex restart detaches the old item only after its transcode has stopped.
        guard playbackExplanation.lane != .notChosen, let item = player.currentItem else { return }
        #if DEBUG
        guard !isFixtureFrozen else { return }
        #endif
        let sampleUptime = ProcessInfo.processInfo.systemUptime
        let presentation = item.presentationSize
        let nextDeliveredWidth = (presentation.width > 0 && presentation.height > 0)
            ? Int(presentation.width.rounded()) : nil
        let nextDeliveredHeight = (presentation.width > 0 && presentation.height > 0)
            ? Int(presentation.height.rounded()) : nil
        let nextBufferedAhead = Self.bufferedAheadSeconds(
            at: player.currentTime().seconds,
            loadedTimeRangeValues: item.loadedTimeRanges
        )
        applyDynamicPlayerSample(likelyToKeepUp: item.isPlaybackLikelyToKeepUp,
                                 deliveredWidth: nextDeliveredWidth,
                                 deliveredHeight: nextDeliveredHeight,
                                 bufferedAheadSeconds: nextBufferedAhead)

        guard includeAccessLog, let access = item.accessLog(), let event = access.events.last else { return }
        let progress = AccessLogProgressSignature(event: event)
        applyDynamicAccessLogSample(
            indicatedBitrateKbps: event.indicatedBitrate > 0 ? event.indicatedBitrate / 1000 : nil,
            indicatedAverageBitrateKbps: event.indicatedAverageBitrate > 0 ? event.indicatedAverageBitrate / 1000 : nil,
            averageVideoBitrateKbps: event.averageVideoBitrate > 0 ? event.averageVideoBitrate / 1000 : nil,
            transferredBytes: event.numberOfBytesTransferred >= 0 ? event.numberOfBytesTransferred : nil,
            observedBitrateKbps: event.observedBitrate > 0 ? event.observedBitrate / 1000 : nil,
            progress: progress,
            sampleUptime: sampleUptime,
            droppedFrames: event.numberOfDroppedVideoFrames >= 0 ? event.numberOfDroppedVideoFrames : nil,
            stalls: event.numberOfStalls >= 0 ? event.numberOfStalls : nil
        )
    }

    func applyDynamicPlayerSample(likelyToKeepUp nextLikelyToKeepUp: Bool,
                                  deliveredWidth nextDeliveredWidth: Int?,
                                  deliveredHeight nextDeliveredHeight: Int?,
                                  bufferedAheadSeconds nextBufferedAhead: Double) {
        #if DEBUG
        guard !isFixtureFrozen else { return }
        #endif
        if likelyToKeepUp != nextLikelyToKeepUp {
            likelyToKeepUp = nextLikelyToKeepUp
        }
        if let nextDeliveredWidth, let nextDeliveredHeight {
            if deliveredWidth != nextDeliveredWidth { deliveredWidth = nextDeliveredWidth }
            if deliveredHeight != nextDeliveredHeight { deliveredHeight = nextDeliveredHeight }
        }
        if bufferedAheadSeconds != nextBufferedAhead {
            bufferedAheadSeconds = nextBufferedAhead
        }
    }

    func applyDynamicAccessLogSample(indicatedBitrateKbps nextIndicated: Double?,
                                     indicatedAverageBitrateKbps nextIndicatedAverage: Double?,
                                     averageVideoBitrateKbps nextAverageVideo: Double?,
                                     transferredBytes nextTransferredBytes: Int64?,
                                     observedBitrateKbps nextObservedKbps: Double?,
                                     progress: AccessLogProgressSignature,
                                     sampleUptime: TimeInterval,
                                     droppedFrames nextDroppedFrames: Int?,
                                     stalls nextStalls: Int?) {
        #if DEBUG
        guard !isFixtureFrozen else { return }
        #endif
        let previousSampleUptime = lastAccessLogSampleUptime
        let previousProgress = lastAccessLogProgress
        lastAccessLogSampleUptime = sampleUptime
        lastAccessLogProgress = progress

        // Only treat counter advancement as live throughput when measured against a recent
        // consecutive sample inside the idle grace window. After a gated sampling gap (e.g.,
        // Stats closed while playback ran and then paused), counters reflect historical bytes
        // downloaded long ago; record them as a fresh baseline instead of claiming `.active`.
        let hasRecentBaseline: Bool
        if let previousSampleUptime {
            let elapsed = sampleUptime - previousSampleUptime
            hasRecentBaseline = elapsed >= 0 && elapsed <= Self.observedIdleGraceSeconds
        } else {
            hasRecentBaseline = false
        }
        let progressAdvanced = hasRecentBaseline && progress.isAhead(of: previousProgress)

        if let nextIndicated, indicatedBitrateKbps != nextIndicated {
            indicatedBitrateKbps = nextIndicated
        }
        if let nextIndicatedAverage, indicatedAverageBitrateKbps != nextIndicatedAverage {
            indicatedAverageBitrateKbps = nextIndicatedAverage
        }
        if let nextAverageVideo, averageVideoBitrateKbps != nextAverageVideo {
            averageVideoBitrateKbps = nextAverageVideo
        }
        if let nextTransferredBytes, transferredBytes != nextTransferredBytes {
            transferredBytes = nextTransferredBytes
        }

        // AVFoundation reports bits/sec; show kbps. -1 means "not available". When the app's
        // loopback proxy fronts a remote HLS seek, this value is localhost/proxy burst rate,
        // not the server/network bitrate; leave Observed blank and rely on Indicated/Target.
        if usesLocalMediaProxy {
            if observedBitrateState != .localProxy { observedBitrateState = .localProxy }
            if observedBitrateKbps != 0 { observedBitrateKbps = 0 }
            lastObservedProgressUptime = nil
        } else if let nextObservedKbps, nextObservedKbps > 0 {
            if !hasRecentBaseline {
                if observedBitrateKbps != nextObservedKbps { observedBitrateKbps = nextObservedKbps }
                if observedBitrateState != .idle { observedBitrateState = .idle }
                lastObservedProgressUptime = nil
            } else if progressAdvanced {
                if observedBitrateKbps != nextObservedKbps { observedBitrateKbps = nextObservedKbps }
                if observedBitrateState != .active { observedBitrateState = .active }
                lastObservedProgressUptime = sampleUptime
            } else if let lastObservedProgressUptime,
                      sampleUptime - lastObservedProgressUptime < Self.observedIdleGraceSeconds {
                // HLS segment loading is bursty: during startup/loading AVFoundation can report the
                // same positive observedBitrate across a quiet 1s tick while the next segment has
                // not advanced the access-log counters yet. Keep the last active value briefly so
                // Stats does not alternate between `idle` and a real bitrate every sample.
                if observedBitrateState != .active { observedBitrateState = .active }
            } else {
                if observedBitrateKbps == 0 { observedBitrateKbps = nextObservedKbps }
                if observedBitrateState != .idle { observedBitrateState = .idle }
            }
        } else {
            if observedBitrateState != .unavailable { observedBitrateState = .unavailable }
            lastObservedProgressUptime = nil
        }
        if let nextDroppedFrames, droppedFrames != nextDroppedFrames {
            droppedFrames = nextDroppedFrames
        }
        if let nextStalls, stalls != nextStalls {
            stalls = nextStalls
        }
    }

    private static func bitrateLabel(_ value: Double) -> String {
        guard value > 0 else { return "—" }
        if value >= 1000 {
            return String(format: "%.1f Mbps", value / 1000)
        }
        return String(format: "%.0f kbps", value)
    }
}

enum ObservedBitrateState: Equatable {
    case unavailable
    case localProxy
    case active
    case idle
}

struct AccessLogProgressSignature: Equatable {
    let transferredBytes: Int64
    let transferDurationMs: Int
    let downloadedDurationMs: Int

    init(transferredBytes: Int64, transferDurationMs: Int = 0, downloadedDurationMs: Int = 0) {
        self.transferredBytes = max(0, transferredBytes)
        self.transferDurationMs = max(0, transferDurationMs)
        self.downloadedDurationMs = max(0, downloadedDurationMs)
    }

    init(event: AVPlayerItemAccessLogEvent) {
        transferredBytes = max(0, event.numberOfBytesTransferred)
        transferDurationMs = Int(max(0, event.transferDuration) * 1000)
        downloadedDurationMs = Int(max(0, event.segmentsDownloadedDuration) * 1000)
    }

    var hasProgress: Bool {
        transferredBytes > 0 || transferDurationMs > 0 || downloadedDurationMs > 0
    }

    func isAhead(of previous: AccessLogProgressSignature?) -> Bool {
        guard let previous else { return false }
        return transferredBytes > previous.transferredBytes
            || transferDurationMs > previous.transferDurationMs
            || downloadedDurationMs > previous.downloadedDurationMs
    }
}
