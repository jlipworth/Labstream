import SwiftUI
import PMSKit

/// Search tab: queries the active backend and renders normalized library/type groups
/// into the same Detail flow as browse. Debounced via `.task(id:)`.
///
/// Results stay inside their source library in backend-native library order. Within
/// a library, video types precede Artists, Albums, Songs, and Playlists; song rows
/// play while music containers retain the library id needed for rich navigation.
struct SearchView: View {
    /// Bumped by RootView's ⌘F shortcut to request focus of the search field. A plain
    /// counter (not a Bool) so every press re-triggers the focus `.task`, even when the
    /// Search tab is already frontmost.
    let focusRequest: Int
    /// Shell hook for leaving the dedicated Search tab/surface after the user clears
    /// the query. In the iOS search-role tab this restores the normal browse tab chrome.
    let onClearSearch: (() -> Void)?
    private let externalQuery: Binding<String>?
    private let catalogRepository: LibraryCatalogRepository

    @Environment(AppModel.self) private var appModel
    @Environment(\.dismissSearch) private var dismissSearch

    #if DEBUG
    @State private var internalQuery = DebugUITestLaunchConfiguration.initialSearchQuery ?? ""
    #else
    @State private var internalQuery = ""
    #endif
    @State private var display = SearchDisplayState()
    @State private var loadState: BrowseLoadState = .idle
    @State private var retryAttempt = 0

    // Retry belongs to the view task. A changed query or server must still cancel it.
    private struct SearchAttempt: Equatable {
        let identity: SearchLoadIdentity
        let retry: Int
    }
    /// Drives programmatic focus of the `.searchable` field for ⌘F (RootView).
    @FocusState private var searchFieldFocused: Bool

    init(query: Binding<String>? = nil,
         focusRequest: Int = 0,
         onClearSearch: (() -> Void)? = nil,
         catalogRepository: LibraryCatalogRepository) {
        self.externalQuery = query
        self.focusRequest = focusRequest
        self.onClearSearch = onClearSearch
        self.catalogRepository = catalogRepository
    }

    var body: some View {
        searchSurface
        .labstreamTopLevelNavigationTitle("Search")
        .navigationDestination(for: MediaItem.self) { item in
            // Capture the active backend as the item's origin (#100) so actions resolve
            // against the source backend even after a backend switch.
            DetailView.destination(for: item, originBackend: appModel.activeBackend)
        }
        .navigationDestination(for: SearchMusicDestination.self) { destination in
            musicDestination(for: destination.item, sectionKey: destination.libraryID)
        }
        .navigationDestination(for: RailViewAllDestination.self) { destination in
            RailViewAllView(destination: destination)
        }
        // iPhone/iPad have no toolbar Clear: the field's own clear button and Cancel already do it
        // (a third control read as three clear buttons in regular width).
        #if os(macOS) || os(visionOS)
        .toolbar {
            if externalQuery == nil, showsClearSearchButton {
                #if os(macOS)
                ToolbarItem {
                    clearSearchToolbarButton
                }
                #else
                ToolbarItem(placement: .topBarTrailing) {
                    clearSearchToolbarButton
                }
                #endif
            }
        }
        #endif
        .task(id: SearchAttempt(identity: searchTaskID, retry: retryAttempt)) {
            await runSearch()
        }
        // ⌘F focus: runs on mount (arriving from a tab switch) and on every re-press.
        .task(id: focusRequest) {
            guard externalQuery == nil, focusRequest > 0 else { return }
            // Let the search bar install before requesting focus, especially right after
            // a tab switch mounts this view.
            try? await Task.sleep(for: .milliseconds(50))
            searchFieldFocused = true
        }
    }

    /// Every platform uses the system search field. On Apple TV that is the inline keyboard row
    /// with live results below it, so dictation needs no Done step. tvOS has no
    /// `searchFocused`; focus reaches the keyboard through the focus engine.
    @ViewBuilder
    private var searchSurface: some View {
        Group {
            if externalQuery == nil {
                searchResultsContent
                    .searchable(text: queryBinding, placement: Self.searchFieldPlacement,
                                prompt: "Movies, shows, music…")
                    #if !os(tvOS)
                    .searchFocused($searchFieldFocused)
                    #endif
            } else {
                searchResultsContent
            }
        }
    }

    private var searchResultsContent: some View {
        ScrollView {
            switch visibleLoadState {
            case .idle:
                ContentUnavailableView("Search your libraries",
                                       systemImage: "magnifyingglass",
                                       description: Text("Find movies, shows, music, and more."))
                .frame(maxWidth: .infinity, minHeight: 300)
            case .loading:
                ProgressView("Searching…")
                    .controlSize(.large)
                    .frame(maxWidth: .infinity, minHeight: 360)
            case .failed(let message):
                ContentUnavailableView {
                    Label("Search failed", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Retry") {
                        loadState = .loading
                        retryAttempt += 1
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 300)
            case .loaded:
                if display.groups.isEmpty {
                    ContentUnavailableView.search(text: display.identity?.query ?? "")
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else {
                    LazyVStack(alignment: .leading, spacing: Self.groupSpacing) {
                        ForEach(display.groups) { group in
                            SearchLibrarySection(group: group,
                                                 query: display.identity?.query ?? "",
                                                 backend: appModel.activeBackend,
                                                 sessionIdentity: appModel.activeBrowseSessionKey,
                                                 isMeasurementMilestone: group.id == display.groups.first?.id) {
                                // Keep the query and make room for the list or mini-player.
                                #if os(iOS)
                                searchFieldFocused = false
                                #endif
                            }
                        }
                    }
                    .padding(.top, Self.resultsTopPadding)
                    .padding(.bottom, DS.Space.xl)
                }
            }
        }
        #if os(iOS)
        .scrollDismissesKeyboard(.immediately)
        #endif
    }

    /// Apple TV: the inline keyboard row already separates results from the tab bar, so the
    /// results start close beneath it and library groups sit closer together.
    private static var resultsTopPadding: CGFloat {
        #if os(tvOS)
        DS.Space.sm
        #else
        DS.Space.xl
        #endif
    }

    private static var groupSpacing: CGFloat {
        #if os(tvOS)
        DS.Space.xxl
        #else
        DS.Space.xxxl
        #endif
    }

    // Retain a previous query during debounce only within the same authenticated
    // session. Never expose an old backend's navigation targets while a task restarts.
    private var visibleLoadState: BrowseLoadState {
        guard !searchTaskID.query.isEmpty else { return .idle }
        if case .loaded = loadState,
           !display.isVisible(in: searchTaskID) { return .loading }
        return loadState
    }

    private var queryBinding: Binding<String> { externalQuery ?? $internalQuery }
    private var queryText: String { queryBinding.wrappedValue }

    private var searchTaskID: SearchLoadIdentity {
        SearchLoadIdentity(appModel: appModel, query: queryText)
    }

    /// iPhone/iPad keep the field under the large title in every width. The automatic placement
    /// moved it into the regular-width navigation bar, which then showed an inline "Search" title
    /// beside the large one.
    private static var searchFieldPlacement: SearchFieldPlacement {
        #if os(iOS)
        .navigationBarDrawer(displayMode: .always)
        #else
        .automatic
        #endif
    }

    private var showsClearSearchButton: Bool {
        !queryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || loadState != .idle
    }

    private var clearSearchToolbarButton: some View {
        Button("Clear") { clearSearch() }
            .accessibilityLabel("Clear Search")
    }

    private func clearSearch() {
        queryBinding.wrappedValue = ""
        display.clear()
        loadState = .idle
        searchFieldFocused = false
        dismissSearch()
        onClearSearch?()
    }

    private var currentSearchAuthorityKey: SearchLoadIdentity {
        SearchLoadIdentity(appModel: appModel, query: queryText)
    }

    private func runSearch() async {
        let trimmed = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            display.clear()
            loadState = .idle
            return
        }
        // `.task(id:)` re-fires on pop-back from a result with the query unchanged;
        // re-running then would flash the spinner and dump the scroll position.
        let searchKey = SearchLoadIdentity(appModel: appModel, query: trimmed)
        if searchKey == display.identity, case .loaded = loadState { return }
        // Light debounce so we don't fire a request per keystroke.
        try? await Task.sleep(for: .milliseconds(300))
        guard SearchRequestAuthority.accepts(capturedKey: searchKey,
                                             currentKey: currentSearchAuthorityKey,
                                             isCancelled: Task.isCancelled) else { return }
        #if DEBUG
        if DebugUIFixtureCatalog.isBrowseEnabled {
            #if os(tvOS)
            if retryAttempt == 0, ProcessInfo.processInfo.arguments.contains("--ui-testing-fail-first-search") {
                loadState = .failed("Couldn’t reach the server.")
                return
            }
            #endif
            let fixture = DebugUIFixtureCatalog.searchResults(query: trimmed, backend: appModel.activeBackend)
            display.publish(fixture, for: searchKey, current: currentSearchAuthorityKey,
                            isCancelled: Task.isCancelled)
            loadState = .loaded
            return
        }
        #endif
        let span = PerformanceInstrumentation.begin(.searchLoad,
                                                     backend: appModel.activeBackend.performanceLabel)

        if appModel.activeBackend.isMediaBrowser {
            loadState = .loading
            do {
                let client = try MediaBrowserCatalogClient(appModel: appModel)
                let request = try catalogRepository.request(appModel: appModel)
                let snapshot = try await catalogRepository.catalog(for: request)
                guard client.matches(snapshot), client.isCurrent(in: appModel) else {
                    throw LibraryCatalogRepositoryError.authorityExpired
                }
                let views = snapshot.descriptors.compactMap(\.mediaBrowserLink)
                let searchResults = try await client.searchResults(query: trimmed, views: views)
                guard SearchRequestAuthority.accepts(capturedKey: searchKey,
                                                     currentKey: currentSearchAuthorityKey,
                                                     isCancelled: Task.isCancelled) else {
                    span.end(result: Task.isCancelled ? "cancelled" : "superseded")
                    return
                }
                display.publish(searchResults, for: searchKey, current: currentSearchAuthorityKey,
                                isCancelled: Task.isCancelled)
                loadState = .loaded
                #if DEBUG || PERFORMANCE_AUDIT
                span.end(fields: searchPerformanceFields(searchResults))
                #endif
            } catch {
                guard SearchRequestAuthority.accepts(capturedKey: searchKey,
                                                     currentKey: currentSearchAuthorityKey,
                                                     isCancelled: Task.isCancelled) else {
                    span.end(result: Task.isCancelled ? "cancelled" : "superseded")
                    return
                }
                span.end(result: "failure",
                         fields: ["error": PerformanceInstrumentation.errorLabel(error)])
                loadState = .failed(friendlyMessage(error))
            }
            return
        }

        guard let service = try? PlexBrowseService(appModel: appModel) else {
            span.end(result: "failure", fields: ["error": "missing_plex_server"])
            loadState = .failed("No server selected.")
            return
        }
        loadState = .loading
        do {
            // Capture both immutable requests in one MainActor turn. Catalog titles are
            // best-effort, but must come from the same opaque authority as the Plex search.
            let catalogRequest = try? catalogRepository.request(appModel: appModel)
            let combined = try await PlexSearchOrchestration.results(
                search: { try await service.search(query: trimmed) },
                catalog: {
                    guard let catalogRequest else {
                        throw LibraryCatalogRepositoryError.noAuthenticatedSession
                    }
                    return try await catalogRepository.catalog(for: catalogRequest).descriptors
                }
            )
            guard SearchRequestAuthority.accepts(capturedKey: searchKey,
                                                 currentKey: currentSearchAuthorityKey,
                                                 isCancelled: Task.isCancelled) else {
                span.end(result: Task.isCancelled ? "cancelled" : "superseded")
                return
            }
            display.publish(combined, for: searchKey, current: currentSearchAuthorityKey,
                            isCancelled: Task.isCancelled)
            loadState = .loaded
            #if DEBUG || PERFORMANCE_AUDIT
            span.end(fields: searchPerformanceFields(combined))
            #endif
        } catch {
            guard SearchRequestAuthority.accepts(capturedKey: searchKey,
                                                 currentKey: currentSearchAuthorityKey,
                                                 isCancelled: Task.isCancelled) else {
                span.end(result: Task.isCancelled ? "cancelled" : "superseded")
                return
            }
            span.end(result: "failure",
                     fields: ["error": PerformanceInstrumentation.errorLabel(error)])
            loadState = .failed(friendlyMessage(error))
        }
    }

    #if DEBUG || PERFORMANCE_AUDIT
    private func searchPerformanceFields(_ searchResults: SearchResults) -> [String: Any] {
        let counts = BrowsePerformanceMeasurementPolicy.aggregateCounts(
            searchResults.groups.map { group in
                group.hubs.reduce(0) { $0 + $1.metadata.count }
            })
        return [
            "group_count": counts.containerCount,
            "item_count": counts.itemCount,
            "publication_count": 1,
        ]
    }
    #endif
}

struct SearchLoadIdentity: Hashable {
    let browse: AuthenticatedBrowseLoadIdentity
    let query: String

    @MainActor
    init(appModel: AppModel, query: String) {
        browse = AuthenticatedBrowseLoadIdentity(appModel: appModel)
        self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// One atomic publication owns both the rendered projection and its request identity.
/// In particular, View All must use this query throughout the next query's debounce.
struct SearchDisplayState {
    private(set) var identity: SearchLoadIdentity?
    private(set) var groups: [SearchPresentationGroup] = []

    mutating func publish(_ results: SearchResults, for captured: SearchLoadIdentity,
                          current: SearchLoadIdentity, isCancelled: Bool) {
        guard SearchRequestAuthority.accepts(capturedKey: captured, currentKey: current,
                                             isCancelled: isCancelled) else { return }
        groups = results.presentationGroups(query: captured.query)
        identity = captured
    }

    func isVisible(in current: SearchLoadIdentity) -> Bool {
        !current.query.isEmpty && identity?.browse == current.browse
    }

    mutating func clear() {
        identity = nil
        groups = []
    }
}

enum PlexSearchOrchestration {
    typealias Search = @MainActor @Sendable () async throws -> [Hub]
    typealias Catalog = @MainActor @Sendable () async throws -> [LibraryCatalogDescriptor]

    @MainActor
    static func results(search: @escaping Search,
                        catalog: @escaping Catalog) async throws -> SearchResults {
        async let searchHubs = search()
        async let catalogDescriptors: [LibraryCatalogDescriptor]? = {
            try? await catalog()
        }()
        let hubs = try await searchHubs
        let sections = await catalogDescriptors?.compactMap(\.plexSection) ?? []
        return .plexNativeHubs(hubs, sections: sections)
    }
}

enum SearchRequestAuthority {
    static func accepts<Key: Equatable>(capturedKey: Key,
                                        currentKey: Key,
                                        isCancelled: Bool) -> Bool {
        !isCancelled && capturedKey == currentKey
    }
}

/// Navigation identity for a music result includes its source library. A bare
/// `MediaItem` loses this context and makes Plex artist pages fall back to the
/// under-listing `/children` endpoint.
private struct SearchMusicDestination: Hashable {
    let item: MediaItem
    let libraryID: String?
}

/// One source-library section containing one or more type/native result hubs.
private struct SearchLibrarySection: View {
    let group: SearchPresentationGroup
    let query: String
    let backend: MediaBackendKind
    let sessionIdentity: String
    let isMeasurementMilestone: Bool
    let onSongAction: () -> Void

    @Environment(\.labstreamCompactWidth) private var compactWidth

    var body: some View {
        VStack(alignment: .leading, spacing: sectionSpacing) {
            if !usesRailTitle {
                Text(group.title)
                    .font(groupTitleFont)
                    .padding(.horizontal, DS.Scroll.railHorizontalMargin(compact: compactWidth))
                    .macSearchResultMeasurementMilestone(isMeasurementMilestone)
            }

            ForEach(group.sections) { section in
                switch section.kind {
                case .artists, .albums, .playlists:
                    SearchMusicRail(section: section, libraryID: group.libraryID)
                case .songs:
                    SearchSongsSection(tracks: section.items, onSongAction: onSongAction)
                case .standard:
                    SearchHubSection(section: section,
                                     destination: destination(for: section),
                                     showsHeader: showsHeader(for: section))
                }
            }
        }
    }

    private var sectionSpacing: CGFloat {
        #if os(tvOS)
        DS.Space.md
        #else
        DS.Space.xl
        #endif
    }

    private var groupTitleFont: Font {
        #if os(iOS) || os(tvOS)
        // iPhone/iPad type scale: one Title style for section headers (Duo design, Color & type).
        // Apple TV uses the same step: `.title.bold()` at ten-foot scale dwarfed the rails.
        .title3.weight(.semibold)
        #else
        compactWidth ? .title2.bold() : .title.bold()
        #endif
    }

    /// A sole matching rail already names its library and can keep View All on the same line.
    private var usesRailTitle: Bool {
        #if os(macOS)
        false // The separate library title carries the Mac result-ready measurement.
        #else
        guard group.sections.count == 1, let section = group.sections.first else { return false }
        // The song list uses its own visible heading, even for a server-named hub.
        return group.title == (section.kind == .songs ? "Songs" : section.title)
        #endif
    }

    private func showsHeader(for section: SearchPresentationSection) -> Bool {
        #if os(iOS) || os(tvOS)
        return usesRailTitle || section.title != group.title || destination(for: section) != nil
        #else
        return true
        #endif
    }

    /// MediaBrowser (Jellyfin/Emby) search hubs get a "View All" paging destination
    /// scoped to this library; Plex and music hubs don't (music routes through
    /// `SearchMusicRail`, and only mediaBrowser search supports the paged query).
    private func destination(for section: SearchPresentationSection) -> RailViewAllDestination? {
        guard backend.isMediaBrowser,
              let libraryID = group.libraryID,
              let itemTypes = mediaBrowserItemTypes(for: section) else { return nil }
        return RailViewAllDestination(title: section.title, backend: backend,
                                      sessionIdentity: sessionIdentity,
                                      query: .mediaBrowserSearch(text: query,
                                                                 parentID: libraryID,
                                                                 itemTypes: itemTypes))
    }

    private func mediaBrowserItemTypes(for section: SearchPresentationSection) -> String? {
        switch section.items.first?.kind {
        case .movie: return "Movie"
        case .show: return "Series"
        case .season: return "Season"
        case .episode: return "Episode"
        case .other("video"): return "Video"
        default: return nil
        }
    }
}

private extension View {
    /// A static result-ready gate for the external Mac workload. The visible server/library
    /// title stays the accessibility label; its opaque identity is never encoded here.
    @ViewBuilder
    func macSearchResultMeasurementMilestone(_ isFirstGroup: Bool) -> some View {
        #if os(macOS)
        if isFirstGroup {
            accessibilityIdentifier("performance.mac.search-results.first-group")
        } else {
            self
        }
        #else
        self
        #endif
    }
}

/// One titled section of search results (a hub) rendered as a horizontal rail.
private struct SearchHubSection: View {
    let section: SearchPresentationSection
    let destination: RailViewAllDestination?
    var showsHeader = true

    @Environment(\.labstreamCompactWidth) private var compactWidth

    var body: some View {
        MediaRailContainer(title: showsHeader ? section.title : nil,
                           destination: destination) { viewportWidth in
            let posterWidth = DS.Poster.measuredRailWidth(
                viewport: viewportWidth,
                compact: compactWidth,
                margin: DS.Scroll.railHorizontalMargin(compact: compactWidth),
                gutter: compactWidth ? DS.Space.md : DS.Space.xl)
            ForEach(section.items) { item in
                NavigationLink(value: item) {
                    RailMediaCell(item: item, posterWidth: posterWidth)
                }
                .cardLink()
                .videoCardContextMenu(for: item)
            }

            #if os(tvOS)
            if let destination {
                RailViewAllCard(title: section.title,
                                destination: destination,
                                width: viewAllCardSize.width,
                                height: viewAllCardSize.height)
            }
            #endif
        }
    }

    #if os(tvOS)
    /// Match the trailing View All card to this hub's artwork frame: 16:9 for episode
    /// hubs (the 360-pt tvOS episode still width in `HomeRailCellMetrics`), else the
    /// canonical 2:3 rail poster.
    private var viewAllCardSize: CGSize {
        if section.items.first?.kind == .episode {
            return CGSize(width: 360, height: (360 * 9.0 / 16.0).rounded())
        }
        let width = DS.Poster.railWidth(compact: false)
        return CGSize(width: width, height: DS.Poster.height(for: width))
    }
    #endif
}

/// Artist/album/playlist rail that carries the source library into the destination.
private struct SearchMusicRail: View {
    let section: SearchPresentationSection
    let libraryID: String?

    @Environment(\.labstreamCompactWidth) private var compactWidth

    var body: some View {
        MediaRailContainer(title: section.title) { viewportWidth in
            let posterWidth = DS.Poster.measuredRailWidth(
                viewport: viewportWidth,
                compact: compactWidth,
                margin: DS.Scroll.railHorizontalMargin(compact: compactWidth),
                gutter: compactWidth ? DS.Space.md : DS.Space.xl)
            ForEach(section.items) { item in
                NavigationLink(value: SearchMusicDestination(item: item,
                                                             libraryID: libraryID)) {
                    RailMediaCell(item: item, posterWidth: posterWidth)
                }
                .cardLink()
            }
        }
    }
}

// MARK: - Songs facet

/// How many song rows show before the "Show all" expander.
private let songsCollapsedCount = 5

/// Vertical list of track results on a material card. Tapping a row PLAYS it with
/// the rest of the song results queued behind it — tracks never navigate. Search
/// hub rows are skinny (no Media/Part), so a tap re-fetches full metadata for the
/// queue in one comma-keyed request first, just like Recently Played.
private struct SearchSongsSection: View {
    let tracks: [MediaItem]
    let onSongAction: () -> Void

    @Environment(AppModel.self) private var appModel
    @Environment(MusicPlayerController.self) private var player
    @Environment(\.labstreamCompactWidth) private var compactWidth

    @State private var showAll = false
    @State private var isStarting = false
    @State private var playError: String?

    var body: some View {
        let visibleTracks = tracks.prefix(showAll ? tracks.count : songsCollapsedCount)
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            Text("Songs")
                .font(DS.railSectionTitleFont(compact: compactWidth))
                .padding(.horizontal, DS.Scroll.railHorizontalMargin(compact: compactWidth))

            VStack(spacing: 0) {
                ForEach(visibleTracks.enumerated(), id: \.element.id) { index, track in
                    Button {
                        guard !isStarting else { return }
                        isStarting = true
                        onSongAction()
                        Task { await play(from: track) }
                    } label: {
                        MusicTrackRow(track: track,
                                      subtitle: songSubtitle(for: track),
                                      isCurrent: player.current?.ratingKey == track.ratingKey,
                                      leading: .artwork,
                                      trailingIndicator: .playOrWaveform)
                    }
                    .cardLink(cornerRadius: DS.Radius.chip)
                    #if !os(tvOS)
                    // Removing every focus target mid-request strands the remote.
                    .disabled(isStarting)
                    #endif
                    // Queue actions (#17 Phase 4). Search rows are skinny (no
                    // Media/Part), so each action re-fetches full metadata first.
                    .contextMenu {
                        Button {
                            Task { await enqueue(track, .playNext) }
                        } label: {
                            Label("Play Next",
                                  systemImage: "text.line.first.and.arrowtriangle.forward")
                        }
                        Button {
                            Task { await enqueue(track, .addToQueue) }
                        } label: {
                            Label("Add to Queue",
                                  systemImage: "text.line.last.and.arrowtriangle.forward")
                        }
                    }

                    if index < visibleTracks.count - 1 {
                        Divider().padding(.leading, DS.Space.xxl + DS.Space.lg)
                    }
                }

                if tracks.count > songsCollapsedCount {
                    Divider().padding(.leading, DS.Space.xxl + DS.Space.lg)
                    Button {
                        onSongAction()
                        withAnimation { showAll.toggle() }
                    } label: {
                        Label(showAll ? "Show fewer" : "Show all \(tracks.count) songs",
                              systemImage: showAll ? "chevron.up" : "chevron.down")
                            .font(.callout)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, DS.Space.lg)
                            .padding(.vertical, DS.Space.md)
                            .contentShape(Rectangle())
                            .padding(.horizontal, DS.Space.sm)
                    }
                    .cardLink(cornerRadius: DS.Radius.chip)
                }
            }
            .padding(.vertical, DS.Space.sm)
            .background(.regularMaterial,
                        in: RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
            .padding(.horizontal, DS.Scroll.railHorizontalMargin(compact: compactWidth))

            if let playError {
                Label(playError, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.yellow)
                    .padding(.horizontal, DS.Scroll.railHorizontalMargin(compact: compactWidth))
            }
        }
    }

    private enum QueueAction { case playNext, addToQueue }

    /// Context-menu queue action: hydrate the skinny search row into a full
    /// track (Media/Part) with one metadata request, then hand it to the player.
    private func enqueue(_ track: MediaItem, _ action: QueueAction) async {
        onSongAction()
        playError = nil

        // MediaBrowser rows are already playable by id — enqueue directly.
        guard appModel.activeBackend == .plex else {
            switch action {
            case .playNext: player.playNext([track])
            case .addToQueue: player.addToQueue([track])
            }
            return
        }

        // Plex: hydrate the skinny search row into a full track (Media/Part) first.
        let intent = player.beginQueueAddition()
        do {
            let service = try PlexBrowseService(appModel: appModel)
            let metadata = try await service.metadataItems(ratingKeys: track.ratingKey)
            guard player.acceptsQueueAddition(intent) else { return }
            guard let full = metadata.first(where: {
                $0.ratingKey == track.ratingKey && MusicStreamResolver.plexPartKey(for: $0) != nil
            }) else {
                playError = "Couldn’t load that song."
                return
            }
            switch action {
            case .playNext: player.playNext([full])
            case .addToQueue: player.addToQueue([full])
            }
        } catch {
            guard player.acceptsQueueAddition(intent) else { return }
            playError = friendlyMessage(error)
        }
    }

    private func play(from tapped: MediaItem) async {
        playError = nil
        defer { isStarting = false }
        playError = await player.playSong(tapped, in: tracks)
    }

    private func songSubtitle(for track: MediaItem) -> String? {
        let joined = [track.grandparentTitle, track.parentTitle]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        return joined.isEmpty ? nil : joined
    }
}
