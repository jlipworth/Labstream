import Foundation

/// Forces video encoding for explicit Maximum intent, an approved fallback, or the DV guard.
/// The caller retains the Original consent gate; an unapproved Original request stays copy-capable.
public enum PlexVideoTranscodePolicy {
    public static func shouldForceVideoTranscode(selectedQualityKbps: Int,
                                                 directPlayProductionFallback: Bool,
                                                 dolbyVisionGuardActive: Bool) -> Bool {
        dolbyVisionGuardActive
            || directPlayProductionFallback
            || selectedQualityKbps == StreamingQuality.maxTranscodedKbps
    }
}

/// Video-copy remux and audio conversion do not require video-encoding consent.
/// Unknown decisions must not silently authorize video encoding for Original quality.
public enum VideoTranscodeConsentPolicy {
    public static func requiresConsent(selectedQualityKbps: Int,
                                       approvedForCurrentItem: Bool,
                                       videoDecision: String?,
                                       forcesVideoEncoding: Bool) -> Bool {
        guard selectedQualityKbps <= 0, !approvedForCurrentItem else { return false }
        if forcesVideoEncoding { return true }
        switch videoDecision?.lowercased() {
        case "copy", "directplay": return false
        default: return true
        }
    }
}

/// AVPlayer can reject a single-rendition Plex HDR master before decoding, for two reasons:
/// - The master declares HDR and the display is SDR.
/// - The video is marked HDR but the master does not say so (CoreMedia -12927). Plex sends this when it
///   converts an HDR film without tone mapping: 8-bit H.264 that is still PQ (#680).
///
/// Opening the media playlist avoids both and keeps the encoded color metadata; never relabel HDR as SDR.
/// Only same-origin HTTP(S) children of an unambiguous single variant are eligible.
public enum PlexHLSMediaPlaylistPolicy {
    /// - Parameter undeclaredHDRPossible: the source is or may be HDR, and the server may have converted it.
    ///   An SDR result, for example from a server that tone-maps, does not need this but may use it too.
    public static func mediaPlaylist(in master: String, baseURL: URL,
                                     hdrDisplayEligible: Bool,
                                     undeclaredHDRPossible: Bool = false) -> URL? {
        guard ["http", "https"].contains(baseURL.scheme?.lowercased() ?? "") else { return nil }
        let lines = master.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard lines.first == "#EXTM3U",
              !lines.contains(where: { $0.hasPrefix("#EXT-X-MEDIA:") }),
              lines.filter({ $0.hasPrefix("#EXT-X-STREAM-INF:") }).count == 1,
              let variantIndex = lines.firstIndex(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") }),
              lines.filter({ !$0.hasPrefix("#") }).count == 1,
              variantIndex + 1 < lines.count else { return nil }
        let range = lines[variantIndex].dropFirst("#EXT-X-STREAM-INF:".count).split(separator: ",")
            .first { $0.hasPrefix("VIDEO-RANGE=") }
        switch range {
        case "VIDEO-RANGE=PQ", "VIDEO-RANGE=HLG": guard !hdrDisplayEligible else { return nil }
        case nil: guard undeclaredHDRPossible else { return nil }
        default: return nil
        }
        let child = lines[variantIndex + 1]
        guard !child.isEmpty, !child.hasPrefix("#"),
              let url = URL(string: child, relativeTo: baseURL)?.absoluteURL,
              url.scheme == baseURL.scheme, url.host == baseURL.host, url.port == baseURL.port,
              url.user == nil, url.password == nil,
              url.pathExtension.lowercased() == "m3u8" else { return nil }
        return url
    }
}
