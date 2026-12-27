import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
import UniformTypeIdentifiers
import PMSKit

/// Settings tab (#26/#47-#49): server info + reachability, playback experience controls,
/// local/remote quality caps, download defaults/storage, maintenance, diagnostics, and sign out.
struct SettingsView: View {
    let authManager: AuthManager
    let catalogRepository: LibraryCatalogRepository
    /// The one category a regular-width two-column Settings detail pane shows (iPhone Duo
    /// unfolded, iPad). `nil` shows the whole form: the compact sheet, visionOS, tvOS and macOS.
    var category: SettingsCategory? = nil
    /// The compact form taking over from the two-column layout scrolls to this category once.
    var restoreCategory: SettingsCategory? = nil

    @Environment(AppModel.self) private var appModel
    @Environment(\.artworkPipeline) private var artworkPipeline
    #if !os(tvOS)
    @Environment(DownloadManager.self) private var downloadManager
    #endif
    @Environment(\.dismiss) private var dismiss

    @State private var rediscovering = false
    @State private var selectingPlexServerID: String?
    @State private var checkingPlexServers = false
    @State private var confirmingSignOut = false
    @State private var confirmingSignOutAll = false
    @State private var confirmingDifferentServerSignIn: MediaBackendKind?
    @State private var confirmingReset = false
    #if !os(tvOS)
    @State private var confirmingRemoveAllDownloads = false
    @State private var confirmingRemoveCompletedDownloads = false
    #endif
    @State private var connectionStatus: ConnectionStatus = .unknown
    @State private var plexServerStatuses: [String: ConnectionStatus] = [:]
    @State private var plexServerOperationID: UUID?
    /// Transient "done" feedback for the one-shot maintenance/About actions.
    @State private var clearedImageCache = false
    @State private var clearingImageCache = false
    @State private var clearedImageCacheResetID: UUID?
    @State private var clearedSpotlightIndex = false
    @State private var clearedSpotlightIndexResetID: UUID?
    @State private var resetPlaybackPrefs = false
    @State private var copiedDiagnostics = false
    @State private var copiedDiagnosticsResetID: UUID?
    #if !os(tvOS)
    @State private var exportingDiagnostics = false
    @State private var diagnosticExportDocument = DiagnosticReportArtifact.Document()
    #endif
    @State private var presentingFeedback = false
    #if os(tvOS)
    @State private var presentingLogShare = false
    #endif
    @State private var switchingBackend: MediaBackendKind?

    @AppStorage(PlaybackPreferences.Keys.homeQualityKbps) private var homeMaxVideoBitrateKbps = PlaybackPreferences.defaultHomeQualityKbps
    @AppStorage(PlaybackPreferences.Keys.remoteQualityKbps) private var remoteMaxVideoBitrateKbps = PlaybackPreferences.defaultRemoteQualityKbps
    @AppStorage(PlaybackPreferences.Keys.autoPlayUpNext) private var autoPlayUpNext = true
    @AppStorage(PlaybackPreferences.Keys.upNextCountdownSeconds) private var upNextCountdownSeconds = PlaybackPreferences.defaultUpNextCountdownSeconds
    @AppStorage(PlaybackPreferences.Keys.resumeRewindSeconds) private var resumeRewindSeconds = 0
    @AppStorage(PlaybackPreferences.Keys.skipIntroMode) private var skipIntroModeRaw = PlaybackPreferences.SkipMode.manual.rawValue
    @AppStorage(PlaybackPreferences.Keys.skipCreditsMode) private var skipCreditsModeRaw = PlaybackPreferences.SkipMode.manual.rawValue
    @AppStorage(PlaybackPreferences.Keys.adaptiveBitrateEnabled) private var adaptiveBitrateEnabled = PlaybackPreferences.defaultAdaptiveBitrateEnabled
    // GH #196: advertises Dolby Vision to servers (dvh1 direct play, DOVI range types) and
    // defers the DV P5 tone-map guard. Default off until device-verified.
    @AppStorage(PlaybackPreferences.Keys.experimentalDVSignalling) private var experimentalDVSignalling = false
    #if !os(tvOS)
    @AppStorage(PlaybackPreferences.Keys.defaultDownloadQuality) private var defaultDownloadQuality = PlaybackPreferences.defaultDownloadQuality
    @AppStorage(PlaybackPreferences.Keys.downloadStorageLimitBytes) private var downloadStorageLimitBytes = DownloadStorageLimit.unlimited
    @AppStorage(PlaybackPreferences.Keys.simultaneousDownloads) private var simultaneousDownloads = PlaybackPreferences.defaultSimultaneousDownloads
    @AppStorage(PlaybackPreferences.Keys.allowCellularDownloads) private var allowCellularDownloads = PlaybackPreferences.defaultAllowCellularDownloads
    @AppStorage(PlaybackPreferences.Keys.prioritizeQuickDownloads) private var prioritizeQuickDownloads = PlaybackPreferences.defaultPrioritizeQuickDownloads
    #endif
    @AppStorage(PlaybackPreferences.Keys.systemMediaSuggestionsEnabled) private var systemMediaSuggestionsEnabled = PlaybackPreferences.defaultSystemMediaSuggestionsEnabled
    /// Opt-in app diagnostics. Persisted, but the event buffer itself stays local/bounded.
    @AppStorage(AppDiagnostics.enabledDefaultsKey) private var diagnosticLoggingEnabled = false
    @AppStorage(PlaybackPreferences.Keys.preferredAudioLanguage) private var preferredAudioLanguage = ""
    @AppStorage(PlaybackPreferences.Keys.preferredSubtitleLanguage) private var preferredSubtitleLanguage = ""
    @AppStorage(PlaybackPreferences.Keys.subtitleAutoSelectMode) private var subtitleAutoSelectModeRaw = SubtitleAutoSelectMode.manual.rawValue
    @AppStorage(PlaybackPreferences.Keys.subtitleBurnMode) private var subtitleBurnModeRaw = SubtitleBurnMode.automatic.rawValue

    var body: some View {
        Form {
            ForEach(formSections, id: \.self) { section in
                formSection(section)
                    .id(section)
            }
        }
        #if os(iOS)
        .modifier(MobileSettingsFormLayout(restoreCategory: restoreCategory))
        #endif
        .navigationDestination(for: SettingsRoute.self) { route in
            switch route {
            case .libraryVisibility:
                LibraryVisibilityEditor(catalogRepository: catalogRepository)
            }
        }
        .modifier(SettingsNavigationTitle(category: category))
        .onAppear {
            PlaybackPreferences.migrateLegacyQualityIfNeeded()
            homeMaxVideoBitrateKbps = PlaybackPreferences.qualityKbps(forDefaultsKey: PlaybackPreferences.Keys.homeQualityKbps)
            remoteMaxVideoBitrateKbps = PlaybackPreferences.qualityKbps(forDefaultsKey: PlaybackPreferences.Keys.remoteQualityKbps)
        }
        #if !os(tvOS)
        .fileExporter(isPresented: $exportingDiagnostics,
                      document: diagnosticExportDocument,
                      contentType: .plainText,
                      defaultFilename: DiagnosticReportArtifact.exportFilename) { result in
            switch result {
            case .success:
                AppDiagnostics.record(.settingsUI, "diagnostics.report_export_completed", fields: [
                    "events_in_buffer": .int(AppDiagnostics.events().count),
                    "logging_enabled": .bool(diagnosticLoggingEnabled),
                ])
            case .failure(let error):
                AppDiagnostics.record(.settingsUI, "diagnostics.report_export_failed", fields: [
                    "events_in_buffer": .int(AppDiagnostics.events().count),
                    "logging_enabled": .bool(diagnosticLoggingEnabled),
                    "error": .error(error),
                ])
            }
        }
        #endif
        .reportProblemSheet(isPresented: $presentingFeedback, source: "settings")
        #if os(tvOS)
        .fullScreenCover(isPresented: $presentingLogShare) {
            TVDiagnosticLogShareScreen { diagnosticReportText }
        }
        #endif
        .confirmationDialog(differentServerConfirmationTitle,
                            isPresented: differentServerConfirmationBinding,
                            titleVisibility: .visible) {
            Button("Sign Out and Continue", role: .destructive) {
                confirmingDifferentServerSignIn = nil
                signOutAndHandoffIfNeeded()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(differentServerConfirmationMessage)
        }
    }

    // MARK: Sections

    /// Form order; a category detail pane shows only its own sections.
    private var formSections: [SettingsFormSection] {
        let all = SettingsFormSection.allCases.filter { section in
            #if os(tvOS)
            return section != .downloads
            #else
            return true
            #endif
        }
        guard let category else { return all }
        return all.filter { SettingsCategoryPolicy.category(of: $0) == category }
    }

    @ViewBuilder
    private func formSection(_ section: SettingsFormSection) -> some View {
        switch section {
        case .backend: backendSection
        case .server: serverSection
        case .libraries: librariesSection
        case .playback: playbackSection
        case .audioSubtitles: audioSubtitlesSection
        case .downloads:
            #if !os(tvOS)
            storageSection
            #endif
        case .maintenance: maintenanceSection
        case .diagnostics: diagnosticsSection
        case .about: aboutSection
        case .account: accountSection
        }
    }

    /// A section header, marked so the compact iPhone/iPad form can report and restore its place.
    /// A one-section category's detail pane drops it: the pane's title already names it.
    @ViewBuilder
    private func settingsHeader(_ title: String, _ section: SettingsFormSection) -> some View {
        if let category, SettingsCategoryPolicy.sections(of: category).count == 1 {
            EmptyView()
        } else {
            Text(title)
                #if os(iOS)
                .modifier(SettingsFormAnchor(section: section))
                #endif
        }
    }

    @ViewBuilder
    private func settingsPicker<Selection: Hashable, Options: View, Title: View>(
        selection: Binding<Selection>, @ViewBuilder content: () -> Options, @ViewBuilder label: () -> Title
    ) -> some View {
        let picker = Picker(selection: selection, content: content, label: label)
        #if os(tvOS)
        // The automatic pushed picker opens an empty page on TV. A menu keeps
        // focus in the form, but shows only its value, so retain the row title.
        LabeledContent {
            picker.pickerStyle(.menu)
        } label: { label() }
        #else
        picker
        #endif
    }

    private static var includesDownloads: Bool {
        #if os(tvOS)
        false
        #else
        true
        #endif
    }

    private func shows(_ option: SettingsOption) -> Bool {
        SettingsOptionPolicy.isShown(option, backend: appModel.activeBackend,
                                     includesDownloads: Self.includesDownloads)
    }

    // MARK: Playback

    private var playbackSection: some View {
        SwiftUI.Section {
            settingsPicker(selection: $homeMaxVideoBitrateKbps) {
                qualityRows
            } label: {
                Label("Home / Local Quality", systemImage: "house")
            }
            .accessibilityIdentifier("settings.quality.local")
            #if os(tvOS)
            .accessibilityLabel("Home / Local Quality")
            .accessibilityValue(StreamingQuality.label(kbps: homeMaxVideoBitrateKbps))
            #endif
            .onChange(of: homeMaxVideoBitrateKbps) { _, newValue in
                PlaybackPreferences.setQualityKbps(newValue, forDefaultsKey: PlaybackPreferences.Keys.homeQualityKbps)
            }

            settingsPicker(selection: $remoteMaxVideoBitrateKbps) {
                qualityRows
            } label: {
                Label("Internet / Remote Quality", systemImage: "globe")
            }
            .accessibilityIdentifier("settings.quality.remote")
            #if os(tvOS)
            .accessibilityLabel("Internet / Remote Quality")
            .accessibilityValue(StreamingQuality.label(kbps: remoteMaxVideoBitrateKbps))
            #endif
            .onChange(of: remoteMaxVideoBitrateKbps) { _, newValue in
                PlaybackPreferences.setQualityKbps(newValue, forDefaultsKey: PlaybackPreferences.Keys.remoteQualityKbps)
            }

            if shows(.upNext) {
                Toggle(isOn: $autoPlayUpNext) {
                    Label("Auto Play Up Next", systemImage: "forward.end")
                }

                settingsPicker(selection: $upNextCountdownSeconds) {
                    ForEach([0, 5, 10, 15, 30, 60], id: \.self) { seconds in
                        Text(seconds == 0 ? "Immediate" : "\(seconds)s").tag(seconds)
                    }
                } label: {
                    Label("Up Next Countdown", systemImage: "timer")
                }
                .disabled(!autoPlayUpNext)
            }

            settingsPicker(selection: $resumeRewindSeconds) {
                ForEach([0, 5, 10, 15, 30, 60], id: \.self) { seconds in
                    Text(seconds == 0 ? "None" : "\(seconds)s").tag(seconds)
                }
            } label: {
                Label("Rewind on Resume", systemImage: "gobackward")
            }

            if shows(.skipIntroAndCredits) {
                settingsPicker(selection: skipIntroModeBinding) {
                    skipModeRows
                } label: {
                    Label("Skip Intro", systemImage: "forward.frame")
                }

                settingsPicker(selection: skipCreditsModeBinding) {
                    skipModeRows
                } label: {
                    Label("Skip Credits", systemImage: "forward.end.alt")
                }
            }

            Toggle(isOn: $adaptiveBitrateEnabled) {
                Label("Adaptive Bitrate", systemImage: "arrow.up.arrow.down.circle")
            }

            Toggle(isOn: $experimentalDVSignalling) {
                Label("Dolby Vision Signalling (Experimental)", systemImage: "sparkles.tv")
            }

            Toggle(isOn: Binding(
                get: { systemMediaSuggestionsEnabled },
                set: { enabled in
                    systemMediaSuggestionsEnabled = enabled
                    if !enabled {
                        SpotlightIndexer.deleteAll { ok in
                            AppDiagnostics.record(.settingsUI, "system_media_suggestions.disabled", fields: [
                                "spotlight_delete_accepted": .bool(ok),
                            ])
                        }
                    }
                    LabstreamShortcuts.updateAppShortcutParameters()
                })) {
                    Label("Show Media in Spotlight & Siri", systemImage: "magnifyingglass.circle")
                }

        } header: {
            settingsHeader("Playback", .playback)
        } footer: {
            Text(playbackFooter)
        }
    }

    // MARK: Audio & Subtitles

    private var audioSubtitlesSection: some View {
        SwiftUI.Section {
            settingsPicker(selection: $preferredAudioLanguage) {
                ForEach(PlaybackLanguageOption.common) { option in
                    Text(option.label).tag(option.id)
                }
            } label: {
                Label("Preferred Audio", systemImage: "speaker.wave.2")
            }

            settingsPicker(selection: Binding(
                get: { preferredSubtitleLanguage },
                set: { language in
                    preferredSubtitleLanguage = language
                    UserDefaults.standard.set(false, forKey: PlaybackPreferences.Keys.subtitlesOff)
                }
            )) {
                ForEach(PlaybackLanguageOption.common) { option in
                    Text(option.label).tag(option.id)
                }
            } label: {
                Label("Preferred Subtitles", systemImage: "captions.bubble")
            }

            settingsPicker(selection: Binding(
                get: { SubtitleAutoSelectMode(rawValue: subtitleAutoSelectModeRaw) ?? .manual },
                set: { subtitleAutoSelectModeRaw = $0.rawValue }
            )) {
                ForEach(SubtitleAutoSelectMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            } label: {
                Label("Auto-select Subtitles", systemImage: "text.bubble")
            }

            if shows(.burnSubtitles) {
                settingsPicker(selection: Binding(
                    get: { SubtitleBurnMode(rawValue: subtitleBurnModeRaw) ?? .automatic },
                    set: { subtitleBurnModeRaw = $0.rawValue }
                )) {
                    ForEach(SubtitleBurnMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                } label: {
                    Label("Burn Subtitles", systemImage: "square.bottomhalf.filled")
                }
            }
        } header: {
            settingsHeader("Audio & Subtitles", .audioSubtitles)
        } footer: {
            if let audioSubtitlesFooter {
                Text(audioSubtitlesFooter)
            }
        }
    }

    /// Plex explains its subtitle auto-select and burn-in modes; the other backends have none.
    private var audioSubtitlesFooter: String? {
        guard appModel.activeBackend == .plex else { return nil }
        let subtitleMode = SubtitleAutoSelectMode(rawValue: subtitleAutoSelectModeRaw) ?? .manual
        let burnMode = SubtitleBurnMode(rawValue: subtitleBurnModeRaw) ?? .automatic
        return "\(subtitleMode.help) \(burnMode.help)"
    }

    @ViewBuilder
    private var qualityRows: some View {
        ForEach(StreamingQuality.ladder) { option in
            Text(StreamingQuality.label(kbps: option.kbps)).tag(option.kbps)
        }
    }

    @ViewBuilder
    private var skipModeRows: some View {
        ForEach(PlaybackPreferences.SkipMode.allCases) { mode in
            Text(mode.label).tag(mode.rawValue)
        }
    }

    private var skipIntroModeBinding: Binding<String> {
        Binding(get: { skipIntroModeRaw }, set: { skipIntroModeRaw = $0 })
    }

    private var skipCreditsModeBinding: Binding<String> {
        Binding(get: { skipCreditsModeRaw }, set: { skipCreditsModeRaw = $0 })
    }

    private var playbackFooter: String {
        let active = "Current \(appModel.activeStreamingQualityScopeLabel) cap: \(StreamingQuality.label(kbps: appModel.activeStreamingQualityKbps))."
        let spotlightNote = "Spotlight & Siri suggestions can expose browsed media titles to system surfaces; turn them off to stop new indexing and clear Labstream's Spotlight index."
        switch appModel.activeBackend {
        case .plex:
            return "\(active) Home/Local applies when the selected Plex connection is advertised as local; Internet/Remote applies otherwise. These are maximum/default caps, not a Direct Play guarantee. Adaptive Bitrate may reopen the stream at a lower or higher capped quality after sustained stalls or healthy playback. \(spotlightNote)"
        case .jellyfin, .emby:
            let backendName = appModel.activeBackend.displayName
            let skipNote = SettingsOptionPolicy.skipNote(
                backend: appModel.activeBackend, includesDownloads: Self.includesDownloads).map { " \($0)" } ?? ""
            return "\(active) Home/Local applies when your \(backendName) server is on the same Wi-Fi or Ethernet network as this device; Internet/Remote applies otherwise, including over a VPN. Adaptive Bitrate may reopen transcoded streams at a lower or higher capped quality after sustained stalls or healthy playback. \(spotlightNote)\(skipNote)"
        }
    }

    // MARK: Backend

    private var backendSection: some View {
        SwiftUI.Section {
            LabstreamSegmentedPicker(
                title: "Media Backend",
                selection: Binding(
                    get: { appModel.activeBackend },
                    set: { backend in
                        switchToBackend(backend)
                    }),
                options: MediaBackendKind.allCases,
                label: \.displayName)
                .disabled(switchingBackend != nil)

            if let switchingBackend {
                HStack {
                    ProgressView()
                    Text("Switching to \(switchingBackend.displayName)…")
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            settingsHeader("Backend", .backend)
        } footer: {
            Text("Switching keeps each backend’s credentials separate. If the selected backend has a saved session, Labstream reconnects automatically; otherwise it opens that backend’s sign-in flow.")
        }
    }

    private func switchToBackend(_ backend: MediaBackendKind) {
        guard backend != appModel.activeBackend else { return }
        switchingBackend = backend
        Task {
            await authManager.switchBackend(backend)
            let requiresSignIn = appModel.activeBackend == backend && !appModel.isBrowseReady
            switchingBackend = nil
            if requiresSignIn {
                handoffRequiredSignInToMainWindow()
            }
        }
    }

    // MARK: Server

    /// Result of the last manual reachability check. No background polling — the probe runs
    /// only on tap (and re-arms after re-discovery, which replaces the connection anyway).
    private enum ConnectionStatus: Equatable {
        case unknown
        case checking
        case reachable(Date)
        case unreachable(Date)
    }

    private var serverSection: some View {
        SwiftUI.Section {
            switch appModel.activeBackend {
            case .plex:
                if appModel.plexServers.isEmpty {
                    Text("No Plex servers discovered.")
                        .foregroundStyle(.secondary)
                } else {
                    settingsPicker(selection: Binding(
                        get: { appModel.selectedServer?.clientIdentifier ?? "" },
                        set: { serverID in
                            guard !serverID.isEmpty,
                                  serverID != appModel.selectedServer?.clientIdentifier else { return }
                            selectingPlexServerID = serverID
                            let operationID = UUID()
                            plexServerOperationID = operationID
                            Task {
                                do {
                                    try await authManager.selectPlexServer(id: serverID)
                                    guard plexServerOperationID == operationID else { return }
                                    plexServerStatuses[serverID] = .reachable(.now)
                                } catch {
                                    guard plexServerOperationID == operationID else { return }
                                    plexServerStatuses[serverID] = .unreachable(.now)
                                }
                                connectionStatus = .unknown
                                selectingPlexServerID = nil
                                plexServerOperationID = nil
                            }
                        })) {
                            ForEach(appModel.plexServers) { server in
                                Text(serverPickerLabel(server))
                                    .tag(server.clientIdentifier)
                            }
                        } label: {
                            Label("Plex Server", systemImage: "server.rack")
                        }
                        .disabled(selectingPlexServerID != nil || rediscovering || checkingPlexServers)
                    if let selectingPlexServerID,
                       let server = appModel.plexServers.first(where: { $0.clientIdentifier == selectingPlexServerID }) {
                        HStack {
                            ProgressView()
                            Text("Selecting \(server.name)…")
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if let server = appModel.selectedServer {
                    LabeledContent("Name", value: server.name)
                    if let version = server.productVersion, !version.isEmpty {
                        LabeledContent("Version", value: version)
                    }
                }
                if let url = appModel.serverBaseURL {
                    LabeledContent("Connection", value: url.absoluteString)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .onChange(of: url) { connectionStatus = .unknown }
                    connectionStatusRow
                }
                Button {
                    Task { await checkPlexServerReachability() }
                } label: {
                    if checkingPlexServers {
                        Label {
                            Text("Checking server reachability…")
                        } icon: {
                            ProgressView()
                        }
                    } else {
                        Label("Check server reachability", systemImage: "dot.radiowaves.left.and.right")
                    }
                }
                .disabled(checkingPlexServers || rediscovering || selectingPlexServerID != nil || appModel.plexServers.isEmpty)

                Button {
                    let operationID = UUID()
                    plexServerOperationID = operationID
                    Task {
                        rediscovering = true
                        try? await authManager.refreshServers()
                        guard plexServerOperationID == operationID else { return }
                        rediscovering = false
                        connectionStatus = .unknown
                        plexServerStatuses.removeAll()
                        plexServerOperationID = nil
                    }
                } label: {
                    if rediscovering {
                        Label {
                            Text("Re-discovering servers…")
                        } icon: {
                            ProgressView()
                        }
                    } else {
                        Label("Re-discover servers", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(rediscovering || selectingPlexServerID != nil || checkingPlexServers)
            case .jellyfin, .emby:
                let backend = appModel.activeBackend
                if let url = appModel.mediaBrowserServerBaseURL(for: backend) {
                    LabeledContent("Connection", value: url.absoluteString)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let userID = appModel.mediaBrowserUserID(for: backend) {
                    LabeledContent("User ID", value: userID)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Button(role: .destructive) {
                    confirmingDifferentServerSignIn = backend
                } label: {
                    Label("Sign in to a different \(backend.displayName) server", systemImage: "arrow.triangle.2.circlepath")
                }
            }
        } header: {
            settingsHeader("Server", .server)
        }
    }

    /// Status dot + last-checked time. The explicit "Check server reachability" row below is
    /// the action; keeping this display-only avoids visionOS rendering the row as a giant button.
    private var connectionStatusRow: some View {
        HStack(spacing: 12) {
            Text("Status")
            Spacer()
            switch connectionStatus {
            case .unknown:
                Text("Not checked")
                    .foregroundStyle(.secondary)
            case .checking:
                ProgressView()
            case .reachable(let date):
                statusValue(checkedAt(date), color: .green)
            case .unreachable(let date):
                statusValue(checkedAt(date), color: .red)
            }
        }
    }

    private func statusValue(_ text: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(color)
                .frame(width: 12, height: 12)
            Text(text)
                .foregroundStyle(color)
        }
    }

    private func checkedAt(_ date: Date) -> String {
        "Checked \(date.formatted(date: .omitted, time: .shortened))"
    }

    private func serverPickerLabel(_ server: PlexDevice) -> String {
        var label = server.name
        switch plexServerStatuses[server.clientIdentifier] {
        case .reachable:
            label += " · Reachable"
        case .unreachable:
            label += " · Unreachable"
        case .checking:
            label += " · Checking"
        case .unknown, nil:
            break
        }
        return label
    }

    private func checkPlexServerReachability() async {
        let operationID = UUID()
        plexServerOperationID = operationID
        checkingPlexServers = true
        let serverIDs = appModel.plexServers.map(\.clientIdentifier)
        for serverID in serverIDs {
            plexServerStatuses[serverID] = .checking
        }
        // Probe servers concurrently and publish each row as its own probe finishes, so one
        // unreachable server does not hold any other row in "Checking" for its full probe
        // timeout. A newer check (different operation ID) suppresses stale publications.
        let authManager = authManager
        let probes = serverIDs.map { serverID in
            Task { @MainActor in
                let ok = await authManager.probePlexServer(id: serverID)
                guard plexServerOperationID == operationID else { return }
                plexServerStatuses[serverID] = ok ? .reachable(.now) : .unreachable(.now)
            }
        }
        await withTaskCancellationHandler {
            for probe in probes { await probe.value }
        } onCancel: {
            probes.forEach { $0.cancel() }
        }
        guard plexServerOperationID == operationID else {
            probes.forEach { $0.cancel() }
            return
        }
        if let selectedID = appModel.selectedServer?.clientIdentifier,
           case let status? = plexServerStatuses[selectedID] {
            connectionStatus = status
        }
        checkingPlexServers = false
        plexServerOperationID = nil
    }

    // MARK: Libraries (#104)

    private var librariesSection: some View {
        SwiftUI.Section {
            NavigationLink(value: SettingsRoute.libraryVisibility) {
                Label("Choose Libraries", systemImage: "rectangle.stack.badge.person.crop")
            }
        } header: {
            settingsHeader("Libraries", .libraries)
        } footer: {
            Text("Pick which libraries appear on the Libraries screen for this server. Choices are saved per backend; new server libraries appear automatically.")
        }
    }

    // MARK: Storage

    #if !os(tvOS)
    private static var hasCellular: Bool {
        #if os(iOS)
        true
        #else
        false
        #endif
    }

    private var storageSection: some View {
        SwiftUI.Section {
            Picker(selection: $defaultDownloadQuality) {
                Text("Original when available").tag("Original")
                ForEach(downloadQualityPresets, id: \.self) { preset in
                    Text(preset).tag(preset)
                }
            } label: {
                Label("Default Quality", systemImage: "arrow.down.circle")
            }

            Picker(selection: $downloadStorageLimitBytes) {
                ForEach(DownloadStorageLimit.options) { option in
                    Text(option.label).tag(option.bytes)
                }
            } label: {
                Label("Storage Limit", systemImage: "internaldrive")
            }

            Toggle(isOn: $allowCellularDownloads) {
                Label(SettingsOptionPolicy.costlyNetworkTitle(hasCellular: Self.hasCellular), systemImage: "antenna.radiowaves.left.and.right")
            }

            Picker(selection: $simultaneousDownloads) {
                ForEach(DownloadAdmissionLimits.supportedTotals, id: \.self) { total in
                    Text("\(total)").tag(total)
                }
            } label: {
                Label("Simultaneous downloads", systemImage: "arrow.down.circle")
            }

            Picker(selection: $prioritizeQuickDownloads) {
                Text("Respect server queue order").tag(false)
                Text("Prioritize quick downloads").tag(true)
            } label: {
                Label("Queue Order", systemImage: "arrow.up.to.line")
            }

            LabeledContent {
                Text("\(downloadManager.records.count)")
            } label: {
                Label("Items", systemImage: "tray.full")
            }
            LabeledContent {
                Text(formattedStorage)
            } label: {
                Label("Storage used", systemImage: "externaldrive")
            }

            if downloadManager.records.contains(where: { $0.isComplete }) {
                Button(role: .destructive) {
                    confirmingRemoveCompletedDownloads = true
                } label: {
                    Label("Remove completed downloads", systemImage: "trash")
                }
            }

            if !downloadManager.records.isEmpty {
                Button(role: .destructive) {
                    confirmingRemoveAllDownloads = true
                } label: {
                    Label("Remove all downloads", systemImage: "trash.slash")
                }
            }
        } header: {
            settingsHeader("Downloads", .downloads)
        } footer: {
            Text("Download quality is the default for new downloads; Original still appears only when feasible. \(SettingsOptionPolicy.costlyNetworkNote(hasCellular: Self.hasCellular)) The network setting applies to new transfers only. Simultaneous downloads limits active downloads; lowering it lets running transfers finish, and raising it starts waiting downloads when slots are available. The storage limit is checked before enqueue/start and won’t delete existing downloads automatically. Prioritizing quick downloads only affects Plex server-side optimize jobs: when permitted, Labstream moves the new conversion behind the currently active one. Jellyfin and Emby keep their normal order.")
        }
        .confirmationDialog("Remove completed downloads?", isPresented: $confirmingRemoveCompletedDownloads, titleVisibility: .visible) {
            Button("Remove Completed", role: .destructive) {
                downloadManager.deleteCompletedDownloads()
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Remove all downloads?", isPresented: $confirmingRemoveAllDownloads, titleVisibility: .visible) {
            Button("Remove All", role: .destructive) {
                downloadManager.deleteAllDownloads()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This cancels active transfers and removes downloaded files from this device.")
        }
    }

    private var downloadQualityPresets: [String] {
        [
            "Original video quality",
            "4K 40 Mbps",
            "1080p 20 Mbps", "1080p 12 Mbps", "1080p 10 Mbps",
            "1080p 8 Mbps", "720p 4 Mbps", "720p 3 Mbps",
            "720p 2 Mbps", "480p 1.5 Mbps"
        ]
    }

    private var formattedStorage: String {
        let total = downloadManager.records.reduce(0) { $0 + $1.bytes }
        return ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file)
    }
    #endif

    // MARK: Maintenance

    private var maintenanceSection: some View {
        SwiftUI.Section {
            Button {
                Task { @MainActor in
                    guard let artworkPipeline else { return }
                    clearingImageCache = true
                    await artworkPipeline.clear()
                    clearingImageCache = false
                    clearedImageCache = true
                    scheduleTransientFeedbackReset(
                        resetID: $clearedImageCacheResetID,
                        flag: $clearedImageCache)
                }
            } label: {
                if clearedImageCache {
                    Label("Cache cleared", systemImage: "checkmark")
                } else if clearingImageCache {
                    Label("Clearing cache…", systemImage: "photo.on.rectangle.angled")
                } else {
                    Label("Clear image cache", systemImage: "photo.on.rectangle.angled")
                }
            }
            .disabled(clearedImageCache || clearingImageCache || artworkPipeline == nil)

            #if !os(tvOS)
            Button {
                SpotlightIndexer.deleteAll { ok in
                    Task { @MainActor in
                        clearedSpotlightIndex = ok
                        if ok {
                            scheduleTransientFeedbackReset(
                                resetID: $clearedSpotlightIndexResetID,
                                flag: $clearedSpotlightIndex)
                        }
                        AppDiagnostics.record(.settingsUI, "spotlight_index.clear_requested", fields: [
                            "accepted": .bool(ok),
                        ])
                    }
                }
            } label: {
                if clearedSpotlightIndex {
                    Label("Spotlight index cleared", systemImage: "checkmark")
                } else {
                    Label("Clear Spotlight search results", systemImage: "magnifyingglass.circle")
                }
            }
            .disabled(clearedSpotlightIndex)
            #endif
        } header: {
            settingsHeader("Maintenance", .maintenance)
        } footer: {
            #if os(tvOS)
            Text("Artwork re-downloads the next time it appears.")
            #else
            Text("Artwork re-downloads on next view. Clearing Spotlight removes Labstream media from system search; browsing Home or library pages again repopulates results.")
            #endif
        }
    }


    private func scheduleTransientFeedbackReset(resetID: Binding<UUID?>, flag: Binding<Bool>) {
        let token = UUID()
        resetID.wrappedValue = token
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard resetID.wrappedValue == token else { return }
            flag.wrappedValue = false
            resetID.wrappedValue = nil
        }
    }

    // MARK: About

    private var diagnosticsSection: some View {
        SwiftUI.Section {
            Toggle(isOn: Binding(
                get: { diagnosticLoggingEnabled },
                set: { enabled in
                    // setEnabled is the single writer of the persisted flag; the @AppStorage
                    // binding observes the same UserDefaults key, so assigning it here would be
                    // a redundant double-write.
                    AppDiagnostics.setEnabled(enabled)
                })) {
                    Label("Enable diagnostic logging", systemImage: "ladybug")
                }

            #if !os(tvOS)
            Button {
                AppDiagnostics.record(.settingsUI, "diagnostics.report_copied", fields: [
                    "events_in_buffer": .int(AppDiagnostics.events().count),
                    "logging_enabled": .bool(diagnosticLoggingEnabled),
                ])
                PlatformPasteboard.copy(diagnosticReportText)
                copiedDiagnostics = true
                scheduleTransientFeedbackReset(
                    resetID: $copiedDiagnosticsResetID,
                    flag: $copiedDiagnostics)
            } label: {
                if copiedDiagnostics {
                    Label("Copied diagnostic report", systemImage: "checkmark")
                } else {
                    Label("Copy diagnostic report", systemImage: "doc.on.doc")
                }
            }
            #endif

            #if !os(tvOS)
            Button {
                AppDiagnostics.record(.settingsUI, "diagnostics.report_export_requested", fields: [
                    "events_in_buffer": .int(AppDiagnostics.events().count),
                    "logging_enabled": .bool(diagnosticLoggingEnabled),
                ])
                diagnosticExportDocument = DiagnosticReportArtifact.Document(text: diagnosticReportText)
                exportingDiagnostics = true
            } label: {
                Label("Export diagnostic report file", systemImage: "square.and.arrow.up")
            }
            #endif

            #if os(tvOS)
            Button {
                presentingLogShare = true
            } label: {
                Label("Send log to iPhone", systemImage: "qrcode")
            }
            #endif

            reportProblemButton
        } header: {
            settingsHeader("Diagnostics", .diagnostics)
        } footer: {
            #if os(tvOS)
            Text("Logging is off by default. When enabled, Labstream keeps a bounded, redacted local log. Send log to iPhone shows a QR code for downloading it to a phone on the same network. Report a problem shows a QR code that opens the report form on your phone, filled in.")
            #else
            Text("Logging is off by default. When enabled, Labstream keeps a bounded local ring buffer for bug reports. Reports are copied or exported only when you tap a button, and sensitive values are omitted. Report a problem opens a redacted report you can preview, share, or send as a GitHub issue.")
            #endif
        }
    }

    /// Shown in Diagnostics and again in About, where people look for help first.
    private var reportProblemButton: some View {
        Button {
            presentingFeedback = true
        } label: {
            Label("Report a problem", systemImage: "exclamationmark.bubble")
        }
    }

    private var aboutSection: some View {
        SwiftUI.Section {
            LabeledContent("Version", value: Self.appVersion)
            LabeledContent("Build", value: Self.appBuild)
            if let slug = Self.buildSlug {
                LabeledContent("Build ID", value: slug)
                    #if !os(tvOS)
                    .textSelection(.enabled)
                    #endif
            }
            if let builtAt = Self.buildDateUTC {
                LabeledContent("Built", value: builtAt)
            }
            LabeledContent("OS", value: ProcessInfo.processInfo.operatingSystemVersionString)
            // Product/device name exactly as sent to Plex. NEVER the client identifier —
            // it's treated as a secret in this repo.
            LabeledContent("Client", value: "\(appModel.identity.product) on \(appModel.identity.deviceName)")
            reportProblemButton
            SupportLinkRows()
        } header: {
            settingsHeader("About", .about)
        } footer: {
            // Trademark/branding sign-off (#92): nominative-use disclaimer covering all three
            // backends. Emby staff explicitly approved this "independent third-party / not
            // affiliated" wording for REST-API clients; Plex/Jellyfin permit descriptive use only.
            // Keep this in sync with the App Store description's disclaimer.
            Text("Labstream is an unofficial, independent third-party app. It is not affiliated "
                 + "with, endorsed by, sponsored by, or officially supported by Plex, Inc., the "
                 + "Jellyfin project, or Emby Media. “Plex”, “Jellyfin”, and “Emby” are trademarks "
                 + "of their respective owners and are used here only to indicate compatibility.")
        }
    }

    private static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    private static var appBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
    }

    private static var buildSlug: String? {
        Bundle.main.object(forInfoDictionaryKey: "LabstreamBuildSlug") as? String
    }

    private static var buildDateUTC: String? {
        Bundle.main.object(forInfoDictionaryKey: "LabstreamBuildDateUTC") as? String
    }

    /// The redacted report for Copy and Export (see `FeedbackReport`). The report screen builds
    /// its own, with the server version it fetches when it opens.
    private var diagnosticReportText: String {
        #if os(tvOS)
        AppDiagnostics.report(context: FeedbackReport.context(appModel: appModel, downloads: nil,
                                                              serverVersion: nil))
        #else
        AppDiagnostics.report(context: FeedbackReport.context(
            appModel: appModel, downloads: FeedbackReport.downloadSummary(downloadManager),
            serverVersion: nil))
        #endif
    }

    // MARK: Account

    private var signOutConfirmationMessage: String {
        SignOutConfirmationCopy.singleBackendMessage(for: appModel.activeBackend)
    }

    private var differentServerConfirmationBinding: Binding<Bool> {
        Binding(
            get: { confirmingDifferentServerSignIn != nil },
            set: { presented in
                if !presented { confirmingDifferentServerSignIn = nil }
            }
        )
    }

    private var differentServerConfirmationBackend: MediaBackendKind {
        confirmingDifferentServerSignIn ?? appModel.activeBackend
    }

    private var differentServerConfirmationTitle: String {
        "Sign in to a different \(differentServerConfirmationBackend.displayName) server?"
    }

    private var differentServerConfirmationMessage: String {
        switch differentServerConfirmationBackend {
        case .plex:
            return signOutConfirmationMessage
        case .jellyfin:
            return "This signs out of the current Jellyfin server. Signing back in requires reconnecting to a Jellyfin server."
        case .emby:
            return "This signs out of the current Emby server. Signing back in requires reconnecting to an Emby server."
        }
    }

    private var accountSection: some View {
        SwiftUI.Section {
            switch appModel.activeBackend {
            case .plex:
                LabeledContent {
                    Text(appModel.plexAccountProfile?.displayName ?? "Unavailable")
                        .lineLimit(1)
                        .truncationMode(.middle)
                } label: {
                    Label("Signed In As", systemImage: "person.crop.circle")
                }
                if let username = appModel.plexAccountProfile?.username, !username.isEmpty,
                   username != appModel.plexAccountProfile?.displayName {
                    LabeledContent("Username", value: username)
                }
                Button {
                    Task { await authManager.refreshPlexAccountProfile() }
                } label: {
                    Label("Refresh account identity", systemImage: "person.crop.circle.badge.checkmark")
                }
            case .jellyfin, .emby:
                EmptyView()
            }

            // Reset lives down here next to Sign Out: both are rarely-used, destructive-ish
            // account actions, so they're grouped away from the everyday playback toggles.
            Button(role: .destructive) {
                confirmingReset = true
            } label: {
                if resetPlaybackPrefs {
                    Label("Preferences reset", systemImage: "checkmark")
                } else {
                    Label("Reset playback preferences", systemImage: "arrow.counterclockwise")
                }
            }
            .disabled(resetPlaybackPrefs)
            // Reset silently throws away remembered choices, so confirm first.
            .confirmationDialog(
                "Reset playback preferences?",
                isPresented: $confirmingReset,
                titleVisibility: .visible
            ) {
                Button("Reset", role: .destructive) {
                    // Clears speed + subtitle/audio-language keys (single source of truth in
                    // PlaybackController). Deliberately leaves quality/up-next/download defaults
                    // alone because their Settings controls own them.
                    let defaults = UserDefaults.standard
                    for key in PlaybackController.persistedPreferenceKeys {
                        defaults.removeObject(forKey: key)
                    }
                    resetPlaybackPrefs = true
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Clears the remembered playback speed, video fit/fill mode, and subtitle/audio language. Quality, Up Next, skip, and download defaults are unaffected.")
            }

            Button(role: .destructive) {
                confirmingSignOut = true
            } label: {
                Label("Sign Out of \(appModel.activeBackend.displayName)", systemImage: "rectangle.portrait.and.arrow.right")
            }
            // Sign-out is genuinely disruptive, so the destructive action gets
            // a backend-specific confirmation (#26/#37).
            .confirmationDialog(
                "Sign out of \(appModel.activeBackend.displayName)?",
                isPresented: $confirmingSignOut,
                titleVisibility: .visible
            ) {
                Button("Sign Out", role: .destructive) {
                    signOutAndHandoffIfNeeded()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(signOutConfirmationMessage)
            }

            if MediaBackendSignOutAllPresentation.shouldOfferAction(
                for: authManager.savedAuthenticatedBackends
            ) {
                Button(role: .destructive) {
                    confirmingSignOutAll = true
                } label: {
                    Label("Sign Out of All Backends",
                          systemImage: "rectangle.portrait.and.arrow.right.fill")
                }
                .confirmationDialog(
                    "Sign out of all backends?",
                    isPresented: $confirmingSignOutAll,
                    titleVisibility: .visible
                ) {
                    Button("Sign Out of All", role: .destructive) {
                        handleSignOutAllConfirmation(.confirm)
                    }
                    Button("Cancel", role: .cancel) {
                        handleSignOutAllConfirmation(.cancel)
                    }
                } message: {
                    Text(signOutAllConfirmationMessage)
                }
            }
        } header: {
            settingsHeader("Account", .account)
        }
    }

    private func signOutAndHandoffIfNeeded() {
        authManager.signOut()
        handoffRequiredSignInToMainWindow()
    }

    private var signOutAllConfirmationMessage: String {
        SignOutConfirmationCopy.allBackendsMessage(for: authManager.savedAuthenticatedBackends)
    }

    private func handleSignOutAllConfirmation(
        _ decision: MediaBackendSignOutAllPresentation.ConfirmationDecision
    ) {
        guard MediaBackendSignOutAllPresentation.effect(for: decision) == .signOutAll else {
            return
        }
        authManager.signOutAll()
        handoffRequiredSignInToMainWindow()
    }

    private func handoffRequiredSignInToMainWindow() {
        #if os(macOS)
        dismiss()
        Task { @MainActor in
            // Let SwiftUI apply the dismissal before asking AppKit to foreground the
            // main window. This avoids the Settings window staying key while the
            // sign-in screen is already visible behind it.
            await Task.yield()
            MacSettingsSignInHandoff.focusMainWindow()
        }
        #endif
    }
}

#if os(macOS)
private enum MacSettingsSignInHandoff {
    @MainActor
    static func focusMainWindow() {
        MacMainWindowController.shared.activateMainWindow()
    }
}
#endif

/// Shared sign-out confirmation copy used by `SettingsView` and `MacRootShell`.
enum SignOutConfirmationCopy {
    static func singleBackendMessage(for backend: MediaBackendKind) -> String {
        switch backend {
        case .plex:
            "Signing back in requires authorizing this device with plex.tv again."
        case .jellyfin:
            "Signing back in requires connecting to your Jellyfin server again."
        case .emby:
            "Signing back in requires connecting to your Emby server again."
        }
    }

    static func allBackendsMessage(for savedBackends: [MediaBackendKind]) -> String {
        let affected = MediaBackendSignOutAllPresentation.affectedBackendsDescription(savedBackends)
        return "This signs out of \(affected). Downloaded media will remain on this device and can be used again after signing back in."
    }
}

/// Value-based Settings navigation, so the iPhone/iPad shell can carry the Settings path between
/// the compact sheet and the regular-width tab across a size-class change.
enum SettingsRoute: Hashable {
    case libraryVisibility
}

extension SettingsRoute {
    /// The two-column Settings category whose detail pane pushes this screen.
    var category: SettingsCategory {
        switch self {
        case .libraryVisibility: .libraries
        }
    }
}

#if os(iOS)
/// iPhone/iPad Settings form layout (iPhone Duo design spec, "Settings"):
/// - row symbols and action rows use the label color; amber means "selected" only, and switches
///   keep their amber on state through `LabstreamSwitchToggleStyle`;
/// - the compact form taking over from the two-column layout scrolls once to that category.
private struct MobileSettingsFormLayout: ViewModifier {
    let restoreCategory: SettingsCategory?

    @State private var restoredCategory: SettingsCategory?
    @Environment(\.settingsFormAnchorTracker) private var tracker

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content
                .tint(.primary)
                // Also set here: sheets do not reliably inherit the app-wide switch style.
                .toggleStyle(LabstreamSwitchToggleStyle())
                .onGeometryChange(for: Double.self) { Double($0.size.height) } action: { height in
                    tracker?.viewportHeight = height
                }
                // Commit the section being read when a scroll settles; a resize never scrolls,
                // so a fold/unfold hands over this value instead of mid-resize geometry.
                .onScrollPhaseChange { old, new in
                    guard new == .idle, old != .idle else { return }
                    tracker?.commit()
                }
                // Keyed on the value: the sheet's first pass can still carry the previous state.
                .task(id: restoreCategory) {
                    guard let restoreCategory, restoreCategory != restoredCategory else { return }
                    restoredCategory = restoreCategory
                    // The form's rows load after the first pass; scroll once they exist.
                    try? await Task.sleep(for: .milliseconds(300))
                    // Not `.top`: that parks the header under the large navigation title.
                    proxy.scrollTo(SettingsCategoryPolicy.anchorSection(for: restoreCategory),
                                   anchor: UnitPoint(x: 0.5, y: 0.2))
                    // A jump leaves stale header positions behind; the restored category stands.
                    tracker?.reset()
                    tracker?.committed = restoreCategory
                }
        }
    }
}

/// Where the compact form is: each rendered section header's last known top edge in the scroll
/// view, and the category it last settled on, so a compact→regular change selects the category
/// the user was reading.
@MainActor
final class SettingsFormAnchorTracker {
    /// Headers in the upper half of the form are "passed": the section above them is the one
    /// being read once its header has scrolled into the upper half.
    static let topLineFraction: Double = 0.5

    var headerTops: [SettingsFormSection: Double] = [:]
    var viewportHeight: Double = 0
    /// The category the form last settled on (a finished scroll or a restore); `nil` at the top
    /// of a fresh visit.
    var committed: SettingsCategory?

    func commit() {
        committed = SettingsCategoryPolicy.category(headerTops: headerTops,
                                                    topLine: viewportHeight * Self.topLineFraction)
    }

    func reset() {
        headerTops = [:]
        committed = nil
    }
}

extension EnvironmentValues {
    /// Installed by the shell on the compact Settings sheet only.
    @Entry var settingsFormAnchorTracker: SettingsFormAnchorTracker? = nil
}

private struct SettingsFormAnchor: ViewModifier {
    let section: SettingsFormSection

    @Environment(\.settingsFormAnchorTracker) private var tracker

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: Double.self) { Double($0.frame(in: .scrollView).minY) } action: { top in
                tracker?.headerTops[section] = top
            }
    }
}

/// The one switch style: the on state is the amber accent (= selected/chosen), never the system
/// green, which is reserved for the Direct-play status.
struct LabstreamSwitchToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        // The asset, not `Color.accentColor`: the latter resolves to the environment tint, and
        // the Settings form tints its rows `.primary`, which turned every switch black.
        Toggle(configuration)
            .toggleStyle(.switch)
            .tint(Color("AccentColor"))
    }
}

extension View {
    /// The iPhone/iPad Settings sheet chrome: the system close button. On the folded iPhone Duo
    /// the sheet keeps its vertical bar (Apple's own single-button sheets, such as Settings'
    /// Apple Account sign-in, keep the status bar and close button in the column).
    func mobileSettingsSheetChrome(onDone: @escaping () -> Void) -> some View {
        toolbar {
            // Not `.confirmationAction`: that slot fills the button with the amber accent, and
            // amber means "selected" only. Apple's close button is neutral glass.
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .close, action: onDone)
            }
        }
    }
}
#endif

/// "Settings" as the top-level title; a two-column detail pane shows its category inline instead.
private struct SettingsNavigationTitle: ViewModifier {
    let category: SettingsCategory?

    func body(content: Content) -> some View {
        #if os(iOS)
        if let category {
            content
                .navigationTitle(category.title)
                .navigationBarTitleDisplayMode(.inline)
        } else {
            content.labstreamTopLevelNavigationTitle("Settings")
        }
        #else
        content.labstreamTopLevelNavigationTitle("Settings")
        #endif
    }
}
