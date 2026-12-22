import SwiftUI
import PMSKit

/// Plexamp-signature album page: the cover art bleeds behind the whole screen as a
/// heavily-blurred backdrop, with the real cover, album credits, Play/Shuffle actions
/// and the track list in the foreground. Tracks come from the album's children
/// (`GET /library/metadata/{ratingKey}/children`), sorted disc-then-track.
struct AlbumDetailView: View {
    let album: MediaItem

    @Environment(AppModel.self) private var appModel
    @Environment(MusicPlayerController.self) private var player

    @State private var tracks: [MediaItem] = []
    @State private var loadState: BrowseLoadState = .idle

    #if os(iOS)
    @Environment(\.labstreamCompactWidth) private var compactWidth

    /// Readable-measure cap for the track list in regular width (iPad), mirroring
    /// `DetailView.readableMetadataWidth`.
    private static let readableContentWidth: CGFloat = 680
    #endif

    /// The readable-width cap applied to the track list: the readable measure on
    /// regular-width iOS, `nil` (uncapped) on compact iOS and on other platforms.
    private var contentMaxWidth: CGFloat? {
        #if os(iOS)
        compactWidth ? nil : Self.readableContentWidth
        #else
        nil
        #endif
    }

    /// On an *album* item, `parentTitle` is the artist name (PMS hierarchy:
    /// artist → album → track).
    private var albumArtist: String? { album.parentTitle }

    /// The album's artist as a pushable item. Albums from hub rails sometimes omit
    /// `parentRatingKey`, so fall back to the loaded tracks' grandparent linkage.
    private var artistItem: MediaItem? {
        album.navigableMusicArtist ?? tracks.first?.navigableMusicArtist
    }

    #if os(iOS)
    /// First visible track, kept across the stack-to-columns reflow.
    @State private var trackAnchor: String?
    #endif

    var body: some View {
        ZStack {
            BlurredArtBackdrop(art: album.thumb ?? album.art)

            #if os(iOS)
            MusicDetailScaffold(trackAnchor: $trackAnchor) { mode in
                centeredHeader(mode)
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
        .navigationTitleHiddenOnTV(album.title)
        .task { await load() }
    }

    private var trackSection: some View {
        BrowseStateContainer(state: loadState,
                             isEmpty: tracks.isEmpty,
                             errorTitle: "Couldn’t load \(album.title)",
                             emptyTitle: "No tracks",
                             emptySystemImage: "music.note",
                             emptyDescription: "Nothing to show for \(album.title).",
                             minHeight: 240,
                             onRetry: tvBrowseRetry { await load() },
                             loading: { MusicTrackSkeleton(rowHeight: 40) }) {
            trackList
        }
    }

    #if os(iOS)
    /// Centred title block and actions (iPhone Duo design spec, Music): the cover, title,
    /// artist and year, then Play/Shuffle; the leading column adds the album description.
    private func centeredHeader(_ mode: MusicDetailHeaderMode) -> some View {
        MusicDetailCenteredHeader(mode: mode,
                                  art: album.thumb,
                                  title: album.title,
                                  caption: album.year.map { "Album · \($0)" },
                                  description: album.summary) {
            if let artist = albumArtist, !artist.isEmpty {
                if let artistItem {
                    NavigationLink(value: artistItem) {
                        Text(artist)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                } else {
                    Text(artist)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        } actions: {
            playActions
        }
    }
    #endif

    private var playActions: some View {
        MusicPlayShuffleActions(isDisabled: tracks.isEmpty) {
            player.play(tracks: tracks, startingAt: 0)
        } onShuffle: {
            player.playAlbumShuffled(tracks: tracks)
        }
    }

    // MARK: - Header (non-iOS)

    #if !os(iOS)
    private static let coverSize: CGFloat = 300

    /// Cover beside the metadata column (canonical wide layout on visionOS, macOS, tvOS).
    private var header: some View {
        HStack(alignment: .bottom, spacing: DS.Space.xxl) {
            PosterImage(path: album.thumb, width: Self.coverSize, height: Self.coverSize,
                        cornerRadius: DS.Radius.poster)
                .background(DS.posterShadow(RoundedRectangle(cornerRadius: DS.Radius.poster,
                                                             style: .continuous)))
            headerMetadata
            Spacer(minLength: 0)
        }
    }

    private var headerMetadata: some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            Text(album.title)
                .font(.largeTitle.bold())
            if let artist = albumArtist, !artist.isEmpty {
                // Tappable like Now Playing's "go to artist" — this view already
                // lives in the music stack, so a plain value link pushes directly.
                if let artistItem {
                    NavigationLink(value: artistItem) {
                        Text(artist)
                            .font(.title3)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, DS.Space.sm)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    #if !os(macOS)
                    .hoverEffect(.highlight)
                    #endif
                    .padding(.leading, -DS.Space.sm) // keep text flush with the title
                } else {
                    Text(artist)
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
            }
            if let year = album.year {
                Text(String(year))
                    .font(.subheadline)
                    .foregroundStyle(.tertiary)
            }

            playActions
                .padding(.top, DS.Space.md)
        }
    }
    #endif

    // MARK: - Track list

    /// Tracks on a single material card, separated by hairlines — denser than the
    /// episode rows but the same visual weight.
    private var trackList: some View {
        VStack(spacing: 0) {
            ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                Button {
                    player.play(tracks: tracks, startingAt: index)
                } label: {
                    MusicTrackRow(track: track,
                                  subtitle: trackArtistSubtitle(for: track),
                                  isCurrent: player.current?.ratingKey == track.ratingKey,
                                  leading: .index(track.index.map(String.init) ?? "–"))
                }
                .cardLink(cornerRadius: DS.Radius.chip)
                // Queue actions (#17 Phase 4). NOTE: contextMenu coexisting with
                // the row's hover chrome is flagged as a risk in MUSIC-DESIGN
                // §3.6 — if hover misbehaves live, fall back to a trailing `…`
                // Menu button.
                .contextMenu { TrackQueueMenu(track: track, player: player) }

                if index < tracks.count - 1 {
                    Divider().padding(.leading, DS.Space.xxl + DS.Space.lg)
                }
            }
        }
        #if os(iOS)
        .scrollTargetLayout()
        #endif
        .padding(.vertical, DS.Space.sm)
        .background(.regularMaterial,
                    in: RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
        // Cap the card to a readable measure on regular-width iPad so rows don't stretch
        // ~1370 pt (no-op on compact/visionOS). Leading-aligned within the page column.
        .frame(maxWidth: contentMaxWidth, alignment: .leading)
    }

    /// Show the track's own artist only when it differs from the album artist (compilations/features).
    private func trackArtistSubtitle(for track: MediaItem) -> String? {
        guard let artist = track.grandparentTitle, !artist.isEmpty, artist != albumArtist else {
            return nil
        }
        return artist
    }

    private func load() async {
        // `.task` re-fires on pop-back/reappear; tracks don't change mid-session,
        // so load once and keep the view (and its scroll position) stable.
        if case .loaded = loadState { return }
        loadState = .loading
        do {
            // The provider returns tracks already in disc-then-track order for the
            // active backend (Plex children, MediaBrowser album items).
            tracks = try await appModel.musicProvider.albumTracks(album: album)
            loadState = .loaded
        } catch {
            loadState = .failed(friendlyMessage(error))
        }
    }
}
