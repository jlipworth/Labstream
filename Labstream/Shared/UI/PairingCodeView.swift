import PMSKit
import SwiftUI

enum PairingCodeActionPolicy: Equatable {
    case copyOnly
    case copyAndOpen(URL)

    enum BrowserCopyFeedbackPlacement: Equatable {
        case none
        case copyButton
        case inlineBelowInstructions
    }

    static func browserHandoff(for backend: MediaBackendID) -> PairingCodeActionPolicy {
        switch backend {
        case .plex: .copyAndOpen(URL(string: "https://plex.tv/link")!)
        case .jellyfin: .copyOnly
        case .emby: .copyAndOpen(URL(string: "https://emby.media/pin.html")!)
        }
    }

    static func browserCopyFeedbackPlacement(for backend: MediaBackendID) -> BrowserCopyFeedbackPlacement {
        switch backend {
        case .plex: .copyButton
        case .jellyfin: .none
        case .emby: .inlineBelowInstructions
        }
    }

    /// Executes the browser handoff contract for `backend`, copying before opening when a
    /// browser link exists and returning where copy feedback should appear.
    @discardableResult
    static func performBrowserHandoff(
        for backend: MediaBackendID,
        copy: () -> Void,
        open: (URL) -> Void
    ) -> BrowserCopyFeedbackPlacement {
        guard case .copyAndOpen(let url) = browserHandoff(for: backend) else {
            return .none
        }
        copy()
        open(url)
        return browserCopyFeedbackPlacement(for: backend)
    }
}

/// Shared glass pairing-code presentation for Plex link, Jellyfin Quick Connect,
/// and Emby Connect PIN flows.
struct PairingCodeCells: View {
    let code: String
    let width: CGFloat
    let height: CGFloat
    let fontSize: CGFloat
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    /// Compact phones and native Mac login panels can't fit the authored cell geometry
    /// (six 64-pt Quick Connect cells + gaps = 444 pt) without feeling oversized, so
    /// the whole cell scales down as a unit; regular width keeps the visionOS/iPad
    /// sizes untouched.
    private var scale: CGFloat {
        #if os(iOS)
        horizontalSizeClass == .compact ? 0.62 : 1
        #elseif os(macOS)
        0.72
        #else
        1
        #endif
    }

    private var cellSpacing: CGFloat {
        scale < 1 ? DS.Space.sm : DS.Space.md
    }

    private var cellShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: DS.Radius.poster * scale, style: .continuous)
    }

    var body: some View {
        HStack(spacing: cellSpacing) {
            ForEach(Array(code.enumerated()), id: \.offset) { _, character in
                Text(String(character))
                    .font(.system(size: fontSize * scale, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .frame(width: width * scale, height: height * scale)
                    .background(.thinMaterial, in: cellShape)
                    .overlay(cellShape.strokeBorder(.primary.opacity(0.10), lineWidth: 0.5))
            }
        }
        .padding(.vertical, DS.Space.xs)
    }
}

/// Shared "enter this code / waiting for authorization" screen used by device-friendly
/// backend pairing-code flows. Callers provide backend-specific instructions and fallback action.
struct PairingCodeView<Header: View>: View {
    let code: String
    let cellWidth: CGFloat
    let cellHeight: CGFloat
    let fontSize: CGFloat
    let fallbackTitle: String?
    let onFallback: (() -> Void)?
    let backendName: String
    private let header: (@escaping () -> Void) -> Header
    @State private var copied = false

    init(code: String,
         cellWidth: CGFloat = 64,
         cellHeight: CGFloat = 82,
         fontSize: CGFloat = 44,
         backendName: String,
         fallbackTitle: String? = nil,
         onFallback: (() -> Void)? = nil,
         @ViewBuilder header: @escaping (@escaping () -> Void) -> Header) {
        self.code = code
        self.cellWidth = cellWidth
        self.cellHeight = cellHeight
        self.fontSize = fontSize
        self.backendName = backendName
        self.fallbackTitle = fallbackTitle
        self.onFallback = onFallback
        self.header = header
    }

    init(code: String,
         cellWidth: CGFloat = 64,
         cellHeight: CGFloat = 82,
         fontSize: CGFloat = 44,
         backendName: String,
         fallbackTitle: String? = nil,
         onFallback: (() -> Void)? = nil,
         @ViewBuilder header: @escaping () -> Header) {
        self.init(code: code,
                  cellWidth: cellWidth,
                  cellHeight: cellHeight,
                  fontSize: fontSize,
                  backendName: backendName,
                  fallbackTitle: fallbackTitle,
                  onFallback: onFallback,
                  header: { _ in header() })
    }

    var body: some View {
        VStack(spacing: DS.Space.lg) {
            header(copyCode)

            PairingCodeCells(code: code, width: cellWidth, height: cellHeight, fontSize: fontSize)

            #if !os(tvOS)
            Button {
                copyCode()
            } label: {
                Label(copied ? "Code copied" : "Copy code",
                      systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .labstreamGlassButtonStyle()
            .accessibilityLabel("Copy \(backendName) pairing code")
            .accessibilityHint("Copies the displayed short code for five minutes")
            #endif

            HStack(spacing: DS.Space.sm) {
                ProgressView()
                Text("Waiting for authorization…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if let fallbackTitle, let onFallback {
                Button(fallbackTitle, action: onFallback)
                    .labstreamGlassButtonStyle()
                    #if os(macOS)
                    .controlSize(.regular)
                    #endif
            }
        }
    }

    private func copyCode() {
        PlatformPasteboard.copyPairingCode(code)
        copied = true
        PlatformAccessibility.announce("Code copied")
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }
}
