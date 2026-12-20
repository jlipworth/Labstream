import Foundation

/// Emby uses `m4s` for fragmented MP4 HLS, unlike Jellyfin's `mp4` dialect.
/// Keep the same fail-closed video-copy and alternate-rendition validation contract.
public enum EmbyVideoCopyPolicy {
    /// Segment length requested for the fragmented-MP4 video-copy lane (#420).
    public static let fragmentedMP4SegmentSeconds = 2

    public static func usesTransportStreamRecovery(videoCodec: String?, prefersStaticRecovery: Bool) -> Bool {
        prefersStaticRecovery && videoCodec?.lowercased() == "h264"
    }

    public static func canAttemptCopy(videoCodec: String?, transcodeReasons: [String],
                                      requiresVideoTransform: Bool) -> Bool {
        JellyfinVideoCopyPolicy.canAttemptCopy(videoCodec: videoCodec,
            transcodeReasons: transcodeReasons, requiresVideoTransform: requiresVideoTransform)
    }

    public static func copyURL(_ url: URL, forceAAC: Bool = false, useMPEGTS: Bool = false) -> URL? {
        guard let copy = JellyfinVideoCopyPolicy.copyURL(url) else { return nil }
        var removing: Set<String> = ["segmentlength"]
        var setting: [(String, String)] = [("SegmentContainer", useMPEGTS ? "ts" : "m4s")]
        if !useMPEGTS {
            // #420: Emby muxes each fMP4 segment as one fragment with all video samples ahead
            // of the audio. At 6 s per 4K segment, a back-pressured video renderer leaves
            // AVPlayer reaching that audio seconds late and discarding it (audible dropouts).
            // Short segments bound how far audio can trail its video.
            setting.append(("SegmentLength", String(fragmentedMP4SegmentSeconds)))
        }
        if forceAAC {
            removing.formUnion(["audiocodec", "allowaudiostreamcopy"])
            setting.append(contentsOf: [
                ("AudioCodec", "aac"),
                ("AllowAudioStreamCopy", "false"),
            ])
        }
        return JellyfinVideoCopyPolicy.replacingQueryItems(in: copy, removing: removing, setting: setting)
    }

    /// An on-demand VOD recovery child owns the full timeline. Preserve session and
    /// track authority but remove server priming before AVPlayer performs its own seek.
    public static func fullTimelineURL(_ url: URL) -> URL? {
        JellyfinVideoCopyPolicy.replacingQueryItems(in: url, removing: ["starttimeticks"])
    }

    public static func copyChild(in master: String, baseURL: URL, forceAAC: Bool = false, useMPEGTS: Bool = false) -> URL? {
        guard let child = JellyfinVideoCopyPolicy.copyChild(in: master, baseURL: baseURL) else { return nil }
        return copyURL(child, forceAAC: forceAAC, useMPEGTS: useMPEGTS)
    }
}

/// Emby's cold AV1 decode/encode can outlive AVFoundation's first-media deadline.
/// A bounded warm-up keeps the initial request alive before AVPlayer attaches.
public enum EmbyStartupPrewarmPolicy {
    public static let budgetSeconds: Double = 20

    public static func shouldPrewarm(isTranscode: Bool, videoCodec: String?, resumeMilliseconds: Int?) -> Bool {
        isTranscode && videoCodec?.lowercased() == "av1"
            && (resumeMilliseconds == nil || resumeMilliseconds == 0)
    }
}

/// #421: Emby can start two transcodes for one video-copy session when an `init.mp4`
/// request lands while a seek-gap restart has the job unregistered. Both write the same
/// init and segments, and AVPlayer may then reject the served init (`fmt?`). A second open
/// of the same verified copy lane normally succeeds, so it precedes the encode-consent prompt.
public enum EmbyCopyReopenRetryPolicy {
    public static func shouldRetry(isEmby: Bool, videoCopyEnforced: Bool, bitrateCeilingKbps: Int,
                                   videoTranscodeApproved: Bool, retryAlreadyUsed: Bool,
                                   failureIsTerminal: Bool) -> Bool {
        isEmby && videoCopyEnforced && bitrateCeilingKbps <= 0 && !videoTranscodeApproved
            && !retryAlreadyUsed && !failureIsTerminal
    }
}

/// #304: avoid offset-primed HLS/proxy startup for the verified 10-bit SDR copy lane.
/// This does not choose a codec or relax a bitrate ceiling; it preserves negotiation.
public enum EmbyHEVCSDRTimelinePolicy {
    public static func shouldUseNativeTimeline(url: URL,
                                              playMethod: MediaBrowserPlayMethod?,
                                              source: MediaBrowserPlaybackSourceMetadata?,
                                              videoCopyEnforced: Bool,
                                              bitrateCeilingKbps: Int,
                                              requiresVideoTransform: Bool) -> Bool {
        guard playMethod == .transcode, !requiresVideoTransform,
              source?.videoCodec?.lowercased() == "hevc",
              source?.hdr?.format == .sdr, source?.hdr?.bitDepth == 10,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.pathExtension.lowercased() == "m3u8" else { return false }
        if videoCopyEnforced { return true }
        // For a capped negotiation, require positive copy-compatible evidence and
        // a known source bitrate within the ceiling. Unknown/video-transform reasons,
        // Maximum, and sources requiring a bitrate reduction retain the existing path.
        guard bitrateCeilingKbps > 0, let bitrate = source?.bitrate,
              bitrate > 0, bitrate <= bitrateCeilingKbps,
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return false }
        let values = query.filter { $0.name.lowercased() == "transcodereasons" }
        guard values.count == 1, let value = values[0].value, !value.isEmpty else { return false }
        let reasons = value.components(separatedBy: ",")
        return EmbyVideoCopyPolicy.canAttemptCopy(videoCodec: source?.videoCodec,
            transcodeReasons: reasons, requiresVideoTransform: false)
    }
}
