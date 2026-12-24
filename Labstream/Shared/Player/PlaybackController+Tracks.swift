import AVFoundation
import Foundation
import PMSKit

extension PlaybackController {
    // MARK: - Subtitles (soft renditions)

    enum SubtitleTrackLoadError: LocalizedError {
        case playerNotReady
        case groupLoadFailed(Error)
        case selectionDidNotApply

        var errorDescription: String? {
            switch self {
            case .playerNotReady:
                "Subtitle tracks are still loading."
            case .groupLoadFailed:
                "Subtitle tracks could not be loaded."
            case .selectionDidNotApply:
                "The selected subtitle track could not be enabled."
            }
        }
    }

    /// Whether the Subtitles tab should fall back to backend/container metadata + a stream reopen
    /// instead of AVFoundation's legible group. Mirrors `supportsMetadataAudioSelection`, but scoped
    /// to backend-reopen sessions (Jellyfin/Emby): Emby's HLS transcode exposes no legible subtitle
    /// renditions, so the only way to show a subtitle is to reopen the stream with the chosen
    /// `SubtitleStreamIndex` (server burn-in). Jellyfin embeds soft renditions and so keeps using the
    /// instant AVFoundation path; this fallback only engages when the loaded asset has no legible
    /// group.
    var supportsMetadataSubtitleSelection: Bool { sessionSource.kind == .mediaBrowser }

    /// Load the current item's legible (subtitle/closed-caption) selection group and its
    /// options, plus which one is active. Returns `nil` for the group when the HLS carries
    /// no legible renditions at all (e.g. a source with no subtitles) so the Subtitles tab
    /// can show a graceful empty state.
    ///
    /// Async because `AVAsset.loadMediaSelectionGroup(for:)` is the modern, non-blocking
    /// accessor (the synchronous `mediaSelectionGroup(forMediaCharacteristic:)` is
    /// deprecated on visionOS).
    func loadSubtitleTracks() async throws -> PlaybackTrackSnapshot<PlaybackSubtitleTrack>? {
        if sessionSource.kind == .offline {
            return await loadOfflineSubtitleTracks()
        }
        if supportsMetadataSubtitleSelection {
            // Backend-resolved MediaBrowser streams (Jellyfin/Emby) need subtitle picks to be
            // carried into PlaybackInfo/HLS reopens as SubtitleStreamIndex. Keep this independent
            // of player.currentItem so the menu does not flash "No subtitle tracks" while a
            // subtitle pick rebuilds/swaps the AVPlayerItem.
            return loadMetadataSubtitleTracks()
        }

        // Plex HLS can expose a partial legible group (observed: only a nominal SDH
        // option that accepts selection but renders no cues) while source metadata has
        // the complete subtitle set. Prefer the authoritative Plex stream metadata
        // whenever available so every choice follows the proven PUT + HLS rebuild path.
        if let metadataTracks = loadPlexMetadataSubtitleTracks() {
            NSLog("LabstreamSubtitles: using Plex metadata optionCount=%d",
                  metadataTracks.tracks.count - 1)
            return metadataTracks
        }

        guard let playerItem = player.currentItem else {
            throw SubtitleTrackLoadError.playerNotReady
        }
        let asset = playerItem.asset
        let group: AVMediaSelectionGroup?
        do {
            group = try await asset.loadMediaSelectionGroup(for: .legible)
        } catch {
            NSLog("LabstreamSubtitles: group load failed itemStatus=%d error=%@",
                  playerItem.status.rawValue, String(describing: type(of: error)))
            throw SubtitleTrackLoadError.groupLoadFailed(error)
        }
        guard let group, !group.options.isEmpty else {
            if playerItem.status == .unknown {
                throw SubtitleTrackLoadError.playerNotReady
            }
            if let metadataTracks = loadPlexMetadataSubtitleTracks() {
                NSLog("LabstreamSubtitles: Plex HLS has no renditions; using metadata optionCount=%d",
                      metadataTracks.tracks.count - 1)
                return metadataTracks
            }
            NSLog("LabstreamSubtitles: group ready optionCount=0 itemStatus=%d", playerItem.status.rawValue)
            return nil
        }

        NSLog("LabstreamSubtitles: group ready optionCount=%d itemStatus=%d",
              group.options.count, playerItem.status.rawValue)

        // "Off" is always offered first. It maps to deselecting the group entirely.
        let current = playerItem.currentMediaSelection.selectedMediaOption(in: group)
        var tracks: [PlaybackSubtitleTrack] = [makeSubtitleTrack(
            displayName: "Off", mechanism: .avFoundationOff,
            route: .avFoundationSoft, isCurrentSelection: current == nil)]
        // Build human-readable labels from each option, de-duplicating collisions (e.g. two
        // distinct "English" renditions) with a trailing index only when needed.
        var seenCounts: [String: Int] = [:]
        for (index, option) in group.options.enumerated() {
            let label = Self.uniqueTrackLabel(await Self.subtitleLabel(for: option),
                                              seenCounts: &seenCounts)
            tracks.append(makeSubtitleTrack(
                displayName: label,
                mechanism: .avFoundation(index: index, option: option),
                route: .avFoundationSoft,
                isCurrentSelection: current == option))
        }

        // Resolve the active selection so the tab can render a checkmark. A `nil`
        // selected option (or a group not currently selected) means the typed Off row.
        let selectedID: PlaybackSubtitleTrack.ID = current.flatMap { selected in
            group.options.firstIndex(of: selected).map(PlaybackSubtitleTrack.ID.avFoundation)
        } ?? .avFoundationOff

        return PlaybackTrackSnapshot(tracks: tracks, selectedID: selectedID)
    }

    func loadOfflineSubtitleTracks() async -> PlaybackTrackSnapshot<PlaybackSubtitleTrack>? {
        let playerItem = player.currentItem
        let generation = playbackGeneration
        let itemGeneration = currentPlayerItemGeneration
        let selectionGeneration = offlineSubtitleSelectionAuthority.generation
        let group: AVMediaSelectionGroup?
        if let playerItem { group = try? await playerItem.asset.loadMediaSelectionGroup(for: .legible) }
        else { group = nil }
        func current() -> Bool {
            !Task.isCancelled && !offlinePlaybackClosed && player.currentItem === playerItem
                && playbackGeneration == generation && currentPlayerItemGeneration == itemGeneration
                && offlineSubtitleSelectionAuthority.generation == selectionGeneration
        }
        guard current() else { return nil }
        let embedded = group.flatMap { playerItem?.currentMediaSelection.selectedMediaOption(in: $0) }
        let selectedID: PlaybackSubtitleTrack.ID = selectedOfflineSubtitleTrackID.map { .offlineSidecar($0) }
            ?? embedded.flatMap { group?.options.firstIndex(of: $0).map { .avFoundation($0) } } ?? .offlineOff
        var tracks = [makeSubtitleTrack(displayName: "Off", mechanism: .offlineOff,
            route: .offlineTextSidecar, isCurrentSelection: selectedID == .offlineOff)]
        var seenCounts: [String: Int] = [:]
        for (index, option) in (group?.options ?? []).enumerated() {
            let label = await Self.subtitleLabel(for: option)
            guard current() else { return nil }
            tracks.append(makeSubtitleTrack(displayName: Self.uniqueTrackLabel(label, seenCounts: &seenCounts),
                mechanism: .avFoundation(index: index, option: option), route: .avFoundationSoft,
                isCurrentSelection: selectedID == .avFoundation(index)))
        }
        for track in offlineTextSubtitles {
            tracks.append(makeSubtitleTrack(displayName: Self.uniqueTrackLabel(track.displayName, seenCounts: &seenCounts),
                mechanism: .offlineSidecar(track), route: .offlineTextSidecar,
                isCurrentSelection: selectedID == .offlineSidecar(track.id)))
        }
        return tracks.count > 1 ? PlaybackTrackSnapshot(tracks: tracks, selectedID: selectedID) : nil
    }

    /// Parse one offline sidecar only when the viewer selects it. Opening the subtitle menu is now
    /// metadata-only even for titles with many feature-length SRT/VTT files.
    func loadOfflineSubtitleCues(for track: OfflineTextSubtitleTrack) async throws {
        if offlineSubtitleCuesByTrackID[track.id] != nil { return }
        guard let base = offlineSubtitleBaseURL else {
            throw SubtitleTrackLoadError.selectionDidNotApply
        }
        let url = base.appendingPathComponent(track.relativePath)
        let playerItem = player.currentItem
        let generation = playbackGeneration
        let selectionGeneration = offlineSubtitleSelectionAuthority.generation
        let cues = try await offlineSubtitleCueLoader(url)
        guard generation == playbackGeneration, player.currentItem === playerItem,
              selectionGeneration == offlineSubtitleSelectionAuthority.generation,
              !Task.isCancelled, !offlinePlaybackClosed else { return }
        guard !cues.isEmpty else { throw SubtitleTrackLoadError.selectionDidNotApply }
        offlineSubtitleCuesByTrackID[track.id] = cues
    }

    func updateOfflineSubtitleOverlay(at seconds: Double) {
        guard sessionSource.kind == .offline, let selectedOfflineSubtitleTrackID else {
            if offlineSubtitleOverlay.text != nil {
                offlineSubtitleOverlay.set(nil)
            }
            return
        }
        guard seconds.isFinite, let cues = offlineSubtitleCuesByTrackID[selectedOfflineSubtitleTrackID] else {
            if offlineSubtitleOverlay.text != nil {
                offlineSubtitleOverlay.set(nil)
            }
            return
        }
        let timeMs = Int(seconds * 1000)
        offlineSubtitleOverlay.set(Self.cueText(in: cues, at: timeMs))
    }

    /// Binary-search the sorted-by-startMs cue list for the one covering `timeMs`, instead of an
    /// O(n) scan on every periodic time-observer tick. Cues are non-overlapping in practice, so the
    /// rightmost cue whose `startMs <= timeMs` is the only candidate.
    static func cueText(in cues: [OfflineTextSubtitleCue], at timeMs: Int) -> String? {
        var lo = 0, hi = cues.count - 1, candidate = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if cues[mid].startMs <= timeMs {
                candidate = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        guard candidate >= 0, cues[candidate].contains(timeMs) else { return nil }
        return cues[candidate].text
    }

    func persistOfflineSubtitlePreference(for track: OfflineTextSubtitleTrack?) {
        let defaults = trackPreferenceDefaults
        guard let track else {
            defaults.set(true, forKey: SubtitlePrefKey.off)
            defaults.removeObject(forKey: SubtitlePrefKey.language)
            defaults.removeObject(forKey: SubtitlePrefKey.role)
            return
        }
        defaults.set(false, forKey: SubtitlePrefKey.off)
        if let language = track.language, !language.isEmpty {
            defaults.set(language, forKey: SubtitlePrefKey.language)
        }
        defaults.set((track.role ?? .full).rawValue, forKey: SubtitlePrefKey.role)
    }

    /// Build the Subtitles tab from part metadata for backends whose HLS carries no legible group
    /// (Emby). Each row maps to a backend subtitle stream index; selecting one reopens the stream
    /// with that `SubtitleStreamIndex` so the server burns it in. The track id IS the stream index
    /// (always ≥ 0, distinct from the "Off" row's -1), so the UI checkmark and the reopen agree.
    /// Returns `nil` when metadata selection isn't supported or no subtitle streams exist, so the
    /// tab shows its graceful empty state.
    func loadMetadataSubtitleTracks() -> PlaybackTrackSnapshot<PlaybackSubtitleTrack>? {
        guard supportsMetadataSubtitleSelection, let part = streamingPart else { return nil }
        let selection = subtitleSelectionOverride
            ?? BackendSubtitleSelection.mediaBrowserWireValue(
                MediaBrowserPlaybackPreferencePolicy.preferredSubtitleStreamIndex(
                    for: item,
                    mediaIndex: mediaIndex, defaults: trackPreferenceDefaults))
            ?? .off
        let route: SubtitleDeliveryRoute = mediaBrowserSession?.backend == .emby
            ? .embyEncodedSelection : .jellyfinMetadata
        return buildMetadataSubtitleTracks(streams: part.subtitleStreams,
                                           selection: selection,
                                           offMechanism: .mediaBrowserOff,
                                           offID: .mediaBrowserOff,
                                           streamMechanism: PlaybackSubtitleTrack.Mechanism.mediaBrowserStream,
                                           streamID: PlaybackSubtitleTrack.ID.mediaBrowserStream,
                                           route: route)
    }

    /// Plex commonly emits no legible HLS renditions after the app explicitly clears its
    /// account-sticky part selection. The source metadata still carries the real subtitle
    /// streams, so expose those choices and rebuild after a pick instead of presenting an
    /// empty menu backed by an empty AVFoundation group.
    func loadPlexMetadataSubtitleTracks() -> PlaybackTrackSnapshot<PlaybackSubtitleTrack>? {
        guard sessionSource.kind == .plex, let part = streamingPart else { return nil }
        // The source snapshot predates our part-level deselection. Manual/Off preferences
        // must not resurrect its account-sticky selected flag in the picker.
        let selection: BackendSubtitleSelection = subtitleSelectionOverride
            ?? (subtitlesOffForNewStream() ? .off : part.subtitleStreams.first(where: { $0.selected == true }).map {
                BackendSubtitleSelection.stream($0.id)
            } ?? .off)
        return buildMetadataSubtitleTracks(streams: part.subtitleStreams,
                                           selection: selection,
                                           offMechanism: .plexOff,
                                           offID: .plexOff,
                                           streamMechanism: PlaybackSubtitleTrack.Mechanism.plexStream,
                                           streamID: PlaybackSubtitleTrack.ID.plexStream,
                                           route: .plexMetadata)
    }

    func buildMetadataSubtitleTracks(
        streams: [PMSKit.Stream],
        selection: BackendSubtitleSelection,
        offMechanism: PlaybackSubtitleTrack.Mechanism,
        offID: PlaybackSubtitleTrack.ID,
        streamMechanism: (Int) -> PlaybackSubtitleTrack.Mechanism,
        streamID: (Int) -> PlaybackSubtitleTrack.ID,
        route: SubtitleDeliveryRoute
    ) -> PlaybackTrackSnapshot<PlaybackSubtitleTrack>? {
        guard !streams.isEmpty else { return nil }
        var tracks: [PlaybackSubtitleTrack] = [makeSubtitleTrack(
            displayName: "Off", mechanism: offMechanism,
            route: .off, isCurrentSelection: selection == .off)]
        var seenCounts: [String: Int] = [:]
        for (index, stream) in streams.enumerated() {
            let label = Self.uniqueTrackLabel(stream.pickerLabel(fallback: "Subtitle \(index + 1)"),
                                              seenCounts: &seenCounts)
            tracks.append(makeSubtitleTrack(
                displayName: label,
                mechanism: streamMechanism(stream.id),
                route: route,
                isCurrentSelection: selection == .stream(stream.id),
                streamCodec: stream.codec))
        }
        let selectedID: PlaybackSubtitleTrack.ID = switch selection {
        case .off: offID
        case .stream(let id): streamID(id)
        }
        let resolvedID = tracks.contains(where: { $0.id == selectedID }) ? selectedID : offID
        return PlaybackTrackSnapshot(tracks: tracks, selectedID: resolvedID)
    }

    static func uniqueTrackLabel(_ base: String, seenCounts: inout [String: Int]) -> String {
        let count = seenCounts[base, default: 0] + 1
        seenCounts[base] = count
        return count == 1 ? base : "\(base) \(count)"
    }

    func makeSubtitleTrack(displayName: String,
                                   mechanism: PlaybackSubtitleTrack.Mechanism,
                                   route: SubtitleDeliveryRoute,
                                   isCurrentSelection: Bool,
                                   streamCodec: String? = nil) -> PlaybackSubtitleTrack {
        let evidence = subtitleServerEvidence
        let risk = SubtitleBurnRiskPolicy.verdict(route: route,
                                                  isCurrentSelection: isCurrentSelection,
                                                  serverEvidence: evidence)
        let normalizedCodec = streamCodec?.lowercased() ?? ""
        let isImageOrAuthored = normalizedCodec.contains("pgs")
            || normalizedCodec.contains("vobsub")
            || normalizedCodec.contains("dvdsub")
            || normalizedCodec == "ass"
            || normalizedCodec == "ssa"
        return PlaybackSubtitleTrack(
            displayName: displayName,
            mechanism: mechanism,
            burnRisk: risk,
            styleCapability: SubtitleStyleCapabilityPolicy.capability(
                route: route,
                burnVerdict: risk,
                isImageOrAuthoredStyle: isImageOrAuthored))
    }

    var subtitleServerEvidence: SubtitleServerEvidence {
        if let decision = lastPlexDecision {
            if decision.savesVideoEncode { return .videoCopyOrDirect }
            return .videoTranscode(subtitleDecision: decision.subtitleDecision, reasons: [])
        }
        switch remotePlayMethod {
        case .directPlay?, .directStream?:
            return .videoCopyOrDirect
        case .transcode?:
            return .videoTranscode(subtitleDecision: nil, reasons: remoteTranscodeReasons)
        case nil:
            return .unavailable
        }
    }

    func shouldConfirmSubtitleSelection(_ track: PlaybackSubtitleTrack,
                                        selectedID: PlaybackSubtitleTrack.ID?) -> Bool {
        SubtitleBurnRiskPolicy.shouldConfirm(candidate: track.burnRisk,
                                              isAlreadySelected: track.id == selectedID,
                                              activeVideoIsTranscoding: diagnostics.isTranscoding)
    }

    static func mediaOptionBaseName(for option: AVMediaSelectionOption) async -> String {
        if let tag = option.extendedLanguageTag,
           let localized = Locale.current.localizedString(forIdentifier: tag),
           !localized.isEmpty {
            return localized
        }
        if let code = option.locale?.language.languageCode?.identifier,
           let localized = Locale.current.localizedString(forLanguageCode: code),
           !localized.isEmpty {
            return localized
        }
        if !option.displayName.isEmpty {
            return option.displayName
        }
        let titles = AVMetadataItem.metadataItems(from: option.commonMetadata,
                                                  withKey: AVMetadataKey.commonKeyTitle,
                                                  keySpace: .common)
        if let title = try? await titles.first?.load(.stringValue), !title.isEmpty {
            return title
        }
        return "Unknown"
    }

    static func appendTrackRole(_ role: String, to name: String) -> String {
        name.lowercased().contains(role.lowercased()) ? name : "\(name) (\(role))"
    }

    /// Derive a human-readable label for a legible `AVMediaSelectionOption`.
    /// `@MainActor` because it touches a non-`Sendable` `AVMediaSelectionOption`.
    static func subtitleLabel(for option: AVMediaSelectionOption) async -> String {
        let name = await mediaOptionBaseName(for: option)
        let role = switch subtitleRole(for: option) {
        case .full: "Full"
        case .forced: "Forced"
        case .hearingImpaired: "SDH/CC"
        }
        return appendTrackRole(role, to: name)
    }

    static func subtitleRole(for option: AVMediaSelectionOption) -> SubtitleStreamRole {
        if option.hasMediaCharacteristic(.containsOnlyForcedSubtitles) { return .forced }
        if option.hasMediaCharacteristic(.transcribesSpokenDialogForAccessibility)
            || option.hasMediaCharacteristic(.describesMusicAndSoundForAccessibility) {
            return .hearingImpaired
        }
        let label = option.displayName.lowercased()
        if label.contains("forced") { return .forced }
        if label.contains("sdh") || label.contains("closed caption") || label == "cc" {
            return .hearingImpaired
        }
        return .full
    }

    /// Persist the user's subtitle choice so it can be reapplied to a later item. Storing the
    /// chosen track's language code (or the "Off" flag) — NOT the option itself, which is
    /// non-`Sendable` and item-specific. Called from the Subtitles tab via `selectSubtitle`.
    func persistSubtitlePreference(for option: AVMediaSelectionOption?) {
        let defaults = trackPreferenceDefaults
        guard let option else {
            // User picked "Off": remember that and clear any language preference.
            defaults.set(true, forKey: SubtitlePrefKey.off)
            defaults.removeObject(forKey: SubtitlePrefKey.language)
            defaults.removeObject(forKey: SubtitlePrefKey.role)
            return
        }
        defaults.set(false, forKey: SubtitlePrefKey.off)
        let code = option.extendedLanguageTag
            ?? option.locale?.language.languageCode?.identifier
        if let code, !code.isEmpty {
            defaults.set(code, forKey: SubtitlePrefKey.language)
        } else {
            defaults.removeObject(forKey: SubtitlePrefKey.language)
        }
        defaults.set(Self.subtitleRole(for: option).rawValue, forKey: SubtitlePrefKey.role)
    }

    /// Apply the subtitle preference to the current item's legible group, once per item
    /// (gated by `didApplySavedSubtitle`). The default is an explicit DESELECT: the HLS
    /// default selection must never stand on its own, because AVFoundation auto-selects
    /// DEFAULT/AUTOSELECT renditions per system caption settings while the picker computes
    /// "Off" — the "subtitles show while Off" bug. A track is selected only when an
    /// auto-select mode applies and a legible option matches the saved language.
    ///
    /// Invoked on `.readyToPlay`; stays on the @MainActor since it reads the non-`Sendable`
    /// `AVMediaSelectionOption`s.
    func applySavedSubtitlePreferenceIfNeeded(playerItem: AVPlayerItem,
                                                       itemGeneration: Int,
                                                       observedPlaybackGeneration: Int) async {
        guard !didApplySavedSubtitle else { return }
        let defaults = trackPreferenceDefaults
        let wantsOff = defaults.bool(forKey: SubtitlePrefKey.off)
        let savedLang = defaults.string(forKey: SubtitlePrefKey.language)
        let mode = SubtitleAutoSelectMode(rawValue: defaults.string(forKey: PlaybackPreferences.Keys.subtitleAutoSelectMode) ?? "")
            ?? .manual

        // Load the legible group once. If the HLS carries no legible renditions, there's
        // nothing to apply on this item — mark applied so we don't re-probe each readyToPlay.
        let selectionGeneration = offlineSubtitleSelectionAuthority.generation
        let loadedGroup = try? await playerItem.asset.loadMediaSelectionGroup(for: .legible)
        guard sessionSource.kind != .offline || selectionGeneration == offlineSubtitleSelectionAuthority.generation else { return }
        guard isCurrentObservedItem(playerItem,
                                    itemGeneration: itemGeneration,
                                    observedPlaybackGeneration: observedPlaybackGeneration) else { return }
        guard let group = loadedGroup, !group.options.isEmpty else {
            didApplySavedSubtitle = true
            return
        }

        // Off unless an auto-select mode picks a matching track (mirrors
        // MediaBrowserPlaybackPreferencePolicy.preferredSubtitleStreamIndex).
        var selection: AVMediaSelectionOption?
        if !wantsOff, mode != .manual,
           let saved = savedLang, !saved.isEmpty,
           mode == .always || sourceAudioIsForeign(toPreferredLanguage: defaults) {
            let desiredRole: SubtitleStreamRole = mode == .foreignAudio
                ? .forced
                : defaults.string(forKey: SubtitlePrefKey.role)
                    .flatMap(SubtitleStreamRole.init(rawValue:)) ?? .full
            selection = group.options.first { option in
                MediaBrowserPlaybackPreferencePolicy.languageMatches(
                    languageTag: option.extendedLanguageTag,
                    languageCode: option.locale?.language.languageCode?.identifier,
                    language: nil,
                    preferredLanguage: saved)
                    && Self.subtitleRole(for: option) == desiredRole
            }
        }
        playerItem.select(selection, in: group)
        didApplySavedSubtitle = true
    }

    /// Apply a subtitle selection chosen in the Subtitles tab. Passing a track whose
    /// `option` is `nil` (the "Off" row) deselects the legible group. This is a soft
    /// switch on the live `AVPlayerItem` — no reload, no playhead snapshot needed.
    func selectSubtitle(_ track: PlaybackSubtitleTrack) async throws {
        switch track.mechanism {
        case .offlineOff, .offlineSidecar:
            guard sessionSource.kind == .offline else { return }
            let playerItem = player.currentItem
            let offlineTrack: OfflineTextSubtitleTrack?
            if case .offlineSidecar(let descriptor) = track.mechanism { offlineTrack = descriptor }
            else { offlineTrack = nil }
            let token = offlineSubtitleSelectionAuthority.begin(trackID: offlineTrack?.id)
            let generation = playbackGeneration
            let itemGeneration = currentPlayerItemGeneration
            selectedOfflineSubtitleTrackID = nil
            offlineSubtitleOverlay.set(nil)
            didApplySavedSubtitle = true
            func current() -> Bool {
                !offlinePlaybackClosed && player.currentItem === playerItem
                    && playbackGeneration == generation && currentPlayerItemGeneration == itemGeneration
                    && offlineSubtitleSelectionAuthority.accepts(token, isCancelled: Task.isCancelled)
            }
            let group: AVMediaSelectionGroup?
            if let playerItem {
                do { group = try await playerItem.asset.loadMediaSelectionGroup(for: .legible) }
                catch {
                    guard current() else { return }
                    throw SubtitleTrackLoadError.groupLoadFailed(error)
                }
            } else { group = nil }
            guard current() else { return }
            if let group { playerItem?.select(nil, in: group) }
            if let offlineTrack {
                do { try await loadOfflineSubtitleCues(for: offlineTrack) }
                catch {
                    guard current() else { return }
                    throw error
                }
                guard current() else { return }
                selectedOfflineSubtitleTrackID = offlineTrack.id
            }
            persistOfflineSubtitlePreference(for: offlineTrack)
            updateOfflineSubtitleOverlay(at: player.currentTime().seconds)

        case .plexOff, .plexStream:
            guard sessionSource.kind == .plex else { return }
            let selection: BackendSubtitleSelection
            switch track.mechanism {
            case .plexOff: selection = .off
            case .plexStream(let streamID): selection = .stream(streamID)
            default: return
            }
            subtitleSelectionOverride = selection
            // Do not attribute the predecessor stream's decision to the newly selected row while
            // the replacement item is negotiating. The picker reports uncertainty until the new
            // structured decision arrives.
            lastPlexDecision = nil
            persistMetadataSubtitlePreference(selection)
            didApplySavedSubtitle = true
            NSLog("LabstreamSubtitles: Plex metadata selection requested streamID=%d",
                  selection.plexWireValue)
            let resumeMs = playheadSnapshotForRestart(cause: .plexSubtitleReload).positionMs
            restartAtCurrentPosition(offsetMs: resumeMs,
                                     bitrateKbps: maxVideoBitrateKbps,
                                     intent: .subtitleTrackChange)

        case .mediaBrowserOff, .mediaBrowserStream:
            guard sessionSource.kind == .mediaBrowser else { return }
            let selection: BackendSubtitleSelection
            switch track.mechanism {
            case .mediaBrowserOff: selection = .off
            case .mediaBrowserStream(let streamIndex): selection = .stream(streamIndex)
            default: return
            }
            if selection == subtitleSelectionOverride {
                persistMetadataSubtitlePreference(selection)
                didApplySavedSubtitle = true
                return
            }
            if let playerItem = player.currentItem,
               let group = try? await playerItem.asset.loadMediaSelectionGroup(for: .legible),
               !group.options.isEmpty {
                playerItem.select(nil, in: group)
            }
            subtitleSelectionOverride = selection
            remotePlayMethod = nil
            remoteTranscodeReasons = []
            persistMetadataSubtitlePreference(selection)
            didApplySavedSubtitle = true
            let resumeMs = playheadSnapshotForRestart(cause: .subtitleReload).positionMs
            restartAtCurrentPosition(offsetMs: resumeMs,
                                     bitrateKbps: maxVideoBitrateKbps,
                                     intent: .subtitleTrackChange)

        case .avFoundationOff, .avFoundation:
            guard let playerItem = player.currentItem else { throw SubtitleTrackLoadError.playerNotReady }
            let generation = playbackGeneration
            let itemGeneration = currentPlayerItemGeneration
            let token = offlineSubtitleSelectionAuthority.begin(trackID: nil)
            if sessionSource.kind == .offline {
                selectedOfflineSubtitleTrackID = nil
                offlineSubtitleOverlay.set(nil)
                didApplySavedSubtitle = true
            }
            guard let group = try? await playerItem.asset.loadMediaSelectionGroup(for: .legible),
                  !group.options.isEmpty else { throw SubtitleTrackLoadError.playerNotReady }
            guard !Task.isCancelled, player.currentItem === playerItem,
                  playbackGeneration == generation, currentPlayerItemGeneration == itemGeneration,
                  offlineSubtitleSelectionAuthority.accepts(token, isCancelled: Task.isCancelled),
                  !offlinePlaybackClosed else { return }
            let requestedOption: AVMediaSelectionOption? = switch track.mechanism {
            case .avFoundationOff: nil
            case .avFoundation(_, let option): option
            default: nil
            }
            guard requestedOption.map({ group.options.contains($0) }) ?? true else {
                throw SubtitleTrackLoadError.selectionDidNotApply
            }
            playerItem.select(requestedOption, in: group)
            let applied = playerItem.currentMediaSelection.selectedMediaOption(in: group)
            guard applied == requestedOption else {
                NSLog("LabstreamSubtitles: selection did not apply optionCount=%d", group.options.count)
                throw SubtitleTrackLoadError.selectionDidNotApply
            }
            persistSubtitlePreference(for: requestedOption)
            didApplySavedSubtitle = true
        }
    }

    /// Persist a metadata-driven selection without exposing backend off sentinels to the picker.
    func persistMetadataSubtitlePreference(_ selection: BackendSubtitleSelection) {
        let defaults = trackPreferenceDefaults
        guard case .stream(let streamIndex) = selection,
              let stream = streamingPart?.subtitleStreams.first(where: { $0.id == streamIndex }) else {
            defaults.set(true, forKey: SubtitlePrefKey.off)
            defaults.removeObject(forKey: SubtitlePrefKey.language)
            defaults.removeObject(forKey: SubtitlePrefKey.role)
            return
        }
        defaults.set(false, forKey: SubtitlePrefKey.off)
        if let lang = stream.languageTag ?? stream.language, !lang.isEmpty {
            defaults.set(lang, forKey: SubtitlePrefKey.language)
        }
        defaults.set(stream.subtitleRole.rawValue, forKey: SubtitlePrefKey.role)
    }

    // MARK: - Audio (soundtrack / language)

    /// Load the current item's audible (soundtrack) selection group and its options, plus which
    /// one is active. Returns `nil` for the group when the HLS carries fewer than two audible
    /// renditions — with nothing to choose between, the Audio tab shows a graceful empty state
    /// rather than a pointless one-row list.
    ///
    /// Async because `AVAsset.loadMediaSelectionGroup(for:)` is the modern, non-blocking accessor
    /// (the synchronous `mediaSelectionGroup(forMediaCharacteristic:)` is deprecated on visionOS).
    func loadAudioTracks() async -> PlaybackTrackSnapshot<PlaybackAudioTrack>? {
        guard let playerItem = player.currentItem else { return nil }
        let asset = playerItem.asset
        guard let group = try? await asset.loadMediaSelectionGroup(for: .audible),
              group.options.count > 1 else {
            return nil
        }

        // Build human-readable labels, de-duplicating collisions (e.g. two distinct "English"
        // renditions) with a trailing index only when needed — mirrors `loadSubtitleTracks`.
        var tracks: [PlaybackAudioTrack] = []
        var seenCounts: [String: Int] = [:]
        for (index, option) in group.options.enumerated() {
            let label = Self.uniqueTrackLabel(await Self.audioLabel(for: option),
                                              seenCounts: &seenCounts)
            tracks.append(PlaybackAudioTrack(
                displayName: label,
                mechanism: .avFoundation(index: index, option: option)))
        }

        // Resolve the active selection so the tab can render a checkmark. Audio is never "off";
        // if AVFoundation reports no explicit selection yet, fall back to the first option.
        let current = playerItem.currentMediaSelection.selectedMediaOption(in: group)
        let selectedID = PlaybackAudioTrack.ID.avFoundation(current.flatMap { selected in
            group.options.firstIndex(of: selected)
        } ?? 0)

        return PlaybackTrackSnapshot(tracks: tracks, selectedID: selectedID)
    }

    /// Derive a human-readable label for an audible `AVMediaSelectionOption`.
    /// `@MainActor` because it touches a non-`Sendable` `AVMediaSelectionOption`.
    static func audioLabel(for option: AVMediaSelectionOption) async -> String {
        let name = await mediaOptionBaseName(for: option)
        let role = switch audioRole(for: option) {
        case .main: "Main"
        case .commentary: "Commentary"
        case .audioDescription: "Audio Description"
        }
        return appendTrackRole(role, to: name)
    }

    static func audioRole(for option: AVMediaSelectionOption) -> AudioStreamRole {
        if option.hasMediaCharacteristic(.describesVideoForAccessibility) { return .audioDescription }
        let label = option.displayName.lowercased()
        if label.contains("commentary") { return .commentary }
        if label.contains("audio description") || label.contains("descriptive audio") {
            return .audioDescription
        }
        return .main
    }

    /// Persist the user's audio-language choice so it can be reapplied to a later item. Stores the
    /// chosen track's language code — NOT the option itself (non-`Sendable`, item-specific).
    /// Called from the Audio tab via `selectAudio`. Unlike subtitles there is no "Off" state.
    func persistAudioPreference(for option: AVMediaSelectionOption) {
        // Normalize to the base two-letter code the Settings picker uses as its ids —
        // storing e.g. a raw "en-US" tag plays back fine but desyncs the Settings checkmark.
        let code = MediaBrowserPlaybackPreferencePolicy.persistableLanguageCode(
            languageTag: option.extendedLanguageTag,
            languageCode: option.locale?.language.languageCode?.identifier)
        let defaults = trackPreferenceDefaults
        if let code {
            defaults.set(code, forKey: AudioPrefKey.language)
        } else {
            defaults.removeObject(forKey: AudioPrefKey.language)
        }
        defaults.set(Self.audioRole(for: option).rawValue, forKey: AudioPrefKey.role)
    }

    /// Auto-apply the persisted audio-language preference to the current item's audible group,
    /// once per item (gated by `didApplyAudioPreference`). Selects the first audible option whose
    /// language matches the saved code; no-op when nothing is saved or no match exists (the HLS
    /// default soundtrack stands). Invoked on `.readyToPlay`; stays on the @MainActor since it
    /// reads the non-`Sendable` `AVMediaSelectionOption`s.
    func applySavedAudioPreferenceIfNeeded(playerItem: AVPlayerItem,
                                                    itemGeneration: Int,
                                                    observedPlaybackGeneration: Int) async {
        guard !didApplyAudioPreference else { return }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--vp-probe-disable-audio"),
           let group = try? await playerItem.asset.loadMediaSelectionGroup(for: .audible),
           isCurrentObservedItem(playerItem, itemGeneration: itemGeneration,
                                 observedPlaybackGeneration: observedPlaybackGeneration) {
            playerItem.select(nil, in: group)
            didApplyAudioPreference = true
            playbackLog.notice("remote.audio_disabled_for_comparison active=true")
            return
        }
        #endif
        let savedLang = trackPreferenceDefaults.string(forKey: AudioPrefKey.language)
        // No preference saved: leave the HLS default and don't burn the one-shot gate yet, so a
        // future pick starts fresh.
        guard let savedLang, !savedLang.isEmpty else { return }

        // Load the audible group once. If the HLS carries no audible renditions there's nothing
        // to apply on this item — mark applied so we don't re-probe each readyToPlay.
        let loadedGroup = try? await playerItem.asset.loadMediaSelectionGroup(for: .audible)
        guard isCurrentObservedItem(playerItem,
                                    itemGeneration: itemGeneration,
                                    observedPlaybackGeneration: observedPlaybackGeneration) else { return }
        guard let group = loadedGroup, !group.options.isEmpty else {
            didApplyAudioPreference = true
            return
        }

        // Select the first audible option whose language matches the saved code. No match →
        // leave the HLS default selection in place.
        let desiredRole = trackPreferenceDefaults.string(forKey: AudioPrefKey.role)
            .flatMap(AudioStreamRole.init(rawValue:)) ?? .main
        let match = group.options.first { option in
            MediaBrowserPlaybackPreferencePolicy.languageMatches(
                languageTag: option.extendedLanguageTag,
                languageCode: option.locale?.language.languageCode?.identifier,
                language: nil,
                preferredLanguage: savedLang)
                && Self.audioRole(for: option) == desiredRole
        }
        if let match {
            playerItem.select(match, in: group)
        }
        didApplyAudioPreference = true
    }

    /// Whether the current preferences resolve to "no subtitles" for a newly built stream.
    /// Delegates to the shared preference policy so Plex's part-level deselect, the picker's
    /// Off row, and the Emby/Jellyfin `-1` wire sentinel all share ONE semantic: explicit Off
    /// and manual mode ("Subtitles stay off until selected in the player") mean off; the
    /// auto-select modes mean off only when no stream matches the saved language.
    func subtitlesOffForNewStream() -> Bool {
        BackendSubtitleSelection.mediaBrowserWireValue(
            MediaBrowserPlaybackPreferencePolicy.preferredSubtitleStreamIndex(
                for: item,
                mediaIndex: mediaIndex, defaults: trackPreferenceDefaults)) == .off
    }

    func selectedBurnSubtitleStreamIDForCurrentPreferences() -> Int? {
        let defaults = trackPreferenceDefaults
        let burnMode = SubtitleBurnMode(rawValue: defaults.string(forKey: PlaybackPreferences.Keys.subtitleBurnMode) ?? "")
            ?? .automatic
        guard burnMode != .automatic else { return nil }

        let autoMode = SubtitleAutoSelectMode(rawValue: defaults.string(forKey: PlaybackPreferences.Keys.subtitleAutoSelectMode) ?? "")
            ?? .manual
        guard autoMode != .manual else { return nil }
        if autoMode == .foreignAudio && !sourceAudioIsForeign(toPreferredLanguage: defaults) {
            return nil
        }

        guard let part = sourcePartForCurrentMedia(),
              !part.subtitleStreams.isEmpty else {
            return nil
        }

        let preferredID = MediaBrowserPlaybackPreferencePolicy.preferredSubtitleStreamIndex(
            for: item, mediaIndex: mediaIndex, defaults: defaults)
        let stream = part.subtitleStreams.first { $0.id == preferredID }
            ?? (burnMode == .always ? part.subtitleStreams.first { $0.subtitleRole == .full } : nil)
        guard let stream else { return nil }

        switch burnMode {
        case .automatic:
            return nil
        case .imageFormatsOnly:
            return Self.isImageSubtitleCodec(stream.codec) ? stream.id : nil
        case .always:
            return stream.id
        }
    }

    func sourceAudioIsForeign(toPreferredLanguage defaults: UserDefaults) -> Bool {
        guard let part = sourcePartForCurrentMedia() else { return false }
        return MediaBrowserPlaybackPreferencePolicy.sourceAudioIsForeign(part: part,
                                                                         defaults: defaults)
    }

    func effectiveRemoteAudioStreamIndex() -> Int? {
        audioStreamIDOverride
            ?? MediaBrowserPlaybackPreferencePolicy.initialAudioStreamIndex(for: item,
                                                                           mediaIndex: mediaIndex, defaults: trackPreferenceDefaults)
    }

    func effectiveRemoteSubtitleStreamIndex() -> Int? {
        subtitleSelectionOverride?.mediaBrowserWireValue
            ?? MediaBrowserPlaybackPreferencePolicy.preferredSubtitleStreamIndex(for: item,
                                                                                 mediaIndex: mediaIndex, defaults: trackPreferenceDefaults)
    }

    func sourcePartForCurrentMedia() -> Part? {
        let media = item.media.flatMap { mediaItems -> Media? in
            if mediaItems.indices.contains(mediaIndex) { return mediaItems[mediaIndex] }
            return mediaItems.first
        }
        return media?.part.first
    }

    static func isImageSubtitleCodec(_ codec: String?) -> Bool {
        guard let codec = codec?.lowercased() else { return false }
        return codec.contains("pgs")
            || codec.contains("vobsub")
            || codec.contains("dvd")
            || codec.contains("hdmv")
            || codec.contains("image")
    }

    /// Apply an audio selection chosen in the Audio tab. A soft switch on the live `AVPlayerItem`
    /// — no reload. Persists the choice (language code) so it's reapplied to the next item, and
    /// marks the auto-select gate spent so a later readyToPlay won't override this manual pick.
    func selectAudio(_ track: PlaybackAudioTrack) async {
        guard case .avFoundation(_, let option) = track.mechanism else { return }
        guard let playerItem = player.currentItem else { return }
        guard let group = try? await playerItem.asset.loadMediaSelectionGroup(for: .audible) else {
            return
        }
        playerItem.select(option, in: group)
        persistAudioPreference(for: option)
        didApplyAudioPreference = true
    }

    // MARK: - Audio (metadata-driven, streaming) — GH #3

    /// A selectable audio track sourced from Plex part metadata (`Stream`, streamType=2).
    ///
    /// Streaming sessions can't use the AVMediaSelection path above: PMS muxes only the
    /// part's *selected* audio track into the HLS transcode, so the audible group never
    /// lists alternates. The real track list lives in the item's metadata, and switching
    /// means PUTting the new `audioStreamID` on the part and rebuilding the transcode.
    /// The media part backing this streaming session (the one `startStreaming` transcodes:
    /// `mediaIndex` + partIndex 0). `nil` when the item metadata carries no Media/Part.
    /// Prefers the backfilled `refreshedItem`: listing copies omit `Stream` children, so
    /// the launching item's part often has no audio metadata (the play-vs-metadata race).
    var streamingPart: Part? {
        let source = refreshedItem ?? item
        guard let media = source.media, media.indices.contains(mediaIndex) else { return nil }
        return media[mediaIndex].part.first
    }


    /// Build the Audio tab's track list from part metadata. Synchronous — pure reads of the
    /// decoded item. Returns an empty array when the metadata carries no audio streams (the
    /// tab then falls back to its empty state).
    func loadAudioStreamChoices() -> PlaybackTrackSnapshot<PlaybackAudioTrack>? {
        guard let part = streamingPart else { return nil }
        let streams = part.audioStreams
        guard !streams.isEmpty else { return nil }

        // Active track: a live override from a switch this session, else the exact policy used
        // for the initial remote open (preferred language, selected, default, then first). Keeping
        // this shared prevents the checkmark from describing a different stream than PlaybackInfo.
        let candidateSelectedID = audioStreamIDOverride
            ?? MediaBrowserPlaybackPreferencePolicy.initialAudioStreamIndex(for: item,
                                                                            mediaIndex: mediaIndex, defaults: trackPreferenceDefaults)
        guard let selectedID = PlaybackTrackSelectionPolicy.resolvedMetadataAudioStreamID(
            candidate: candidateSelectedID,
            streams: streams) else { return nil }

        // Label preference: displayTitle ("English (AAC Stereo)") is PMS's purpose-built
        // short label; fall back through the longer/raw fields, then a positional name.
        var choices: [PlaybackAudioTrack] = []
        var seenCounts: [String: Int] = [:]
        for (index, stream) in streams.enumerated() {
            let label = Self.uniqueTrackLabel(stream.pickerLabel(fallback: "Track \(index + 1)"),
                                              seenCounts: &seenCounts)
            let mechanism: PlaybackAudioTrack.Mechanism
            switch sessionSource.kind {
            case .plex: mechanism = .plexStream(stream.id)
            case .mediaBrowser: mechanism = .mediaBrowserStream(stream.id)
            case .offline: return nil
            }
            choices.append(PlaybackAudioTrack(displayName: label, mechanism: mechanism))
        }
        let selectedTrackID: PlaybackAudioTrack.ID
        switch sessionSource.kind {
        case .plex: selectedTrackID = .plexStream(selectedID)
        case .mediaBrowser: selectedTrackID = .mediaBrowserStream(selectedID)
        case .offline: return nil
        }
        return PlaybackTrackSnapshot(tracks: choices, selectedID: selectedTrackID)
    }

    /// Switch the active audio track for a streaming session: persist the selection on the
    /// part server-side, then rebuild the transcode at the live playhead (same mechanics as
    /// the Quality reload — PMS can't swap audio mid-session, so the stream must restart).
    /// Also persists the language preference so the next item auto-selects it.
    enum MetadataAudioServerMutationResult {
        case applied
        case superseded
        case failed(String)
    }

    func selectAudioStream(_ choice: PlaybackAudioTrack) async {
        guard !metadataAudioSelectionStopped, supportsMetadataAudioSelection,
              let part = streamingPart else { return }
        let streamID: Int
        switch choice.mechanism {
        case .plexStream(let id) where sessionSource.kind == .plex: streamID = id
        case .mediaBrowserStream(let index) where sessionSource.kind == .mediaBrowser: streamID = index
        default: return
        }
        guard streamID != audioStreamIDOverride else { return }
        let selectionToken = metadataAudioSelectionAuthority.begin(streamID: streamID)

        if isStreaming, let server, let token {
            let predecessor = metadataAudioSelectionTail
            let mutation = Task { @MainActor [weak self] () -> MetadataAudioServerMutationResult in
                await predecessor?.value
                guard let self,
                      self.metadataAudioSelectionAuthority.accepts(
                        selectionToken,
                        isCancelled: false) else {
                    return .superseded
                }
                do {
                    if let plexAudioStreamSelector = self.plexAudioStreamSelector {
                        try await plexAudioStreamSelector(part.id, streamID)
                    } else {
                        let request = StreamSelectionRequest.selectAudioStream(
                            server: server,
                            token: token,
                            identity: self.identity,
                            partID: part.id,
                            audioStreamID: streamID)
                        try await self.client.send(request)
                    }
                } catch {
                    guard self.metadataAudioSelectionAuthority.accepts(
                        selectionToken,
                        isCancelled: false) else {
                        return .superseded
                    }
                    return .failed(Self.safeErrorSummary(error))
                }
                guard self.metadataAudioSelectionAuthority.accepts(
                    selectionToken,
                    isCancelled: false) else {
                    return .superseded
                }
                return .applied
            }
            metadataAudioSelectionTail = Task { @MainActor in
                _ = await mutation.value
            }
            switch await mutation.value {
            case .applied:
                break
            case .superseded:
                return
            case .failed(let summary):
                NSLog("PlaybackController: audio stream selection failed: %@", summary)
                return
            }
        }
        guard metadataAudioSelectionAuthority.accepts(selectionToken,
                                                       isCancelled: false) else {
            return
        }

        audioStreamIDOverride = streamID
        // Persist a normalized code, never the display name ("English") — the Settings picker
        // matches the stored string against its two-letter ids.
        if let stream = part.audioStreams.first(where: { $0.id == streamID }),
           let lang = MediaBrowserPlaybackPreferencePolicy.persistableLanguageCode(
               languageTag: stream.languageTag, languageCode: stream.languageCode) {
            trackPreferenceDefaults.set(lang, forKey: AudioPrefKey.language)
        }
        if let stream = part.audioStreams.first(where: { $0.id == streamID }) {
            trackPreferenceDefaults.set(stream.audioRole.rawValue, forKey: AudioPrefKey.role)
        }

        // Restart/reopen where the viewer is — same UX as Quality reload. Plex persists the
        // stream selection above; Jellyfin carries the stream index in the reopen request.
        let resumeMs = playheadSnapshotForRestart(cause: .audioReload).positionMs
        restartAtCurrentPosition(offsetMs: resumeMs,
                                 bitrateKbps: maxVideoBitrateKbps,
                                 intent: .audioTrackChange)
    }

}
