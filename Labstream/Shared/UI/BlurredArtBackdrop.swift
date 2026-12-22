import SwiftUI

/// Heavily-blurred, dimmed wash of artwork behind detail and music content.
///
/// Purely decorative: a gradient scrim keeps foreground text legible and it never
/// intercepts touches or inflates the enclosing container's ideal width. Renders
/// nothing when `art` is nil or empty.
struct BlurredArtBackdrop: View {
    let art: String?

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let art, !art.isEmpty {
            // Color.clear.overlay, NOT a bare PosterImage: the 900x600 poster frame
            // is an intrinsic size, and a ZStack consulting it inflates the whole
            // page to ~900 pt on narrow windows. Zero-ideal-size + scale-to-cover +
            // clipped keeps the wash purely decorative at any window size.
            Color.clear
                .overlay {
                    GeometryReader { geo in
                        let scale = max(geo.size.width / 900, geo.size.height / 600, 1)
                        PosterImage(path: art, width: 900, height: 600, cornerRadius: 0, requestScale: 1.0,
                                    showsLoadingShimmer: false)
                            .scaleEffect(scale)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .blur(radius: 60)
                            .opacity(0.30)
                    }
                }
                .clipped()
                .overlay(
                    // A dark wash behind dark secondary labels loses the lower metadata in light mode.
                    LinearGradient(colors: [.clear, (colorScheme == .dark ? Color.black : .white).opacity(0.55)],
                                   startPoint: .top, endPoint: .bottom)
                )
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
