#if DEBUG && (os(iOS) || os(tvOS))
import PMSKit
import SwiftUI

/// Exercise the real player in a full-screen cover over a generated local clip.
struct DebugPlayerFixtureView: View {
    #if os(iOS)
    private let identifier = "mobile.fixture.player"
    @State private var orientationCoordinator = MobilePlayerOrientationCoordinator()
    #else
    private let identifier = "tv.fixture.player"
    #endif

    private enum Phase {
        case preparing
        case ready(URL)
        case closed
        case failed(String)
    }

    @State private var phase: Phase = .preparing
    @State private var presentingPlayer = false

    var body: some View {
        ZStack {
            switch phase {
            case .preparing:
                ProgressView("Preparing fixture video…")
            case .ready(let url):
                Color.black
                    .ignoresSafeArea()
                    .fullScreenCover(isPresented: $presentingPlayer,
                                     onDismiss: { phase = .closed }) {
                        fixturePlayer(url: url)
                            #if os(tvOS)
                            .ignoresSafeArea()
                            #endif
                    }
            case .closed:
                VStack(spacing: 24) {
                    Text("Player closed")
                        #if os(tvOS)
                        .font(.title2)
                        #endif
                        .accessibilityIdentifier("\(identifier).closed")
                    Button("Reopen Player") {
                        phase = .preparing
                        Task { await prepare() }
                    }
                    .accessibilityIdentifier("\(identifier).reopen")
                }
            case .failed(let message):
                Text("Fixture failed: \(message)")
                    .accessibilityIdentifier("\(identifier).failed")
            }
        }
        .task { await prepare() }
    }

    @ViewBuilder
    private func fixturePlayer(url: URL) -> some View {
        let item = DebugPlayerFixtureMedia.item
        #if os(iOS)
        configuredPlayer(item: item, url: url)
            .withMobileOrientationCoordinator(orientationCoordinator)
        #else
        if DebugUITestLaunchConfiguration.playerFixtureStartsBuffering
            || DebugUITestLaunchConfiguration.playerFixtureStartsPaused
            || DebugUITestLaunchConfiguration.playerFixtureStartsFailed
            || DebugStatsFixture.scenario != nil {
            configuredPlayer(item: item, url: url)
        } else {
            CustomPlayerView(localFile: url, item: item, onClose: { presentingPlayer = false })
        }
        #endif
    }

    private func configuredPlayer(item: MediaItem, url: URL) -> CustomPlayerView {
        let identity = PlatformClientIdentity.make(clientIdentifier: "offline")
        let client = PlexClient(identity: identity)
        return CustomPlayerView(item: item, controllerFactory: {
            let controller = PlaybackController(
                item: item, sessionSource: .offline(OfflinePlaybackSession(fileURL: url)),
                identity: identity, client: client)
            let paused = DebugUITestLaunchConfiguration.playerFixtureStartsPaused
            if paused { holdPaused(controller) }
            if DebugUITestLaunchConfiguration.playerFixtureStartsBuffering {
                #if os(iOS)
                controller.transportStatus.holdForTesting(paused ? .pausedBuffering : .buffering)
                #else
                controller.transportStatus.holdForTesting(.buffering)
                #endif
            }
            #if os(tvOS)
            if DebugUITestLaunchConfiguration.playerFixtureStartsFailed {
                controller.transportStatus.holdForTesting(.failed(message: "Fixture playback failure"))
            }
            #endif
            DebugStatsFixture.seedWhenReady(controller)
            return controller
        }, onClose: { presentingPlayer = false })
    }

    /// Pause once the local item is playing so the chrome stays revealed in the paused state.
    private func holdPaused(_ controller: PlaybackController) {
        Task { @MainActor [weak controller] in
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(250))
                guard let controller else { return }
                if controller.player.currentItem?.status == .readyToPlay {
                    try? await Task.sleep(for: .milliseconds(500))
                    controller.requestPause()
                    return
                }
            }
        }
    }

    private func prepare() async {
        DebugStatsFixture.prepareLaunch()
        do {
            #if os(iOS)
            let size = DebugUITestLaunchConfiguration.playerFixtureAspect.encodedSize
            let url = try await DebugPlayerFixtureMedia.ensureVideoFile(width: size.width,
                                                                        height: size.height)
            #else
            let url = try await DebugPlayerFixtureMedia.ensureVideoFile()
            #endif
            phase = .ready(url)
            #if os(iOS)
            let delay = DebugUITestLaunchConfiguration.playerFixturePresentDelaySeconds
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            await orientationCoordinator.enterLandscapeBeforePresentationIfNeeded()
            #endif
            presentingPlayer = true
        } catch {
            phase = .failed(String(describing: error))
        }
    }
}
#endif
