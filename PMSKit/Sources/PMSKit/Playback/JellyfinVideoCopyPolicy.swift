import Foundation

/// Original-quality Jellyfin HLS must never expose an encoder variant to AVPlayer.
/// `AllowVideoStreamCopy` is permission, not a decision. Explicit `VideoCodec=copy`
/// keeps the server's audio conversion while forbidding video encoding.
public enum JellyfinVideoCopyPolicy {
    public static func canAttemptCopy(videoCodec: String?, transcodeReasons: [String],
                                      requiresVideoTransform: Bool) -> Bool {
        guard !requiresVideoTransform,
              ["h264", "hevc"].contains(videoCodec?.lowercased() ?? "") else { return false }
        let copySafeReasons: Set<String> = [
            "ContainerNotSupported", "AudioCodecNotSupported", "AudioProfileNotSupported",
            "AudioChannelsNotSupported", "AudioBitrateNotSupported", "AudioSampleRateNotSupported",
            "AudioBitDepthNotSupported", "ContainerBitrateExceedsLimit"
        ]
        return transcodeReasons.allSatisfy { copySafeReasons.contains($0) }
    }

    public static func copyURL(_ url: URL) -> URL? {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(c.scheme?.lowercased() ?? ""),
              c.host != nil, c.user == nil, c.password == nil,
              url.pathExtension.lowercased() == "m3u8" else { return nil }
        return replacingQueryItems(in: url, setting: [
            ("AllowVideoStreamCopy", "true"),
            ("EnableAdaptiveBitrateStreaming", "false"),
            ("SegmentContainer", "mp4"),
            ("VideoCodec", "copy"),
        ])
    }

    static func replacingQueryItems(in url: URL,
                                    removing: Set<String> = [],
                                    setting: [(String, String)] = []) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let drop = removing.union(setting.map { $0.0.lowercased() })
        var items = components.queryItems ?? []
        items.removeAll { drop.contains($0.name.lowercased()) }
        items.append(contentsOf: setting.map { URLQueryItem(name: $0.0, value: $0.1) })
        components.queryItems = items
        return components.url
    }

    /// Jellyfin adds SDR encode alternatives to HDR-copy masters. Select only the primary
    /// copy child, never an alternate that explicitly disables copy. Do not drop external
    /// audio/subtitle renditions: those require a separately validated delivery path.
    public static func copyChild(in master: String, baseURL: URL) -> URL? {
        let lines = master.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.first == "#EXTM3U",
              !lines.contains(where: { $0.hasPrefix("#EXT-X-MEDIA:") }),
              let index = lines.firstIndex(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") }),
              index + 1 < lines.count, !lines[index + 1].hasPrefix("#"),
              let child = URL(string: lines[index + 1], relativeTo: baseURL)?.absoluteURL,
              child.scheme == baseURL.scheme, child.host == baseURL.host, child.port == baseURL.port,
              let query = URLComponents(url: child, resolvingAgainstBaseURL: false)?.queryItems,
              query.filter({ $0.name.lowercased() == "videocodec" }).map(\.value) == ["copy"],
              !query.contains(where: { $0.name.lowercased() == "allowvideostreamcopy" && $0.value?.lowercased() != "true" })
        else { return nil }
        return copyURL(child)
    }
}
