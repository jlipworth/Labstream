import SwiftUI

/// Compact one-line page header for Apple TV browse pages that hide the system navigation bar.
///
/// The tvOS navigation title is drawn as a large, dimmed label pinned over the top of the
/// content and stays there while the page scrolls. Pages that hide the bar
/// (`.toolbar(.hidden, for: .navigationBar)`) name themselves with this header instead, using the
/// same inset and type scale as the library grid's in-content header.
struct TVPageHeader: View {
    let title: String
    var subtitle: String?

    /// Leading/trailing page inset shared by tvOS browse grids, lists and headers.
    static let pageInset: CGFloat = 56

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.md) {
            Text(title)
                .font(.headline)
                .lineLimit(1)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Self.pageInset)
        .padding(.top, DS.Space.md)
        .padding(.bottom, DS.Space.sm)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("tv.page.header")
    }
}

extension View {
    /// The page's navigation title everywhere except Apple TV, where the page already names itself
    /// in its own content and the system bar is hidden: tvOS draws the title as a large dimmed
    /// label pinned over the content that stays put while the page scrolls.
    @ViewBuilder
    func navigationTitleHiddenOnTV(_ title: String) -> some View {
        #if os(tvOS)
        toolbar(.hidden, for: .navigationBar)
        #else
        navigationTitle(title)
        #endif
    }
}
