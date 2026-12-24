import SwiftUI
import PMSKit

/// An artist's page, Plexamp-style: header (portrait + name + bio) above shelves in
/// Plexamp's order — Popular tracks, Albums, the PMS-categorized release shelves
/// (Singles & EPs / Soundtracks / Compilations / Live / …), Appears On, and Similar
/// Artists.
///
/// Sourcing (all proven against a live PMS — see MUSIC-DESIGN §6):
/// - Own discography: `…/all?type=9&artist.id={rk}` — NOT `/children`, which
///   under-lists (returned size=0 for an artist owning two albums).
/// - Categorized shelves + Similar Artists: `/library/metadata/{rk}/related` hubs
///   (`artist.albums.singles` "Singles & EPs", `.compilation`, `artist.similar`, …).
/// - Appears On: `…/all?type=9&track.originalTitle={name}` — compilation tracks
///   carry the performing artist as TEXT, unlinked to the artist node; exact-match
///   only ("Artist feat. X" credits are missed — PMS has no contains operator).
/// - Popular: plexapi's `popularTracks` query (ratingCount:desc, compilations/live
///   excluded); rows come back with Media/Part, so they play directly.
struct ArtistDetailView: View {
    let artist: MediaItem
    /// Music section the artist was browsed from; nil → children fallback
    /// (cross-section search results), which renders a single Albums shelf.
    var sectionKey: String? = nil

    @Environment(AppModel.self) private var appModel
    @Environment(MusicPlayerController.self) private var player

    @State private var popular: [MediaItem] = []
    /// Own albums not already on a categorized shelf (the LPs, typically).
    @State private var albums: [MediaItem] = []
    /// PMS-categorized release shelves (Singles & EPs / Compilations / …), server order.
    /// Empty for MediaBrowser backends, which only surface the flat Albums shelf.
    @State private var categorized: [ArtistShelf] = []
    @State private var appearsOn: [MediaItem] = []
    @State private var similar: [MediaItem] = []
    @State private var loadState: BrowseLoadState = .idle
    /// Play/Shuffle Artist in flight (the allLeaves fetch) — disables both buttons.
    @State private var isStartingPlayback = false
    @State private var playError: String?

    @Environment(\.labstreamCompactWidth) private var compactWidth

    /// Header portrait size — larger than a grid cell, smaller than an album hero.
    /// Compact shrinks it so the name/buttons column keeps usable width beside it.
    private var portraitSize: CGFloat { compactWidth ? 110 : 160 }

    /// Readable-measure cap for the bio so it doesn't stretch to ~1000-pt lines on wide
    /// iPad/visionOS windows (mirrors DetailView's readable metadata column).
    private static let readableBioWidth: CGFloat = 640

    private var isEmpty: Bool {
        popular.isEmpty && albums.isEmpty && categorized.isEmpty
            && appearsOn.isEmpty && similar.isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Space.xxl) {
                header

                BrowseStateContainer(state: loadState,
                                     isEmpty: isEmpty,
                                     errorTitle: "Couldn’t load \(artist.title)",
                                     emptyTitle: "No albums",
                                     emptySystemImage: "music.note",
                                     emptyDescription: "Nothing to show for \(artist.title).",
                                     onRetry: tvBrowseRetry { await load() },
                                     loading: { shelfSkeleton }) {
                    shelves
                }
            }
            // Loading and loaded states both occupy the navigation viewport. In particular,
            // never let a row of authored-width placeholders become the vertical ScrollView's
            // ideal width and briefly widen the whole artist destination.
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, DS.Space.xl)
        }
        .navigationTitleHiddenOnTV(artist.title)
        .task { await load() }
    }

    /// Portrait + name + short bio. Side-by-side on regular width; compact stacks the
    /// portrait above a full-width name/buttons column — the Play/Shuffle pair can't fit
    /// the ~224-pt column left beside the portrait on a phone.
    private var header: some View {
        let layout = compactWidth
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: DS.Space.lg))
            : AnyLayout(HStackLayout(alignment: .top, spacing: DS.Space.xl))
        return layout {
            PosterImage(path: artist.thumb, width: portraitSize, height: portraitSize,
                        cornerRadius: DS.Radius.poster)

            VStack(alignment: .leading, spacing: DS.Space.sm) {
                Text(artist.title)
                    .font(compactWidth ? .title.bold() : .largeTitle.bold())
                if let summary = artist.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        // Cap the bio to a readable measure so it doesn't stretch to
                        // ~1000 pt on wide iPad/visionOS windows (mirrors DetailView's
                        // readable metadata column).
                        .frame(maxWidth: Self.readableBioWidth, alignment: .leading)
                }

                // Play/Shuffle the whole discography via `allLeaves` (MUSIC-DESIGN
                // §3.5) — same button treatment as the album header. Radio is v2
                // (Pass-gated, probe-only — §6).
                MusicPlayShuffleActions(isDisabled: isStartingPlayback,
                                        usesAdaptiveActionFont: false) {
                    Task { await playDiscography(shuffled: false) }
                } onShuffle: {
                    Task { await playDiscography(shuffled: true) }
                }
                .padding(.top, DS.Space.md)

                if let playError {
                    Label(playError, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.yellow)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, DS.pagePadding(compact: compactWidth))
    }

    /// Fetch every track under the artist in one flat list and play it (in album
    /// order, or shuffled), publishing only while its queue intent still owns playback.
    private func playDiscography(shuffled: Bool) async {
        isStartingPlayback = true
        playError = nil
        defer { isStartingPlayback = false }
        playError = await player.playDiscography(
            artist: artist, shuffled: shuffled, provider: appModel.musicProvider)
    }

    @ViewBuilder
    private var shelves: some View {
        if !popular.isEmpty { popularList }
        if !albums.isEmpty { MusicRail(title: "Albums", items: albums) }
        ForEach(categorized) { shelf in
            MusicRail(title: shelf.title, items: shelf.items)
        }
        if !appearsOn.isEmpty { MusicRail(title: "Appears On", items: appearsOn) }
        if !similar.isEmpty { MusicRail(title: "Similar Artists", items: similar) }
    }

    /// Top tracks on a material card, ranked; tap plays the popular list from there.
    private var popularList: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            Text("Popular")
                .font(.title2.bold())

            VStack(spacing: 0) {
                ForEach(Array(popular.enumerated()), id: \.element.id) { index, track in
                    Button {
                        player.play(tracks: popular, startingAt: index)
                    } label: {
                        MusicTrackRow(track: track,
                                      subtitle: track.parentTitle,
                                      isCurrent: player.current?.ratingKey == track.ratingKey,
                                      leading: .index(String(index + 1)),
                                      usesPlatformBodyCaptionFonts: false)
                    }
                    .cardLink(cornerRadius: DS.Radius.chip)
                    // Queue actions (#17 Phase 4); §3.6 contextMenu-on-row-chrome caveat.
                    .contextMenu { TrackQueueMenu(track: track, player: player) }

                    if index < popular.count - 1 {
                        Divider().padding(.leading, DS.Space.xxl + DS.Space.lg)
                    }
                }
            }
            .padding(.vertical, DS.Space.sm)
            .background(.regularMaterial,
                        in: RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
        }
        .padding(.horizontal, DS.pagePadding(compact: compactWidth))
    }

    /// First-frame loading structure mirrors the two leading loaded sections. The albums
    /// placeholders own their horizontal overflow, while the Popular card remains viewport
    /// bounded; this avoids both the old title-row flash and its oversized intrinsic width.
    private var shelfSkeleton: some View {
        VStack(alignment: .leading, spacing: DS.Space.xxl) {
            VStack(alignment: .leading, spacing: DS.Space.lg) {
                Text("Popular").font(.title2.bold())
                VStack(spacing: 0) {
                    ForEach(0..<4, id: \.self) { index in
                        RoundedRectangle(cornerRadius: DS.Radius.chip, style: .continuous)
                            .fill(.regularMaterial)
                            .frame(maxWidth: .infinity, minHeight: 54)
                            .overlay { ShimmerView() }
                        if index < 3 { Divider() }
                    }
                }
                .padding(DS.Space.sm)
                .background(.regularMaterial,
                            in: RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
            }
            .padding(.horizontal, DS.pagePadding(compact: compactWidth))

            VStack(alignment: .leading, spacing: DS.Space.lg) {
                Text("Albums").font(.title2.bold())
                    .padding(.horizontal, DS.pagePadding(compact: compactWidth))
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: compactWidth ? DS.Space.md : DS.Space.xl) {
                        ForEach(0..<6, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: DS.Radius.poster, style: .continuous)
                                .fill(.regularMaterial)
                                .frame(width: MusicArt.railSize(compact: compactWidth),
                                       height: MusicArt.railSize(compact: compactWidth))
                                .overlay { ShimmerView() }
                        }
                    }
                    .padding(.horizontal, DS.pagePadding(compact: compactWidth))
                }
            }
        }
        .accessibilityIdentifier("artist.loading.stable")
    }

    private func load() async {
        // `.task` re-fires when popping back from a pushed album; reloading then
        // resets the scroll position the user is returning to. Load once.
        if case .loaded = loadState { return }
        loadState = .loading
        do {
            // The provider fills the Plex-specific shelves (popular / categorized /
            // appears-on / similar) for Plex and leaves them empty for MediaBrowser,
            // so the view renders whatever it's handed — no backend branching here.
            let content = try await appModel.musicProvider.artistDetail(artist: artist,
                                                                        libraryID: sectionKey)
            popular = content.popular
            albums = content.albums
            categorized = content.categorized
            appearsOn = content.appearsOn
            similar = content.similar
            loadState = .loaded
        } catch {
            loadState = .failed(friendlyMessage(error))
        }
    }
}

