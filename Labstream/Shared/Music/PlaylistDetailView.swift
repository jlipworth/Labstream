import SwiftUI
import PMSKit

/// Playlist page — a structural clone of `AlbumDetailView` minus the year header and
/// disc sort (MUSIC-DESIGN §3.4): blurred composite-art backdrop, title and
/// track-count/duration credits, Play / Shuffle, and the ordered track list. Items
/// come through the duplicate-preserving `PlaylistPagingModel` and PLAYLIST ORDER IS
/// PRESERVED — no client-side sorting or identity de-duplication. Per-row 44-pt art because artwork varies across a
/// playlist (unlike an album, where the cover is the header). Read-only in v1.
struct PlaylistDetailView: View {
    let playlist: MediaItem

    @Environment(AppModel.self) private var appModel
    @Environment(MusicPlayerController.self) private var player

    @State private var model = PlaylistPagingModel()

    private var source: PlaylistPagingSource {
        PlaylistPagingSource(playlist: playlist, appModel: appModel)
    }

    private var tracks: [MediaItem] { model.items }

    #if os(iOS)
    /// First visible track position, kept across the stack-to-columns reflow.
    @State private var trackAnchor: Int?
    #endif

    var body: some View {
        ZStack {
            BlurredArtBackdrop(art: playlist.musicArtPath)

            #if os(iOS)
            MusicDetailScaffold(trackAnchor: $trackAnchor) { mode in
                MusicDetailCenteredHeader(mode: mode,
                                          art: playlist.musicArtPath,
                                          title: playlist.title,
                                          caption: credits,
                                          description: playlist.summary) {
                    EmptyView()
                } actions: {
                    playActions
                }
            } tracks: {
                trackSection
            }
            #else
            ScrollView {
                VStack(alignment: .leading, spacing: DS.Space.xxl) {
                    header
                    trackSection
                }
                .padding(.horizontal, DS.pagePadding(compact: false))
                .padding(.vertical, DS.Space.xl)
            }
            #endif
        }
        .navigationTitleHiddenOnTV(playlist.title)
        .task(id: source.identity) { await load() }
        .refreshable { await load(force: true) }
    }

    private var trackSection: some View {
        BrowseStateContainer(state: model.loadState,
                             isEmpty: tracks.isEmpty,
                             errorTitle: "Couldn’t load \(playlist.title)",
                             emptyTitle: "No tracks",
                             emptySystemImage: "music.note.list",
                             emptyDescription: "Nothing to show for \(playlist.title).",
                             minHeight: 240,
                             onRetry: { Task { await load(force: true) } },
                             loading: { MusicTrackSkeleton(rowHeight: 52) }) {
            VStack(spacing: DS.Space.xxl) {
                trackList
                pagingStatus
            }
        }
    }

    private var playActions: some View {
        // The old unpaged loader always produced a complete queue. Keep that semantic:
        // page zero may render early, but transport controls stay disabled until every
        // positional row (including duplicates) is present.
        MusicPlayShuffleActions(isDisabled: tracks.isEmpty || !model.isComplete) {
            player.play(tracks: tracks, startingAt: 0)
        } onShuffle: {
            player.playAlbumShuffled(tracks: tracks)
        }
    }

    // MARK: - Header (non-iOS)

    #if !os(iOS)
    private static let coverSize: CGFloat = 300

    /// Composite art beside title + "N tracks · duration" + Play / Shuffle actions.
    private var header: some View {
        HStack(alignment: .bottom, spacing: DS.Space.xxl) {
            PosterImage(path: playlist.musicArtPath, width: Self.coverSize, height: Self.coverSize,
                        cornerRadius: DS.Radius.poster)
                .background(DS.posterShadow(RoundedRectangle(cornerRadius: DS.Radius.poster,
                                                             style: .continuous)))
            headerMetadata
            Spacer(minLength: 0)
        }
    }

    private var headerMetadata: some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            Text(playlist.title)
                .font(.largeTitle.bold())
            if let credits {
                Text(credits)
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }

            playActions
                .padding(.top, DS.Space.md)
        }
    }
    #endif

    /// "42 tracks · 2 hr 5 min" — counts the loaded items when present (truth), the
    /// playlist row's `leafCount`/`duration` before they arrive; drops missing halves.
    private var credits: String? {
        let count = model.reportedTotal ?? playlist.leafCount ?? (tracks.isEmpty ? nil : tracks.count)
        let totalMs = model.isComplete && !tracks.isEmpty
            ? tracks.compactMap(\.duration).reduce(0, +)
            : playlist.duration
        var parts: [String] = []
        if let count { parts.append(count == 1 ? "1 track" : "\(count) tracks") }
        if let totalMs, totalMs > 0 { parts.append(formatPlaylistDuration(milliseconds: totalMs)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: - Track list

    /// Tracks on a single material card in PLAYLIST ORDER, separated by hairlines —
    /// same card as the album list, but rows carry 44-pt art instead of numbers.
    private var trackList: some View {
        // Lazy: a long playlist must not realize every row (and start every row's artwork
        // fetch and shimmer) as soon as it loads.
        LazyVStack(spacing: 0) {
            // Position-keyed: a playlist may contain the SAME track twice, so the
            // ratingKey is not a unique row identity here (unlike an album).
            ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                Button {
                    player.play(tracks: tracks, startingAt: index)
                } label: {
                    MusicTrackRow(track: track,
                                  subtitle: playlistTrackSubtitle(for: track),
                                  isCurrent: player.current?.ratingKey == track.ratingKey,
                                  leading: .artwork,
                                  trailingIndicator: .playingWaveformOnly)
                }
                .cardLink(cornerRadius: DS.Radius.chip)
                .disabled(!model.isComplete)
                // Queue actions (#17 Phase 4): playlist items are FULL tracks
                // (Media/Part present), so the shared menu applies directly.
                .contextMenu { TrackQueueMenu(track: track, player: player) }

                if index < tracks.count - 1 {
                    // Align the hairline to where MusicTrackRow's text starts:
                    // outer inset (sm) + inner padding (lg) + 44-pt art + art→text spacing (lg).
                    Divider().padding(.leading, DS.Space.sm + DS.Space.lg + 44 + DS.Space.lg)
                }
            }
        }
        #if os(iOS)
        .scrollTargetLayout()
        #endif
        .padding(.vertical, DS.Space.sm)
        .background(.regularMaterial,
                    in: RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
    }

    /// "artist · album" — `originalTitle` (compilation performer) wins over
    /// `grandparentTitle`; drops whichever half is missing.
    private func playlistTrackSubtitle(for track: MediaItem) -> String? {
        let artist = [track.originalTitle, track.grandparentTitle]
            .compactMap { $0 }.first { !$0.isEmpty }
        let joined = [artist, track.parentTitle]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        return joined.isEmpty ? nil : joined
    }

    @ViewBuilder
    private var pagingStatus: some View {
        if model.isLoadingNext {
            ProgressView("Loading playlist…")
                .frame(maxWidth: .infinity)
                .padding(.vertical, DS.Space.lg)
        } else if let message = model.nextError {
            VStack(spacing: DS.Space.sm) {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button("Retry") {
                    Task {
                        await model.retryNext(source: source)
                        await model.loadRemaining(source: source)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, DS.Space.lg)
        }
    }

    private func load(force: Bool = false) async {
        await model.loadInitial(source: source, force: force)
        guard case .loaded = model.loadState else { return }
        await model.loadRemaining(source: source)
    }
}

/// Header total as "2 hr 5 min" / "23 min" — coarse on purpose (Apple Music style);
/// per-row durations stay exact. Shared with the MediaBrowser playlist detail (#111).
func formatPlaylistDuration(milliseconds: Int) -> String {
    let totalMinutes = max(1, milliseconds / 60_000)
    let hours = totalMinutes / 60
    let minutes = totalMinutes % 60
    return hours > 0 ? "\(hours) hr \(minutes) min" : "\(minutes) min"
}
