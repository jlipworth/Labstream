#if !os(tvOS)
import SwiftUI
import PMSKit

/// Pure presentation, option-selection, estimate, and confirmation policy for
/// `DownloadOptionsSheet`. Shared across macOS, iOS/iPadOS, and visionOS so platform chrome stays
/// thin and every selection rule is unit-testable without constructing SwiftUI views.
enum DownloadOptionsSheetPolicy {
    static let checkingMessage = "Checking compatibility…"
    static let originalSectionTitle = "Original"
    static let originalRowTitle = "Download original"
    static let originalSectionFooter =
        "Downloads the raw source file without server conversion. This is the most resumable route when the server supports byte ranges."
    static let originalQualitySectionTitle = "Original quality"
    static let compatibleRemuxRowTitle = "Original quality (compatible)"
    static let originalUnsupportedMessage =
        "The original can stream, but its file container may not play as a raw offline local file here. Original quality is not available for this item/server response, so pick a bitrate preset to create a compatible offline copy."
    static let plexOriginalQualityRowTitle = "Original video quality"
    static let plexOriginalQualityRowSubtitle = "Keeps the source quality in a compatible Plex-prepared copy"
    static let plexOriginalQualityFooter =
        "Creates a compatible offline copy at Plex's original video quality. Plex may prepare the file on the server before downloading."
    static let existingVersionsSectionTitle = "Existing server versions"
    static let existingVersionsSectionFooter =
        "Downloads a version your server already has, exactly as-is — no new conversion is started and the server's existing copy is left in place."
    static let existingVersionUnplayableDetail = "Won't play offline on this device"
    static let unknownSizeStorageNotice = "Size unknown — this download is not counted toward the storage limit."
    static let backgroundTransferNotice =
        "Transfers can continue in the background, but the system may pause them while the app is backgrounded or the device sleeps."

    static func selectedAudioTrack(item: MediaItem,
                                   mediaIndex: Int,
                                   partIndex: Int,
                                   audioStreamIndexOverride: Int?) -> DownloadAudioTrackSelection? {
        let selection = DownloadMediaSelectionPolicy.selection(item: item,
                                                               mediaIndex: mediaIndex,
                                                               partIndex: partIndex)
        return DownloadAudioSelectionPolicy.selectedAudioTrack(
            part: selection.part,
            overrideStreamIndex: audioStreamIndexOverride)
    }

    static func serverPreparedAudioCaption(backend: DownloadBackendKind,
                                           selectedAudioTrack: DownloadAudioTrackSelection?) -> String? {
        guard backend == .jellyfin || backend == .emby,
              let track = selectedAudioTrack else { return nil }
        return "Audio: \(track.displayName)"
    }

    static func serverPreparedSubtitle(_ subtitle: String?,
                                       backend: DownloadBackendKind,
                                       selectedAudioTrack: DownloadAudioTrackSelection?) -> String? {
        guard let caption = serverPreparedAudioCaption(backend: backend,
                                                       selectedAudioTrack: selectedAudioTrack) else {
            return subtitle
        }
        guard let subtitle, !subtitle.isEmpty else { return caption }
        return "\(subtitle)\n\(caption)"
    }

    static func directDetail(sizeBytes: Int?, resolution: String?) -> String {
        var parts: [String] = []
        if let sizeBytes, sizeBytes > 0 {
            parts.append(DownloadStorageLimitPolicy.byteString(sizeBytes))
        }
        if let resolution { parts.append(resolution) }
        return parts.isEmpty ? "Original file" : parts.joined(separator: " · ")
    }

    static func compatibleRemuxSubtitle(option: DownloadOptionsModel.CompatibleRemuxOption,
                                        backend: DownloadBackendKind,
                                        selectedAudioTrack: DownloadAudioTrackSelection?) -> String? {
        var lines = [option.codecSummary ?? "Keeps original video, converts to a compatible MP4"]
        if DownloadCompatibleRemuxDisclosurePolicy.showsFallbackDisclosure(backend: backend) {
            lines.append(DownloadCompatibleRemuxDisclosurePolicy.fallbackCaption)
        }
        return serverPreparedSubtitle(lines.joined(separator: "\n"),
                                      backend: backend,
                                      selectedAudioTrack: selectedAudioTrack)
    }

    static func compatibleRemuxFooter(backend: DownloadBackendKind) -> String {
        var text = "Keeps original video quality by copying/remuxing into a compatible MP4 (audio is converted only if needed). This uses a live server remux, not a prebuilt offline copy; it can be slower and may restart from the beginning if interrupted."
        if DownloadCompatibleRemuxDisclosurePolicy.showsFallbackDisclosure(backend: backend) {
            text += " " + DownloadCompatibleRemuxDisclosurePolicy.fallbackCaption
        }
        return text
    }

    static func plexOriginalOptimizePreset(in presets: [String], backend: DownloadBackendKind) -> String? {
        guard backend == .plex else { return nil }
        return DownloadPresetPolicy.plexOriginalQualityPreset(in: presets)
    }

    static func optimizePresetsExcludingPlexOriginal(_ presets: [String],
                                                     backend: DownloadBackendKind) -> [String] {
        guard backend == .plex else { return presets }
        return DownloadPresetPolicy.presetsExcludingPlexOriginalQuality(presets)
    }

    static func optimizeSectionTitle(backend: DownloadBackendKind) -> String {
        switch backend {
        case .plex:
            "Optimize on server"
        case .jellyfin, .emby:
            "Convert on server"
        }
    }

    static func optimizeSectionFooter(probeFailed: Bool, originalAvailable: Bool) -> String {
        if probeFailed {
            return "Couldn't check compatibility, so Labstream will ask the server for a compatible offline version. Server work can take a while and may require retry if interrupted."
        }
        if originalAvailable {
            return "The server prepares a bitrate-capped compatible copy. This can take a while and can continue from checkpoints when the server provides a static file; live streams may require retry if interrupted."
        }
        return "The server prepares a compatible offline version. This can take a while and can continue from checkpoints when the server provides a static file; live streams may require retry if interrupted."
    }

    static func existingVersionDetail(_ version: DownloadExistingVersionOption) -> String? {
        version.playableOffline ? version.detail : existingVersionUnplayableDetail
    }

    static func selection(forExistingVersion option: DownloadExistingVersionOption) -> DownloadOptionsModel.Selection {
        switch option.target {
        case .plexMediaIndex(let index):
            return .existingVersion(index)
        case .embyMediaSource(let id, let sizeBytes):
            return .embyExistingVersion(mediaSourceId: id, sizeBytes: sizeBytes)
        }
    }

    static func selection(for intent: DownloadIntentChoice,
                          backend: DownloadBackendKind,
                          mediaIndex: Int) -> DownloadOptionsModel.Selection {
        switch intent {
        case .original:
            return .original
        case .optimizeCompatible:
            return .optimizeCompatible
        case .existingVersion:
            return .existingVersion(mediaIndex)
        case .optimize(let targetName):
            if backend == .plex, DownloadPresetPolicy.isPlexOriginalQualityTarget(targetName) {
                return .plexOriginalQuality(targetName)
            }
            return .optimize(targetName)
        }
    }

    static func preferredSelection(originalAvailable: Bool,
                                   compatibleRemuxAvailable: Bool,
                                   presets: [String],
                                   backend: DownloadBackendKind,
                                   defaultDownloadQuality: String,
                                   mediaIndex: Int) -> DownloadOptionsModel.Selection? {
        DownloadPresetPolicy.preferredPickerChoice(originalAvailable: originalAvailable,
                                                   compatibleRemuxAvailable: compatibleRemuxAvailable,
                                                   presets: presets,
                                                   backend: backend,
                                                   defaultDownloadQuality: defaultDownloadQuality)
            .map { selection(for: $0, backend: backend, mediaIndex: mediaIndex) }
    }

    /// Reconcile the current choice when the optimize section appears. Self-contained choices
    /// (valid original, compatible remux, Plex original quality, existing server versions, or a
    /// preset present in `allPresets`) are preserved; stale or missing choices fall back to the
    /// preferred preset selection.
    static func reconciledSelectionOnOptimizeAppear(current: DownloadOptionsModel.Selection?,
                                                    originalAvailable: Bool,
                                                    allPresets: [String],
                                                    backend: DownloadBackendKind,
                                                    defaultDownloadQuality: String,
                                                    mediaIndex: Int) -> DownloadOptionsModel.Selection? {
        if current == .original, originalAvailable { return current }
        // Original-quality helper selections are self-contained (not in this preset list); leave
        // them intact.
        if current == .optimizeCompatible { return current }
        if case .plexOriginalQuality = current { return current }
        // #112/#126: an explicit existing-version pick is self-contained; never clobber it.
        if case .existingVersion = current { return current }
        if case .embyExistingVersion = current { return current }
        if case .optimize(let selected)? = current, allPresets.contains(selected) { return current }
        return preferredSelection(originalAvailable: originalAvailable,
                                  compatibleRemuxAvailable: false,
                                  presets: allPresets,
                                  backend: backend,
                                  defaultDownloadQuality: defaultDownloadQuality,
                                  mediaIndex: mediaIndex)
    }

    static func storageLimitMessage(resolvedSelection: DownloadOptionsModel.ResolvedSelection?,
                                    estimatedMediaBytes: () -> Int?,
                                    storageLimitMessageForAddedBytes: (Int) -> String?) -> String? {
        guard let resolvedSelection else { return nil }
        // #126: an Emby existing version is addressed by MediaSource id, not a `Media` index, so the
        // estimator can't size it — use the converted source's own reported size for the pre-check.
        let addedBytes: Int?
        switch resolvedSelection.sizing {
        case .reported(let sizeBytes):
            addedBytes = sizeBytes
        case .estimateFromMedia:
            addedBytes = estimatedMediaBytes()
        }
        // pu-13 (P5): an unknown size is said, not silently counted as zero.
        guard let addedBytes else {
            return unknownSizeStorageNotice
        }
        return storageLimitMessageForAddedBytes(addedBytes)
    }

    static func showsDownloadAction(hasExistingRecord: Bool,
                                    probeState: DownloadOptionsModel.ProbeState) -> Bool {
        !hasExistingRecord && probeState != .checking
    }

    static func isDownloadActionDisabled(isStartingDownload: Bool,
                                         selectedChoice: DownloadOptionsModel.Selection?,
                                         storageLimitMessage: String?,
                                         isStartupRecoveryReady: Bool = true) -> Bool {
        isStartingDownload || !isStartupRecoveryReady || selectedChoice == nil || storageLimitMessage != nil
    }

    static func requiresCompatibleRemuxConfirmation(selectedChoice: DownloadOptionsModel.Selection?,
                                                    item: MediaItem,
                                                    mediaIndex: Int,
                                                    partIndex: Int,
                                                    backend: DownloadBackendKind) -> Bool {
        guard selectedChoice == .optimizeCompatible else { return false }
        let source = DownloadMediaSelectionPolicy.selection(
            item: item, mediaIndex: mediaIndex, partIndex: partIndex).media
        return DownloadCompatibleRemuxDisclosurePolicy.requiresConfirmation(
            backend: backend, sourceWidth: source?.width, sourceHeight: source?.height)
    }

    static func mediaSourceIDOverride(for resolvedSelection: DownloadOptionsModel.ResolvedSelection,
                                      backend: DownloadBackendKind) -> String? {
        backend == .emby ? resolvedSelection.mediaSourceIDOverride : nil
    }
}

/// Probe-first download sheet (offline-download redesign). On appear it checks whether the
/// selected source can be downloaded directly *and* asks the server for its real optimizer
/// presets. Optimizer presets are always shown: a source file may stream/direct-play but still be
/// an offline-unplayable container (for example MKV), so "Original" is only an optional extra.
/// Both routes converge on the same background-`URLSession` + validation pipeline.
struct DownloadOptionsSheet: View {
    let item: MediaItem
    var mediaIndex: Int = 0
    var partIndex: Int = 0
    var audioStreamIndexOverride: Int? = nil
    var backend: DownloadBackendKind? = nil

    @Environment(AppModel.self) private var appModel
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(\.dismiss) private var dismiss

    @AppStorage(PlaybackPreferences.Keys.defaultDownloadQuality) private var defaultDownloadQuality = PlaybackPreferences.defaultDownloadQuality

    private typealias OriginalOption = DownloadOptionsModel.OriginalOption
    private typealias CompatibleRemuxOption = DownloadOptionsModel.CompatibleRemuxOption
    private typealias DownloadSelection = DownloadOptionsModel.Selection

    @State private var optionsModel = DownloadOptionsModel()
    @State private var isStartingDownload = false
    @State private var confirmingExistingDownloadRemoval = false
    @State private var pendingExistingRemoval: DownloadOptionsModel.RemovalConfirmation?
    @State private var confirmingCompatibleRemuxFallback = false

    private var probeState: DownloadOptionsModel.ProbeState {
        get { optionsModel.probeState }
        nonmutating set { optionsModel.probeState = newValue }
    }
    private var selectedChoice: DownloadSelection? {
        get { optionsModel.selection }
        nonmutating set { optionsModel.selection = newValue }
    }

    private var sheetBackend: DownloadBackendKind {
        backend ?? appModel.activeBackend
    }

    private var selectedDownloadAudioTrack: DownloadAudioTrackSelection? {
        DownloadOptionsSheetPolicy.selectedAudioTrack(
            item: item,
            mediaIndex: mediaIndex,
            partIndex: partIndex,
            audioStreamIndexOverride: audioStreamIndexOverride)
    }

    private var selectedDownloadAudioStreamIndex: Int? {
        selectedDownloadAudioTrack?.streamIndex
    }

    private var serverPreparedAudioCaption: String? {
        DownloadOptionsSheetPolicy.serverPreparedAudioCaption(
            backend: sheetBackend,
            selectedAudioTrack: selectedDownloadAudioTrack)
    }

    private var existingRecord: DownloadRecord? {
        let key = DownloadRecordIdentity.recordKey(for: item.ratingKey, backend: sheetBackend)
        return downloadManager.records.first { $0.ratingKey == key }
    }

    private var showsDownloadAction: Bool {
        DownloadOptionsSheetPolicy.showsDownloadAction(
            hasExistingRecord: existingRecord != nil,
            probeState: probeState)
    }

    private var isDownloadActionDisabled: Bool {
        DownloadOptionsSheetPolicy.isDownloadActionDisabled(
            isStartingDownload: isStartingDownload,
            selectedChoice: selectedChoice,
            storageLimitMessage: selectedStorageLimitMessage,
            isStartupRecoveryReady: downloadManager.startupRecoveryState == .ready)
    }

    var body: some View {
        Group {
            #if os(macOS)
            macDialog
            #else
            formDialog
            #endif
        }
        .task { await runProbe() }
        .confirmationDialog(existingDownloadRemovalTitle,
                            isPresented: $confirmingExistingDownloadRemoval,
                            titleVisibility: .visible) {
            Button(existingDownloadRemovalActionTitle, role: .destructive) {
                deleteExistingDownload()
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(existingDownloadRemovalMessage)
        }
        .confirmationDialog(DownloadCompatibleRemuxDisclosurePolicy.confirmationTitle,
                            isPresented: $confirmingCompatibleRemuxFallback,
                            titleVisibility: .visible) {
            Button("Continue with fallback") { startDownload() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(DownloadCompatibleRemuxDisclosurePolicy.confirmationMessage)
        }
    }

    // MARK: - Platform Chrome

    #if os(macOS)
    private var macDialog: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Download")
                    .font(.title2.weight(.semibold))
                Spacer()
            }
            .padding(.horizontal, 24)
            .padding(.top, 22)
            .padding(.bottom, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    optionsContent
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 360, maxHeight: 520)

            Divider()

            HStack(spacing: 12) {
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if showsDownloadAction {
                    Button("Download") { requestStartDownload() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(isDownloadActionDisabled)
                }
            }
            .padding(24)
        }
        .frame(width: 680)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
    #else
    private var formDialog: some View {
        NavigationStack {
            Form {
                optionsContent
            }
            .navigationTitle("Download")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                if showsDownloadAction {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Download") { requestStartDownload() }
                            .disabled(isDownloadActionDisabled)
                    }
                }
            }
        }
    }
    #endif

    // MARK: - Shared Sections

    @ViewBuilder
    private var optionsContent: some View {
        if let record = existingRecord {
            #if os(macOS)
            optionSection(title: "Current download", footer: nil) {
                sharedExistingContent(record)
            }
            #else
            optionSection(title: nil, footer: nil) {
                sharedExistingContent(record)
            }
            #endif
        } else {
            switch probeState {
            case .checking:
                infoNoticeSection(systemImage: "wifi",
                                  message: DownloadOptionsSheetPolicy.checkingMessage,
                                  isChecking: true)
            case let .ready(original, compatibleRemux, presets, probeFailed, unsupportedOriginal, existingVersions):
                if let original {
                    optionSection(title: DownloadOptionsSheetPolicy.originalSectionTitle,
                                  footer: DownloadOptionsSheetPolicy.originalSectionFooter) {
                        optionRow(title: DownloadOptionsSheetPolicy.originalRowTitle,
                                  subtitle: DownloadOptionsSheetPolicy.directDetail(
                                      sizeBytes: original.sizeBytes,
                                      resolution: original.resolution),
                                  systemImage: "checkmark.seal",
                                  selected: selectedChoice == .original) {
                            selectedChoice = .original
                        }
                    }
                }
                if let compatibleRemux {
                    optionSection(title: DownloadOptionsSheetPolicy.originalQualitySectionTitle,
                                  footer: DownloadOptionsSheetPolicy.compatibleRemuxFooter(backend: sheetBackend),
                                  footerIcon: "info.circle") {
                        optionRow(title: DownloadOptionsSheetPolicy.compatibleRemuxRowTitle,
                                  subtitle: DownloadOptionsSheetPolicy.compatibleRemuxSubtitle(
                                      option: compatibleRemux,
                                      backend: sheetBackend,
                                      selectedAudioTrack: selectedDownloadAudioTrack),
                                  systemImage: "wand.and.stars",
                                  selected: selectedChoice == .optimizeCompatible) {
                            selectedChoice = .optimizeCompatible
                        }
                    }
                }
                if unsupportedOriginal, compatibleRemux == nil {
                    infoNoticeSection(systemImage: "info.circle",
                                      message: DownloadOptionsSheetPolicy.originalUnsupportedMessage)
                }
                if let plexOriginalPreset = DownloadOptionsSheetPolicy.plexOriginalOptimizePreset(
                    in: presets, backend: sheetBackend) {
                    optionSection(title: DownloadOptionsSheetPolicy.originalQualitySectionTitle,
                                  footer: DownloadOptionsSheetPolicy.plexOriginalQualityFooter,
                                  footerIcon: "info.circle") {
                        optionRow(title: DownloadOptionsSheetPolicy.plexOriginalQualityRowTitle,
                                  subtitle: DownloadOptionsSheetPolicy.plexOriginalQualityRowSubtitle,
                                  systemImage: "wand.and.stars",
                                  selected: selectedChoice == .plexOriginalQuality(plexOriginalPreset)) {
                            selectedChoice = .plexOriginalQuality(plexOriginalPreset)
                        }
                    }
                }
                optimizeSection(
                    presets: DownloadOptionsSheetPolicy.optimizePresetsExcludingPlexOriginal(
                        presets, backend: sheetBackend),
                    allPresets: presets,
                    probeFailed: probeFailed,
                    originalAvailable: original != nil)
                // #112: existing server versions go BELOW the quality presets as a distinct section.
                if !existingVersions.isEmpty {
                    existingVersionsSection(existingVersions)
                }
                if case .blocked(let message) = downloadManager.startupRecoveryState {
                    infoNoticeSection(systemImage: "exclamationmark.triangle",
                                      message: message)
                }
                if let message = selectedStorageLimitMessage {
                    infoNoticeSection(systemImage: "internaldrive.fill.badge.exclamationmark",
                                      message: message)
                }
                infoNoticeSection(systemImage: "wifi",
                                  message: DownloadOptionsSheetPolicy.backgroundTransferNotice)
            }
        }
    }

    @ViewBuilder
    private func optimizeSection(presets: [String], allPresets: [String], probeFailed: Bool,
                                 originalAvailable: Bool) -> some View {
        optionSection(
            title: DownloadOptionsSheetPolicy.optimizeSectionTitle(backend: sheetBackend),
            footer: DownloadOptionsSheetPolicy.optimizeSectionFooter(
                probeFailed: probeFailed, originalAvailable: originalAvailable),
            footerIcon: "exclamationmark.triangle"
        ) {
            ForEach(presets, id: \.self) { preset in
                optionRow(title: preset,
                          subtitle: serverPreparedAudioCaption,
                          systemImage: "gauge.with.dots.needle.bottom.50percent",
                          selected: selectedChoice == .optimize(preset)) {
                    selectedChoice = .optimize(preset)
                }
            }
        }
        .onAppear {
            selectedChoice = DownloadOptionsSheetPolicy.reconciledSelectionOnOptimizeAppear(
                current: selectedChoice,
                originalAvailable: originalAvailable,
                allPresets: allPresets,
                backend: sheetBackend,
                defaultDownloadQuality: defaultDownloadQuality,
                mediaIndex: mediaIndex)
        }
    }

    @ViewBuilder
    private func existingVersionsSection(_ versions: [DownloadExistingVersionOption]) -> some View {
        optionSection(
            title: DownloadOptionsSheetPolicy.existingVersionsSectionTitle,
            footer: DownloadOptionsSheetPolicy.existingVersionsSectionFooter
        ) {
            ForEach(versions) { version in
                let selection = DownloadOptionsSheetPolicy.selection(forExistingVersion: version)
                optionRow(title: version.label,
                          subtitle: DownloadOptionsSheetPolicy.existingVersionDetail(version),
                          systemImage: "rectangle.stack.badge.play",
                          selected: version.playableOffline && selectedChoice == selection,
                          disabled: !version.playableOffline) {
                    selectedChoice = selection
                }
            }
        }
    }

    // MARK: - Platform Section & Row Primitives

    @ViewBuilder
    private func optionSection<Content: View>(title: String?,
                                              footer: String?,
                                              footerIcon: String? = nil,
                                              @ViewBuilder content: () -> Content) -> some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title)
                    .font(.headline)
            }
            VStack(spacing: 8) {
                content()
            }
            if let footer {
                Text(footer)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }
        }
        #else
        if let title, let footer {
            SwiftUI.Section {
                content()
            } header: {
                Text(title)
            } footer: {
                formSectionFooter(footer, systemImage: footerIcon)
            }
        } else if let title {
            SwiftUI.Section {
                content()
            } header: {
                Text(title)
            }
        } else if let footer {
            SwiftUI.Section {
                content()
            } footer: {
                formSectionFooter(footer, systemImage: footerIcon)
            }
        } else {
            SwiftUI.Section {
                content()
            }
        }
        #endif
    }

    #if !os(macOS)
    @ViewBuilder
    private func formSectionFooter(_ text: String, systemImage: String?) -> some View {
        if let systemImage {
            Label {
                Text(text)
            } icon: {
                Image(systemName: systemImage)
            }
        } else {
            Text(text)
        }
    }
    #endif

    private func optionRow(title: String,
                           subtitle: String?,
                           systemImage: String,
                           selected: Bool,
                           disabled: Bool = false,
                           action: @escaping () -> Void) -> some View {
        #if os(macOS)
        Button(action: action) {
            DownloadOptionContent(title: title, detail: subtitle, systemImage: systemImage,
                                  selected: selected, disabled: disabled)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(selected ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        #else
        Button(action: action) {
            DownloadOptionContent(title: title, detail: subtitle, systemImage: systemImage,
                                  selected: selected, disabled: disabled)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        #endif
    }

    @ViewBuilder
    private func infoNoticeSection(systemImage: String,
                                   message: String,
                                   isChecking: Bool = false) -> some View {
        #if os(macOS)
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemImage)
                .font(.title3)
                .frame(width: 28)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.secondary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        #else
        if isChecking {
            SwiftUI.Section { Label(message, systemImage: systemImage) }
        } else {
            SwiftUI.Section {
                Label {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } icon: {
                    Image(systemName: systemImage)
                }
            }
        }
        #endif
    }

    // MARK: - Probe & Resolution

    private func runProbe() async {
        guard existingRecord == nil else { return }
        let result = await DownloadItemPlanner(appModel: appModel, downloadManager: downloadManager)
            .options(for: item,
                     mediaIndex: mediaIndex,
                     partIndex: partIndex,
                     audioStreamIndexOverride: audioStreamIndexOverride,
                     preferredAudioLanguage: UserDefaults.standard.string(
                        forKey: PlaybackPreferences.Keys.preferredAudioLanguage),
                     preferredAudioRole: UserDefaults.standard.string(
                        forKey: PlaybackPreferences.Keys.preferredAudioRole)
                        .flatMap(AudioStreamRole.init(rawValue:)) ?? .main,
                     backend: sheetBackend)
        let original = result.original.map {
            OriginalOption(sizeBytes: $0.sizeBytes, resolution: $0.resolution)
        }
        let compatible = result.compatibleRemux.map {
            CompatibleRemuxOption(codecSummary: $0.codecSummary)
        }
        selectedChoice = DownloadOptionsSheetPolicy.preferredSelection(
            originalAvailable: original != nil,
            compatibleRemuxAvailable: compatible != nil,
            presets: result.presets,
            backend: sheetBackend,
            defaultDownloadQuality: defaultDownloadQuality,
            mediaIndex: mediaIndex)
        probeState = .ready(
            original: original,
            compatibleRemux: compatible,
            presets: result.presets,
            probeFailed: result.probeFailed,
            originalStreamableButOfflineUnsupported: result.originalStreamableButOfflineUnsupported,
            existingVersions: result.existingVersions)
    }

    private var selectedStorageLimitMessage: String? {
        DownloadOptionsSheetPolicy.storageLimitMessage(
            resolvedSelection: resolvedSelection,
            estimatedMediaBytes: {
                guard let resolvedSelection else { return nil }
                return downloadManager.estimatedBytes(
                    for: item, choice: resolvedSelection.intent.choice,
                    mediaIndex: resolvedSelection.mediaIndex,
                    partIndex: resolvedSelection.partIndex)
            },
            storageLimitMessageForAddedBytes: { addedBytes in
                downloadManager.storageLimitMessage(
                    adding: addedBytes,
                    replacingRatingKey: DownloadRecordIdentity.recordKey(
                        for: item.ratingKey, backend: sheetBackend))
            })
    }

    private var resolvedSelection: DownloadOptionsModel.ResolvedSelection? {
        optionsModel.resolvedSelection(baseMediaIndex: mediaIndex, basePartIndex: partIndex,
                                       audioStreamIndex: selectedDownloadAudioStreamIndex)
    }

    // MARK: - Already-downloaded state

    /// Both native wrappers render the library's live value, including waiting, server indexing,
    /// verification, error detail and exact action identity.
    @ViewBuilder
    private func sharedExistingContent(_ record: DownloadRecord) -> some View {
        let presentation = Self.existingPresentation(record, library: downloadManager.offlineLibrarySnapshot)
        DownloadRowContent(presentation: presentation)
        ForEach(presentation.actions.filter { $0 != .play }, id: \.rawValue) { action in
            if action == .delete {
                Button(role: .destructive) {
                    pendingExistingRemoval = .init(record: record)
                    confirmingExistingDownloadRemoval = true
                } label: { Label("Remove Download", systemImage: "trash") }
                .accessibilityLabel(presentation.actionLabel(.delete))
                .accessibilityIdentifier("download.delete")
                .disabled(downloadManager.startupRecoveryState != .ready)
            } else {
                Button {
                    switch action {
                    case .pause: downloadManager.pause(presentation.actionIdentity)
                    case .resume, .retry: downloadManager.retry(presentation.actionIdentity)
                    case .play, .delete: break
                    }
                    dismiss()
                } label: {
                    Label(action == .pause ? "Pause Download" : action == .resume ? "Resume Download" : "Retry Download",
                          systemImage: action == .pause ? "pause.circle" : action == .resume ? "play.circle" : "arrow.clockwise")
                }
                .foregroundStyle(.tint)
                .accessibilityLabel(presentation.actionLabel(action))
                .accessibilityIdentifier("download.\(action.rawValue)")
                .disabled(downloadManager.startupRecoveryState != .ready)
            }
        }
    }

    static func existingPresentation(_ record: DownloadRecord,
                                     library: OfflineLibrarySnapshot,
                                     phase: DownloadJobPhase? = nil) -> DownloadRowPresentation {
        DownloadRowPresentation(row: DownloadOptionsModel.existingRow(record, library: library), phase: phase)
    }

    private var existingDownloadRemovalTitle: String {
        pendingExistingRemoval?.title ?? "Remove download?"
    }
    private var existingDownloadRemovalActionTitle: String {
        pendingExistingRemoval?.actionTitle ?? "Remove Download"
    }
    private var existingDownloadRemovalMessage: String {
        pendingExistingRemoval?.message ?? Self.removalMessage(for: nil)
    }
    static func removalMessage(for record: DownloadRecord?) -> String {
        DownloadRemovalMessage.message(cancelsServerPrep: DownloadDeletePolicy.deletionCancelsServerPrep(record))
    }
    private func deleteExistingDownload() {
        guard let confirmation = pendingExistingRemoval else { return }
        Self.deleteExistingDownload(identity: confirmation.identity, manager: downloadManager)
        pendingExistingRemoval = nil
    }
    static func deleteExistingDownload(identity: OfflineDownloadRowActionIdentity, manager: DownloadManager) {
        manager.delete(identity)
    }

    // MARK: - Actions

    private func requestStartDownload() {
        guard !isStartingDownload,
              downloadManager.startupRecoveryState == .ready,
              existingRecord == nil,
              selectedChoice != nil else { return }
        if DownloadOptionsSheetPolicy.requiresCompatibleRemuxConfirmation(
            selectedChoice: selectedChoice,
            item: item,
            mediaIndex: mediaIndex,
            partIndex: partIndex,
            backend: sheetBackend) {
            confirmingCompatibleRemuxFallback = true
            return
        }
        startDownload()
    }

    private func startDownload() {
        guard !isStartingDownload,
              downloadManager.startupRecoveryState == .ready,
              existingRecord == nil,
              let resolvedSelection else { return }
        isStartingDownload = true
        let intent = resolvedSelection.intent
        let choice = intent.choice
        let audioStreamIndex = intent.audioStreamIndex
        // #112: an existing-version pick downloads from THAT version's `Media` index (part 0), not
        // the selected source index. Every other choice resolves to the sheet's media/part index.
        let downloadMediaIndex = resolvedSelection.mediaIndex
        let downloadPartIndex = resolvedSelection.partIndex
        // Exhaustive over the backend so a new lane is a compile error here, not a silent
        // fall-through into the Plex download path (which fails quietly on nil Plex creds).
        // P4: a tap goes through admission. It starts at once when a lane has room; otherwise it
        // waits as a durable planned row. #126: an Emby existing-version pick passes its
        // MediaSource id so the lane downloads THAT copy byte-for-byte.
        Task {
            await downloadManager.requestDownload(
                item, backend: sheetBackend, choice: choice,
                mediaIndex: downloadMediaIndex, partIndex: downloadPartIndex,
                audioStreamIndex: audioStreamIndex,
                mediaSourceIDOverride: DownloadOptionsSheetPolicy.mediaSourceIDOverride(
                    for: resolvedSelection, backend: sheetBackend))
        }
        dismiss()
    }
}
#endif
