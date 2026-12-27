import Foundation
import AVFoundation
import PMSKit

extension PlaybackController {

    func diagnosticFields(_ fields: [String: DiagnosticFieldValue]) -> [String: DiagnosticFieldValue] {
        var merged: [String: DiagnosticFieldValue] = [
            "session": .identifier(sessionID),
            "item_type": .label(item.type),
            "media_index": .int(mediaIndex),
            "quality_label": .label(StreamingQuality.label(kbps: maxVideoBitrateKbps)),
            "quality_kbps": .int(maxVideoBitrateKbps),
        ]
        merged.merge(fields) { _, new in new }
        return merged
    }

    func sourceDiagnosticFields() -> [String: DiagnosticFieldValue] {
        PlaybackSourceSummary.plex(item: item, mediaIndex: mediaIndex).diagnosticFields
    }

    func mediaBrowserSourceDiagnosticFields(_ source: MediaBrowserPlaybackSourceMetadata?) -> [String: DiagnosticFieldValue] {
        PlaybackSourceSummary.mediaBrowser(source)?.diagnosticFields ?? [:]
    }

    /// Closed-enum playback explanations only. Never export raw backend reason arrays or prose.
    func playbackExplanationDiagnosticFields() -> [String: DiagnosticFieldValue] {
        [
            "playback_explanation_lane": .label(diagnostics.playbackExplanation.lane.rawValue),
            "playback_explanation_reasons": .label(
                diagnostics.playbackExplanation.diagnosticTokens.joined(separator: ",")),
        ]
    }

    func decisionDiagnosticFields(_ decision: DecisionResponse) -> [String: DiagnosticFieldValue] {
        var fields: [String: DiagnosticFieldValue] = [
            "pms_decision_mode": .label(Self.decisionModeLabel(decision)),
            "saves_video_encode": .bool(decision.savesVideoEncode),
            "plays_whole_file_directly": .bool(decision.playsWholeFileDirectly),
            "part_decision": .label(decision.partDecision),
            "video_decision": .label(decision.videoDecision),
            "audio_decision": .label(decision.audioDecision),
        ]
        if let code = decision.generalDecisionCode {
            fields["general_decision_code"] = .int(code)
        }
        if let code = decision.mdeDecisionCode {
            fields["mde_decision_code"] = .int(code)
        }
        // Do not export Plex's open-ended prose. Structured decisions and the closed-enum
        // normalized explanation carry the useful facts without a backend-controlled leak path.
        return fields
    }

    static func decisionModeLabel(_ decision: DecisionResponse) -> String {
        switch decision.decision {
        case .directPlay:
            return "direct_play"
        case .transcode:
            return "transcode"
        case .unsupported:
            return "unsupported"
        }
    }

    func runtimeSnapshotFields() -> [String: DiagnosticFieldValue] {
        var fields: [String: DiagnosticFieldValue] = [
            "target_bitrate_kbps": .int(diagnostics.targetBitrateKbps),
            "target_bitrate_label": .label(diagnostics.targetBitrateLabel),
            "source_bitrate_kbps": .int(diagnostics.sourceBitrateKbps),
            "observed_bitrate_kbps": .double(diagnostics.observedBitrateKbps),
            "observed_bitrate_state": .label(String(describing: diagnostics.observedBitrateState)),
            "indicated_bitrate_kbps": .double(diagnostics.indicatedBitrateKbps),
            "indicated_average_bitrate_kbps": .double(diagnostics.indicatedAverageBitrateKbps),
            "average_video_bitrate_kbps": .double(diagnostics.averageVideoBitrateKbps),
            "required_bitrate_kbps": .double(diagnostics.requiredBitrateKbps),
            "buffer_ahead_seconds": .double(diagnostics.bufferedAheadSeconds),
            "likely_to_keep_up": .bool(diagnostics.likelyToKeepUp),
            "stall_count": .int(diagnostics.stalls),
            "dropped_frames": .int(diagnostics.droppedFrames),
            "decision_summary": .text(diagnostics.decisionText),
        ]
        // `isTranscoding` outlives a cleared delivery, so log it only beside a chosen method.
        if diagnostics.playbackExplanation.lane != .notChosen {
            fields["is_transcoding"] = .bool(diagnostics.isTranscoding)
        }
        fields.merge(hdrSnapshotFields()) { current, _ in current }
        fields.merge(playbackExplanationDiagnosticFields()) { current, _ in current }
        return fields
    }

    /// HDR facts for exported snapshots (#195): source classification, runtime probe
    /// label, and the tone-map inference. Labels only — never URLs/tokens/titles.
    private func hdrSnapshotFields() -> [String: DiagnosticFieldValue] {
        var fields: [String: DiagnosticFieldValue] = [:]
        if let sourceHDR = diagnostics.sourceHDRLabel {
            fields["source_hdr_detail"] = .label(sourceHDR)
        }
        if let format = diagnostics.sourceHDRFormat {
            fields["source_hdr"] = .label(format.rawValue)
        }
        if let runtimeHDR = diagnostics.runtimeContainsHDR {
            fields["runtime_hdr"] = .label(runtimeHDR ? "hdr" : "sdr")
        }
        if let transfer = diagnostics.runtimeTransferFunction {
            fields["runtime_transfer"] = .label(transfer)
        }
        if let fourCC = diagnostics.runtimeVideoCodecFourCC {
            fields["runtime_video_codec"] = .label(fourCC)
        }
        if let eligible = diagnostics.runtimeEligibleForHDR {
            fields["hdr_eligible"] = .bool(eligible)
        }
        fields["display_capability"] = .label(diagnostics.displayCapabilityLabel)
        if let rendered = diagnostics.renderedLabel {
            fields["rendered"] = .label(rendered)
        }
        return fields
    }

    static func timeControlStatusLabel(_ status: AVPlayer.TimeControlStatus) -> String {
        switch status {
        case .paused:
            return "paused"
        case .waitingToPlayAtSpecifiedRate:
            return "waiting"
        case .playing:
            return "playing"
        @unknown default:
            return "unknown"
        }
    }

    static func itemStatusLabel(_ status: AVPlayerItem.Status) -> String {
        switch status {
        case .unknown:
            return "unknown"
        case .readyToPlay:
            return "readyToPlay"
        case .failed:
            return "failed"
        @unknown default:
            return "unknown"
        }
    }

    static func playerStatusLabel(_ status: AVPlayer.Status) -> String {
        switch status {
        case .unknown:
            return "unknown"
        case .readyToPlay:
            return "readyToPlay"
        case .failed:
            return "failed"
        @unknown default:
            return "unknown"
        }
    }

    /// Active audio/subtitle names for the Stats panel (#331), read through the same loaders
    /// the Audio and Subtitles menus use so the panel never names a different track than the
    /// menu's checkmark. Read-only: nothing is selected or reopened.
    func activeTrackNamesForStats() async -> PlaybackStatsSummary.Tracks {
        #if DEBUG
        if let fixtureTracks = DebugStatsFixture.tracks { return fixtureTracks }
        #endif
        let audio = supportsMetadataAudioSelection ? loadAudioStreamChoices() : await loadAudioTracks()
        let audioName = audio.flatMap { snapshot in
            snapshot.tracks.first { $0.id == snapshot.selectedID }?.displayName
        }
        guard let subtitles = try? await loadSubtitleTracks(),
              let selected = subtitles.tracks.first(where: { $0.id == subtitles.selectedID }) else {
            return .init(audioName: audioName)
        }
        let isOff = switch selected.id {
        case .avFoundationOff, .plexOff, .mediaBrowserOff, .offlineOff: true
        default: false
        }
        return .init(audioName: audioName,
                     subtitleName: isOff ? nil : selected.displayName,
                     subtitlesOff: isOff)
    }

    static func errorDomainFamily(_ domain: String) -> String {
        DiagnosticRedactor.errorDomainFamily(domain)
    }
}
