import SwiftUI
import PMSKit

// MARK: - Duration formatting

/// Format a track duration as `m:ss`, or `h:mm:ss` at an hour or more.
func formatTrackDuration(milliseconds: Int) -> String {
    let total = milliseconds / 1000
    let hours = total / 3600
    let minutes = (total % 3600) / 60
    let seconds = total % 60
    return hours > 0
        ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
        : String(format: "%d:%02d", minutes, seconds)
}

/// Format a second count as `m:ss`, or `h:mm:ss` at an hour or more.
func formatTrackDuration(seconds: Double) -> String {
    let total = Int(seconds.rounded())
    let hours = total / 3600
    let minutes = (total % 3600) / 60
    let secs = total % 60
    return hours > 0
        ? String(format: "%d:%02d:%02d", hours, minutes, secs)
        : String(format: "%d:%02d", minutes, secs)
}

// MARK: - Music hierarchy navigation helpers

extension MediaItem {
    /// Navigable artist synthesized from an album's parent link or a track's grandparent link.
    var navigableMusicArtist: MediaItem? {
        switch kind {
        case .album:
            guard let key = parentRatingKey, !key.isEmpty,
                  let title = parentTitle, !title.isEmpty else { return nil }
            return MediaItem(ratingKey: key, title: title, type: "artist", thumb: parentThumb)
        case .track:
            guard let key = grandparentRatingKey, !key.isEmpty,
                  let title = grandparentTitle, !title.isEmpty else { return nil }
            return MediaItem(ratingKey: key, title: title, type: "artist", thumb: grandparentThumb)
        default:
            return nil
        }
    }

    /// Navigable album synthesized from a track's parent link.
    func navigableMusicAlbum(fallbackTitle: String? = nil) -> MediaItem? {
        guard kind == .track,
              let key = parentRatingKey, !key.isEmpty else { return nil }
        let resolvedTitle = [parentTitle, fallbackTitle].compactMap { $0 }.first { !$0.isEmpty }
        guard let title = resolvedTitle else { return nil }
        return MediaItem(ratingKey: key, title: title, type: "album", thumb: parentThumb)
    }
}

// MARK: - Shared music rows, actions, skeletons, and scrubber

/// The bright selection tint is meant for a fill. Small labels and waveforms
/// need a darker amber against the light album list and Up Next material.
struct PlayingTrackStyle: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> some ShapeStyle {
        #if os(iOS)
        if environment.colorScheme == .light {
            return AnyShapeStyle(Color(red: 0.52, green: 0.34, blue: 0))
        }
        #endif
        return AnyShapeStyle(.tint)
    }
}

/// Shared track row used across album, playlist, artist popular, and search song lists.
struct MusicTrackRow: View {
    enum Leading {
        /// Track number or rank; swaps to a tinted waveform glyph while playing.
        case index(String)
        /// 44-pt square album artwork (used where artwork varies per row).
        case artwork
    }

    enum TrailingIndicator {
        case none
        case playingWaveformOnly
        case playOrWaveform
    }

    let track: MediaItem
    let subtitle: String?
    let isCurrent: Bool
    let leading: Leading
    var trailingIndicator: TrailingIndicator = .none
    var usesPlatformBodyCaptionFonts: Bool = true

    var body: some View {
        HStack(spacing: DS.Space.lg) {
            leadingView

            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(titleFont)
                    .foregroundStyle(isCurrent ? AnyShapeStyle(PlayingTrackStyle()) : AnyShapeStyle(.primary))
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: DS.Space.md)

            if let duration = track.duration {
                Text(formatTrackDuration(milliseconds: duration))
                    .font(captionFont)
                    .foregroundStyle(.secondary)
            }

            trailingView
        }
        .padding(.horizontal, DS.Space.lg)
        .padding(.vertical, verticalPadding)
        .contentShape(Rectangle())
        // Highlight comes from the wrapping button's `.cardLink(cornerRadius: .chip)` —
        // a custom ButtonStyle misroutes pinches to neighboring rows (DEVELOPMENT.md).
        // The outer inset keeps the row highlight clear of the card's corner curve.
        .padding(.horizontal, DS.Space.sm)
    }

    @ViewBuilder
    private var leadingView: some View {
        switch leading {
        case .index(let label):
            Group {
                if isCurrent {
                    Image(systemName: "waveform")
                        .foregroundStyle(PlayingTrackStyle())
                } else {
                    Text(label)
                        .foregroundStyle(.secondary)
                }
            }
            .font(captionFont)
            .frame(width: DS.Space.xxl, alignment: .trailing)
        case .artwork:
            PosterImage(path: track.musicArtPath, width: 44, height: 44,
                        cornerRadius: DS.Radius.chip)
        }
    }

    @ViewBuilder
    private var trailingView: some View {
        switch trailingIndicator {
        case .none:
            EmptyView()
        case .playingWaveformOnly:
            if isCurrent {
                Image(systemName: "waveform")
                    .font(.subheadline)
                    .foregroundStyle(PlayingTrackStyle())
            }
        case .playOrWaveform:
            Image(systemName: isCurrent ? "waveform" : "play.fill")
                .font(.subheadline)
                .foregroundStyle(isCurrent ? AnyShapeStyle(PlayingTrackStyle()) : AnyShapeStyle(.secondary))
        }
    }

    private var verticalPadding: CGFloat {
        switch leading {
        case .index: DS.Space.sm + 2
        case .artwork: DS.Space.sm
        }
    }

    private var titleFont: Font {
        #if os(iOS)
        usesPlatformBodyCaptionFonts ? .subheadline : .body
        #else
        .body
        #endif
    }

    private var captionFont: Font {
        #if os(iOS)
        usesPlatformBodyCaptionFonts ? .caption.monospacedDigit() : .subheadline.monospacedDigit()
        #else
        .subheadline.monospacedDigit()
        #endif
    }
}

/// Shared Play / Shuffle action pair for album, playlist, and artist detail headers.
struct MusicPlayShuffleActions: View {
    let isDisabled: Bool
    var usesAdaptiveActionFont: Bool = true
    let onPlay: () -> Void
    let onShuffle: () -> Void

    var body: some View {
        HStack(spacing: DS.Space.lg) {
            Button(action: onPlay) {
                Label("Play", systemImage: "play.fill")
                    .font(actionFont.weight(.semibold))
            }
            .labstreamGlassProminentButtonStyle()

            Button(action: onShuffle) {
                Label("Shuffle", systemImage: "shuffle")
                    .font(actionFont)
            }
            .labstreamGlassButtonStyle()
        }
        .disabled(isDisabled)
    }

    private var actionFont: Font {
        #if os(iOS)
        usesAdaptiveActionFont ? .subheadline : .title3
        #else
        .title3
        #endif
    }
}

/// Shimmering row placeholders keeping a track card's footprint while tracks load.
struct MusicTrackSkeleton: View {
    let rowHeight: CGFloat

    var body: some View {
        VStack(spacing: DS.Space.md) {
            ForEach(0..<8, id: \.self) { _ in
                RoundedRectangle(cornerRadius: DS.Radius.chip, style: .continuous)
                    .fill(.regularMaterial)
                    .frame(height: rowHeight)
                    .overlay { ShimmerView() }
                    .clipShape(RoundedRectangle(cornerRadius: DS.Radius.chip, style: .continuous))
            }
        }
    }
}

/// Playhead scrubber shared by `NowPlayingView` and the macOS `MiniPlayerBar`.
/// Owns its own scrub state so the player's 0.5 s `elapsedSeconds` tick invalidates
/// only this subtree, not the enclosing panel or bar.
struct MusicPlaybackScrubber: View {
    enum Style {
        case fullWithTimeLabels
        case compactMacBar
    }

    let style: Style

    @Environment(MusicPlayerController.self) private var player
    @State private var scrubGeneration: MusicPlaybackLifecycle.Generation?
    @State private var scrubSeconds: Double = 0

    private var displayedSeconds: Double {
        scrubGeneration == player.scrubGeneration ? scrubSeconds : player.elapsedSeconds
    }

    var body: some View {
        switch style {
        case .fullWithTimeLabels:
            VStack(spacing: DS.Space.xs) {
                #if os(tvOS)
                ProgressView(value: displayedSeconds,
                             total: max(player.durationSeconds, 1))
                #else
                slider
                    .disabled(player.current == nil)
                #endif

                HStack {
                    Text(formatTrackDuration(seconds: displayedSeconds))
                        #if os(tvOS)
                        .accessibilityIdentifier("nowPlaying.elapsed")
                        #endif
                    Spacer()
                    Text(formatTrackDuration(seconds: player.durationSeconds))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        case .compactMacBar:
            #if os(macOS)
            slider
                .controlSize(.small)
                .accessibilityLabel("Playback position")
                .accessibilityValue(compactAccessibilityValue)
                .help("Scrub track")
            #else
            EmptyView()
            #endif
        }
    }

    #if !os(tvOS)
    private var slider: some View {
        Slider(
            value: Binding(
                get: { displayedSeconds },
                set: { scrubSeconds = $0 }
            ),
            in: 0...max(player.durationSeconds, 1)
        ) { editing in
            if editing {
                scrubSeconds = player.elapsedSeconds
                scrubGeneration = player.scrubGeneration
            } else if let generation = scrubGeneration {
                scrubGeneration = nil
                player.seek(to: scrubSeconds, ifCurrent: generation)
            }
        }
    }
    #endif

    private var compactAccessibilityValue: String {
        let current = Int(displayedSeconds)
        let duration = Int(player.durationSeconds)
        return "\(current / 60):\(String(format: "%02d", current % 60)) of \(duration / 60):\(String(format: "%02d", duration % 60))"
    }
}

/// Shared circular Close / Stop overlay button for Now Playing panels (preserves 60-pt
/// gaze targets on visionOS via `minHitSide`).
struct NowPlayingOverlayButton: View {
    let systemImage: String
    let accessibilityLabel: String
    var minHitSide: CGFloat? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .padding(DS.Space.md)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .frame(minWidth: minHitSide, minHeight: minHitSide)
        .padding(DS.Space.lg)
        .accessibilityLabel(accessibilityLabel)
    }
}
