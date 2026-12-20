import SwiftUI

/// Shared horizontal media rail container preserving visionOS gaze hit targets
/// (`contentMargins` via `.mediaRailScrollStyle`), iOS Duo viewport measurement and
/// scroll-anchor continuity (`.railViewportWidth` / `.railScrollAnchor`), and tvOS
/// whole-rail focus routing (`.focusSection()`).
struct MediaRailContainer<Content: View>: View {
    let title: String?
    let destination: RailViewAllDestination?
    let sectionSpacing: CGFloat?
    let itemSpacing: CGFloat?
    let alignment: VerticalAlignment
    let verticalPadding: CGFloat
    let tracksScrollAnchor: Bool
    let scrollAccessibilityIdentifier: String?
    let fixedHeight: ((CGFloat?) -> CGFloat?)?
    @ViewBuilder let content: (CGFloat?) -> Content

    @Environment(\.labstreamCompactWidth) private var compactWidth
    @State private var railViewportWidth: CGFloat?
    @State private var firstVisibleItemID: String?

    init(title: String? = nil,
         destination: RailViewAllDestination? = nil,
         sectionSpacing: CGFloat? = nil,
         itemSpacing: CGFloat? = nil,
         alignment: VerticalAlignment = .center,
         verticalPadding: CGFloat = DS.Space.sm,
         tracksScrollAnchor: Bool = true,
         scrollAccessibilityIdentifier: String? = nil,
         fixedHeight: ((CGFloat?) -> CGFloat?)? = nil,
         @ViewBuilder content: @escaping (CGFloat?) -> Content) {
        self.title = title
        self.destination = destination
        self.sectionSpacing = sectionSpacing
        self.itemSpacing = itemSpacing
        self.alignment = alignment
        self.verticalPadding = verticalPadding
        self.tracksScrollAnchor = tracksScrollAnchor
        self.scrollAccessibilityIdentifier = scrollAccessibilityIdentifier
        self.fixedHeight = fixedHeight
        self.content = content
    }

    private var resolvedSectionSpacing: CGFloat {
        sectionSpacing ?? (compactWidth ? DS.Space.sm : DS.Space.lg)
    }

    private var resolvedItemSpacing: CGFloat {
        itemSpacing ?? (compactWidth ? DS.Space.md : DS.Space.xl)
    }

    private var horizontalMargin: CGFloat {
        DS.Scroll.railHorizontalMargin(compact: compactWidth)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: resolvedSectionSpacing) {
            if let title {
                RailSectionHeader(title: title, destination: destination)
            }

            railScroll
        }
    }

    @ViewBuilder
    private var railScroll: some View {
        let scroll = ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: alignment, spacing: resolvedItemSpacing) {
                content(railViewportWidth)
            }
            .railScrollTargetLayout()
            .frame(height: fixedHeight?(railViewportWidth), alignment: .top)
            .padding(.vertical, verticalPadding)
        }
        // contentMargins, not .padding on the lazy content — keeps the inset out of the
        // cards' own geometry (see docs/DEVELOPMENT.md gaze-routing invariant).
        .mediaRailScrollStyle(horizontalMargin: horizontalMargin)
        .railViewportWidth($railViewportWidth)

        if let scrollAccessibilityIdentifier {
            anchored(scroll)
                .accessibilityIdentifier(scrollAccessibilityIdentifier)
                #if os(tvOS)
                .focusSection()
                #endif
        } else {
            anchored(scroll)
                #if os(tvOS)
                .focusSection()
                #endif
        }
    }

    @ViewBuilder
    private func anchored<V: View>(_ view: V) -> some View {
        if tracksScrollAnchor {
            view.railScrollAnchor($firstVisibleItemID)
        } else {
            view
        }
    }
}
