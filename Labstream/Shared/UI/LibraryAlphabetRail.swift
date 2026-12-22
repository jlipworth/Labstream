import SwiftUI
import PMSKit
import Observation

/// Video and music grids share the same sparse offsets. Reveal a placeholder immediately,
/// then re-anchor only if this is still the user's latest selection in the same listing.
@MainActor
@Observable
final class LibraryAlphabetJump {
    @ObservationIgnored private(set) var loadTask: Task<Void, Never>?
    private(set) var focusOffset: Int?

    func cancel() {
        loadTask?.cancel()
        loadTask = nil
        focusOffset = nil
    }

    func select(_ offset: Int, paging: LibraryPagingModel, source: LibraryPagingSource,
                isCurrent: @escaping @MainActor () -> Bool,
                reveal: @escaping @MainActor (Int) -> Void) {
        cancel()
        guard paging.slots.indices.contains(offset), isCurrent() else { return }
        let loaded = paging.isLoaded(at: offset)
        if loaded { focusOffset = offset }
        reveal(offset)
        guard !loaded else { return }
        loadTask = Task { [weak self] in
            await paging.loadPage(containing: offset, source: source, isCurrent: isCurrent)
            guard let self, !Task.isCancelled else { return }
            self.loadTask = nil
            // Only the selected page's own success may request focus. A later
            // scroll-prefetch after a failed jump must not claim the remote.
            guard isCurrent(), paging.isLoaded(at: offset) else { return }
            self.focusOffset = offset
            reveal(offset)
        }
    }
}

#if os(tvOS)
/// A lazy grid can scroll to a placeholder before its focusable link exists.
/// The picker can also restore focus to Jump after a first write to a visible card.
struct TVAlphabetJumpFocus: ViewModifier {
    let jump: LibraryAlphabetJump
    let index: Int
    let loaded: Bool
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        let requested = loaded && jump.focusOffset == index
        content
            .focused($focused)
            .task(id: requested) {
                guard requested else { return }
                // Leaving Jump, including a successful handoff, cancels the request.
                // Retry only while the picker is still returning control to the grid.
                await Task.yield()
                for _ in 0..<6 {
                    guard !Task.isCancelled, jump.focusOffset == index else { return }
                    focused = true
                    do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                }
                guard !Task.isCancelled, jump.focusOffset == index else { return }
                jump.cancel()
            }
    }
}
#endif

#if os(visionOS) || os(tvOS)
/// Focus/gaze-friendly replacement for the persistent edge index on spatial and television
/// platforms. The popover keeps all available buckets close while the button makes jumping an
/// intentional browse action instead of permanent chrome over the poster grid.
struct LibraryAlphabetJumpButton: View {
    let entries: [AlphabetBucket]
    let jump: LibraryAlphabetJump
    let onPick: (AlphabetBucket) -> Void

    @State private var isPresented = false
    #if os(tvOS)
    @State private var selectedEntry: AlphabetBucket?
    @FocusState private var buttonFocused: Bool
    #endif
    private var cellSide: CGFloat {
        #if os(tvOS)
        100
        #else
        44
        #endif
    }

    private let columnCount = 6

    private var columns: [GridItem] {
        Array(repeating: GridItem(.fixed(cellSide), spacing: gridSpacing), count: columnCount)
    }

    private var gridSpacing: CGFloat {
        #if os(tvOS)
        DS.Space.lg
        #else
        DS.Space.sm
        #endif
    }

    var body: some View {
        Button {
            jump.cancel()
            isPresented = true
        } label: {
            Label("Jump", systemImage: "textformat.abc")
                .font(.callout)
        }
        .buttonStyle(.bordered)
        #if os(tvOS)
        .controlSize(.small)
        #endif
        .accessibilityLabel("Jump through library")
        #if os(tvOS)
        .focused($buttonFocused)
        .onChange(of: buttonFocused) { _, focused in
            // After the picker closes, focus rests on Jump until the destination
            // loads. Leaving it with the remote supersedes the pending request.
            if !focused { jump.cancel() }
        }
        .fullScreenCover(isPresented: $isPresented, onDismiss: {
            // Wait for the grid to own focus again. Back makes no selection.
            guard let selectedEntry else { return }
            self.selectedEntry = nil
            onPick(selectedEntry)
        }) {
            tvJumpPicker
        }
        #else
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            jumpPickerContent
            .padding(popoverPadding)
            .frame(width: popoverWidth)
        }
        #endif
    }

    private var jumpPickerContent: some View {
        VStack(alignment: .leading, spacing: DS.Space.md) {
            Text("Jump to")
                .font(.headline)

            LazyVGrid(columns: columns, spacing: gridSpacing) {
                ForEach(entries, id: \.display) { entry in
                    Button {
                        isPresented = false
                        #if os(tvOS)
                        selectedEntry = entry
                        #else
                        onPick(entry)
                        #endif
                    } label: {
                        Text(entry.display)
                            .font(jumpCellFont)
                            .frame(width: cellLabelSide, height: cellLabelSide)
                    }
                    .buttonStyle(.bordered)
                    #if os(tvOS)
                    .controlSize(.small)
                    #endif
                    .accessibilityLabel("Jump to \(entry.display)")
                }
            }
        }
    }

    #if os(tvOS)
    private var tvJumpPicker: some View {
        jumpPickerContent
            .padding(DS.Space.xxl)
            .frame(width: popoverWidth)
            .background(Color.black.opacity(0.88),
                        in: RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                    .strokeBorder(.white.opacity(0.12), lineWidth: 1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.opacity(0.45).ignoresSafeArea())
            .onExitCommand { isPresented = false }
    }
    #endif

    private var jumpCellFont: Font {
        #if os(tvOS)
        .body.weight(.semibold).monospaced()
        #else
        .callout.weight(.semibold).monospaced()
        #endif
    }

    private var cellLabelSide: CGFloat {
        #if os(tvOS)
        36
        #else
        28
        #endif
    }

    private var popoverPadding: CGFloat {
        #if os(tvOS)
        DS.Space.xl
        #else
        DS.Space.lg
        #endif
    }

    private var popoverWidth: CGFloat {
        #if os(tvOS)
        780
        #else
        340
        #endif
    }
}
#endif

#if !os(visionOS) && !os(tvOS)
/// The trailing A–Z jump rail shared by the movies/TV `LibraryGridView` and the music
/// `MusicPagedGrid` (#96, #111). Each entry scrolls the grid to the first item under that
/// character; the offset math lives in `AlphabetBucket`, so every backend's rail jumps to
/// the same place. Extracted from `LibraryGridView` so the music grids reuse it verbatim.
///
/// SwiftUI 26's native `.sectionIndexLabel` / `.listSectionIndexVisibility` is the
/// long-term ideal for `List`/`Section` content, but these browse surfaces are paged
/// `LazyVGrid`s. Until the grids move to a native sectioned container, keep this custom
/// control visually close to UIKit's section index on iOS/iPadOS: a compact trailing
/// stack of secondary glyphs with just enough backing/outline to read over posters.
///
/// A full A–Z+# rail is taller than iPhone landscape or a short iPad Split View pane,
/// so the rail thins itself (every 2nd/3rd/4th bucket) until it fits the height it's
/// offered instead of clipping the ends off-screen unreachably.
struct LibraryAlphabetRail: View {
    let entries: [AlphabetBucket]
    let onPick: (AlphabetBucket) -> Void

    /// Extra trailing room compact grids should reserve when the rail is visible.
    /// The iOS rail is intentionally narrow like a native table section index.
    static let compactGridTrailingReservation: CGFloat = 30

    /// Extra trailing room any other (regular-width) grid must reserve so its last column
    /// clears the rail. The rail's footprint from the trailing safe edge is the compact grid's
    /// 12-pt inset plus its reservation; a grid whose own padding already covers part of that
    /// reserves only the remainder. The rail is laid out inside the safe area, so the iOS 27.1
    /// vertical bar's trailing inset is already excluded and needs no extra term here.
    static func regularGridTrailingReservation(pagePadding: CGFloat) -> CGFloat {
        max(0, 12 + compactGridTrailingReservation - pagePadding)
    }

    var body: some View {
        ViewThatFits(in: .vertical) {
            railColumn(thinning: 1)
            railColumn(thinning: 2)
            railColumn(thinning: 3)
            railColumn(thinning: 4)
        }
    }

    private func railColumn(thinning step: Int) -> some View {
        let shown = stride(from: 0, to: entries.count, by: step).map { entries[$0] }
        return AlphabetRailColumn(entries: shown, onPick: onPick)
    }
}

/// One concrete rail column (a specific thinning level). Owns the drag-to-scrub
/// state so each `ViewThatFits` candidate maps finger position against its own rows.
private struct AlphabetRailColumn: View {
    let entries: [AlphabetBucket]
    let onPick: (AlphabetBucket) -> Void

    /// Last bucket index delivered during an active scrub — dedupes onChanged spam.
    @State private var scrubIndex: Int?
    /// Visual feedback for the current tap/scrub target. The rail is otherwise too
    /// easy to lose against poster art, and drag scrubbing should show what will jump.
    @State private var activeDisplay: String?
    @State private var clearActiveTask: Task<Void, Never>?

    /// Row geometry shared by layout and the scrub math, mirroring the compact native table index.
    private let rowHeight: CGFloat = 18
    private let rowSpacing: CGFloat = 1
    private let verticalPadding: CGFloat = 5
    private let horizontalPadding: CGFloat = 3
    private let labelWidth: CGFloat = 24
    private let activeCornerRadius: CGFloat = 6
    private let activeFillOpacity: Double = 0.16
    private let activeStrokeOpacity: Double = 0.36
    private let calloutSize: CGFloat = 48
    private let calloutOffsetX: CGFloat = -56

    var body: some View {
        VStack(spacing: rowSpacing) {
            ForEach(entries, id: \.display) { entry in
                Button {
                    pick(entry, clearsAfterDelay: true)
                } label: {
                    Text(entry.display)
                        .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                        .monospaced()
                        .foregroundStyle(labelForeground)
                        .frame(width: labelWidth, height: rowHeight)
                        .background {
                            if activeDisplay == entry.display {
                                RoundedRectangle(cornerRadius: activeCornerRadius, style: .continuous)
                                    .fill(.tint.opacity(activeFillOpacity))
                            }
                        }
                        .overlay {
                            if activeDisplay == entry.display {
                                RoundedRectangle(cornerRadius: activeCornerRadius, style: .continuous)
                                    .strokeBorder(.tint.opacity(activeStrokeOpacity), lineWidth: 1)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Jump to \(entry.display)")
            }
        }
        .padding(.vertical, verticalPadding)
        .padding(.horizontal, horizontalPadding)
        .railBackdrop()
        .overlay(alignment: .leading) {
            if let activeDisplay {
                selectedLetterCallout(activeDisplay)
                    .offset(x: calloutOffsetX)
                    .transition(.scale(scale: 0.86).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .animation(.snappy(duration: 0.16), value: activeDisplay)
        #if os(iOS)
        // Section-index scrub: the rows are precise enough for a pointer but not a
        // fingertip, so a drag anywhere on the strip sweeps through buckets
        // UITableView-style. simultaneousGesture keeps plain taps on the
        // per-letter buttons working.
        .simultaneousGesture(
            DragGesture(minimumDistance: 3)
                .onChanged { value in
                    let pitch = rowHeight + rowSpacing
                    let raw = Int((value.location.y - verticalPadding) / pitch)
                    let index = min(max(raw, 0), entries.count - 1)
                    guard index != scrubIndex else { return }
                    scrubIndex = index
                    pick(entries[index], clearsAfterDelay: false)
                }
                .onEnded { _ in
                    scrubIndex = nil
                    clearActiveSoon()
                }
        )
        #endif
        .onDisappear {
            clearActiveTask?.cancel()
            clearActiveTask = nil
        }
    }

    /// Letters are the secondary label on iPhone/iPad (where amber means "selected" only,
    /// which here is the active letter's highlight). macOS keeps its authored accent letters.
    private var labelForeground: AnyShapeStyle {
        #if os(macOS)
        AnyShapeStyle(.tint)
        #else
        AnyShapeStyle(.secondary)
        #endif
    }

    /// Callout and backdrop outlines: neutral on iPhone/iPad (amber = selected only), the
    /// authored accent outline on macOS.
    fileprivate static var outlineStyle: AnyShapeStyle {
        #if os(iOS)
        AnyShapeStyle(.secondary)
        #else
        AnyShapeStyle(.tint)
        #endif
    }

    private func selectedLetterCallout(_ display: String) -> some View {
        Text(display)
            .font(.title3.weight(.bold))
            .monospaced()
            .foregroundStyle(.primary)
            .frame(width: calloutSize, height: calloutSize)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: calloutSize / 3, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: calloutSize / 3, style: .continuous)
                    .strokeBorder(Self.outlineStyle.opacity(0.32), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    }

    private func pick(_ entry: AlphabetBucket, clearsAfterDelay: Bool) {
        clearActiveTask?.cancel()
        activeDisplay = entry.display
        onPick(entry)
        if clearsAfterDelay {
            clearActiveSoon()
        }
    }

    private func clearActiveSoon() {
        clearActiveTask?.cancel()
        clearActiveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled else { return }
            activeDisplay = nil
            clearActiveTask = nil
        }
    }
}

private extension View {
    func railBackdrop() -> some View {
        // Native iOS section indexes float lightly over table/list content, but this
        // grid sits on busy poster art; a faint material + outline keeps the index
        // discoverable without going back to the old heavy glass-button rail.
        background(.thinMaterial, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(AlphabetRailColumn.outlineStyle.opacity(0.24), lineWidth: 0.75)
            }
            .contentShape(Rectangle())
    }
}
#endif
