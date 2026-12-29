import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import PMSKit

/// Opt-in probe for #525: a start that Plex handles after Close's stop, on a real server.
/// `scripts/live-probe.sh [--fixtures] plex-late-start`. The probe sends the late start after the
/// stop, which is the order the server sees when a cancelled request arrives late. It uses its own
/// session id, ends that session, and sends no playback progress.
struct LivePlexLateStartProbeTests {
    private static let transport = LiveProbeTransport()

    @Test(.timeLimit(.minutes(1))) func repeatedStopsEndAStartThatArrivesLate() async throws {
        guard let cfg = LiveProbeConfig(), let metadataKey = cfg.metadataKey else {
            print(">>> LATESTART VERDICT: SKIP — set PLEX_LIVE_SERVER / _TOKEN / _METADATA_KEY to run.")
            return
        }
        let session = "late-start-\(UUID().uuidString)"
        let transcode = TranscodeRequest(
            server: cfg.server, token: cfg.token, identity: cfg.identity, metadataKey: metadataKey,
            maxVideoBitrateKbps: 2_000, sessionID: session, mediaIndex: cfg.mediaIndex, partIndex: cfg.partIndex)
        let stop = TranscodeRequest.stop(server: cfg.server, token: cfg.token, identity: cfg.identity, sessionID: session)
        @Sendable func sendStop() async throws -> Int { try await Self.transport.send(stop.urlRequest()).status }
        func isRunning() async throws -> Bool {
            let list = try await Self.transport.send(cfg.plexRequest(path: "/transcode/sessions").urlRequest())
            try #require(list.status == 200)
            return String(decoding: list.data, as: UTF8.self).contains(session)
        }

        #expect(try await Self.transport.send(transcode.decisionRequest().urlRequest()).status == 200)
        #expect(try await isRunning() == false, "a decision starts nothing")
        #expect(try await sendStop() == 404, "Close's stop finds nothing to end")

        var start = URLRequest(url: transcode.startM3U8URL())
        start.allHTTPHeaderFields = PlexHeaders.media(identity: cfg.identity, token: cfg.token)
        #expect(try await Self.transport.send(start).status == 200)
        try await Task.sleep(for: .seconds(2))
        let before = try await isRunning()
        print(">>> LATESTART after one stop: running=\(before)")
        #expect(before, "the late start should outlive the one stop")

        var policy = PlexLateStartPolicy(resendDelays: [0.5, 1])
        policy.startSent(session: session)
        #expect(policy.takeUnansweredSessions(at: 0) == [session])
        await PlexLateStartPolicy.resend(after: policy.resendDelays) { _ = try? await sendStop() }
        let after = try await isRunning()
        print(">>> LATESTART after the repeated stops: running=\(after)")
        #expect(!after)
        if after { _ = try await sendStop() }
    }
}
