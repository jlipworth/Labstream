import Foundation

/// The audio track a server-prepared download should ask the backend to bake into the output file.
public struct DownloadAudioTrackSelection: Sendable, Equatable {
    /// Plex uses `Stream.id`; Jellyfin/Emby canonical streams map `MediaStream.Index` into `id`.
    public let streamIndex: Int
    /// Short user-facing label suitable for picker/download sheet captions.
    public let displayName: String

    public init(streamIndex: Int, displayName: String) {
        self.streamIndex = streamIndex
        self.displayName = displayName
    }
}

/// Shared audio-track defaulting for offline-download starts.
///
/// Server-prepared download lanes usually produce one audio stream. When the caller has an active
/// playback override, use it. Otherwise mirror the player's metadata fallback: selected track,
/// container default, then first audio stream.
public enum DownloadAudioSelectionPolicy {
    public static func selectedAudioStreamIndex(part: Part?,
                                                overrideStreamIndex: Int? = nil,
                                                preferredLanguage: String? = nil,
                                                preferredRole: AudioStreamRole = .main) -> Int? {
        selectedAudioTrack(part: part, overrideStreamIndex: overrideStreamIndex,
                           preferredLanguage: preferredLanguage,
                           preferredRole: preferredRole)?.streamIndex
    }

    public static func selectedAudioTrack(part: Part?,
                                          overrideStreamIndex: Int? = nil,
                                          preferredLanguage: String? = nil,
                                          preferredRole: AudioStreamRole = .main) -> DownloadAudioTrackSelection? {
        let streams = part?.audioStreams ?? []
        if let overrideStreamIndex, overrideStreamIndex >= 0 {
            let match = matchedAudioStream(part: part, streamIdentifier: overrideStreamIndex)
            // The selection carries the matched stream's `Stream.id` (what Plex's audioStreamID
            // expects), even when the override matched by container index.
            return makeSelection(streamIndex: match?.id ?? overrideStreamIndex, stream: match, position: nil)
        }

        let preferred = preferredLanguage.flatMap { language in
            best(in: streams.filter {
                languageMatches($0, preferredLanguage: language) && $0.audioRole == preferredRole
            })
        }
        let fallback = preferredLanguage == nil ? streams : streams.filter { $0.audioRole == preferredRole }
        let existingFallback = preferredFallback(in: fallback) ?? preferredFallback(in: streams)
        guard let selected = preferred ?? existingFallback else {
            return nil
        }
        let position = streams.firstIndex(where: { $0.id == selected.id }).map { $0 + 1 }
        return makeSelection(streamIndex: selected.id, stream: selected, position: position)
    }

    /// The audio stream an override value names: an exact `Stream.id` match first, then a
    /// container `Stream.index` match. Callers sending the selection to Plex must send the
    /// returned stream's `id`, never the raw override value.
    public static func matchedAudioStream(part: Part?, streamIdentifier: Int) -> Stream? {
        let streams = part?.audioStreams ?? []
        return streams.first { $0.id == streamIdentifier }
            ?? streams.first { $0.index == streamIdentifier }
    }

    private static func preferredFallback(in streams: [Stream]) -> Stream? {
        if let selected = streams.first(where: { $0.selected == true }) {
            return selected
        }
        if let defaultStream = streams.first(where: { $0.isDefault == true }) {
            return defaultStream
        }
        return streams.first
    }

    private static func best(in streams: [Stream]) -> Stream? {
        streams.enumerated().min { lhs, rhs in
            let l = (lhs.element.selected == true ? 0 : lhs.element.isDefault == true ? 1 : 2,
                     lhs.element.id, lhs.offset)
            let r = (rhs.element.selected == true ? 0 : rhs.element.isDefault == true ? 1 : 2,
                     rhs.element.id, rhs.offset)
            return l < r
        }?.element
    }

    private static func languageMatches(_ stream: Stream, preferredLanguage: String) -> Bool {
        let wanted = normalizedLanguageCodes(preferredLanguage)
        guard !wanted.isEmpty else { return false }
        let candidates = [stream.languageTag, stream.languageCode, stream.language]
            .compactMap { $0 }
            .flatMap(normalizedLanguageCodes)
        return candidates.contains { wanted.contains($0) }
    }

    private static func normalizedLanguageCodes(_ raw: String) -> Set<String> {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !value.isEmpty else { return [] }
        let base = value.split(separator: "-").first.map(String.init) ?? value
        var result: Set<String> = [value, base]
        let threeToTwo = [
            "eng": "en", "spa": "es", "fre": "fr", "fra": "fr", "ger": "de", "deu": "de",
            "ita": "it", "por": "pt", "jpn": "ja", "kor": "ko", "chi": "zh", "zho": "zh",
            "dut": "nl", "nld": "nl", "swe": "sv", "nor": "no", "dan": "da", "fin": "fi",
        ]
        if let two = threeToTwo[base] { result.insert(two) }
        if let localized = Locale.current.localizedString(forLanguageCode: base)?.lowercased() {
            result.insert(localized)
        }
        return result
    }

    private static func makeSelection(streamIndex: Int,
                                      stream: Stream?,
                                      position: Int?) -> DownloadAudioTrackSelection {
        let displayName = displayName(for: stream, streamIndex: streamIndex, position: position)
        return DownloadAudioTrackSelection(streamIndex: streamIndex, displayName: displayName)
    }

    private static func displayName(for stream: Stream?,
                                    streamIndex: Int,
                                    position: Int?) -> String {
        if let label = firstNonEmpty(stream?.displayTitle, stream?.extendedDisplayTitle) {
            if let stream, stream.audioRole != .main,
               let role = stream.roleLabel, !label.lowercased().contains(role.lowercased()) {
                return label + " (\(role))"
            }
            return label
        }

        var pieces: [String] = []
        if let language = firstNonEmpty(stream?.language, stream?.title) {
            pieces.append(language)
        }
        if let format = AVFormatLabels.audioDisplayName(codec: stream?.codec,
                                                        channels: stream?.channels,
                                                        profile: stream?.profile) {
            pieces.append(format)
        }
        if !pieces.isEmpty {
            return pieces.joined(separator: " · ")
        }
        if let position {
            return "Track \(position)"
        }
        return "Track \(streamIndex)"
    }

    private static func firstNonEmpty(_ values: String?...) -> String? {
        values
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }
}
