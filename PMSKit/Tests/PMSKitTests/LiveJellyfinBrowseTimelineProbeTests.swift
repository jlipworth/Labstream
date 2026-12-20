import Foundation
import Testing
@testable import PMSKit

/// Secret-gated Phase 3D/4A proof against a real Jellyfin server.
///
/// Timeline acceptance MUTATES a TEST ACCOUNT resume point. A PASS requires explicit write opt-in,
/// a distinct safe offset, successful readback, and verified restoration of the original offset.
/// The timeline uses the source id, session id, and play method negotiated by real PlaybackInfo;
/// it never fabricates playback identity merely to make the progress endpoints accept a request.
struct LiveJellyfinBrowseTimelineProbeTests {
    @Test func liveJellyfinBrowseAndTimeline() async throws {
        try await LiveMediaBrowserBrowseTimelineRunner(backend: .jellyfin).run(.jellyfin())
    }
}
