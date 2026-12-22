#if DEBUG && (os(iOS) || os(tvOS) || os(visionOS))
import PMSKit
import SwiftUI

/// Exercise the real player in a full-screen cover over a generated local clip.
struct DebugPlayerFixtureView: View {
    #if os(iOS)
    private let identifier = "mobile.fixture.player"
    @State private var orientationCoordinator = MobilePlayerOrientationCoordinator()
    #elseif os(visionOS)
    private let identifier = "vision.fixture.player"
    #else
    private let identifier = "tv.fixture.player"
    @State private var advancedItem: MediaItem?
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
        #elseif os(tvOS)
        if DebugUITestLaunchConfiguration.playerFixtureHasNextEpisode {
            episodePlayer(url: url, duration: item.duration ?? 0)
        } else if DebugUITestLaunchConfiguration.playerFixtureRequestsConsent {
            CustomPlayerView(item: item, controllerFactory: {
                DebugPlayerFixtureMedia.consentController(item: item, file: url)
            }, onClose: { presentingPlayer = false })
        } else {
            standardPlayer(item: item, url: url)
        }
        #else
        standardPlayer(item: item, url: url)
        #endif
    }

    #if os(tvOS)
    /// Seed only the queue. The actual playhead drives the card, countdown and advance.
    private func episodePlayer(url: URL, duration: Int) -> some View {
        let first = MediaItem(ratingKey: "fixture-first", title: "First Episode", type: "episode",
                              duration: duration, viewOffset: max(0, duration - 25_000))
        let item = advancedItem ?? first
        return configuredPlayer(item: item, url: url, next: advancedItem == nil
            ? MediaItem(ratingKey: "fixture-next", title: "Next Episode", type: "episode", duration: duration)
            : nil, onRequestPlay: { advancedItem = $0 })
            .id(item.ratingKey)
    }
    #endif

    #if !os(iOS)
    @ViewBuilder
    private func standardPlayer(item: MediaItem, url: URL) -> some View {
        if DebugUITestLaunchConfiguration.playerFixtureStartsBuffering
            || DebugUITestLaunchConfiguration.playerFixtureStartsPaused
            || DebugUITestLaunchConfiguration.playerFixtureStartsFailed
            || DebugStatsFixture.scenario != nil {
            configuredPlayer(item: item, url: url)
        } else {
            CustomPlayerView(localFile: url, item: item, onClose: { presentingPlayer = false })
        }
    }
    #endif

    private func configuredPlayer(item: MediaItem, url: URL, next: MediaItem? = nil,
                                  onRequestPlay: ((MediaItem) -> Void)? = nil) -> CustomPlayerView {
        let identity = PlatformClientIdentity.make(clientIdentifier: "offline")
        let client = PlexClient(identity: identity)
        return CustomPlayerView(item: item, controllerFactory: {
            let controller = PlaybackController(
                item: item, sessionSource: .offline(OfflinePlaybackSession(fileURL: url)),
                identity: identity, client: client)
            DebugPlayerFixtureMedia.configure(controller)
            if let next { controller.upNext.setNextItem(next) }
            return controller
        }, onClose: { presentingPlayer = false }, onRequestPlay: onRequestPlay)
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
            #if os(tvOS)
            advancedItem = nil
            #endif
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
