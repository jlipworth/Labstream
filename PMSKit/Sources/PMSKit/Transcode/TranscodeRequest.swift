import Foundation

/// Builds the two PMS "universal transcode" URLs from one shared parameter set:
///   - `decisionURL()`     → `/video/:/transcode/universal/decision`  (+ `hasMDE=1`)
///   - `startM3U8URL()`    → `/video/:/transcode/universal/start.m3u8`
///
/// Port of `python-plexapi.getStreamURL()` param shapes (research/09).
///
/// IMPORTANT: `partIndex` is its OWN index into a media item's parts. python-plexapi
/// has a long-standing bug where it passes `partIndex=mediaIndex` (research/09); we do
/// NOT replicate that — `mediaIndex` and `partIndex` are independent here.
public struct TranscodeRequest: Sendable, Equatable {
    /// Server base URL, e.g. `https://192.0.2.10:32400`.
    public let server: URL
    /// Plex auth token, sent as the `X-Plex-Token` QUERY param (not a header) on streaming URLs.
    public let token: String
    public let identity: ClientIdentity
    /// The metadata key, e.g. `/library/metadata/101`. Sent as the `path` param.
    public let metadataKey: String
    /// Hard cap on transcoded video bitrate, in kbps.
    public let maxVideoBitrateKbps: Int
    /// Optional resolution cap paired with the streaming-quality ladder (e.g. 1280x720).
    public let maxVideoResolution: String?
    /// Optional audio bitrate cap in kbps. Low/mid profiles cap audio so TrueHD/DTS sources do
    /// not consume the entire bandwidth budget; high/maximum profiles leave audio uncapped.
    public let maxAudioBitrateKbps: Int?
    /// Per-playback transcode session identifier.
    public let sessionID: String
    /// The id this viewing's timelines carry. A restart changes `sessionID` but not this, so PMS
    /// keeps one Now Playing entry and ties it to the new transcode (#529).
    public let playbackSessionID: String?
    /// Index into the item's `Media` array.
    public let mediaIndex: Int
    /// Index into the chosen `Media`'s `Part` array. INDEPENDENT of `mediaIndex`.
    public let partIndex: Int
    /// When non-nil, requests subtitle burn-in for the given stream id (`subtitleStreamID`)
    /// with `subtitleSize`. When nil, subtitles are left as `auto`.
    public let burnSubtitleStreamID: Int?
    /// Resume position in **seconds**. When non-nil/>0, PMS primes the transcoder AT
    /// this point and emits `#EXT-X-START:TIME-OFFSET` in the media playlist, so the
    /// player begins there with the first segment produced quickly — instead of PMS
    /// transcoding from 0 and the client precise-seeking into an unprimed position
    /// (which times out the deep segment and stalls the load). This is how official
    /// Plex clients resume. Streaming-only; the download URL strips it.
    public let startOffsetSeconds: Int?
    /// GH #196 DV P5 guard: when true, `directStream=0` is sent (directPlay is already 0
    /// on the production lanes) so PMS must fully transcode — and tone-map — the video
    /// instead of copy-remuxing a stream AVPlayer cannot decode.
    public let forceTranscode: Bool
    /// GH #196 spike (a): advertise Dolby Vision MP4 direct-play in the profile Extra.
    /// Experimental, default false; the base profile name stays "Generic" either way.
    public let advertiseDolbyVision: Bool
    /// Asks for MPEG-TS segments while PMS copies the video; ignored when `forceTranscode` is set.
    /// Set it only for an H.264 source: PMS would convert HEVC. PMS copies video in 10-second
    /// segments, and AVPlayer needs one more whole segment before it plays fMP4 than TS (#675).
    public let prefersTransportStream: Bool

    public init(server: URL,
                token: String,
                identity: ClientIdentity,
                metadataKey: String,
                maxVideoBitrateKbps: Int,
                maxVideoResolution: String? = nil,
                maxAudioBitrateKbps: Int? = nil,
                sessionID: String,
                playbackSessionID: String? = nil,
                mediaIndex: Int,
                partIndex: Int,
                burnSubtitleStreamID: Int? = nil,
                startOffsetSeconds: Int? = nil,
                forceTranscode: Bool = false,
                advertiseDolbyVision: Bool = false,
                prefersTransportStream: Bool = false) {
        self.server = server
        self.token = token
        self.identity = identity
        self.metadataKey = metadataKey
        self.maxVideoBitrateKbps = maxVideoBitrateKbps
        self.maxVideoResolution = maxVideoResolution ?? Self.resolutionCap(forBitrateKbps: maxVideoBitrateKbps)
        self.maxAudioBitrateKbps = maxAudioBitrateKbps ?? Self.audioBitrateCap(forBitrateKbps: maxVideoBitrateKbps)
        self.sessionID = sessionID
        self.playbackSessionID = playbackSessionID
        self.mediaIndex = mediaIndex
        self.partIndex = partIndex
        self.burnSubtitleStreamID = burnSubtitleStreamID
        self.startOffsetSeconds = startOffsetSeconds
        self.forceTranscode = forceTranscode
        self.advertiseDolbyVision = advertiseDolbyVision
        self.prefersTransportStream = prefersTransportStream
    }

    /// Returns the same logical session with only its Direct Stream policy changed.
    ///
    /// Direct Play probing and production fallback must share all identifiers and media
    /// selection inputs, while the fallback may need to disable video copy after that lane
    /// was rejected. Keeping this copy operation here prevents those request shapes drifting.
    public func withForceTranscode(_ forceTranscode: Bool) -> Self {
        Self(server: server,
             token: token,
             identity: identity,
             metadataKey: metadataKey,
             maxVideoBitrateKbps: maxVideoBitrateKbps,
             maxVideoResolution: maxVideoResolution,
             maxAudioBitrateKbps: maxAudioBitrateKbps,
             sessionID: sessionID,
             playbackSessionID: playbackSessionID,
             mediaIndex: mediaIndex,
             partIndex: partIndex,
             burnSubtitleStreamID: burnSubtitleStreamID,
             startOffsetSeconds: startOffsetSeconds,
             forceTranscode: forceTranscode,
             advertiseDolbyVision: advertiseDolbyVision,
             prefersTransportStream: prefersTransportStream)
    }

    /// The device profile advertised to PMS for this request.
    public var deviceProfile: DeviceProfile {
        DeviceProfile.streaming(maxVideoBitrateKbps: maxVideoBitrateKbps,
                                maxAudioBitrateKbps: maxAudioBitrateKbps,
                                advertiseDolbyVision: advertiseDolbyVision,
                                prefersTransportStream: prefersTransportStream && !forceTranscode)
    }

    public static func resolutionCap(forBitrateKbps kbps: Int) -> String? {
        switch kbps {
        case 1...4_000:
            return "1280x720"
        case 4_001...20_000:
            return "1920x1080"
        case 20_001...40_000:
            return "3840x2160"
        default:
            return nil
        }
    }

    public static func audioBitrateCap(forBitrateKbps kbps: Int) -> Int? {
        switch kbps {
        case 1...4_000:
            return 256
        case 4_001...20_000:
            return 640
        default:
            return nil
        }
    }

    /// The shared parameter set used by both URLs.
    public func sharedQueryItems() -> [URLQueryItem] {
        var items: [URLQueryItem] = [
            .init(name: "path", value: metadataKey),
            .init(name: "protocol", value: "hls"),
            .init(name: "maxVideoBitrate", value: String(maxVideoBitrateKbps)),
            .init(name: "videoQuality", value: "100"),
            .init(name: "directPlay", value: "0"),
            .init(name: "directStream", value: forceTranscode ? "0" : "1"),
            .init(name: "audioBoost", value: "100"),
            .init(name: "mediaIndex", value: String(mediaIndex)),
            // partIndex is its own index — do NOT tie it to mediaIndex.
            .init(name: "partIndex", value: String(partIndex)),
            .init(name: "session", value: sessionID),
            // PMS resolves this name to a built-in profile file (`Profiles/<Name>.xml`).
            // There is NO "visionOS" profile on the server, and an unknown name makes
            // the universal transcoder return a bare HTTP 400 (verified against live
            // PMS). Use "Generic" plus our explicit `X-Plex-Client-Profile-Extra` so
            // PMS will direct-stream/remux HEVC video when the requested cap permits it.
            // The Safari profile hard-limits 10-bit HEVC and caused high-bitrate 4K MKV
            // titles to be video-transcoded at ~20 Mbps even on Original (Direct Stream).
            .init(name: "X-Plex-Client-Profile-Name", value: "Generic"),
            .init(name: "X-Plex-Client-Profile-Extra", value: deviceProfile.clientProfileExtra),
        ]

        if let playbackSessionID {
            items.append(.init(name: TimelineRequest.sessionIdentifierName, value: playbackSessionID))
        }

        // Match the app's quality ladder semantics. PMS honors maxVideoBitrate, but without an
        // explicit resolution cap a "3 Mbps · 720p" selection can still resolve as a larger
        // rendition depending on source/server heuristics. Keep maximum/high profiles uncapped
        // so high-quality audio remains available when explicitly selected.
        if let maxVideoResolution {
            items.append(.init(name: "maxVideoResolution", value: maxVideoResolution))
        }
        if let maxAudioBitrateKbps {
            items.append(.init(name: "maxAudioBitrate", value: String(maxAudioBitrateKbps)))
        }

        // Resume offset: tell PMS where to start the transcode session (seconds).
        if let off = startOffsetSeconds, off > 0 {
            items.append(.init(name: "offset", value: String(off)))
        }

        // Subtitles: either burn-in a specific stream, or let PMS auto-select.
        if let sid = burnSubtitleStreamID {
            items.append(.init(name: "subtitles", value: "burn"))
            items.append(.init(name: "subtitleStreamID", value: String(sid)))
            items.append(.init(name: "subtitleSize", value: "100"))
        } else {
            items.append(.init(name: "subtitles", value: "auto"))
        }

        // Standard X-Plex-* identity params (sent on the URL for streaming endpoints),
        // including the token as a query param.
        for (name, value) in PlexHeaders.standard(identity: identity, token: token) {
            guard name.hasPrefix("X-Plex-") else { continue }
            // Profile name/extra already added explicitly above.
            if name == "X-Plex-Client-Profile-Name" || name == "X-Plex-Client-Profile-Extra" {
                continue
            }
            items.append(.init(name: name, value: value))
        }

        return items
    }

    /// `/video/:/transcode/universal/decision` + the shared params + `hasMDE=1`.
    public func decisionURL() -> URL {
        var items = sharedQueryItems()
        items.append(.init(name: "hasMDE", value: "1"))
        return buildURL(path: "/video/:/transcode/universal/decision", queryItems: items)
    }

    /// The production decision call as a ready-to-send `PlexRequest`. CRITICAL: carries
    /// `PlexHeaders.standard` so `Accept: application/json` is set — without it PMS returns
    /// XML and every decode fails ("Unexpected character '<'"), silently dropping the player
    /// to the start.m3u8 fallback. Callers MUST use this rather than wrapping `decisionURL()`
    /// in a bare `PlexRequest`. (The token still rides in the query string; the header set is
    /// what makes PMS speak JSON.)
    public func decisionRequest() -> PlexRequest {
        PlexRequest(url: decisionURL(), method: "GET",
                    headers: PlexHeaders.standard(identity: identity, token: token))
    }

    /// `/video/:/transcode/universal/start.m3u8` + the shared params.
    public func startM3U8URL() -> URL {
        buildURL(path: "/video/:/transcode/universal/start.m3u8", queryItems: sharedQueryItems())
    }

    /// Decision-only probe URL (issue #7): same core params as `decisionURL()` but advertises
    /// direct-play capability (`directPlay=1`) and the direct-play probe profile. Hitting this
    /// against /decision tells us whether the title would Direct Play / Direct Stream within the
    /// cap. It does NOT change what the player loads — only `start.m3u8` (directPlay=0) is played.
    ///
    /// Built additively from `sharedQueryItems()`: we swap `directPlay` 0→1 and replace the
    /// `X-Plex-Client-Profile-Extra` with the direct-play probe variant, then append `hasMDE=1`.
    /// Everything else (path/protocol/session/token/maxVideoBitrate/mediaIndex/partIndex/profile
    /// name `Generic`/subtitles/offset/identity) is identical to `decisionURL()`. Query-param
    /// order is irrelevant to PMS, so this stays consistent with the production decision request.
    public func directPlayProbeDecisionURL() -> URL {
        var items = directPlayQueryItems()
        // Decision endpoint: ask the Media Decision Engine for its verdict.
        items.append(.init(name: "hasMDE", value: "1"))
        return buildURL(path: "/video/:/transcode/universal/decision", queryItems: items)
    }

    /// The direct-play probe (#7) as a ready-to-send `PlexRequest`, with `Accept:
    /// application/json` (see `decisionRequest()` — same XML-by-default trap, and it bit the
    /// probe just as hard, so `savesVideoEncode` could never become true).
    public func directPlayProbeRequest() -> PlexRequest {
        PlexRequest(url: directPlayProbeDecisionURL(), method: "GET",
                    headers: PlexHeaders.standard(identity: identity, token: token))
    }

    /// `sharedQueryItems()` with the two direct-play deltas applied: `directPlay` 0→1 and the
    /// `X-Plex-Client-Profile-Extra` swapped for the direct-play-capable profile. Everything
    /// else (path/protocol/session/token/cap/indices/profile name `Generic`/subtitles/offset/
    /// identity) is identical to the production transcode params.
    private func directPlayQueryItems() -> [URLQueryItem] {
        var items = sharedQueryItems()
        // Allow direct play (production decision/start keep directPlay=0).
        items.removeAll { $0.name == "directPlay" }
        items.append(.init(name: "directPlay", value: "1"))
        // Advertise the direct-play-capable profile only on this path.
        items.removeAll { $0.name == "X-Plex-Client-Profile-Extra" }
        let probeProfile = DeviceProfile.directPlayProbe(maxVideoBitrateKbps: maxVideoBitrateKbps,
                                                         maxAudioBitrateKbps: maxAudioBitrateKbps,
                                                         advertiseDolbyVision: advertiseDolbyVision)
        items.append(.init(name: "X-Plex-Client-Profile-Extra", value: probeProfile.clientProfileExtra))
        return items
    }

    /// `/video/:/transcode/universal/stop` — gracefully end the server-side transcode
    /// session. HLS playback gives PMS no signal that the client left (segments just
    /// stop being requested), so without this every player close/rebuild orphans a
    /// live FFmpeg job until the server's inactivity reaper notices — orphans burn
    /// CPU and count against the concurrent-transcode limit. Official clients hit
    /// this endpoint on close; so do we. Static because teardown happens long after
    /// the full `TranscodeRequest` parameter set is gone — only the session matters.
    public static func stop(server: URL,
                            token: String,
                            identity: ClientIdentity,
                            sessionID: String) -> PlexRequest {
        let url = server.appendingPathComponent("/video/:/transcode/universal/stop")
        var items: [URLQueryItem] = [
            .init(name: "session", value: sessionID),
            .init(name: "X-Plex-Token", value: token),
        ]
        items.append(contentsOf: TimelineRequest.identityQueryItems(identity))
        return PlexRequest(url: url, method: "GET",
                           queryItems: items,
                           headers: PlexHeaders.standard(identity: identity, token: token))
    }

    /// `/video/:/transcode/universal/ping` — keep an idle transcode session alive.
    ///
    /// While the player is paused AVFoundation stops requesting segments, and PMS reaps a
    /// universal-transcode job that sees no segment or ping traffic for its idle window
    /// (observed live: ~30–60 s paused on Apple TV, then every segment request 404s on
    /// resume). Official web clients ping this endpoint while paused; the paused keepalive
    /// does the same alongside its `.paused` timeline. Static for the same reason as `stop`:
    /// only the session id matters.
    public static func ping(server: URL,
                            token: String,
                            identity: ClientIdentity,
                            sessionID: String) -> PlexRequest {
        let url = server.appendingPathComponent("/video/:/transcode/universal/ping")
        var items: [URLQueryItem] = [
            .init(name: "session", value: sessionID),
            .init(name: "X-Plex-Token", value: token),
        ]
        items.append(contentsOf: TimelineRequest.identityQueryItems(identity))
        return PlexRequest(url: url, method: "GET",
                           queryItems: items,
                           headers: PlexHeaders.standard(identity: identity, token: token))
    }

    private func buildURL(path: String, queryItems: [URLQueryItem]) -> URL {
        guard var components = URLComponents(url: server, resolvingAgainstBaseURL: false) else {
            preconditionFailure("TranscodeRequest: server URL is not decomposable: \(server)")
        }
        components.path = path
        PlexURLQueryEncoder.replaceQueryItems(queryItems, in: &components)
        guard let url = components.url else {
            preconditionFailure("TranscodeRequest: could not rebuild URL for path \(path)")
        }
        return url
    }
}
