#if !os(tvOS)
import Foundation
import PMSKit
import Testing
@testable import Labstream

@Suite("Download options sheet policy")
struct DownloadOptionsSheetPolicyTests {
    private static func makeItem(
        width: Int? = 3_840,
        height: Int? = 2_160,
        streams: [PMSKit.Stream] = []
    ) -> MediaItem {
        let part = Part(id: 101, key: "/library/parts/101", size: 4_000_000_000,
                        container: "mkv", streams: streams)
        let media = Media(id: 1, width: width, height: height, videoCodec: "hevc",
                          container: "mkv", part: [part])
        return MediaItem(ratingKey: "fixture-item-1", title: "Sample Fixture",
                         type: "movie", media: [media])
    }

    // MARK: - Quality & Preset Resolution

    @Test("Plex original quality preset is extracted only on Plex")
    func plexOriginalQualityExtractionByBackend() {
        let presets = [
            DownloadPresetPolicy.compatibleOriginalQualityName,
            "1080p 8 Mbps",
            "720p 4 Mbps",
        ]

        #expect(DownloadOptionsSheetPolicy.plexOriginalOptimizePreset(in: presets, backend: .plex)
                == DownloadPresetPolicy.compatibleOriginalQualityName)
        #expect(DownloadOptionsSheetPolicy.optimizePresetsExcludingPlexOriginal(presets, backend: .plex)
                == ["1080p 8 Mbps", "720p 4 Mbps"])

        for backend in [DownloadBackendKind.jellyfin, .emby] {
            #expect(DownloadOptionsSheetPolicy.plexOriginalOptimizePreset(in: presets, backend: backend) == nil)
            #expect(DownloadOptionsSheetPolicy.optimizePresetsExcludingPlexOriginal(presets, backend: backend) == presets)
        }
    }

    @Test("Optimize section title and footer vary cleanly by backend and probe result")
    func optimizeSectionTitleAndFooter() {
        #expect(DownloadOptionsSheetPolicy.optimizeSectionTitle(backend: .plex) == "Optimize on server")
        #expect(DownloadOptionsSheetPolicy.optimizeSectionTitle(backend: .jellyfin) == "Convert on server")
        #expect(DownloadOptionsSheetPolicy.optimizeSectionTitle(backend: .emby) == "Convert on server")

        let probeFailedFooter = DownloadOptionsSheetPolicy.optimizeSectionFooter(
            probeFailed: true, originalAvailable: false)
        let originalAvailableFooter = DownloadOptionsSheetPolicy.optimizeSectionFooter(
            probeFailed: false, originalAvailable: true)
        let noOriginalFooter = DownloadOptionsSheetPolicy.optimizeSectionFooter(
            probeFailed: false, originalAvailable: false)

        #expect(probeFailedFooter.contains("Couldn't check compatibility"))
        #expect(originalAvailableFooter.contains("bitrate-capped compatible copy"))
        #expect(noOriginalFooter.contains("compatible offline version"))
        #expect(probeFailedFooter != originalAvailableFooter)
        #expect(originalAvailableFooter != noOriginalFooter)
    }

    @Test("Preferred initial selection respects backend rules across Plex, Jellyfin, and Emby")
    func preferredSelectionAcrossBackends() {
        let plexPresets = [
            DownloadPresetPolicy.compatibleOriginalQualityName,
            "1080p 8 Mbps",
            "720p 4 Mbps",
        ]
        let mediaBrowserPresets = ["4K 40 Mbps", "1080p 8 Mbps", "720p 4 Mbps"]

        // When original is available, every backend prefers .original.
        for backend in [DownloadBackendKind.plex, .jellyfin, .emby] {
            #expect(DownloadOptionsSheetPolicy.preferredSelection(
                originalAvailable: true,
                compatibleRemuxAvailable: true,
                presets: mediaBrowserPresets,
                backend: backend,
                defaultDownloadQuality: "1080p 8 Mbps",
                mediaIndex: 0) == .original)
        }

        // Plex prefers its dedicated Original quality target before bitrate presets.
        #expect(DownloadOptionsSheetPolicy.preferredSelection(
            originalAvailable: false,
            compatibleRemuxAvailable: false,
            presets: plexPresets,
            backend: .plex,
            defaultDownloadQuality: "1080p 8 Mbps",
            mediaIndex: 0) == .plexOriginalQuality(DownloadPresetPolicy.compatibleOriginalQualityName))

        // Jellyfin and Emby prefer compatible remux when original isn't directly playable.
        for backend in [DownloadBackendKind.jellyfin, .emby] {
            #expect(DownloadOptionsSheetPolicy.preferredSelection(
                originalAvailable: false,
                compatibleRemuxAvailable: true,
                presets: mediaBrowserPresets,
                backend: backend,
                defaultDownloadQuality: "1080p 8 Mbps",
                mediaIndex: 0) == .optimizeCompatible)

            // Without original or compatible remux, fall back to the default bitrate preset.
            #expect(DownloadOptionsSheetPolicy.preferredSelection(
                originalAvailable: false,
                compatibleRemuxAvailable: false,
                presets: mediaBrowserPresets,
                backend: backend,
                defaultDownloadQuality: "720p 4 Mbps",
                mediaIndex: 0) == .optimize("720p 4 Mbps"))
        }
    }

    @Test("Optimize section onAppear reconciliation preserves valid self-contained picks and repairs stale ones")
    func reconciledSelectionOnOptimizeAppear() {
        let presets = ["1080p 8 Mbps", "720p 4 Mbps"]

        // Valid .original stays when original is available; falls back when unavailable.
        #expect(DownloadOptionsSheetPolicy.reconciledSelectionOnOptimizeAppear(
            current: .original, originalAvailable: true, allPresets: presets,
            backend: .plex, defaultDownloadQuality: "1080p 8 Mbps", mediaIndex: 0) == .original)
        #expect(DownloadOptionsSheetPolicy.reconciledSelectionOnOptimizeAppear(
            current: .original, originalAvailable: false, allPresets: presets,
            backend: .plex, defaultDownloadQuality: "1080p 8 Mbps", mediaIndex: 0) == .optimize("1080p 8 Mbps"))

        // Self-contained choices are never clobbered.
        let preservedChoices: [DownloadOptionsModel.Selection] = [
            .optimizeCompatible,
            .plexOriginalQuality(DownloadPresetPolicy.compatibleOriginalQualityName),
            .existingVersion(2),
            .embyExistingVersion(mediaSourceId: "emby-src-9", sizeBytes: 512_000_000),
            .optimize("720p 4 Mbps"),
        ]
        for choice in preservedChoices {
            #expect(DownloadOptionsSheetPolicy.reconciledSelectionOnOptimizeAppear(
                current: choice, originalAvailable: false, allPresets: presets,
                backend: .emby, defaultDownloadQuality: "1080p 8 Mbps", mediaIndex: 0) == choice)
        }

        // Stale or nil selection reconciles to preferred preset.
        #expect(DownloadOptionsSheetPolicy.reconciledSelectionOnOptimizeAppear(
            current: .optimize("Missing Preset"), originalAvailable: false, allPresets: presets,
            backend: .jellyfin, defaultDownloadQuality: "720p 4 Mbps", mediaIndex: 0) == .optimize("720p 4 Mbps"))
        #expect(DownloadOptionsSheetPolicy.reconciledSelectionOnOptimizeAppear(
            current: nil, originalAvailable: false, allPresets: presets,
            backend: .jellyfin, defaultDownloadQuality: "1080p 8 Mbps", mediaIndex: 0) == .optimize("1080p 8 Mbps"))
    }

    // MARK: - Existing Server Versions

    @Test("Existing server version mapping, offline-playability detail, and Emby override scoping")
    func existingVersionsAndOverrides() throws {
        let plexVersion = DownloadExistingVersionOption(
            id: "plex-2",
            label: "1080p · H264 · 8.0 Mbps",
            detail: "MP4 · 1.5 GB",
            sizeBytes: 1_500_000_000,
            playableOffline: true,
            target: .plexMediaIndex(2))
        let unplayableVersion = DownloadExistingVersionOption(
            id: "emby-blocked",
            label: "720p · MPEG2",
            detail: "MP4 · 500 MB",
            sizeBytes: 500_000_000,
            playableOffline: false,
            target: .embyMediaSource(id: "src-blocked", sizeBytes: 500_000_000))
        let embyPlayable = DownloadExistingVersionOption(
            id: "emby-ok",
            label: "1080p · H264 · 6.0 Mbps avg",
            detail: "MP4 · 1.2 GB",
            sizeBytes: 1_200_000_000,
            playableOffline: true,
            target: .embyMediaSource(id: "src-ok", sizeBytes: 1_200_000_000))

        #expect(DownloadOptionsSheetPolicy.selection(forExistingVersion: plexVersion) == .existingVersion(2))
        #expect(DownloadOptionsSheetPolicy.selection(forExistingVersion: embyPlayable)
                == .embyExistingVersion(mediaSourceId: "src-ok", sizeBytes: 1_200_000_000))

        #expect(DownloadOptionsSheetPolicy.existingVersionDetail(plexVersion) == "MP4 · 1.5 GB")
        #expect(DownloadOptionsSheetPolicy.existingVersionDetail(unplayableVersion)
                == DownloadOptionsSheetPolicy.existingVersionUnplayableDetail)

        var model = DownloadOptionsModel()
        model.selection = DownloadOptionsSheetPolicy.selection(forExistingVersion: embyPlayable)
        let resolved = try #require(model.resolvedSelection(
            baseMediaIndex: 0, basePartIndex: 0, audioStreamIndex: nil))
        #expect(DownloadOptionsSheetPolicy.mediaSourceIDOverride(for: resolved, backend: .emby) == "src-ok")
        #expect(DownloadOptionsSheetPolicy.mediaSourceIDOverride(for: resolved, backend: .jellyfin) == nil)
        #expect(DownloadOptionsSheetPolicy.mediaSourceIDOverride(for: resolved, backend: .plex) == nil)
    }

    // MARK: - Audio Track & Subtitle Formatting

    @Test("Audio track selection honors override and captions only Jellyfin/Emby server-prepared rows")
    func audioSelectionAndCaptions() throws {
        let english = PMSKit.Stream(id: 201, streamType: 2, index: 1, codec: "aac",
                                    language: "English", displayTitle: "English (AAC Stereo)", selected: true)
        let japanese = PMSKit.Stream(id: 202, streamType: 2, index: 2, codec: "ac3",
                                     language: "Japanese", displayTitle: "Japanese (AC3 5.1)", selected: false)
        let item = Self.makeItem(streams: [english, japanese])

        let defaultTrack = try #require(DownloadOptionsSheetPolicy.selectedAudioTrack(
            item: item, mediaIndex: 0, partIndex: 0, audioStreamIndexOverride: nil))
        #expect(defaultTrack.streamIndex == 201)
        #expect(defaultTrack.displayName == "English (AAC Stereo)")

        let overrideTrack = try #require(DownloadOptionsSheetPolicy.selectedAudioTrack(
            item: item, mediaIndex: 0, partIndex: 0, audioStreamIndexOverride: 2))
        #expect(overrideTrack.streamIndex == 202)
        #expect(overrideTrack.displayName == "Japanese (AC3 5.1)")

        #expect(DownloadOptionsSheetPolicy.serverPreparedAudioCaption(
            backend: .plex, selectedAudioTrack: overrideTrack) == nil)
        #expect(DownloadOptionsSheetPolicy.serverPreparedAudioCaption(
            backend: .jellyfin, selectedAudioTrack: overrideTrack) == "Audio: Japanese (AC3 5.1)")
        #expect(DownloadOptionsSheetPolicy.serverPreparedAudioCaption(
            backend: .emby, selectedAudioTrack: overrideTrack) == "Audio: Japanese (AC3 5.1)")

        #expect(DownloadOptionsSheetPolicy.serverPreparedSubtitle(
            "Base line", backend: .jellyfin, selectedAudioTrack: overrideTrack)
                == "Base line\nAudio: Japanese (AC3 5.1)")
        #expect(DownloadOptionsSheetPolicy.serverPreparedSubtitle(
            "", backend: .emby, selectedAudioTrack: overrideTrack)
                == "Audio: Japanese (AC3 5.1)")
        #expect(DownloadOptionsSheetPolicy.serverPreparedSubtitle(
            "Base line", backend: .plex, selectedAudioTrack: overrideTrack)
                == "Base line")
    }

    @Test("Direct detail and compatible-remux subtitle/footer copy across backends")
    func directAndCompatibleRemuxCopy() {
        #expect(DownloadOptionsSheetPolicy.directDetail(sizeBytes: nil, resolution: nil) == "Original file")
        #expect(DownloadOptionsSheetPolicy.directDetail(sizeBytes: 0, resolution: "4K") == "4K")
        #expect(DownloadOptionsSheetPolicy.directDetail(sizeBytes: 2_000_000_000, resolution: "4K")
                == "\(DownloadStorageLimitPolicy.byteString(2_000_000_000)) · 4K")

        let track = DownloadAudioTrackSelection(streamIndex: 2, displayName: "English (AAC Stereo)")
        let option = DownloadOptionsModel.CompatibleRemuxOption(codecSummary: "HEVC copy + AAC audio")

        let plexSubtitle = DownloadOptionsSheetPolicy.compatibleRemuxSubtitle(
            option: option, backend: .plex, selectedAudioTrack: track)
        let jellyfinSubtitle = DownloadOptionsSheetPolicy.compatibleRemuxSubtitle(
            option: option, backend: .jellyfin, selectedAudioTrack: track)
        let embySubtitle = DownloadOptionsSheetPolicy.compatibleRemuxSubtitle(
            option: option, backend: .emby, selectedAudioTrack: track)

        #expect(plexSubtitle == "HEVC copy + AAC audio")
        #expect(jellyfinSubtitle == "HEVC copy + AAC audio\nAudio: English (AAC Stereo)")
        #expect(embySubtitle == "HEVC copy + AAC audio\n\(DownloadCompatibleRemuxDisclosurePolicy.fallbackCaption)\nAudio: English (AAC Stereo)")

        let defaultSummaryOption = DownloadOptionsModel.CompatibleRemuxOption(codecSummary: nil)
        #expect(DownloadOptionsSheetPolicy.compatibleRemuxSubtitle(
            option: defaultSummaryOption, backend: .plex, selectedAudioTrack: nil)
                == "Keeps original video, converts to a compatible MP4")

        #expect(!DownloadOptionsSheetPolicy.compatibleRemuxFooter(backend: .plex)
            .contains(DownloadCompatibleRemuxDisclosurePolicy.fallbackCaption))
        #expect(!DownloadOptionsSheetPolicy.compatibleRemuxFooter(backend: .jellyfin)
            .contains(DownloadCompatibleRemuxDisclosurePolicy.fallbackCaption))
        #expect(DownloadOptionsSheetPolicy.compatibleRemuxFooter(backend: .emby)
            .contains(DownloadCompatibleRemuxDisclosurePolicy.fallbackCaption))
    }

    // MARK: - Storage Limit Estimate & Confirmation State

    @Test("Storage limit evaluation handles nil selection, reported Emby size, estimated media size, and unknown size")
    func storageLimitMessageStates() throws {
        // No selection -> no message.
        #expect(DownloadOptionsSheetPolicy.storageLimitMessage(
            resolvedSelection: nil,
            estimatedMediaBytes: { Issue.record("Should not estimate when selection is nil"); return 1 },
            storageLimitMessageForAddedBytes: { _ in Issue.record("Should not check limit"); return nil }) == nil)

        // Emby existing version with reported size bypasses media estimator.
        var embyModel = DownloadOptionsModel()
        embyModel.selection = .embyExistingVersion(mediaSourceId: "src-1", sizeBytes: 900_000_000)
        let embyResolved = try #require(embyModel.resolvedSelection(
            baseMediaIndex: 0, basePartIndex: 0, audioStreamIndex: nil))
        var checkedBytes: Int?
        let embyMessage = DownloadOptionsSheetPolicy.storageLimitMessage(
            resolvedSelection: embyResolved,
            estimatedMediaBytes: { Issue.record("Reported Emby size must not call estimator"); return 1 },
            storageLimitMessageForAddedBytes: { bytes in
                checkedBytes = bytes
                return "Over limit"
            })
        #expect(checkedBytes == 900_000_000)
        #expect(embyMessage == "Over limit")

        // Emby existing version with unknown reported size surfaces explicit unknown-size notice.
        embyModel.selection = .embyExistingVersion(mediaSourceId: "src-unknown", sizeBytes: nil)
        let unknownEmbyResolved = try #require(embyModel.resolvedSelection(
            baseMediaIndex: 0, basePartIndex: 0, audioStreamIndex: nil))
        #expect(DownloadOptionsSheetPolicy.storageLimitMessage(
            resolvedSelection: unknownEmbyResolved,
            estimatedMediaBytes: { 123 },
            storageLimitMessageForAddedBytes: { _ in nil }) == DownloadOptionsSheetPolicy.unknownSizeStorageNotice)

        // Standard selection uses estimator and surfaces unknown-size notice when estimate is nil.
        var standardModel = DownloadOptionsModel()
        standardModel.selection = .optimize("1080p 8 Mbps")
        let standardResolved = try #require(standardModel.resolvedSelection(
            baseMediaIndex: 0, basePartIndex: 0, audioStreamIndex: 1))
        #expect(DownloadOptionsSheetPolicy.storageLimitMessage(
            resolvedSelection: standardResolved,
            estimatedMediaBytes: { nil },
            storageLimitMessageForAddedBytes: { _ in nil }) == DownloadOptionsSheetPolicy.unknownSizeStorageNotice)
        #expect(DownloadOptionsSheetPolicy.storageLimitMessage(
            resolvedSelection: standardResolved,
            estimatedMediaBytes: { 2_500_000_000 },
            storageLimitMessageForAddedBytes: { bytes in bytes > 2_000_000_000 ? "Limit reached" : nil })
                == "Limit reached")
    }

    @Test("Download action visibility, enabled state, and Emby 4K remux fallback confirmation")
    func confirmAndActionStates() {
        let readyState = DownloadOptionsModel.ProbeState.ready(
            original: nil, compatibleRemux: nil, presets: ["1080p 8 Mbps"],
            probeFailed: false, originalStreamableButOfflineUnsupported: false, existingVersions: [])

        #expect(!DownloadOptionsSheetPolicy.showsDownloadAction(hasExistingRecord: true, probeState: readyState))
        #expect(!DownloadOptionsSheetPolicy.showsDownloadAction(hasExistingRecord: false, probeState: .checking))
        #expect(DownloadOptionsSheetPolicy.showsDownloadAction(hasExistingRecord: false, probeState: readyState))

        #expect(DownloadOptionsSheetPolicy.isDownloadActionDisabled(
            isStartingDownload: true, selectedChoice: .original, storageLimitMessage: nil))
        #expect(DownloadOptionsSheetPolicy.isDownloadActionDisabled(
            isStartingDownload: false, selectedChoice: nil, storageLimitMessage: nil))
        #expect(DownloadOptionsSheetPolicy.isDownloadActionDisabled(
            isStartingDownload: false, selectedChoice: .original, storageLimitMessage: "Limit reached"))
        #expect(DownloadOptionsSheetPolicy.isDownloadActionDisabled(
            isStartingDownload: false, selectedChoice: .original, storageLimitMessage: nil,
            isStartupRecoveryReady: false))
        #expect(!DownloadOptionsSheetPolicy.isDownloadActionDisabled(
            isStartingDownload: false, selectedChoice: .original, storageLimitMessage: nil,
            isStartupRecoveryReady: true))

        let item4K = Self.makeItem(width: 3_840, height: 2_160)
        let item1080p = Self.makeItem(width: 1_920, height: 1_080)

        // Emby >1080p compatible remux requires explicit 1080p-fallback confirmation.
        #expect(DownloadOptionsSheetPolicy.requiresCompatibleRemuxConfirmation(
            selectedChoice: .optimizeCompatible, item: item4K,
            mediaIndex: 0, partIndex: 0, backend: .emby))

        // Emby 1080p, non-remux selections, Jellyfin 4K, and Plex 4K do not require confirmation.
        #expect(!DownloadOptionsSheetPolicy.requiresCompatibleRemuxConfirmation(
            selectedChoice: .optimizeCompatible, item: item1080p,
            mediaIndex: 0, partIndex: 0, backend: .emby))
        #expect(!DownloadOptionsSheetPolicy.requiresCompatibleRemuxConfirmation(
            selectedChoice: .optimize("4K 40 Mbps"), item: item4K,
            mediaIndex: 0, partIndex: 0, backend: .emby))
        #expect(!DownloadOptionsSheetPolicy.requiresCompatibleRemuxConfirmation(
            selectedChoice: .optimizeCompatible, item: item4K,
            mediaIndex: 0, partIndex: 0, backend: .jellyfin))
        #expect(!DownloadOptionsSheetPolicy.requiresCompatibleRemuxConfirmation(
            selectedChoice: .optimizeCompatible, item: item4K,
            mediaIndex: 0, partIndex: 0, backend: .plex))
    }
}
#endif
