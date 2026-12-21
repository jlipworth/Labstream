import Testing
import Foundation
@testable import PMSKit

private let server = URL(string: "https://plex.example.internal:32400")!
private let identity = ClientIdentity(clientIdentifier: "CID",
                                      product: "Labstream",
                                      version: "1.0",
                                      deviceName: "Test",
                                      platform: "tvOS")

private func query(_ req: PlexRequest, _ name: String) -> String? {
    req.queryItems.first { $0.name == name }?.value
}

// MARK: - Transcode ping

@Test func pingRequestTargetsUniversalPingWithSession() {
    let req = TranscodeRequest.ping(server: server, token: "tok", identity: identity,
                                    sessionID: "visionplay-SESSION")
    #expect(req.url.path == "/video/:/transcode/universal/ping")
    #expect(req.method == "GET")
    #expect(query(req, "session") == "visionplay-SESSION")
    #expect(query(req, "X-Plex-Token") == "tok")
    #expect(query(req, "X-Plex-Client-Identifier") == "CID")
    #expect(req.headers["X-Plex-Token"] == "tok")
    #expect(req.headers["X-Plex-Client-Identifier"] == "CID")
    #expect(req.headers["Accept"] == "application/json")
}

@Test func pingAndStopShareSessionShape() {
    let ping = TranscodeRequest.ping(server: server, token: "tok", identity: identity, sessionID: "S")
    let stop = TranscodeRequest.stop(server: server, token: "tok", identity: identity, sessionID: "S")
    #expect(ping.queryItems == stop.queryItems)
    #expect(ping.headers == stop.headers)
    #expect(ping.url != stop.url)
}

// MARK: - Timeline session identifier

@Test func timelineCarriesSessionIdentifierWhenProvided() {
    let req = TimelineRequest.timeline(server: server, token: "tok", identity: identity,
                                       ratingKey: "101", key: "/library/metadata/101",
                                       state: .paused, timeMs: 1_000, durationMs: 10_000,
                                       sessionIdentifier: "visionplay-SESSION")
    #expect(query(req, "X-Plex-Session-Identifier") == "visionplay-SESSION")
    #expect(req.headers["X-Plex-Session-Identifier"] == "visionplay-SESSION")
    #expect(query(req, "state") == "paused")
}

@Test func timelineOmitsSessionIdentifierByDefault() {
    let req = TimelineRequest.timeline(server: server, token: "tok", identity: identity,
                                       ratingKey: "101", key: "/library/metadata/101",
                                       state: .playing, timeMs: 1_000, durationMs: 10_000)
    #expect(query(req, "X-Plex-Session-Identifier") == nil)
    #expect(req.headers["X-Plex-Session-Identifier"] == nil)
    let empty = TimelineRequest.timeline(server: server, token: "tok", identity: identity,
                                         ratingKey: "101", key: "/library/metadata/101",
                                         state: .playing, timeMs: 1_000, durationMs: 10_000,
                                         sessionIdentifier: "")
    #expect(empty.headers["X-Plex-Session-Identifier"] == nil)
}

// MARK: - Session-expiry one-shot reopen

@Test func expiredSessionReopensOnceThenSurfaces() {
    var policy = PlexSessionExpiryReopenPolicy()
    #expect(policy.evaluate(isPlexStreaming: true, httpStatus: 404, hasObservedPlayback: true) == .reopen)
    #expect(!policy.isArmed)
    #expect(policy.evaluate(isPlexStreaming: true, httpStatus: 404, hasObservedPlayback: true)
            == .surface(.alreadyAttempted))
    #expect(policy.evaluate(isPlexStreaming: true, httpStatus: 410, hasObservedPlayback: true)
            == .surface(.alreadyAttempted))
}

@Test func onlySessionGoneStatusesQualify() {
    for status in [nil, 400, 401, 403, 500, 503] as [Int?] {
        var policy = PlexSessionExpiryReopenPolicy()
        #expect(policy.evaluate(isPlexStreaming: true, httpStatus: status, hasObservedPlayback: true)
                == .surface(.notSessionGoneStatus))
        #expect(policy.isArmed, "a non-qualifying status must not consume the allowance")
    }
    var gone = PlexSessionExpiryReopenPolicy()
    #expect(gone.evaluate(isPlexStreaming: true, httpStatus: 410, hasObservedPlayback: true) == .reopen)
}

@Test func nonPlexOrNeverPlayedSurfacesWithoutConsuming() {
    var policy = PlexSessionExpiryReopenPolicy()
    #expect(policy.evaluate(isPlexStreaming: false, httpStatus: 404, hasObservedPlayback: true)
            == .surface(.notPlexStreaming))
    #expect(policy.evaluate(isPlexStreaming: true, httpStatus: 404, hasObservedPlayback: false)
            == .surface(.neverPlayed))
    #expect(policy.isArmed)
}

@Test func rearmsOnlyAfterSustainedHealthyPlayback() {
    var policy = PlexSessionExpiryReopenPolicy()
    _ = policy.evaluate(isPlexStreaming: true, httpStatus: 404, hasObservedPlayback: true)
    // PlaybackRestart.ExpiryRearmAfterThree checks this threshold independently
    // of the implementation's configured value.
    for _ in 0..<2 {
        policy.noteHealthyPlaybackTick()
        #expect(!policy.isArmed)
    }
    #expect(policy.evaluate(isPlexStreaming: true, httpStatus: 404, hasObservedPlayback: true)
            == .surface(.alreadyAttempted))
    policy.noteHealthyPlaybackTick()
    #expect(policy.isArmed)
    #expect(policy.healthyTicksSinceAttempt == 0)
    #expect(policy.evaluate(isPlexStreaming: true, httpStatus: 404, hasObservedPlayback: true) == .reopen)
}

@Test func healthyTicksWhileArmedDoNotAccumulate() {
    var policy = PlexSessionExpiryReopenPolicy()
    for _ in 0..<10 { policy.noteHealthyPlaybackTick() }
    #expect(policy.healthyTicksSinceAttempt == 0)
    _ = policy.evaluate(isPlexStreaming: true, httpStatus: 404, hasObservedPlayback: true)
    policy.noteHealthyPlaybackTick()
    #expect(!policy.isArmed, "pre-attempt ticks must not count toward re-arming")
}
