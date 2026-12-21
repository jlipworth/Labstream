#if DEBUG
import AVFoundation
import Foundation
import PMSKit

extension PlaybackController {
    /// Allowlisted read-only facts; no URL, token, title, raw session ID, or error text.
    func debugEvidenceSnapshot() -> DebugPlaybackEvidence.Snapshot {
        var video: DebugPlaybackEvidence.Decision = .unknown
        var audio: DebugPlaybackEvidence.Decision = .unknown
        var provenance: DebugPlaybackEvidence.Provenance = .unknown
        if let decision = lastPlexDecision {
            if ["copy", "directplay"].contains(decision.videoDecision?.lowercased() ?? "") { video = .copy }
            if decision.videoDecision?.lowercased() == "transcode" { video = .encode }
            if ["copy", "directplay"].contains(decision.audioDecision?.lowercased() ?? "") { audio = .copy }
            if decision.audioDecision?.lowercased() == "transcode" { audio = .encode }
            if video != .unknown { provenance = .serverDecision }
        } else if mediaBrowserVideoCopyEnforced {
            video = .copy; provenance = .enforcedRequest
        } else if remotePlayMethod == .directPlay {
            // The negotiated original-file lane copies both streams. This records the
            // server decision, not independent verification of rendered media or cleanup.
            video = .copy; audio = .copy; provenance = .serverDecision
        }
        let backend: DebugPlaybackEvidence.Backend
        switch sessionSource {
        case .plex: backend = .plex
        case .offline: backend = .offline
        case .mediaBrowser(let session):
            backend = .init(rawValue: session.backend.rawValue) ?? .unknown
        }
        let position = player.currentTime().seconds
        let buffer = player.currentItem.map(bufferedAheadSeconds) ?? diagnostics.bufferedAheadSeconds
        let phase: DebugPlaybackEvidence.Phase = debugCleanupRequested ? .stopped
            : videoTranscodeConsent.isPending ? .consent
            : playbackError.isFailed ? .failed
            : player.timeControlStatus == .playing ? .playing
            : player.timeControlStatus == .waitingToPlayAtSpecifiedRate ? .waiting : .paused
        return .init(buildNumber: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0,
            phase: phase, bufferBucketSeconds: buffer.isFinite ? Int(min(3600, max(0, buffer))) / 5 * 5 : 0,
            renderedFormat: ["avc1", "avc3", "hvc1", "hev1", "dvh1", "dvhe"].contains(diagnostics.runtimeVideoCodecFourCC ?? "")
                ? diagnostics.runtimeVideoCodecFourCC! : "unknown", schemaVersion: 1, generation: playbackGeneration,
            backend: backend,
            qualityKbps: max(0, min(1_000_000, userSelectedMaxVideoBitrateKbps)),
            videoDecision: video, videoProvenance: provenance, audioDecision: audio,
            consent: videoTranscodeConsent.isPending ? .pending : .notPending,
            visibleAttachment: debugVisibleAttachmentCount == 0 ? .detached
                : debugVisibleWindowIsVisible.map { $0() ? .attached : .detached } ?? .unknown,
            positionBucketSeconds: position.isFinite ? Int(min(604_800, max(0, position))) / 5 * 5 : 0,
            cleanupRequested: debugCleanupRequested, serverCleanup: "unknown",
            deliveryTransport: DebugPlaybackEvidence.deliveryTransport(
                assetURL: (player.currentItem?.asset as? AVURLAsset)?.url,
                originalFileRoute: remotePlayMethod == .directPlay))
    }

    func setOfflineSubtitleCueLoaderForP7Testing(_ loader: @escaping OfflineSubtitleCueLoader) {
        offlineSubtitleCueLoader = loader
    }

    /// Test seam for #526: stands in for an in-flight restart's `load()` bumping the generation
    /// while a retry task's join is held, an interleaving no public API forces deterministically.
    func advancePlaybackGenerationForTesting() {
        playbackGeneration += 1
    }
}
#endif
