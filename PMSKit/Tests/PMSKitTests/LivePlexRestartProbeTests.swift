import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import PMSKit

/// Opt-in probe for #529 and #536: what a real Plex server does with the session ids of an
/// in-place restart. A quality change starts a second transcode, and the stop of the first may
/// arrive after it. It sends the app's own decision, start and stop requests under a client
/// identity of its own, so it cannot end another probe's transcode.
///
///   scripts/live-probe.sh --fixtures plex-restart
struct LivePlexRestartProbeTests {
    private let transport = LiveProbeTransport()

    private struct Running: Decodable {
        struct Container: Decodable {
            let sessions: [Session]?
            enum CodingKeys: String, CodingKey { case sessions = "TranscodeSession" }
        }
        struct Session: Decodable { let key: String }
        let container: Container
        enum CodingKeys: String, CodingKey { case container = "MediaContainer" }
    }

    private struct Client {
        let cfg: LiveProbeConfig
        let identity = ClientIdentity(clientIdentifier: "labstream-restart-probe-\(UUID().uuidString)",
                                      product: "Labstream", version: "0.1.0", deviceName: "Labstream Live Probe")
        let first = "visionplay-" + UUID().uuidString, second = "visionplay-" + UUID().uuidString
    }

    /// The decision, the master playlist and the media playlist, which starts the transcoder.
    private func start(_ client: Client, _ session: String, kbps: Int, offset: Int) async throws {
        let request = TranscodeRequest(
            server: client.cfg.server, token: client.cfg.token, identity: client.identity,
            metadataKey: LiveProbeConfig.metadataPath(try #require(client.cfg.metadataKey)),
            maxVideoBitrateKbps: kbps, sessionID: session, playbackSessionID: client.first, mediaIndex: 0, partIndex: 0,
            startOffsetSeconds: offset, forceTranscode: true)
        #expect(try await transport.send(request.decisionRequest().urlRequest()).1 == 200)
        let master = request.startM3U8URL()
        let (playlist, status) = try await transport.send(URLRequest(url: master))
        try #require(status == 200)
        let child = try #require(String(decoding: playlist, as: UTF8.self)
            .split(whereSeparator: \.isNewline).first { !$0.hasPrefix("#") })
        let media = try #require(URL(string: String(child), relativeTo: master))
        #expect(try await transport.send(URLRequest(url: media)).1 == 200)
    }

    private func stop(_ client: Client, _ session: String) async throws -> Int {
        try await transport.send(TranscodeRequest.stop(server: client.cfg.server, token: client.cfg.token,
                                                       identity: client.identity, sessionID: session).urlRequest()).1
    }

    /// Which of the client's two sessions the server still transcodes, once that has settled.
    private func running(_ client: Client) async throws -> [String] {
        try await Task.sleep(for: .seconds(1))
        let (data, _) = try await transport.send(client.cfg.plexRequest(path: "/transcode/sessions").urlRequest())
        let keys = try JSONDecoder().decode(Running.self, from: data).container.sessions?.map(\.key) ?? []
        return [("first", client.first), ("second", client.second)]
            .filter { _, id in keys.contains { $0.contains(id) } }.map(\.0)
    }

    /// Reports playback as the app does and returns how many Now Playing entries the client has.
    private func nowPlaying(_ client: Client, seconds: Int) async throws -> Int {
        let key = LiveProbeConfig.metadataPath(try #require(client.cfg.metadataKey))
        let report = TimelineRequest.timeline(
            server: client.cfg.server, token: client.cfg.token, identity: client.identity,
            ratingKey: LiveProbeConfig.ratingKey(key), key: key, state: .playing,
            timeMs: seconds * 1_000, durationMs: 600_000, sessionIdentifier: client.first)
        #expect(try await transport.send(report.urlRequest()).1 == 200)
        let (data, _) = try await transport.send(client.cfg.plexRequest(path: "/status/sessions").urlRequest())
        return String(decoding: data, as: UTF8.self)
            .components(separatedBy: "\"machineIdentifier\":\"\(client.identity.clientIdentifier)\"").count - 1
    }

    private func withClient(_ body: (Client) async throws -> Void) async throws {
        guard let cfg = LiveProbeConfig(), cfg.metadataKey != nil else {
            print(">>> RESTART skipped: set PLEX_LIVE_SERVER / PLEX_LIVE_TOKEN / PLEX_LIVE_METADATA_KEY.")
            return
        }
        let client = Client(cfg: cfg)
        let result: Result<Void, any Error>
        do { result = .success(try await body(client)) } catch { result = .failure(error) }
        _ = try? await transport.send(TimelineRequest.timeline(
            server: cfg.server, token: cfg.token, identity: client.identity,
            ratingKey: LiveProbeConfig.ratingKey(cfg.metadataKey ?? ""), key: LiveProbeConfig.metadataPath(cfg.metadataKey ?? ""),
            state: .stopped, timeMs: 0, durationMs: 600_000, sessionIdentifier: client.first).urlRequest())
        _ = try? await stop(client, client.first)
        _ = try? await stop(client, client.second)
        try result.get()
    }

    /// The app's order when the stop goes unanswered.
    @Test func aStopThatArrivesAfterTheReplacementLeavesItRunning() async throws {
        try await withClient { client in
            try await start(client, client.first, kbps: 4_000, offset: 30)
            #expect(try await running(client) == ["first"])
            #expect(try await nowPlaying(client, seconds: 30) == 1)
            try await start(client, client.second, kbps: 2_000, offset: 60)
            let beside = try await running(client)
            #expect(try await nowPlaying(client, seconds: 60) == 1, "the restart is still one viewing")
            #expect(beside == ["second"], "the server ends the client's old transcode by itself")
            let status = try await stop(client, client.first)
            let after = try await running(client)
            #expect(after == ["second"])
            print(">>> RESTART new id: running \(beside), late stop HTTP \(status), then \(after)")
            #expect(try await stop(client, client.second) == 200)
            #expect(try await running(client).isEmpty)
        }
    }

    /// Why a restart may not reuse its id.
    @Test func aLateStopEndsAReplacementUnderTheSameID() async throws {
        try await withClient { client in
            try await start(client, client.first, kbps: 4_000, offset: 30)
            try await start(client, client.first, kbps: 2_000, offset: 60)
            #expect(try await running(client) == ["first"])
            #expect(try await stop(client, client.first) == 200)
            let after = try await running(client)
            #expect(after.isEmpty)
            print(">>> RESTART reused id: running after the late stop \(after)")
        }
    }
}
