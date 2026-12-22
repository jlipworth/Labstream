#if DEBUG
import AVFoundation
import Foundation
import PMSKit
import SwiftUI

/// Isolated, synthetic surface over the actual player/chrome. Live auth is never used.
struct MacPlayerFixtureView: View {
    @State private var file: URL?
    @State private var closed = false
    @State private var failed = false

    var body: some View {
        Group {
            if closed {
                Text("Fixture stopped").accessibilityIdentifier("playback.fixture.stopped")
            } else if failed {
                Text("Fixture blocked").accessibilityIdentifier("playback.fixture.blocked")
            } else if let file {
                CustomPlayerView(item: DebugPlayerFixtureMedia.item, controllerFactory: {
                    let value: PlaybackController
                    if DebugUITestLaunchConfiguration.playerFixtureRequestsConsent {
                        value = DebugPlayerFixtureMedia.consentController(item: DebugPlayerFixtureMedia.item, file: file)
                    } else {
                        let identity = PlatformClientIdentity.make(clientIdentifier: "fixture")
                        value = PlaybackController(item: DebugPlayerFixtureMedia.item,
                            sessionSource: .offline(OfflinePlaybackSession(fileURL: file)),
                            identity: identity, client: PlexClient(identity: identity), maxVideoBitrateKbps: 0)
                    }
                    DebugPlayerFixtureMedia.configure(value)
                    return value
                }, onClose: { closed = true })
            } else { ProgressView("Preparing fixture") }
        }
        .task {
            DebugStatsFixture.prepareLaunch()
            do { file = try await DebugPlayerFixtureMedia.ensureVideoFile() }
            catch { failed = true }
        }
    }
}
#endif
