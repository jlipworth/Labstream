import Foundation

/// The client transcode profile we advertise to PMS via `X-Plex-Client-Profile-Extra`.
///
/// The directive grammar (ported from research/09's worked example) is a `+`-separated
/// list of directives, each of the form `name(key=value&key=value&...)`. We declare:
///   - `add-transcode-target` for HLS so PMS knows we want segmented HLS output,
///     listing the containers / video codecs / audio codecs we can play.
///   - `add-limitation` capping the video bitrate so PMS transcodes down to our cap.
///
/// AVPlayer (visionOS and iPadOS alike) plays HLS with fMP4 or MPEG-TS segments and H.264 / HEVC video
/// (HEVC over HLS requires the fMP4 container — see research/09 — which is why `mp4` is
/// listed as a transcode-target container alongside `ts`).
public struct DeviceProfile: Sendable, Equatable {
    /// The fully-rendered value for the `X-Plex-Client-Profile-Extra` param.
    public let clientProfileExtra: String

    public init(clientProfileExtra: String) {
        self.clientProfileExtra = clientProfileExtra
    }

    /// Build the streaming device profile (shared by every Apple platform — the AVPlayer
    /// codec surface is identical), capping the transcoded video bitrate and, for
    /// low/mid quality ladder rungs, audio bitrate.
    /// - Parameter maxVideoBitrateKbps: hard cap on transcoded video bitrate, in kbps.
    /// - Parameter maxAudioBitrateKbps: optional cap on transcoded audio bitrate, in kbps.
    /// GH #196 spike (a): the Dolby Vision direct-play directive appended when the
    /// experimental DV-signalling setting is on. MP4-family only (DV MP4s carry real
    /// `dvh1`/`dvhe` sample entries); default-off so the shipping profile is unchanged.
    /// Device-unverified — see issue #196 for the pending headset matrix.
    static let dolbyVisionDirectPlayDirective =
        "add-direct-play-profile(type=videoProfile&container=mp4,m4v,mov&videoCodec=hevc&videoProfile=dvhe.05,dvhe.08,dvh1.05,dvh1.08&audioCodec=aac,ac3,eac3)"

    /// - Parameter prefersTransportStream: ask for H.264 in MPEG-TS before fMP4. Only for an H.264
    ///   source: PMS uses the first target it can produce, so it would convert HEVC to H.264.
    public static func streaming(maxVideoBitrateKbps: Int,
                                 maxAudioBitrateKbps: Int? = nil,
                                 advertiseDolbyVision: Bool = false,
                                 prefersTransportStream: Bool = false) -> DeviceProfile {
        build(maxVideoBitrateKbps: maxVideoBitrateKbps,
              maxAudioBitrateKbps: maxAudioBitrateKbps,
              advertiseDolbyVision: advertiseDolbyVision,
              prefersTransportStream: prefersTransportStream,
              includeDirectPlayProbe: false)
    }

    /// Direct-play-capable profile used ONLY by the decision probe (issue #7). Prepends an
    /// `add-direct-play-profile` and marks the bitrate limit `isRequired=true` so above-cap
    /// sources are forced to transcode rather than direct-played over the cap. NOT used by the
    /// production playback request yet.
    ///
    /// Whitelists only the lowest-risk codec/container/audio intersection that AVPlayer
    /// can also open as a local offline file: H.264/HEVC video in MP4-family containers
    /// (`mp4`, `m4v`, `mov`) with AAC or AC-3 audio (research/13 §1.1, §3.1). AV1 /
    /// Dolby Vision / TrueHD / DTS / EAC3 are deliberately omitted so they
    /// fall to the transcode path until verified on-device.
    ///
    /// The two `add-transcode-target` directives are identical to `streaming(...)` so
    /// above-cap (or non-whitelisted) sources still have a valid transcode target.
    /// - Parameter maxVideoBitrateKbps: hard cap on video bitrate, in kbps; `isRequired=true`.
    /// - Parameter maxAudioBitrateKbps: optional cap on audio bitrate, in kbps.
    public static func directPlayProbe(maxVideoBitrateKbps: Int,
                                       maxAudioBitrateKbps: Int? = nil,
                                       advertiseDolbyVision: Bool = false) -> DeviceProfile {
        build(maxVideoBitrateKbps: maxVideoBitrateKbps,
              maxAudioBitrateKbps: maxAudioBitrateKbps,
              advertiseDolbyVision: advertiseDolbyVision,
              prefersTransportStream: false,
              includeDirectPlayProbe: true)
    }

    private static func build(maxVideoBitrateKbps: Int,
                              maxAudioBitrateKbps: Int?,
                              advertiseDolbyVision: Bool,
                              prefersTransportStream: Bool,
                              includeDirectPlayProbe: Bool) -> DeviceProfile {
        // HEVC over HLS must use the fMP4 (mp4) container; H.264 works in both ts and mp4.
        var directives: [String] = []
        if advertiseDolbyVision {
            directives.append(dolbyVisionDirectPlayDirective)
        }
        if includeDirectPlayProbe {
            directives.append("add-direct-play-profile(type=videoProfile&container=mp4,m4v,mov&videoCodec=h264,hevc&audioCodec=aac,ac3)")
        }
        let videoBitrateSuffix = includeDirectPlayProbe ? "&isRequired=true" : ""
        if prefersTransportStream {
            // PMS also accepts `container=ts`, but then lists an fMP4 header in the playlist.
            directives.append("add-transcode-target(type=videoProfile&context=streaming&protocol=hls&container=mpegts&videoCodec=h264&audioCodec=aac,ac3)")
        }
        directives.append(contentsOf: [
            "add-transcode-target(type=videoProfile&context=streaming&protocol=hls&container=mp4&videoCodec=h264,hevc&audioCodec=aac,ac3)",
            "add-transcode-target(type=videoProfile&context=streaming&protocol=hls&container=ts&videoCodec=h264&audioCodec=aac,ac3)",
            "add-limitation(scope=videoCodec&scopeName=*&type=upperBound&name=video.bitrate&value=\(maxVideoBitrateKbps)\(videoBitrateSuffix))",
        ])
        if let maxAudioBitrateKbps {
            directives.append("add-limitation(scope=audioCodec&scopeName=*&type=upperBound&name=audio.bitrate&value=\(maxAudioBitrateKbps))")
        }
        return DeviceProfile(clientProfileExtra: directives.joined(separator: "+"))
    }
}
