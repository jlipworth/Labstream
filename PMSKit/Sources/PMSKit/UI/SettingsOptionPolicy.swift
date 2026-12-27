/// Settings options that don't work with every server. Hiding one keeps its saved value.
public enum SettingsOption: CaseIterable, Sendable {
    /// Auto Play Up Next and its countdown.
    case upNext
    case skipIntroAndCredits
    case burnSubtitles
}

public enum SettingsOptionPolicy {
    /// Up Next and burn-in only ever apply to a Plex stream. Skip ranges come from Plex markers,
    /// which a Plex download keeps, and downloads play whichever server is active.
    public static func isShown(_ option: SettingsOption, backend: MediaBackendID, includesDownloads: Bool) -> Bool {
        switch option {
        case .upNext, .burnSubtitles: backend == .plex
        case .skipIntroAndCredits: backend == .plex || includesDownloads
        }
    }

    public static func skipNote(backend: MediaBackendID, includesDownloads: Bool) -> String? {
        guard backend != .plex,
              isShown(.skipIntroAndCredits, backend: backend, includesDownloads: includesDownloads) else { return nil }
        return "With \(backend.displayName), Skip Intro and Skip Credits apply only to Plex downloads."
    }

    /// The switch also covers hotspots and Low Data Mode, so it matters on devices without cellular.
    public static func costlyNetworkTitle(hasCellular: Bool) -> String {
        hasCellular ? "Use cellular data for downloads" : "Allow downloads on hotspots and in Low Data Mode"
    }

    public static func costlyNetworkNote(hasCellular: Bool) -> String {
        hasCellular
            ? "Cellular downloads are off by default; while off, downloads also avoid Low Data Mode and expensive networks such as a personal hotspot."
            : "Downloads avoid personal hotspots and networks in Low Data Mode unless you allow them."
    }
}
