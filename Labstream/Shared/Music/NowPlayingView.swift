import SwiftUI
import PMSKit

/// Full now-playing screen presented from `MiniPlayerBar`, with a blurred
/// cover-art backdrop, big centered artwork, scrubber, transport controls and the
/// Up Next queue. All state lives in `MusicPlayerController`; the only local state
/// is the in-flight scrub position so a drag never fights the playback clock.
struct NowPlayingView: View {
    /// When true, the presentation opens pre-scrolled to the Up Next card (the mini bar's
    /// ☰ queue button); default presentation opens at the top as before.
    var scrollToQueue: Bool = false
    /// App-owned visionOS presentation supplies its own dismissal action; system
    /// sheets continue to use the environment dismissal when this is nil.
    var onRequestDismiss: (() -> Void)? = nil

    @Environment(MusicPlayerController.self) private var player
    @Environment(\.dismiss) private var dismiss
    @Environment(\.labstreamCompactWidth) private var compactWidth

    /// First play-order position the Up Next card displays. Trails playback
    /// by ~1.5s: as playback advances, the played rows pop off the front so the
    /// playing track is always the top row; rewinding prepends them back.
    @State private var displayStart: Int?
    private var queueStart: Int {
        let playing = player.currentPlayPosition ?? 0
        return min(displayStart ?? playing, playing)
    }
    /// Queue index of the row pinned at the top of the card's scroll window;
    /// tracks user scrolling and is SET on each front-pop to re-anchor the
    /// playing row at the top.
    @State private var queueTopRow: Int?
    /// In-flight delayed front-pop. The delay is deliberate: an accidental
    /// "next" can be undone with "previous" before the list moves; any further
    /// index change cancels the pending update and re-arms it.
    @State private var followTask: Task<Void, Never>?

    /// Measured sheet size on iOS (zero until the first layout). Read with
    /// `onGeometryChange`, which observes without taking part in layout, so the sheet's
    /// centering is unaffected (a wrapping GeometryReader broke it).
    @State private var viewportSize: CGSize = .zero

    /// Hero artwork size — small enough that title, scrubber and transport all fit
    /// in the sheet without scrolling (420 pushed the controls below the fold).
    /// 300 pt overflows a 390-pt phone sheet with the content padding, so compact width
    /// drops to the 220-pt hero. On iOS the authored size is additionally bounded by the
    /// measured sheet, so short viewports (iPhone landscape, a folded or resized iPhone Duo)
    /// shrink the art instead of pushing the transport below the fold; roomy sheets keep
    /// the authored size exactly.
    private var artSize: CGFloat {
        let preferred = DS.Poster.detailWidth(compact: compactWidth)
        #if os(iOS)
        return CGFloat(MobileDetailLayoutPolicy.heroSide(
            preferred: Double(preferred),
            viewportWidth: Double(viewportSize.width),
            viewportHeight: Double(viewportSize.height),
            horizontalPadding: Double(compactWidth ? DS.pagePadding(compact: true) : DS.Space.xxl)))
        #else
        return preferred
        #endif
    }

    #if os(tvOS)
    private enum TVFocus: Hashable {
        case play
        case track(Int)
    }
    @FocusState private var tvFocus: TVFocus?
    @State private var pendingQueueMove: (source: Int, destination: Int, key: String)?

    private var tvInitialFocus: TVFocus {
        if let index = player.currentIndex { return scrollToQueue ? .track(index) : .play }
        return .track(player.playOrder.first ?? 0)
    }

    // Put both destinations on screen. A vertical sheet starts above the playback
    // controls and makes the queue a second, nested scroll on the remote.
    private var tvPlayer: some View {
        HStack(spacing: 96) {
            VStack(spacing: DS.Space.xl) {
                errorBanner
                if player.current == nil {
                    titleBlock
                    Text("Choose a song in Up Next to play it.")
                        .foregroundStyle(.secondary)
                } else {
                    coverArt
                    titleBlock
                    // The TV progress bar has no drag gesture. Give each seek its
                    // own button so arrow presses only move focus.
                    HStack(spacing: DS.Space.lg) {
                        tvSeekButton(forward: false)
                        MusicPlaybackScrubber(style: .fullWithTimeLabels)
                        tvSeekButton(forward: true)
                    }
                    .focusSection()
                    transportRow
                }
                // Down from Play/Pause should close the panel without stopping
                // playback. Keep the destructive action one step to the right.
                HStack(spacing: 28) {
                    Button { dismiss() } label: {
                        Label("Close Now Playing", systemImage: "xmark")
                            .frame(minWidth: 280)
                    }
                    Button {
                        player.stop()
                        dismiss()
                    } label: {
                        if player.current == nil {
                            Label("Clear Queue", systemImage: "trash")
                        } else {
                            Label("Stop Music", systemImage: "stop.fill")
                        }
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.top, DS.Space.md)
            }
            .frame(width: 660)
            .focusSection()

            if !player.queue.isEmpty {
                upNext
                    .frame(width: 660)
                    .focusSection()
            }
        }
        .onChange(of: tvFocus) { _, focused in
            // A context menu suspends focus, then restores the row it
            // came from. Follow the song once, only if that row came back.
            guard let focused, let move = pendingQueueMove else { return }
            pendingQueueMove = nil
            guard focused == .track(move.source),
                  player.queue.indices.contains(move.destination),
                  player.queue[move.destination].ratingKey == move.key else { return }
            tvFocus = .track(move.destination)
        }
        .defaultFocus($tvFocus, tvInitialFocus)
        .onChange(of: player.currentIndex) { _, index in
            // The last playing row disappeared. Restore focus after the leading
            // rows mount again, including a shuffled queue whose first index isn't zero.
            guard index == nil, let first = player.playOrder.first else { return }
            Task { @MainActor in
                await Task.yield()
                guard player.currentIndex == nil, player.playOrder.first == first else { return }
                tvFocus = .track(first)
            }
        }
    }

    private func tvSeekButton(forward: Bool) -> some View {
        Button {
            player.seek(to: player.elapsedSeconds + (forward ? 10 : -10))
        } label: {
            Label(forward ? "Skip forward 10 seconds" : "Skip back 10 seconds",
                  systemImage: forward ? "goforward.10" : "gobackward.10")
                .labelStyle(.iconOnly)
                .font(.title3)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(player.current == nil)
    }
    #endif

    private var coverArt: some View {
        PosterImage(path: artPath, width: artSize, height: artSize,
                    cornerRadius: DS.Radius.poster)
            .background(DS.posterShadow(RoundedRectangle(cornerRadius: DS.Radius.poster,
                                                        style: .continuous)))
    }

    var body: some View {
        ZStack {
            artBackdrop
            #if os(tvOS)
            tvPlayer
            #else
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: DS.Space.xl) {
                        errorBanner

                        coverArt

                        titleBlock
                        MusicPlaybackScrubber(style: .fullWithTimeLabels)
                            .frame(maxWidth: 420)
                        transportRow

                        if !player.queue.isEmpty {
                            upNext
                                .id(upNextAnchorID)
                        }
                    }
                    // Compact tightens the horizontal inset to the phone page padding;
                    // the 32-pt regular inset burns too much of a 390-pt sheet column.
                    .padding(.horizontal, compactWidth ? DS.pagePadding(compact: true) : DS.Space.xxl)
                    .padding(.vertical, DS.Space.xxl)
                    .frame(maxWidth: .infinity)
                }
                #if os(iOS)
                // Measure the scroll viewport, not the ZStack: the blurred backdrop can be
                // larger than the sheet.
                .onGeometryChange(for: CGSize.self) { proxy in
                    proxy.size
                } action: { size in
                    viewportSize = size
                }
                #endif
                .onAppear {
                    // The ☰ queue button's pre-scroll (MUSIC-DESIGN §4.1). Unanimated:
                    // an animated scroll during sheet presentation visibly fights the
                    // presentation transition.
                    if scrollToQueue, !player.queue.isEmpty {
                        proxy.scrollTo(upNextAnchorID, anchor: .top)
                    }
                }
            }
            #endif
        }
        #if os(tvOS)
        .onExitCommand { dismiss() }
        #endif
        // On the fitted sheets, MiniPlayerBar owns the close overlay so it stays
        // inside the sheet even when the blurred backdrop extends beyond it.
    }

    /// Album-first art (track thumbs 404 on some PMS builds — see `musicArtPath`).
    private var artPath: String? {
        player.current?.musicArtPath
    }

    /// ScrollViewReader anchor for the Up Next card (queue-button pre-scroll).
    private let upNextAnchorID = "upNext"

    // MARK: - Backdrop

    /// Blurred wash of the current artwork behind everything — same decorative
    /// treatment as the album page. Never hit-testable.
    private var artBackdrop: some View {
        BlurredArtBackdrop(art: artPath)
    }

    // MARK: - Metadata

    /// Track / artist / album, in descending visual weight. Artist and album are
    /// tappable (Plexamp's "go to artist" / "go to album"): the sheet dismisses and
    /// `RootView` routes the item into the Music tab's navigation stack.
    private var titleBlock: some View {
        VStack(spacing: DS.Space.xs) {
            Text(player.current?.title ?? "Nothing Playing")
                .font(.title2.bold())
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .accessibilityIdentifier("nowPlaying.title")
            // On a track, grandparentTitle == artist and parentTitle == album.
            if let artist = player.current?.grandparentTitle {
                Button {
                    goTo(artistItem)
                } label: {
                    Text(artist)
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, DS.Space.sm)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                #if !os(macOS)
                .hoverEffect(.highlight)
                #endif
                .disabled(artistItem == nil)
            }
            if let albumTitle = player.current?.parentTitle {
                Button {
                    goTo(albumItem)
                } label: {
                    Text(albumTitle)
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .padding(.horizontal, DS.Space.sm)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                #if !os(macOS)
                .hoverEffect(.highlight)
                #endif
                .disabled(albumItem == nil)
            }
        }
        .frame(maxWidth: .infinity)
        .multilineTextAlignment(.center)
    }

    /// The playing track's artist as a navigable item, when PMS linked one.
    private var artistItem: MediaItem? {
        player.current?.navigableMusicArtist
    }

    /// The playing track's album as a navigable item.
    private var albumItem: MediaItem? {
        player.current?.navigableMusicAlbum()
    }

    private func goTo(_ item: MediaItem?) {
        guard let item else { return }
        player.navigationRequest = item
        if let onRequestDismiss {
            onRequestDismiss()
        } else {
            dismiss()
        }
    }

    /// Compact warning when the controller surfaces a playback error.
    @ViewBuilder
    private var errorBanner: some View {
        if let message = player.playbackErrorMessage {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline)
                .foregroundStyle(.yellow)
                .padding(.horizontal, DS.Space.lg)
                .padding(.vertical, DS.Space.sm)
                .background(.thinMaterial, in: Capsule())
        }
    }

    // MARK: - Transport

    private struct ModeIcon: View {
        let symbol: String
        let active: Bool

        #if os(iOS)
        var body: some View {
            Image(systemName: symbol)
                .font(.system(size: 20))
                .foregroundStyle(active ? Color.black : Color.secondary)
                .frame(width: 44, height: 44)
                .background {
                    if active { Circle().fill(.tint).padding(DS.Space.xs) }
                }
                .contentShape(Rectangle())
        }
        #else
        #if os(tvOS)
        @Environment(\.isFocused) private var isFocused
        #endif

        private var color: AnyShapeStyle {
            #if os(tvOS)
            // A focused button has a white background. Keep its icon legible
            // and use the filled circle to show the mode is on.
            if isFocused { return AnyShapeStyle(.primary) }
            #endif
            return active ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary)
        }

        var body: some View {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(color)
                #if os(tvOS)
                .symbolVariant(active ? .circle.fill : .none)
                #endif
        }
        #endif
    }

    private func trackIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            #if os(iOS)
            .font(.system(size: 28))
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            #elseif os(tvOS)
            .font(.title3)
            #else
            .font(.title)
            #endif
    }

    /// Shuffle · previous · play/pause · next · repeat.
    private var transportRow: some View {
        #if os(tvOS)
        // Leave room for the system focus highlight on either side of Play.
        let spacing = DS.Space.xxxl
        #elseif os(iOS)
        let spacing = compactWidth ? DS.Space.sm : DS.Space.xl
        #else
        let spacing = compactWidth ? DS.Space.lg : DS.Space.xxl
        #endif
        return HStack(spacing: spacing) {
            Button {
                player.toggleShuffle()
            } label: {
                ModeIcon(symbol: "shuffle", active: player.shuffleEnabled)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Shuffle")
            .accessibilityValue(player.shuffleEnabled ? "On" : "Off")

            Button {
                player.previous()
            } label: {
                trackIcon("backward.fill")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Previous track")
            #if os(tvOS)
            .accessibilityIdentifier("nowPlaying.previousTrack")
            #endif

            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: compactWidth ? 56 : 72))
                    .symbolRenderingMode(.hierarchical)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            #if os(tvOS)
            .focused($tvFocus, equals: .play)
            .accessibilityIdentifier("nowPlaying.transport")
            #endif

            Button {
                player.next()
            } label: {
                trackIcon("forward.fill")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Next track")
            #if os(tvOS)
            .accessibilityIdentifier("nowPlaying.nextTrack")
            #endif

            Button {
                player.cycleRepeatMode()
            } label: {
                ModeIcon(symbol: player.repeatMode.symbolName, active: player.repeatMode != .off)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Repeat")
            .accessibilityValue(player.repeatMode == .one ? "One track" : player.repeatMode == .all ? "All tracks" : "Off")
        }
        .disabled(player.current == nil)
    }

    // MARK: - Up Next

    private func moveSong(at position: Int, by step: Int) {
        guard player.canMoveUpcoming(at: position, by: step) else { return }
        #if os(tvOS)
        let source = player.playOrder[position]
        let movedKey = player.queue[source].ratingKey
        #endif
        player.moveUpcoming(at: position, by: step)
        #if os(tvOS)
        let destination = position + step
        guard player.playOrder.indices.contains(destination) else { return }
        let index = player.playOrder[destination]
        // In shuffle mode the queue index follows the song already.
        guard source != index else { return }
        if tvFocus == .track(source) {
            tvFocus = .track(index)
        } else if tvFocus == nil {
            pendingQueueMove = (source, index, movedKey)
        }
        #endif
    }

    /// The play queue; the current row is highlighted and any row jumps playback.
    /// Per-row long-press menu offers Move Up / Move Down / Remove (#17 Phase 4 —
    /// the design's documented fallback to `List.onMove`, whose drag handles need
    /// a real `List` and are flagged finicky under gaze input); the header's
    /// Clear button drops everything but the current track.
    private var upNext: some View {
        VStack(alignment: .leading, spacing: DS.Space.md) {
            HStack {
                Text("Up Next")
                    .font(.title3.bold())
                #if !os(tvOS)
                Spacer()
                #endif
                if showsClearUpcoming {
                    Button {
                        player.clearUpcoming()
                        displayStart = 0
                        queueTopRow = 0
                        #if os(tvOS)
                        Task { @MainActor in
                            await Task.yield()
                            tvFocus = .track(0)
                        }
                        #endif
                    } label: {
                        Text("Clear Queue")
                            .font(.subheadline)
                            .padding(.horizontal, DS.Space.xs)
                    }
                    .labstreamGlassButtonStyle()
                    .accessibilityHint("Keeps the current song and removes the rest.")
                    .accessibilityIdentifier("nowPlaying.clearUpcoming")
                }
            }
            #if os(tvOS)
            // Leave the top-right corner free for the system song banner.
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()
            #endif

            // The card shows the remaining playback order. Played tracks pop off
            // the front (Plexamp-style "Up Next"), they don't accumulate above the
            // highlight. Scrolling the sheet to "follow" the row was wrong twice
            // over (live): it moved the whole screen, and the dead rows stayed.
            ScrollView {
                queueRows
            }
            .frame(height: queueWindowHeight)
            .scrollBounceBehavior(.basedOnSize)
            #if os(tvOS)
            // A remote scroll can be many rows into the old queue. Reusing that
            // offset after trimming the prefix scrolls the selected row offscreen.
            .id(queueStart)
            #else
            // Declarative re-anchor: a pop shrinks the content ABOVE the viewport,
            // so a scrolled list leapt to arbitrary rows and the playing track
            // vanished (live: "there is no anchor"). ScrollViewReader.scrollTo in
            // the same transaction resolved against stale layout (live: still
            // jumped) — scrollPosition commits with the content change instead.
            .scrollPosition(id: $queueTopRow, anchor: .top)
            #endif
            .onAppear {
                // Open already trimmed to the playing track — no pop animation
                // during sheet presentation.
                displayStart = player.currentPlayPosition ?? 0
            }
            .onChange(of: player.shuffleEnabled) {
                followTask?.cancel()
                displayStart = player.currentPlayPosition ?? 0
                queueTopRow = player.currentIndex
            }
            // Trail playback: pop played rows / prepend rewound ones after a
            // grace period, so an accidental "next" can be undone with
            // "previous" before the list moves.
            .onChange(of: player.currentIndex) { _, newIndex in
                followTask?.cancel()
                guard let index = newIndex else { return }
                followTask = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.5))
                    guard !Task.isCancelled else { return }
                    #if os(tvOS)
                    let focused = tvFocus
                    displayStart = player.currentPlayPosition ?? 0
                    guard case .track(let prior) = focused else { return }
                    let target = player.playOrder.dropFirst(queueStart).contains(prior) ? prior : index
                    await Task.yield()
                    guard !Task.isCancelled, player.currentIndex == index else { return }
                    tvFocus = .track(target)
                    #else
                    withAnimation(.easeInOut(duration: 0.5)) {
                        displayStart = player.currentPlayPosition ?? 0
                        queueTopRow = index
                    }
                    #endif
                }
            }
            .onDisappear { followTask?.cancel() }
            .background(.regularMaterial,
                        in: RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
        }
        #if !os(tvOS)
        .frame(maxWidth: 520)
        #endif
    }

    private var showsClearUpcoming: Bool {
        #if os(tvOS)
        // Without a current song, Clear Queue replaces Stop Music and tears down the session.
        if player.current == nil { return false }
        #endif
        return player.queue.count > 1
    }

    /// Height of the queue's scroll window: caps at ~6.5 rows so a long queue
    /// visibly scrolls (the half row signals there's more), but shrinks to fit
    /// what's left to play so the card carries no dead glass.
    private var queueWindowHeight: CGFloat {
        #if os(tvOS)
        let rowHeight: CGFloat = 96
        #else
        let rowHeight: CGFloat = 52   // two text lines + vertical padding + divider
        #endif
        let visibleCount = max(1, player.playOrder.count - queueStart)
        return min(rowHeight * 6.5, CGFloat(visibleCount) * rowHeight + DS.Space.sm * 2)
    }

    private var queueRows: some View {
        // Capture one snapshot so delayed row construction cannot index into
        // a shorter, newly replaced queue. Rows keep their absolute queue keys
        // while the ordering, divider and move actions follow playback.
        let queue = player.queue
        let order = player.playOrder
        let start = queueStart
        return LazyVStack(spacing: 0) {
            ForEach(order.enumerated().dropFirst(start), id: \.element) { position, index in
                let track = queue[index]
                let isCurrent = index == player.currentIndex
                Button {
                    player.jump(to: index)
                } label: {
                    HStack(spacing: DS.Space.md) {
                        Image(systemName: isCurrent ? "waveform" : "music.note")
                            .font(.caption)
                            .foregroundStyle(isCurrent ? AnyShapeStyle(PlayingTrackStyle())
                                                       : AnyShapeStyle(.tertiary))
                            .frame(width: DS.Space.xl)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(track.title)
                                .font(.subheadline)
                                .foregroundStyle(isCurrent ? AnyShapeStyle(PlayingTrackStyle())
                                                           : AnyShapeStyle(.primary))
                                .lineLimit(1)
                            if let artist = track.grandparentTitle {
                                Text(artist)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: DS.Space.md)
                        if let duration = track.duration {
                            Text(formatTrackDuration(seconds: Double(duration) / 1000))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, DS.Space.lg)
                    .padding(.vertical, DS.Space.sm)
                    .contentShape(Rectangle())
                    .padding(.horizontal, DS.Space.sm)
                }
                // Built-in style via `.cardLink()` — a custom ButtonStyle misregisters
                // the gaze region and misroutes pinches to a NEIGHBORING row
                // (DEVELOPMENT.md); the chip-radius contentShape tames its highlight.
                .cardLink(cornerRadius: DS.Radius.chip)
                // Int identity feeds scrollPosition's re-anchor (pins the
                // playing row to the top of the card after a front-pop).
                .id(index)
                #if os(tvOS)
                .focused($tvFocus, equals: .track(index))
                #endif
                .accessibilityIdentifier("nowPlaying.track.\(index)")
                .contextMenu {
                    Button {
                        moveSong(at: position, by: -1)
                    } label: {
                        Label("Move Up", systemImage: "arrow.up")
                    }
                    .disabled(!player.canMoveUpcoming(at: position, by: -1))

                    Button {
                        moveSong(at: position, by: 1)
                    } label: {
                        Label("Move Down", systemImage: "arrow.down")
                    }
                    .disabled(!player.canMoveUpcoming(at: position, by: 1))

                    Button(role: .destructive) {
                        player.remove(at: index)
                    } label: {
                        Label("Remove from Queue", systemImage: "trash")
                    }
                }
                .overlay(alignment: .bottom) {
                    if position < order.count - 1 {
                        Divider().padding(.leading, DS.Space.xxl + DS.Space.md)
                    }
                }
            }
        }
        .padding(.vertical, DS.Space.sm)
        // Exposes the rows' Int ids to `scrollPosition` for the re-anchor.
        .scrollTargetLayout()
    }
}
