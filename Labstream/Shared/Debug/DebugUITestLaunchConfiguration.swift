#if DEBUG
import Foundation
import PMSKit

/// Production-isolated launch configuration for deterministic agent and UI-test runs.
///
/// `--ui-testing` opens a signed-out app, the player over a generated clip, or the offline launch
/// screen, without a server. Browsing always uses a real one: see `DebugFixtureServerSession`, which
/// also enables the capture routes below. Release builds cannot see this type.
@MainActor
enum DebugUITestLaunchConfiguration {
    nonisolated static let enabledFlag = "--ui-testing"
    nonisolated static let backendFlag = "--ui-testing-backend"
    nonisolated static let fixtureFlag = "--ui-testing-fixture"
    nonisolated static let downloadCompositionEvidenceFlag = "--ui-testing-download-composition-evidence"

    nonisolated static var isEnabled: Bool {
        isEnabled(in: ProcessInfo.processInfo.arguments)
    }

    /// Capture routes for a fixture-server launch: select a tab (`home`, `libraries`, `search`,
    /// `music`, `offline`, or `settings` on iPhone and iPad), open a library, film or show by its
    /// exact title, or seed the Search query. Nothing deep-links to these screens and simulator taps
    /// are not scriptable everywhere, so these make folded/appResize and layout captures possible.
    nonisolated static let initialTabFlag = "--ui-testing-initial-tab"
    nonisolated static let openLibraryFlag = "--ui-testing-open-library"
    nonisolated static let searchQueryFlag = "--ui-testing-search-query"
    nonisolated static let openItemFlag = "--ui-testing-open-item"

    nonisolated static func argumentValue(_ flag: String, in arguments: [String]) -> String? {
        guard isEnabled(in: arguments) || DebugFixtureServerSession(arguments: arguments) != nil else { return nil }
        return DebugLaunchArguments.value(after: flag, in: arguments)
    }

    private static func routeValue(_ flag: String) -> String? {
        guard DebugFixtureServerSession.current != nil else { return nil }
        return argumentValue(flag, in: ProcessInfo.processInfo.arguments)
    }

    /// The evidence runners pass this so the first-run library picker does not cover the screen.
    static var isScreenCapture: Bool {
        DebugFixtureServerSession.current != nil && ProcessInfo.processInfo.arguments.contains("--ui-testing-capture")
    }

    nonisolated static let keepPlayerControlsFlag = "--ui-testing-keep-player-controls"

    /// The player's controls stay up instead of hiding after five seconds. XCTest can wait a minute
    /// around every tap, so a test that taps them cannot count on reaching them in time (#704).
    nonisolated static let keepsPlayerControls = ProcessInfo.processInfo.arguments.contains(keepPlayerControlsFlag)

    static var initialTab: String? { routeValue(initialTabFlag) }
    static var initialLibraryTitle: String? { routeValue(openLibraryFlag) }
    static var initialSearchQuery: String? { routeValue(searchQueryFlag) }

    static var initialBackend: MediaBackendKind? {
        initialBackend(in: ProcessInfo.processInfo.arguments)
    }

    nonisolated static func isEnabled(in arguments: [String]) -> Bool {
        arguments.contains(enabledFlag)
    }

    nonisolated static func initialBackend(in arguments: [String]) -> MediaBackendKind? {
        guard isEnabled(in: arguments) else { return nil }
        guard let raw = DebugLaunchArguments.value(after: backendFlag, in: arguments) else { return .plex }
        return MediaBackendKind(rawValue: raw) ?? .plex
    }

    /// Deterministic launch surfaces for UI tests that need no server.
    enum FixtureKind: String {
        /// The shared custom player over a generated local file (all simulators and macOS dev
        /// identities).
        case player
        /// Restricted cold-launch Offline surface (banner + Offline library) without a
        /// reachable server. Not available on tvOS, which has no Offline surface.
        case offline
    }

    static let fixtureKind: FixtureKind? = fixtureKind(in: ProcessInfo.processInfo.arguments)

    nonisolated static func fixtureKind(in arguments: [String]) -> FixtureKind? {
        guard isEnabled(in: arguments),
              let raw = DebugLaunchArguments.value(after: fixtureFlag, in: arguments) else { return nil }
        return FixtureKind(rawValue: raw)
    }

    /// Opt-in launch marker used by the TV UI smoke to prove that the streaming-only
    /// composition path reached first render. Requiring both flags keeps test evidence out of
    /// ordinary Debug launches just like the fixture catalog itself.
    static var requestsDownloadCompositionEvidence: Bool {
        isEnabled && ProcessInfo.processInfo.arguments.contains(downloadCompositionEvidenceFlag)
    }

    /// Player-fixture variant: pins the controller's transport status in `.buffering` (or
    /// `.pausedBuffering` with the paused flag on iPhone/iPad) through the real presentation
    /// timing, so the spinner and escalated card can be reviewed deterministically (TVUI-025).
    static var playerFixtureStartsBuffering: Bool {
        fixtureKind == .player && ProcessInfo.processInfo.arguments.contains("--ui-testing-player-buffering")
    }

    nonisolated static let playerSkipMarkerFlag = "--ui-testing-player-skip-marker"
    nonisolated static let playerFailedFlag = "--ui-testing-player-failed"

    /// Player-fixture variant: the fixture item carries an intro marker spanning almost the
    /// whole clip, so the Skip Intro affordance is on screen for remote-focus coverage.
    nonisolated static var playerFixtureShowsSkipMarker: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        return fixtureKind(in: arguments) == .player && arguments.contains(playerSkipMarkerFlag)
    }

    /// Player-fixture variant: pins the transport status in `.failed` so the failure card
    /// (Retry / Close / Report a problem) is on screen for remote-focus coverage.
    static var playerFixtureStartsFailed: Bool {
        fixtureKind == .player && ProcessInfo.processInfo.arguments.contains(playerFailedFlag)
    }

    #if os(tvOS)
    /// Player-fixture variant: disables every control in an open player menu, which holds the
    /// "menu open, nothing focused" state that a real menu only passes through (#668).
    static var playerFixtureMenusRefuseFocus: Bool {
        fixtureKind == .player
            && ProcessInfo.processInfo.arguments.contains("--ui-testing-player-menu-unfocused")
    }
    #endif

    #if os(tvOS) || os(macOS)
    static var playerFixtureRequestsConsent: Bool {
        fixtureKind == .player && ProcessInfo.processInfo.arguments.contains("--ui-testing-player-consent")
    }
    #endif

    #if os(tvOS)
    static var playerFixtureHasNextEpisode: Bool {
        fixtureKind == .player && ProcessInfo.processInfo.arguments.contains("--ui-testing-player-up-next")
    }
    #endif

    /// Mobile player-fixture source aspect (#258). Each value maps to an even encoded size of the
    /// synthetic local clip so chrome geometry can be compared across source aspects.
    enum PlayerFixtureAspect: String, CaseIterable {
        case widescreen = "16x9"
        case scope = "239x100"
        case academy = "4x3"

        var encodedSize: (width: Int, height: Int) {
            switch self {
            case .widescreen: (1280, 720)
            case .scope: (1280, 536)
            case .academy: (960, 720)
            }
        }
    }

    nonisolated static let playerAspectFlag = "--ui-testing-player-aspect"
    nonisolated static let playerPausedFlag = "--ui-testing-player-paused"
    nonisolated static let playerGeometryFlag = "--ui-testing-player-geometry"
    nonisolated static let playerAllMenusFlag = "--ui-testing-player-all-menus"
    nonisolated static let playerPresentDelayFlag = "--ui-testing-player-present-delay"

    /// Seconds the player fixture waits before presenting the player (default 0). A host-side
    /// `devicectl device appResize` session can only start while the app is portrait and
    /// frontmost, so the iPhone Duo resize proxy starts it during this window, before the player
    /// applies its landscape lock.
    nonisolated static func playerFixturePresentDelaySeconds(in arguments: [String]) -> Int {
        guard fixtureKind(in: arguments) == .player,
              let seconds = DebugLaunchArguments.intValue(after: playerPresentDelayFlag, in: arguments) else { return 0 }
        return min(max(seconds, 0), 60)
    }

    static var playerFixturePresentDelaySeconds: Int {
        playerFixturePresentDelaySeconds(in: ProcessInfo.processInfo.arguments)
    }

    nonisolated static func playerFixtureAspect(in arguments: [String]) -> PlayerFixtureAspect {
        guard fixtureKind(in: arguments) == .player,
              let raw = DebugLaunchArguments.value(after: playerAspectFlag, in: arguments) else { return .widescreen }
        return PlayerFixtureAspect(rawValue: raw) ?? .widescreen
    }

    static var playerFixtureAspect: PlayerFixtureAspect {
        playerFixtureAspect(in: ProcessInfo.processInfo.arguments)
    }

    /// Holds the fixture paused once playback is ready, so the chrome stays visible in one
    /// deterministic state for geometry comparison (iPhone/iPad and tvOS).
    static var playerFixtureStartsPaused: Bool {
        fixtureKind == .player && ProcessInfo.processInfo.arguments.contains(playerPausedFlag)
    }

    /// Debug-only privacy-safe chrome/video geometry log (labels and frames only). Requires the
    /// UI-testing flag, so ordinary Debug launches stay quiet.
    static var logsPlayerGeometry: Bool {
        isEnabled && ProcessInfo.processInfo.arguments.contains(playerGeometryFlag)
    }

    /// Player-fixture variant: offers the Quality menu even though a local file cannot reopen a
    /// stream, so the fixture can hold the full streaming menu set (the widest bottom row).
    static var playerFixtureShowsAllMenus: Bool {
        fixtureKind == .player && ProcessInfo.processInfo.arguments.contains(playerAllMenusFlag)
    }

    /// Shared capture route, applied once when the authenticated shell appears on every product.
    /// Settings presentation stays platform-owned (the compact iPhone shell uses a sheet), and
    /// tvOS has no Offline destination, so neither is routed here.
    static func applySharedCaptureRoute(to navigation: RootNavigationCoordinator, runtime: AppRuntime) async {
        if let raw = initialTab,
           let destination = AppDestination.allCases.first(where: { "\($0)" == raw }),
           destination != .settings {
            #if os(tvOS)
            if destination != .offline { navigation.selection = destination }
            #else
            navigation.selection = destination
            #endif
        }
        guard initialLibraryTitle != nil || routeValue(openItemFlag) != nil else { return }
        let appModel = runtime.appModel
        guard let libraries = try? await runtime.libraryCatalogRepository.catalog(appModel: appModel).descriptors
        else { return }
        #if !os(macOS)
        // On Mac the selected sidebar library is the root of the stack: see `MacRootShell`.
        if let title = initialLibraryTitle, let library = libraries.first(where: { $0.title == title }) {
            navigation.selection = .libraries
            navigation.librariesPath.append(LibraryGridSource(catalog: library))
        }
        #endif
        if let title = routeValue(openItemFlag),
           let item = await item(titled: title, libraries: libraries, appModel: appModel) {
            navigation.selection = .home
            navigation.homePath.append(item)
        }
    }

    private static func item(titled title: String, libraries: [LibraryCatalogDescriptor],
                             appModel: AppModel) async -> MediaItem? {
        let hubs: [Hub]?
        if appModel.activeBackend == .plex {
            hubs = try? await PlexBrowseService(appModel: appModel).search(query: title)
        } else {
            hubs = try? await MediaBrowserBrowseService(backend: appModel.activeBackend, appModel: appModel)
                .searchResults(query: title, views: libraries.compactMap(\.mediaBrowserLink))
                .groups.flatMap(\.hubs)
        }
        return hubs?.flatMap(\.metadata).first { $0.title == title }
    }

    static func configure(appModel: AppModel, bootstrap: SessionBootstrap) {
        guard let initialBackend else { return }
        appModel.activeBackend = initialBackend
        bootstrap.didStartRestore = true
        bootstrap.isRestoring = false
    }
}
#endif
