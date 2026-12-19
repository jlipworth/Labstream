import SwiftUI
import PMSKit

/// Browser for a backend container (`show`, `season`, or collection/BoxSet).
///
/// - A `show` lists its seasons; selecting one pushes another `DetailView`, which (since a
///   season is itself a container) recurses into this browser to show that season's
///   episodes.
/// - A `season` lists its episodes directly.
///
/// Selecting an episode pushes `DetailView(item: episode)` — a LEAF — whose Play/Download/
/// Mark actions target the episode's own ratingKey (the item that owns a Media/Part),
/// which is the fix for the series-download HTTP 400.
///
/// TV children come from `GET /library/metadata/{ratingKey}/children` via `BrowseAPI.children`.
/// Collection children use backend-specific collection item reads (Plex
/// `/library/collections/{id}/items`; Jellyfin/Emby generic Items + ParentId).
struct ContainerBrowserView: View {
    let container: MediaItem

    @Environment(AppModel.self) private var appModel
    @Environment(\.labstreamCompactWidth) private var compactWidth

    @State private var children: [MediaItem] = []
    @State private var loadState: BrowseLoadState = .idle
    @State private var collectionPaging = LibraryPagingModel()
    #if os(tvOS)
    /// Measured width of the page's scroll viewport; the season and collection grids derive an
    /// explicit column count and poster width from it so posters fill the screen.
    @State private var tvContentWidth: CGFloat = 0
    #endif
    #if !os(tvOS)
    @State private var showingSeasonDownloadPlanner = false
    /// B70: the backend the season planner was opened for, captured at the tap.
    @State private var seasonDownloadPlannerBackend: DownloadBackendKind = .plex
    #endif

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: DS.Poster.gridMin(compact: compactWidth),
                            maximum: DS.Poster.gridMax(compact: compactWidth)),
                  spacing: DS.gridGutter(compact: compactWidth))]
    }

    /// A season lists episodes (drawn as wide episode rows); a show lists seasons (posters).
    private var childrenAreEpisodes: Bool { container.kind == .season }
    private var isCollection: Bool { container.isCollection }

    var body: some View {
        if isCollection {
            collectionBody
        } else {
            #if os(iOS)
            // iPhone/iPad (iPhone Duo design spec, Show detail): the show page with its header and
            // resume action (split with the season on the unfolded-sideways inner display), and the
            // season level as one episode-row list.
            if container.kind == .show {
                MobileShowBrowser(show: container)
            } else if childrenAreEpisodes {
                MobileSeasonPage(season: container)
            } else {
                tvBody
            }
            #else
            tvBody
            #endif
        }
    }

    private var tvBody: some View {
        #if os(tvOS)
        // The tvOS navigation title is a large dimmed label pinned over the content ("Season 1"
        // stayed over the episode list while scrolling). Hide the bar and name the page with the
        // compact in-content header the library grid uses.
        VStack(alignment: .leading, spacing: 0) {
            TVPageHeader(title: tvHeaderTitle, subtitle: tvHeaderSubtitle)
            containerScroll
                .measuringTVContentWidth($tvContentWidth)
        }
        .toolbar(.hidden, for: .navigationBar)
        .id(container.ratingKey)
        .task(id: container.ratingKey) { await load() }
        #else
        containerScroll
            .navigationTitle(navigationTitle)
            .toolbar {
                if ContainerBrowserFeaturePolicy.showsSeasonDownloadAction(
                    supportsDownloads: PlatformFeaturePolicy.supportsDownloads,
                    childrenAreEpisodes: childrenAreEpisodes,
                    hasLoadedChildren: loadState == .loaded && !children.isEmpty
                ) {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Download Season", systemImage: "arrow.down.circle") {
                            seasonDownloadPlannerBackend = appModel.activeBackend
                            showingSeasonDownloadPlanner = true
                        }
                    }
                }
            }
            .sheet(isPresented: $showingSeasonDownloadPlanner) {
                SeasonDownloadPlannerSheet(season: container, backend: seasonDownloadPlannerBackend)
            }
            .id(container.ratingKey)
            .task(id: container.ratingKey) { await load() }
        #endif
    }

    private var containerScroll: some View {
        ScrollView {
            switch loadState {
            case .idle, .loading:
                ProgressView("Loading…")
                    .controlSize(.large)
                    .frame(maxWidth: .infinity, minHeight: 360)
            case .failed(let message):
                ContentUnavailableView("Couldn’t load \(container.title)",
                                       systemImage: "exclamationmark.triangle",
                                       description: Text(message))
                    .frame(maxWidth: .infinity, minHeight: 360)
            case .loaded:
                if children.isEmpty {
                    ContentUnavailableView(emptyTitle,
                                           systemImage: emptySystemImage,
                                           description: Text(emptyDescription))
                        .frame(maxWidth: .infinity, minHeight: 360)
                } else if childrenAreEpisodes {
                    episodeList
                } else {
                    posterGrid
                }
            }
        }
    }

    #if os(tvOS)
    /// Show page: the show's title. Season page: the show's title, with "Season N" beside it.
    private var tvHeaderTitle: String {
        if childrenAreEpisodes {
            return container.parentTitle ?? container.grandparentTitle ?? container.title
        }
        return container.title
    }

    private var tvHeaderSubtitle: String? {
        if childrenAreEpisodes {
            let showTitle = container.parentTitle ?? container.grandparentTitle
            return showTitle == nil ? nil : container.title
        }
        guard loadState == .loaded, !children.isEmpty else { return nil }
        return children.count == 1 ? "1 Season" : "\(children.count) Seasons"
    }

    private func tvGridMetrics(_ style: MobileLibraryGridLayout.Style) -> MobileLibraryGridLayout.Metrics {
        // Before the first measurement, assume the 1920 pt screen inside its 80 pt safe area so
        // the first frame already has the final column count.
        let width = tvContentWidth > 0 ? tvContentWidth : 1_760
        return MobileLibraryGridLayout.metrics(availableWidth: Double(width), style: style)
    }

    private func tvGridColumns(_ metrics: MobileLibraryGridLayout.Metrics) -> [GridItem] {
        metrics.columnSpacings.map { spacing in
            GridItem(.fixed(CGFloat(metrics.posterWidth)), spacing: CGFloat(spacing))
        }
    }
    #endif

    private var collectionBody: some View {
        ScrollView {
            switch collectionPaging.loadState {
            case .idle, .loading:
                ProgressView("Loading collection…")
                    .controlSize(.large)
                    .frame(maxWidth: .infinity, minHeight: 360)
            case .failed(let message):
                ContentUnavailableView("Couldn’t load \(container.title)",
                                       systemImage: "exclamationmark.triangle",
                                       description: Text(message))
                    .frame(maxWidth: .infinity, minHeight: 360)
            case .loaded:
                if collectionPaging.slots.isEmpty {
                    VStack(spacing: DS.Space.xl) {
                        CollectionDetailHeader(collection: container, total: nil)
                        ContentUnavailableView(emptyTitle,
                                               systemImage: emptySystemImage,
                                               description: Text(emptyDescription))
                            .frame(maxWidth: .infinity, minHeight: 280)
                    }
                    .modifier(ContainerPagePadding(compactWidth: compactWidth))
                } else {
                    VStack(alignment: .leading, spacing: collectionStackSpacing) {
                        CollectionDetailHeader(collection: container, total: collectionPaging.total)
                        LazyVGrid(columns: collectionColumns, spacing: collectionRowSpacing) {
                            ForEach(Array(collectionPaging.slots.enumerated()), id: \.offset) { index, slot in
                                if let item = slot {
                                    NavigationLink(value: item) {
                                        PosterCell(item: item, width: collectionPosterWidth)
                                    }
                                    .cardLink()
                                    .id(index)
                                } else {
                                    LibraryPlaceholderPoster(width: collectionPosterWidth)
                                        .id(index)
                                        .task { await prefetchCollectionPage(containing: index) }
                                }
                            }
                        }
                    }
                    .modifier(ContainerPagePadding(compactWidth: compactWidth))
                }
            }
        }
        #if os(tvOS)
        // The collection header names the page; the tvOS navigation title would be a second,
        // dimmed copy pinned over the content.
        .toolbar(.hidden, for: .navigationBar)
        .measuringTVContentWidth($tvContentWidth)
        #else
        .navigationTitle(container.title)
        #endif
        .id(collectionLoadIdentity)
        .task(id: collectionLoadIdentity) { await loadCollection() }
        .refreshable { await loadCollection(force: true) }
    }

    private var collectionColumns: [GridItem] {
        #if os(tvOS)
        tvGridColumns(tvGridMetrics(.television))
        #else
        columns
        #endif
    }

    private var collectionPosterWidth: CGFloat {
        #if os(tvOS)
        CGFloat(tvGridMetrics(.television).posterWidth)
        #else
        DS.Poster.gridMin(compact: compactWidth)
        #endif
    }

    private var collectionRowSpacing: CGFloat {
        #if os(tvOS)
        CGFloat(tvGridMetrics(.television).rowSpacing)
        #else
        compactWidth ? DS.Space.lg : DS.Space.xxl
        #endif
    }

    private var collectionStackSpacing: CGFloat {
        #if os(tvOS)
        DS.Space.xl
        #else
        DS.Space.xxl
        #endif
    }

    /// Seasons/collection items as a poster grid (same look as a library section).
    @ViewBuilder
    private var posterGrid: some View {
        #if os(tvOS)
        // A show has few seasons: an explicit column count with larger posters that fill the
        // measured width, rather than 220 pt cells inside wider adaptive tracks.
        let metrics = tvGridMetrics(.televisionSeasons)
        LazyVGrid(columns: tvGridColumns(metrics), spacing: CGFloat(metrics.rowSpacing)) {
            ForEach(Array(children.enumerated()), id: \.element.containerRowIdentity) { _, child in
                NavigationLink(value: child) {
                    PosterCell(item: child, width: CGFloat(metrics.posterWidth))
                }
                .cardLink()
                .videoCardContextMenu(for: child)
            }
        }
        .padding(.horizontal, CGFloat(metrics.horizontalPadding))
        .padding(.vertical, DS.Space.lg)
        #else
        LazyVGrid(columns: columns, spacing: compactWidth ? DS.Space.lg : DS.Space.xxl) {
            ForEach(Array(children.enumerated()), id: \.element.containerRowIdentity) { _, child in
                NavigationLink(value: child) {
                    PosterCell(item: child, width: DS.Poster.gridMin(compact: compactWidth))
                }
                .cardLink()
                .videoCardContextMenu(for: child)
            }
        }
        .padding(DS.pagePadding(compact: compactWidth))
        #endif
    }

    private var navigationTitle: String {
        if isCollection { return container.title }
        return container.grandparentTitle ?? container.title
    }

    private var emptyTitle: String {
        if isCollection { return "No collection items" }
        return childrenAreEpisodes ? "No episodes" : "No seasons"
    }

    private var emptySystemImage: String {
        isCollection ? "rectangle.stack" : "tv"
    }

    private var emptyDescription: String {
        if isCollection {
            return "This server did not return any items for \(container.title)."
        }
        return "Nothing to show for \(container.title)."
    }

    /// Episodes as a vertical list of wide rows, each reading
    /// "S{parentIndex}E{index} · {title}" — Plex/Emby style.
    private var episodeList: some View {
        LazyVStack(spacing: DS.Space.md) {
            ForEach(Array(children.enumerated()), id: \.element.containerRowIdentity) { _, episode in
                NavigationLink(value: episode) {
                    EpisodeRow(episode: episode)
                }
                .cardLink(cornerRadius: DS.Radius.card)
                .videoCardContextMenu(for: episode)
            }
        }
        .modifier(ContainerPagePadding(compactWidth: compactWidth))
    }

    private var collectionPagingSource: LibraryPagingSource {
        let backend = appModel.activeBackend
        return LibraryPagingSource(
            title: container.title,
            identity: collectionLoadIdentity,
            backendLabel: backend.displayName,
            cacheEmptyFirstPage: true,
            supportsAlphabetRail: false,
            fetchPage: { start, limit in
                switch backend {
                case .plex:
                    guard let server = appModel.serverBaseURL,
                          let token = appModel.serverToken else {
                        throw LibraryPagingError.missingPlexServer
                    }
                    let req = BrowseAPI.collectionItems(server: server,
                                                        token: token,
                                                        identity: appModel.identity,
                                                        collectionId: container.ratingKey,
                                                        containerStart: start,
                                                        containerSize: limit)
                    let resp = try await appModel.client.send(req, as: MetadataResponse.self)
                    return LibraryPagingPage(items: resp.mediaContainer.metadata,
                                             reportedTotal: resp.mediaContainer.totalSize)
                case .jellyfin:
                    let page = try await JellyfinBrowseService(appModel: appModel)
                        .collectionItemsPage(collectionId: container.ratingKey,
                                             startIndex: start,
                                             limit: limit)
                    return LibraryPagingPage(items: page.items, reportedTotal: page.total)
                case .emby:
                    let page = try await EmbyBrowseService(appModel: appModel)
                        .collectionItemsPage(collectionId: container.ratingKey,
                                             startIndex: start,
                                             limit: limit)
                    return LibraryPagingPage(items: page.items, reportedTotal: page.total)
                }
            },
            fetchAlphabetCounts: { [] }
        )
    }

    private var collectionLoadIdentity: String {
        "\(appModel.browseSessionKey(for: appModel.activeBackend)):collection:\(container.ratingKey)"
    }

    private func loadCollection(force: Bool = false) async {
        let source = collectionPagingSource
        await collectionPaging.load(source: source, force: force) {
            collectionLoadIdentity == source.identity
        }
    }

    /// Runs inside the placeholder's `.task`: a placeholder scrolled away before its page
    /// arrives cancels its waiter, so flings do not fetch every page they pass.
    private func prefetchCollectionPage(containing index: Int) async {
        let source = collectionPagingSource
        await collectionPaging.prefetch(containing: index, source: source) {
            collectionLoadIdentity == source.identity
        }
    }

    private func load() async {
        // Always reload when this browser appears. Season/episode payloads are small, and this
        // avoids keeping a stale, duplicated child snapshot alive across navigation restoration
        // or backend/model changes.
        children = []
        loadState = .loading
        do {
            children = try await Self.fetchChildren(of: container, appModel: appModel)
            loadState = .loaded
        } catch {
            loadState = .failed(friendlyMessage(error))
        }
    }

    /// One hierarchy level (a show's seasons or a season's episodes) from the active backend,
    /// normalized for display (episode order, duplicate rows collapsed), with the
    /// `container.children` diagnostics. Shared by the iPhone/iPad show and season pages.
    static func fetchChildren(of container: MediaItem, appModel: AppModel) async throws -> [MediaItem] {
        let childrenAreEpisodes = container.kind == .season
        #if DEBUG
        if let fixtureChildren = DebugUIFixtureCatalog.containerChildren(for: container) {
            return fixtureChildren.normalizedForContainerBrowser(childrenAreEpisodes: childrenAreEpisodes)
        }
        #endif
        let loaded: [MediaItem]
        let backendLabel: String
        switch appModel.activeBackend {
        case .jellyfin:
            loaded = try await JellyfinBrowseService(appModel: appModel)
                .items(parentId: container.ratingKey, recursive: false)
            backendLabel = "Jellyfin"
        case .emby:
            loaded = try await EmbyBrowseService(appModel: appModel)
                .items(parentId: container.ratingKey, recursive: false)
            backendLabel = "Emby"
        case .plex:
            guard let service = try? PlexBrowseService(appModel: appModel) else {
                throw ContainerChildrenError.noServer
            }
            loaded = try await service.children(ratingKey: container.ratingKey)
            backendLabel = "Plex"
        }
        let normalized = loaded.normalizedForContainerBrowser(childrenAreEpisodes: childrenAreEpisodes)
        recordContainerChildrenDiagnostics(container: container, loaded, normalized: normalized,
                                           backend: backendLabel)
        return normalized
    }

    private static func recordContainerChildrenDiagnostics(container: MediaItem,
                                                           _ loaded: [MediaItem],
                                                           normalized: [MediaItem],
                                                           backend: String) {
        let childrenAreEpisodes = container.kind == .season
        guard childrenAreEpisodes else { return }
        guard AppDiagnostics.isEnabled else { return }
        let summary = BrowseDiagnostics.containerChildren(rawItems: loaded,
                                                          normalizedItems: normalized,
                                                          backend: backend,
                                                          container: container,
                                                          childrenAreEpisodes: childrenAreEpisodes)
        AppDiagnostics.record(.browse, "container.children", fields: summary.fields)
        #if DEBUG
        NSLog("%@", "container.children \(summary.consoleLine)")
        #endif
    }
}

/// Page padding for the container browser's lists and collection body. Apple TV uses the shared
/// TV page inset with a short top/bottom pad: the system overscan already insets the content, so
/// the 80 pt page padding stacked on top of it left a wide empty border.
private struct ContainerPagePadding: ViewModifier {
    let compactWidth: Bool

    func body(content: Content) -> some View {
        #if os(tvOS)
        content
            .padding(.horizontal, TVPageHeader.pageInset)
            .padding(.vertical, DS.Space.lg)
        #else
        content.padding(DS.pagePadding(compact: compactWidth))
        #endif
    }
}

extension View {
    /// Apple TV: report the view's width so grids can derive an explicit column count.
    @ViewBuilder
    func measuringTVContentWidth(_ width: Binding<CGFloat>) -> some View {
        #if os(tvOS)
        onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            if abs(width.wrappedValue - newWidth) > 0.5 { width.wrappedValue = newWidth }
        }
        #else
        self
        #endif
    }
}

enum ContainerChildrenError: LocalizedError {
    case noServer

    var errorDescription: String? {
        switch self {
        case .noServer: "No server selected."
        }
    }
}

/// Pure contract for the season browser's only download affordance. The view additionally
/// compiles that affordance and its planner sheet out of tvOS, while this policy gives every
/// target a deterministic assertion over the reachable season-surface conditions.
enum ContainerBrowserFeaturePolicy {
    static func showsSeasonDownloadAction(
        supportsDownloads: Bool,
        childrenAreEpisodes: Bool,
        hasLoadedChildren: Bool
    ) -> Bool {
        supportsDownloads && childrenAreEpisodes && hasLoadedChildren
    }
}

extension MediaItem {
    /// Stable per-row identity for season/episode container browsers. Keep backend id in the
    /// SwiftUI identity so taps still route to the exact item when rows are legitimately distinct.
    var containerRowIdentity: String {
        [ratingKey, type, parentIndex.map(String.init), index.map(String.init), title]
            .compactMap { $0 }
            .joined(separator: "|")
    }

    /// Visible episode identity for de-duping server duplicates. Jellyfin can expose multiple
    /// physical entries/versions with distinct item ids but identical S/E/title/artwork; a season
    /// browser should show one row for that episode, not four indistinguishable rows.
    var episodeDisplayIdentity: String {
        [parentIndex.map(String.init), index.map(String.init), title]
            .compactMap { $0 }
            .joined(separator: "|")
    }
}

extension Array where Element == MediaItem {
    /// Normalize a show/season child payload at the UI boundary: sort episode lists by numeric
    /// S/E order and collapse visible duplicate episode rows. Use display identity for episodes
    /// (S/E/title) rather than backend id, because duplicate files can arrive as separate Jellyfin
    /// items while being impossible to distinguish in this list.
    func normalizedForContainerBrowser(childrenAreEpisodes: Bool) -> [MediaItem] {
        let ordered = childrenAreEpisodes ? sortedByEpisodeOrder() : self
        var seen = Set<String>()
        return ordered.filter { item in
            let key = childrenAreEpisodes ? item.episodeDisplayIdentity : item.containerRowIdentity
            return seen.insert(key).inserted
        }
    }
}

/// A wide episode row used inside a season: thumbnail + "S{x}E{y} · Title" + summary,
/// with a continue-watching sliver when the episode carries a resume offset.
struct EpisodeRow: View {
    let episode: MediaItem
    @Environment(\.labstreamCompactWidth) private var compactWidth

    var body: some View {
        // Shrink the 16:9 thumbnail on compact width so the title/summary column
        // isn't squeezed to a sliver on a narrow phone.
        let thumbWidth: CGFloat = compactWidth ? 128 : 200
        let thumbHeight = round(thumbWidth * 9 / 16)
        HStack(alignment: .top, spacing: compactWidth ? DS.Space.md : DS.Space.lg) {
            PosterImage(path: episode.thumb ?? episode.parentThumb,
                        width: thumbWidth,
                        height: thumbHeight,
                        cornerRadius: DS.Radius.poster)
                .overlay(alignment: .bottom) { progressSliver }

            VStack(alignment: .leading, spacing: DS.Space.xs) {
                Text(episodeTitle)
                    .font(.headline)
                    .multilineTextAlignment(.leading)
                    .accessibilityIdentifier("container.episode.title.\(episode.ratingKey)")
                if let summary = episode.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(DS.Space.md)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
        // NOTE: highlight comes from the wrapping link's `.cardLink(cornerRadius: DS.Radius.card)`
        // — a custom ButtonStyle here misroutes pinches to neighboring rows (DEVELOPMENT.md).
        // tvOS is the exception: its cardLink style draws nothing, so the owned ring is here.
        .tvFocusHighlight(cornerRadius: DS.Radius.card)
    }

    /// "S{parentIndex}E{index} · {title}", falling back to the bare title.
    private var episodeTitle: String {
        if let code = episode.seasonEpisodeCode {
            return "\(code) · \(episode.title)"
        }
        return episode.title
    }

    private var progressSliver: some View {
        ProgressSliver(offset: episode.viewOffset, duration: episode.duration)
    }
}

private struct CollectionDetailHeader: View {
    @Environment(\.labstreamCompactWidth) private var compactWidth

    let collection: MediaItem
    let total: Int?

    /// Compact phones shrink the 160-pt poster to keep it from crowding the title beside it.
    private var posterWidth: CGFloat { compactWidth ? 120 : 160 }

    var body: some View {
        // Compact width stacks the poster above the text (like the leaf detail hero) so the
        // title/summary get the full pane; regular width keeps the side-by-side layout.
        Group {
            if compactWidth {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    poster
                    metadata
                }
            } else {
                HStack(alignment: .top, spacing: DS.Space.xl) {
                    poster
                    metadata
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(DS.Space.lg)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
    }

    private var poster: some View {
        PosterImage(path: collection.thumb,
                    width: posterWidth,
                    height: CGFloat(Double(posterWidth) / collection.resolvedPosterAspect(fallback: Double(DS.Poster.aspect))),
                    cornerRadius: DS.Radius.poster)
            .shadow(color: .black.opacity(0.25), radius: 12, x: 0, y: 8)
    }

    private var metadata: some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            Text(collection.title)
                .font(compactWidth ? .title2.weight(.semibold) : .largeTitle.weight(.semibold))
                .multilineTextAlignment(.leading)
            if let total, total > 0 {
                Text("\(total) item\(total == 1 ? "" : "s")")
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
            if let summary = collection.summary, !summary.isEmpty {
                Text(summary)
                    .font(.body)
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)
            }
        }
    }
}
