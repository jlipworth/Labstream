import SwiftUI
import PMSKit

/// Collapsed movie-version chooser (#108). This is distinct from the media-version picker below:
/// each row is a separate backend item/ratingKey that the grid collapsed into one logical movie.
struct DetailMovieVersionPicker: View {
    /// iPhone/iPad menus use the Body style; other platforms keep `.callout`.
    private static var labelFont: Font {
        #if os(iOS)
        .subheadline
        #else
        .callout
        #endif
    }

    let versions: [MediaItem]
    let activeVersionRatingKey: String
    @Binding var selectedVersionRatingKey: String?
    let resolvedLabels: [String: String]

    var body: some View {
        if versions.count > 1 {
            Menu {
                ForEach(Array(versions.enumerated()), id: \.element.ratingKey) { index, version in
                    Button {
                        selectedVersionRatingKey = version.ratingKey
                    } label: {
                        if version.ratingKey == activeVersionRatingKey {
                            Label(label(for: version, index: index), systemImage: "checkmark")
                        } else {
                            Text(label(for: version, index: index))
                        }
                    }
                }
            } label: {
                #if os(tvOS)
                Label("Choose Edition (\(versions.count))", systemImage: "square.stack.3d.up")
                    .font(.body)
                #else
                Label("Version: \(label(for: currentVersion, index: currentVersionIndex))",
                      systemImage: "square.stack.3d.up")
                    .font(Self.labelFont)
                    // Server-derived label, unbounded length — keep the header row
                    // one line; the dropdown shows the full text.
                    .lineLimit(1)
                    .truncationMode(.tail)
                #endif
            }
            #if os(tvOS)
            .menuStyle(.button)
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .accessibilityIdentifier("detail.edition")
            .accessibilityLabel("Choose Edition")
            .accessibilityValue(label(for: currentVersion, index: currentVersionIndex))
            #else
            .menuStyle(.borderlessButton)
            #if os(iOS)
            // Neutral (monochrome) label on iOS — a borderless menu otherwise inherits
            // the amber app accent, which piles onto the "all yellow" detail chrome.
            .tint(.primary)
            #endif
            #endif
        }
    }

    private var currentVersion: MediaItem {
        versions.first { $0.ratingKey == activeVersionRatingKey } ?? versions[0]
    }

    private var currentVersionIndex: Int {
        versions.firstIndex { $0.ratingKey == activeVersionRatingKey } ?? 0
    }

    /// Prefer the per-version metadata fetch label; fall back to whatever the collapsed grid
    /// payload carried; then use a stable ordinal so duplicate-title versions remain distinct.
    private func label(for version: MediaItem, index: Int) -> String {
        if let resolved = resolvedLabels[version.ratingKey], !resolved.isEmpty {
            return resolved
        }
        if let media = version.media?.first {
            let label = MediaVersionLabel.versionLabel(for: media)
            if label != "Version" { return label }
        }
        return "Version \(index + 1)"
    }
}

/// In-item media-version chooser. These are multiple `Media` entries inside one backend item,
/// e.g. 4K vs 1080p files under the same ratingKey.
struct DetailMediaVersionPicker: View {
    /// iPhone/iPad menus use the Body style; other platforms keep `.callout`.
    private static var labelFont: Font {
        #if os(iOS)
        .subheadline
        #else
        .callout
        #endif
    }

    let media: [Media]?
    @Binding var selectedMediaIndex: Int

    var body: some View {
        if let media, media.count > 1 {
            Menu {
                ForEach(Array(media.enumerated()), id: \.element.id) { index, item in
                    Button {
                        selectedMediaIndex = index
                    } label: {
                        if index == selectedMediaIndex {
                            Label(MediaVersionLabel.versionLabel(for: item), systemImage: "checkmark")
                        } else {
                            Text(MediaVersionLabel.versionLabel(for: item))
                        }
                    }
                }
            } label: {
                #if os(tvOS)
                Label("Choose File (\(media.count))", systemImage: "rectangle.stack.badge.play")
                    .font(.body)
                #else
                Label("Version: \(MediaVersionLabel.versionLabel(for: media[safe: selectedMediaIndex] ?? media[0]))",
                      systemImage: "rectangle.stack.badge.play")
                    .font(Self.labelFont)
                    .lineLimit(1)
                    .truncationMode(.tail)
                #endif
            }
            #if os(tvOS)
            .menuStyle(.button)
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .accessibilityIdentifier("detail.file")
            .accessibilityLabel("Choose File")
            .accessibilityValue(MediaVersionLabel.versionLabel(for: media[safe: selectedMediaIndex] ?? media[0]))
            #else
            .menuStyle(.borderlessButton)
            #if os(iOS)
            .tint(.primary)
            #endif
            #endif
        }
    }
}
