import Foundation
import PMSKit

/// GH #196 — copy-lane startup hardening for Plex universal-transcode HLS.
///
/// PMS's HEVC video-copy lane emits a SINGLE-variant master playlist whose fMP4 segments
/// are 10 seconds / tens of MB each. AVFoundation enforces hard per-file startup deadlines
/// (-12889 "no response in 10s", -16830 "media file not received in 20s"); on a miss it
/// removes the variant, and with only one variant playback dies permanently
/// (-12880 "can not proceed after removing variants") instead of buffering. On a cold
/// session the PMS transcoder only starts writing once the child playlist is fetched, so
/// under server load the first segment can miss those deadlines even on a healthy link.
///
/// Two complementary mitigations live here:
///  - `HLSStartupDeadlinePolicy`: classify the CoreMedia error-log codes so the controller
///    can auto-retry once (segments written during the failed attempt make the retry warm)
///    and surface an accurate message instead of a generic capacity hint.
///  - `HLSSessionPrewarmer`: fetch master + child playlist (which starts the transcoder) and
///    poll the init header / first segment until PMS actually has bytes, BEFORE AVPlayer
///    attaches — so AVPlayer's deadlines start with media already on disk.
enum HLSStartupDeadlinePolicy {
    /// "No response for media file in 10 seconds" — AVFoundation abandons the file.
    static let noResponseCode = -12889
    /// "Media file not received in 20s" — AVFoundation abandons the file.
    static let notReceivedCode = -16830
    /// "Can not proceed after removing variants" — terminal: the only variant is gone.
    static let variantsRemovedCode = -12880

    static func isStartupDeadlineCode(_ code: Int) -> Bool {
        code == noResponseCode || code == notReceivedCode || code == variantsRemovedCode
    }

    /// User-facing message for a startup-deadline abandonment on the copy lane.
    static func failureMessage(errorLogCodes: [Int]) -> String {
        // Codes remain in playback diagnostics, not in the user-facing explanation.
        PlaybackFailureExplanation.deliveryTimeout
    }
}

/// Warms a PMS `start.m3u8` transcode session before AVPlayer attaches: fetches the master
/// playlist, fetches the child playlist (this is what actually starts the transcoder), then
/// polls the `#EXT-X-MAP` init header and the first media segment until the server serves
/// them. All failures are soft — the caller proceeds to AVPlayer regardless; the prewarm
/// only buys head start, never gates playback.
enum HLSSessionPrewarmer {
    /// Privacy-bounded observations: never retain request URLs, bodies, or error descriptions.
    struct Observation: Sendable {
        enum Phase: String, Sendable { case master, child, `init`, segment }
        enum PlaylistKind: String, Sendable { case master, media, unknown }
        let phase: Phase
        let elapsedMS: Int
        let httpStatus: Int?
        let urlErrorCode: Int?
        let success: Bool
        let startTimeTicksPresent: Bool
        let playlistKind: PlaylistKind?
        let ordinaryURIsWithStartTimeTicks: Int?
        let quotedURIsWithStartTimeTicks: Int?
        let timeline: TimelineTopology?
    }

    struct TimelineTopology: Sendable {
        enum SegmentExtension: String, Sendable { case ts, m4s, mp4, other }
        let mediaSequence: Int?
        let segmentCount: Int
        let totalDurationMS: Int?
        let startOffsetMS: Int?
        let endList: Bool
        let firstSegmentExtension: SegmentExtension?
        let firstSegmentOrdinal: Int?
    }

    /// Only timeline numbers and allowlisted format labels survive parsing.
    static func playlistTimeline(_ playlist: String) -> TimelineTopology {
        var sequence: Int?
        var count = 0
        var total: Double = 0
        var validDurations = true
        var start: Int?
        var endList = false
        var awaitsSegment = false
        var firstExtension: TimelineTopology.SegmentExtension?
        var firstOrdinal: Int?
        func milliseconds(_ seconds: Double) -> Int? {
            let value = (seconds * 1000).rounded()
            guard value.isFinite, value >= Double(Int.min), value < Double(Int.max) else { return nil }
            return Int(value)
        }
        for line in playlist.split(whereSeparator: \.isNewline) {
            let raw = line.trimmingCharacters(in: .whitespaces)
            if raw.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                let value = raw.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)
                if let parsed = Int(value), parsed >= 0 { sequence = parsed }
            } else if raw.hasPrefix("#EXTINF:") {
                count += 1
                awaitsSegment = true
                let value = raw.dropFirst("#EXTINF:".count).split(separator: ",", omittingEmptySubsequences: false).first ?? ""
                if let duration = Double(value), duration.isFinite, duration >= 0 {
                    total += duration
                } else { validDurations = false }
            } else if raw.hasPrefix("#EXT-X-START:") {
                for attribute in raw.dropFirst("#EXT-X-START:".count).split(separator: ",") {
                    let parts = attribute.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
                    if parts.count == 2, parts[0] == "TIME-OFFSET", let seconds = Double(parts[1]) {
                        start = milliseconds(seconds)
                    }
                }
            } else if raw == "#EXT-X-ENDLIST" {
                endList = true
            } else if !raw.isEmpty, !raw.hasPrefix("#"), awaitsSegment {
                awaitsSegment = false
                if firstExtension == nil {
                    let path = URLComponents(string: raw)?.path ?? ""
                    let component = (path as NSString).lastPathComponent
                    let ext = (component as NSString).pathExtension.lowercased()
                    firstExtension = TimelineTopology.SegmentExtension(rawValue: ext) ?? .other
                    let basename = (component as NSString).deletingPathExtension
                    if !basename.isEmpty, basename.utf8.allSatisfy({ (48...57).contains($0) }) {
                        firstOrdinal = Int(basename)
                    }
                }
            }
        }
        return TimelineTopology(mediaSequence: sequence, segmentCount: count,
            totalDurationMS: validDurations ? milliseconds(total) : nil,
            startOffsetMS: start, endList: endList,
            firstSegmentExtension: firstExtension, firstSegmentOrdinal: firstOrdinal)
    }

    static func hasStartTimeTicks(_ uri: String) -> Bool {
        URLComponents(string: uri)?.queryItems?.contains {
            $0.name.caseInsensitiveCompare("StartTimeTicks") == .orderedSame
        } == true
    }

    static func playlistTopology(_ playlist: String) -> (kind: Observation.PlaylistKind, ordinary: Int, quoted: Int) {
        var ordinary = 0
        var quoted = 0
        for line in playlist.split(whereSeparator: \.isNewline) {
            let raw = line.trimmingCharacters(in: .whitespaces)
            if !raw.hasPrefix("#") {
                if hasStartTimeTicks(raw) { ordinary += 1 }
            } else {
                var remaining = raw[...]
                while let marker = remaining.range(of: "URI=\"") {
                    remaining = remaining[marker.upperBound...]
                    guard let end = remaining.firstIndex(of: "\"") else { break }
                    if hasStartTimeTicks(String(remaining[..<end])) { quoted += 1 }
                    remaining = remaining[remaining.index(after: end)...]
                }
            }
        }
        let kind: Observation.PlaylistKind = playlist.contains("#EXT-X-STREAM-INF:") ? .master
            : playlist.contains("#EXTINF:") ? .media : .unknown
        return (kind, ordinary, quoted)
    }

    private static func observation(phase: Observation.Phase, started: ContinuousClock.Instant,
                                    url: URL, status: Int?, error: Int?, success: Bool,
                                    playlist: String? = nil) -> Observation {
        let duration = started.duration(to: .now).components
        let topology = playlist.map(playlistTopology)
        return Observation(phase: phase,
                           elapsedMS: Int(duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000),
                           httpStatus: status, urlErrorCode: error, success: success,
                           startTimeTicksPresent: hasStartTimeTicks(url.absoluteString),
                           playlistKind: topology?.kind,
                           ordinaryURIsWithStartTimeTicks: topology?.ordinary,
                           quotedURIsWithStartTimeTicks: topology?.quoted,
                           timeline: playlist.map(playlistTimeline))
    }

    struct Result {
        enum Outcome: String {
            case ready              // header (and first-segment first byte) confirmed served
            case timedOut           // budget elapsed before media appeared
            case playlistUnavailable // master/child fetch failed or unparseable
            case cancelled
        }
        let outcome: Outcome
        let elapsedSeconds: Double
        let polls: Int
    }

    /// Warms the init header and the segment AVPlayer asks for first. That segment existing is what
    /// gets the item to `readyToPlay` inside AVFoundation's deadlines. It is segment 0, or the one
    /// containing `targetMs` when the item starts at a resume point: polling segment 0 then would
    /// move the server's job away from the target.
    ///
    /// Pass `master` when the caller already fetched the start playlist, so it is not requested twice.
    /// `together` polls the header and segment at the same time. Plex starts one transcoder for both.
    static func prewarm(startURL: URL,
                        headers: [String: String],
                        master fetchedMaster: String? = nil,
                        targetMs: Int? = nil,
                        together: Bool = false,
                        budgetSeconds: Double = 20,
                        observe: (@Sendable (Observation) -> Void)? = nil) async -> Result {
        let clock = ContinuousClock.now
        @Sendable func elapsed() -> Double {
            Double(clock.duration(to: .now).components.seconds)
                + Double(clock.duration(to: .now).components.attoseconds) / 1e18
        }
        @Sendable func remaining() -> Double { budgetSeconds - elapsed() }

        var master = fetchedMaster
        if master == nil {
            master = await fetchPlaylist(startURL, headers: headers, timeout: remaining(), phase: .master, observe: observe)
        }
        guard let master, let childURL = childPlaylistURL(inStartPlaylist: master, baseURL: startURL) else {
            return Result(outcome: .playlistUnavailable, elapsedSeconds: elapsed(), polls: 0)
        }
        guard let child = await fetchPlaylist(childURL, headers: headers, timeout: remaining(), phase: .child, observe: observe) else {
            return Result(outcome: .playlistUnavailable, elapsedSeconds: elapsed(), polls: 0)
        }
        let headerURL = mapURI(inChild: child, baseURL: childURL)
        let segmentURL = targetMs.flatMap { Self.segmentURL(containingMs: $0, inMediaPlaylist: child, baseURL: childURL) }
            ?? firstSegmentURL(inChild: child, baseURL: childURL)
        guard headerURL != nil || segmentURL != nil else {
            return Result(outcome: .playlistUnavailable, elapsedSeconds: elapsed(), polls: 0)
        }

        /// Polls until the server serves the resource. Also counts the polls.
        @Sendable func poll(_ url: URL, fully: Bool) async -> (served: Bool, polls: Int) {
            var polls = 0
            while remaining() > 0, !Task.isCancelled {
                polls += 1
                if await probeServed(url, headers: headers, fully: fully, timeout: remaining(),
                                     phase: fully ? .`init` : .segment, observe: observe) {
                    return (true, polls)
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
            return (false, polls)
        }
        // The header is small and written as soon as the transcoder starts, so fetch all of it.
        // The first byte is enough for the first media segment, because segments are huge.
        var polls = 0
        var served = true
        if together, let headerURL, let segmentURL {
            async let header = poll(headerURL, fully: true)
            async let segment = poll(segmentURL, fully: false)
            let results = await [header, segment]
            polls = results.map(\.polls).reduce(0, +)
            served = results.allSatisfy(\.served)
        } else {
            for (url, fully) in [(headerURL, true), (segmentURL, false)] {
                guard served, let url else { continue }
                let result = await poll(url, fully: fully)
                polls += result.polls
                served = result.served
            }
        }
        if Task.isCancelled {
            return Result(outcome: .cancelled, elapsedSeconds: elapsed(), polls: polls)
        }
        guard served else {
            return Result(outcome: .timedOut, elapsedSeconds: elapsed(), polls: polls)
        }
        return Result(outcome: .ready, elapsedSeconds: elapsed(), polls: polls)
    }

    /// #421: an Emby copy session with no running job races an `init.mp4` request against the
    /// seek target's segment request. The init starts a job from zero, the target request is
    /// mis-assigned and stalls, and every later segment then restarts the encoder (each restart
    /// also drops audio, #420). Serving the target segment first leaves a job running at the
    /// target, so AVPlayer's init request joins it. The whole segment is read because a client
    /// disconnect mid-segment can make Emby restart its encoder (#305). Soft, like `prewarm`.
    ///
    /// Encoded streams use this too (#380). Emby numbers segments over the full timeline, so
    /// polling segment 0 converts the opening and throws it away. `playlistURL` may be a master,
    /// whose first child is then followed.
    static func warmTargetSegment(playlistURL: URL,
                                  targetMs: Int,
                                  headers: [String: String],
                                  budgetSeconds: Double = 8,
                                  observe: (@Sendable (Observation) -> Void)? = nil) async -> Result {
        let clock = ContinuousClock.now
        func elapsed() -> Double {
            let components = clock.duration(to: .now).components
            return Double(components.seconds) + Double(components.attoseconds) / 1e18
        }
        func remaining() -> Double { budgetSeconds - elapsed() }
        guard let segmentURL = await targetSegmentURL(playlistURL: playlistURL, targetMs: targetMs, headers: headers,
                                                      budgetSeconds: budgetSeconds, observe: observe) else {
            return Result(outcome: .playlistUnavailable, elapsedSeconds: elapsed(), polls: 0)
        }
        var polls = 0
        while remaining() > 0, !Task.isCancelled {
            polls += 1
            if await probeServed(segmentURL, headers: headers, fully: true, timeout: remaining(),
                                 phase: .segment, observe: observe) {
                return Result(outcome: .ready, elapsedSeconds: elapsed(), polls: polls)
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return Result(outcome: Task.isCancelled ? .cancelled : .timedOut, elapsedSeconds: elapsed(), polls: polls)
    }

    /// Reads the playlists up to the segment that contains `targetMs`, without requesting any media.
    static func targetSegmentURL(playlistURL: URL, targetMs: Int, headers: [String: String],
                                 budgetSeconds: Double,
                                 observe: (@Sendable (Observation) -> Void)? = nil) async -> URL? {
        let deadline = ContinuousClock.now.advanced(by: .seconds(budgetSeconds))
        func remaining() -> Double {
            let left = ContinuousClock.now.duration(to: deadline).components
            return Double(left.seconds) + Double(left.attoseconds) / 1e18
        }
        guard let start = await fetchPlaylist(playlistURL, headers: headers, timeout: remaining(),
                                              phase: .child, observe: observe) else { return nil }
        guard let childURL = childPlaylistURL(inStartPlaylist: start, baseURL: playlistURL) else {
            return segmentURL(containingMs: targetMs, inMediaPlaylist: start, baseURL: playlistURL)
        }
        guard let child = await fetchPlaylist(childURL, headers: headers, timeout: remaining(),
                                              phase: .child, observe: observe) else { return nil }
        return segmentURL(containingMs: targetMs, inMediaPlaylist: child, baseURL: childURL)
    }

    /// The Jellyfin form of `targetSegmentURL`. It has to finish before AVPlayer has read the same two
    /// playlists, so it reads them together: Jellyfin serves the child of `master.m3u8` as `main.m3u8`
    /// with the same query. Returns nil unless the master confirms that and has no other variant,
    /// because AVPlayer might pick the other one.
    ///
    /// Jellyfin names every segment of the film, with about 780 bytes each, and AVPlayer downloads that
    /// list too. This reads no more of it than it needs (#684).
    static func jellyfinTargetSegmentURL(playlistURL: URL, targetMs: Int, durationMs: Int? = nil,
                                         headers: [String: String], budgetSeconds: Double) async -> URL? {
        guard playlistURL.lastPathComponent == "master.m3u8",
              var components = URLComponents(url: playlistURL, resolvingAgainstBaseURL: false) else {
            return await targetSegmentURL(playlistURL: playlistURL, targetMs: targetMs, headers: headers,
                                          budgetSeconds: budgetSeconds)
        }
        components.percentEncodedPath = String(components.percentEncodedPath.dropLast("master.m3u8".count)) + "main.m3u8"
        guard let childURL = components.url else { return nil }
        async let masterText = fetchPlaylist(playlistURL, headers: headers, timeout: budgetSeconds, phase: .master, observe: nil)
        async let segment = jellyfinSegmentURL(childURL: childURL, targetMs: targetMs, durationMs: durationMs,
                                               headers: headers, timeout: budgetSeconds)
        guard let master = await masterText, let segment = await segment,
              master.components(separatedBy: "#EXT-X-STREAM-INF:").count == 2,
              childPlaylistURL(inStartPlaylist: master, baseURL: playlistURL) == childURL else { return nil }
        return segment
    }

    /// Reads Jellyfin's media playlist line by line and stops the download at the target segment, or at
    /// the first one when that is enough to work out the target's address.
    private static func jellyfinSegmentURL(childURL: URL, targetMs: Int, durationMs: Int?,
                                           headers: [String: String], timeout: Double) async -> URL? {
        guard timeout > 0,
              let (bytes, response) = try? await ServerSession.shared.serverBytes(
                  for: request(childURL, headers: headers, timeout: timeout)) else { return nil }
        defer { bytes.task.cancel() }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        var segmentStartMs = 0.0
        var pendingDuration: Double?
        var last: URL?
        do {
            for try await line in bytes.lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("#EXTINF:") {
                    guard let duration = segmentDurationMs(trimmed) else { return nil }
                    pendingDuration = duration
                } else if !trimmed.isEmpty, !trimmed.hasPrefix("#"), let duration = pendingDuration {
                    if last == nil, let durationMs, let address = convertedJellyfinSegment(
                        first: trimmed, firstMs: duration, targetMs: targetMs, durationMs: durationMs) {
                        return serverURL(address, baseURL: childURL)
                    }
                    pendingDuration = nil
                    last = serverURL(trimmed, baseURL: childURL)
                    if Double(max(0, targetMs)) < segmentStartMs + duration { return last }
                    segmentStartMs += duration
                }
            }
            return last
        } catch {
            return nil
        }
    }

    /// The address of the segment at `targetMs`, worked out from the first one. Jellyfin converts at the
    /// time in this address, so it has to be exact. It cuts a converted video into equal 3-second
    /// segments. A copied one is cut at its keyframes, at least 6 seconds apart, and returns nil here.
    /// So does the end of the film, where the last segment is shorter.
    static func convertedJellyfinSegment(first: String, firstMs: Double, targetMs: Int, durationMs: Int) -> String? {
        let lengthMs = 3_000, ticksPerMs = 10_000
        let index = max(0, targetMs) / lengthMs
        let query = "&runtimeTicks=0&actualSegmentLengthTicks=\(lengthMs * ticksPerMs)"
        guard firstMs == Double(lengthMs), (index + 1) * lengthMs <= durationMs, first.hasSuffix(query),
              let name = first.range(of: "/0.mp4?") else { return nil }
        return first[..<name.lowerBound] + "/\(index).mp4?" + first[name.upperBound...].dropLast(query.count)
            + "&runtimeTicks=\(index * lengthMs * ticksPerMs)&actualSegmentLengthTicks=\(lengthMs * ticksPerMs)"
    }

    /// The milliseconds in an `#EXTINF:` line, or nil when it is not a usable duration.
    private static func segmentDurationMs(_ line: String) -> Double? {
        let raw = line.dropFirst("#EXTINF:".count).split(separator: ",", omittingEmptySubsequences: false).first ?? ""
        guard let seconds = Double(raw), seconds.isFinite, seconds > 0 else { return nil }
        return seconds * 1000
    }

    /// Asks once for a media segment, so the server starts converting there. The answer is not used.
    static func requestSegment(_ url: URL, headers: [String: String], timeout: Double = 30) async {
        _ = await probeServed(url, headers: headers, fully: true, timeout: timeout, phase: .segment, observe: nil)
    }

    // MARK: - Playlist parsing (line-oriented; PMS output is simple)

    /// A playlist entry's address, if it is on the playlist's own server.
    static func serverURL(_ entry: String, baseURL: URL) -> URL? {
        guard let url = URL(string: entry, relativeTo: baseURL)?.absoluteURL,
              ServerRedirectPolicy.allows(from: baseURL, to: url) else { return nil }
        return url
    }

    /// The media segment whose `#EXTINF` span contains `targetMs`, clamped to the last segment.
    /// Only a media playlist with valid durations qualifies; a master playlist returns nil.
    static func segmentURL(containingMs targetMs: Int, inMediaPlaylist playlist: String, baseURL: URL) -> URL? {
        guard playlistTopology(playlist).kind == .media else { return nil }
        var segmentStartMs = 0.0
        var pendingDuration: Double?
        var last: URL?
        for line in playlist.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#EXTINF:") {
                guard let duration = segmentDurationMs(trimmed) else { return nil }
                pendingDuration = duration
            } else if !trimmed.isEmpty, !trimmed.hasPrefix("#"), let duration = pendingDuration {
                pendingDuration = nil
                last = serverURL(trimmed, baseURL: baseURL)
                if Double(max(0, targetMs)) < segmentStartMs + duration { return last }
                segmentStartMs += duration
            }
        }
        return last
    }

    /// The start URL must be a master. Given a media playlist, its first URI is segment 0,
    /// and fetching that as a "child" makes Emby start a competing transcode from zero (#421).
    static func childPlaylistURL(inStartPlaylist playlist: String, baseURL: URL) -> URL? {
        guard playlistTopology(playlist).kind == .master else { return nil }
        return firstMediaPlaylistURL(inMaster: playlist, baseURL: baseURL)
    }

    static func firstMediaPlaylistURL(inMaster playlist: String, baseURL: URL) -> URL? {
        for line in playlist.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            return serverURL(trimmed, baseURL: baseURL)
        }
        return nil
    }

    static func mapURI(inChild playlist: String, baseURL: URL) -> URL? {
        for line in playlist.split(whereSeparator: \.isNewline) {
            guard line.hasPrefix("#EXT-X-MAP:") else { continue }
            guard let range = line.range(of: "URI=\"") else { continue }
            let rest = line[range.upperBound...]
            guard let end = rest.firstIndex(of: "\"") else { continue }
            return serverURL(String(rest[..<end]), baseURL: baseURL)
        }
        return nil
    }

    static func firstSegmentURL(inChild playlist: String, baseURL: URL) -> URL? {
        for line in playlist.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            return serverURL(trimmed, baseURL: baseURL)
        }
        return nil
    }

    // MARK: - Transport

    private static func request(_ url: URL, headers: [String: String], timeout: Double) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = max(2, min(timeout, 30))
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        return request
    }

    private static func fetchPlaylist(_ url: URL, headers: [String: String], timeout: Double,
                                      phase: Observation.Phase,
                                      observe: (@Sendable (Observation) -> Void)?) async -> String? {
        guard timeout > 0 else { return nil }
        let started = ContinuousClock.now
        var status: Int?
        var errorCode: Int?
        var playlist: String?
        defer { observe?(observation(phase: phase, started: started, url: url, status: status,
                                    error: errorCode, success: playlist != nil, playlist: playlist)) }
        do {
            let (data, response) = try await ServerSession.shared.serverData(for: request(url, headers: headers, timeout: timeout))
            status = (response as? HTTPURLResponse)?.statusCode
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            playlist = String(data: data, encoding: .utf8)
            return playlist
        } catch {
            errorCode = (error as? URLError)?.code.rawValue
            return nil
        }
    }

    /// True once the server serves the resource. `fully: false` reads only the first byte
    /// (session segments are tens of MB) — a served first byte is the signal AVPlayer's
    /// "no response" deadline needs.
    private static func probeServed(_ url: URL, headers: [String: String], fully: Bool, timeout: Double,
                                    phase: Observation.Phase,
                                    observe: (@Sendable (Observation) -> Void)?) async -> Bool {
        guard timeout > 0 else { return false }
        let started = ContinuousClock.now
        var status: Int?
        var errorCode: Int?
        var success = false
        defer { observe?(observation(phase: phase, started: started, url: url, status: status,
                                    error: errorCode, success: success)) }
        do {
            if fully {
                let (_, response) = try await ServerSession.shared.serverData(for: request(url, headers: headers, timeout: timeout))
                status = (response as? HTTPURLResponse)?.statusCode
                success = status == 200
                return success
            }
            let (bytes, response) = try await ServerSession.shared.serverBytes(for: request(url, headers: headers, timeout: timeout))
            status = (response as? HTTPURLResponse)?.statusCode
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return false }
            for try await _ in bytes { success = true; return true } // first byte is enough; dropping the sequence cancels the task
            return false
        } catch {
            errorCode = (error as? URLError)?.code.rawValue
            return false
        }
    }
}
