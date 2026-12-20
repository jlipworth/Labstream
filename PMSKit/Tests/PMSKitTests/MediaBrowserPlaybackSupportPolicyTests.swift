import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import PMSKit

// MARK: - EmbyCopyReopenRetryPolicyTests

@Suite struct EmbyCopyReopenRetryPolicyTests {
    private func retry(isEmby: Bool = true, copy: Bool = true, ceiling: Int = 0, approved: Bool = false,
                       used: Bool = false, terminal: Bool = false) -> Bool {
        EmbyCopyReopenRetryPolicy.shouldRetry(isEmby: isEmby, videoCopyEnforced: copy,
            bitrateCeilingKbps: ceiling, videoTranscodeApproved: approved,
            retryAlreadyUsed: used, failureIsTerminal: terminal)
    }

    @Test func retriesAVerifiedEmbyCopyFailureOnce() {
        #expect(retry())
        #expect(!retry(used: true))
    }

    @Test func leavesOtherLanesAndTerminalFailuresToTheExistingPath() {
        #expect(!retry(isEmby: false))
        #expect(!retry(copy: false))
        #expect(!retry(ceiling: 8_000))
        #expect(!retry(approved: true))
        #expect(!retry(terminal: true))
    }
}

// MARK: - EmbyHEVCSDRTimelinePolicyTests

struct EmbyHEVCSDRTimelinePolicyTests {
    private let url = URL(string: "https://emby.example.internal/videos/item/master.m3u8?TranscodeReasons=ContainerNotSupported&StartTimeTicks=90000000&PlaySessionId=fixture")!

    private func source(codec: String = "hevc", format: VideoHDRFormat = .sdr,
                        depth: Int? = 10, bitrate: Int? = 4000) -> MediaBrowserPlaybackSourceMetadata {
        MediaBrowserPlaybackSourceMetadata(bitrate: bitrate, videoCodec: codec,
            hdr: VideoHDRMetadata(format: format, bitDepth: depth, colorPrimaries: nil,
                colorTransfer: nil, colorSpace: nil, colorRange: nil,
                dolbyVision: nil, hdr10PlusPresent: nil))
    }

    private func eligible(_ source: MediaBrowserPlaybackSourceMetadata?,
                          url: URL? = nil, method: MediaBrowserPlayMethod? = .transcode,
                          enforced: Bool = false, ceiling: Int = 8000, transform: Bool = false) -> Bool {
        EmbyHEVCSDRTimelinePolicy.shouldUseNativeTimeline(url: url ?? self.url, playMethod: method,
            source: source, videoCopyEnforced: enforced, bitrateCeilingKbps: ceiling,
            requiresVideoTransform: transform)
    }

    @Test func originalAndCompatibleCappedCopyUseNativeTimeline() {
        #expect(eligible(source(), enforced: true, ceiling: 0))
        #expect(eligible(source(codec: "HEVC")))
        #expect(eligible(source(bitrate: 8000)))
    }

    @Test func excludesHDRUnknownAndOtherSourceFormats() {
        for format in VideoHDRFormat.allCases where format != .sdr {
            #expect(!eligible(source(format: format), enforced: true))
        }
        #expect(!eligible(nil))
        #expect(!eligible(MediaBrowserPlaybackSourceMetadata(videoCodec: "hevc")))
        for depth in [nil, 8, 12] as [Int?] { #expect(!eligible(source(depth: depth))) }
        for codec in ["h264", "av1", ""] { #expect(!eligible(source(codec: codec))) }
    }

    @Test func preservesEncodeAndUnknownNegotiationPaths() {
        for bitrate in [nil, 0, 8001] as [Int?] { #expect(!eligible(source(bitrate: bitrate))) }
        #expect(!eligible(source(), ceiling: 0))
        #expect(!eligible(source(), enforced: true, transform: true))
        for method in [nil, .directPlay, .directStream] as [MediaBrowserPlayMethod?] {
            #expect(!eligible(source(), method: method))
        }
        for query in ["", "TranscodeReasons=", "TranscodeReasons=VideoCodecNotSupported",
                      "TranscodeReasons=ContainerNotSupported,Unknown",
                      "TranscodeReasons=ContainerNotSupported&transcodereasons=ContainerNotSupported"] {
            #expect(!eligible(source(), url: URL(string: "https://emby.example.internal/master.m3u8?" + query)!))
        }
        #expect(!eligible(source(), url: URL(string: "https://emby.example.internal/video.mp4")!, enforced: true))
    }

    @Test func fullTimelineRetainsSessionAuthorityAndFragmentedMP4() throws {
        let original = URL(string: url.absoluteString + "&SegmentContainer=m4s&VideoCodec=hevc&AudioStreamIndex=1")!
        let full = try #require(EmbyVideoCopyPolicy.fullTimelineURL(original))
        let items = try #require(URLComponents(url: full, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(!items.contains { $0.name.lowercased() == "starttimeticks" })
        for (name, value) in [("PlaySessionId", "fixture"), ("SegmentContainer", "m4s"),
                              ("VideoCodec", "hevc"), ("AudioStreamIndex", "1")] {
            #expect(items.first { $0.name == name }?.value == value)
        }
    }
}

// MARK: - EmbyStartupPrewarmPolicyTests

struct EmbyStartupPrewarmPolicyTests {
    @Test func warmsOnlyColdAV1Transcodes() {
        for resume in [nil, 0] as [Int?] {
            #expect(EmbyStartupPrewarmPolicy.shouldPrewarm(isTranscode: true, videoCodec: "AV1", resumeMilliseconds: resume))
            #expect(!EmbyStartupPrewarmPolicy.shouldPrewarm(isTranscode: false, videoCodec: "av1", resumeMilliseconds: resume))
            for codec in [nil, "h264", "hevc", ""] as [String?] {
                #expect(!EmbyStartupPrewarmPolicy.shouldPrewarm(isTranscode: true, videoCodec: codec, resumeMilliseconds: resume))
            }
        }
        for resume in [-1, 1, 60_000] {
            #expect(!EmbyStartupPrewarmPolicy.shouldPrewarm(isTranscode: true, videoCodec: "av1", resumeMilliseconds: resume))
        }
        #expect(EmbyStartupPrewarmPolicy.budgetSeconds == 20)
    }
}

// MARK: - JellyfinVideoCopyPolicyTests

@Suite struct JellyfinVideoCopyPolicyTests {
    let base = URL(string: "https://jellyfin.example.internal/Videos/item/master.m3u8?ApiKey=fixture&VideoCodec=hevc&AudioCodec=aac&PlaySessionId=session&SubtitleStreamIndex=-1")!

    @Test func permitsContainerAndAudioConversionButNotVideoTransforms() {
        #expect(JellyfinVideoCopyPolicy.canAttemptCopy(videoCodec: "hevc",
            transcodeReasons: ["ContainerNotSupported", "AudioCodecNotSupported"], requiresVideoTransform: false))
        for reason in ["VideoCodecNotSupported", "VideoProfileNotSupported", "SubtitleCodecNotSupported", "Unknown"] {
            #expect(!JellyfinVideoCopyPolicy.canAttemptCopy(videoCodec: "hevc",
                transcodeReasons: [reason], requiresVideoTransform: false))
        }
        #expect(!JellyfinVideoCopyPolicy.canAttemptCopy(videoCodec: "hevc", transcodeReasons: [], requiresVideoTransform: true))
        #expect(!JellyfinVideoCopyPolicy.canAttemptCopy(videoCodec: nil, transcodeReasons: [], requiresVideoTransform: false))
    }

    @Test func copyRequestPreservesAuthorityAudioAndSelection() throws {
        let url = try #require(JellyfinVideoCopyPolicy.copyURL(base))
        let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        for (key, value) in ["ApiKey": "fixture", "PlaySessionId": "session", "AudioCodec": "aac",
                              "SubtitleStreamIndex": "-1", "VideoCodec": "copy", "SegmentContainer": "mp4"] {
            #expect(query.filter { $0.name == key }.map(\.value) == [value])
        }
    }

    @Test func excludesHiddenSDREncoderVariants() throws {
        let masterURL = try #require(JellyfinVideoCopyPolicy.copyURL(base))
        let master = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=70000000,VIDEO-RANGE=PQ
        main.m3u8?VideoCodec=copy&AllowVideoStreamCopy=true&AudioCodec=aac&ApiKey=fixture
        #EXT-X-STREAM-INF:BANDWIDTH=70000000,VIDEO-RANGE=SDR
        main.m3u8?VideoCodec=h264&AllowVideoStreamCopy=false
        """
        let child = try #require(JellyfinVideoCopyPolicy.copyChild(in: master, baseURL: masterURL))
        #expect(child.path.hasSuffix("/main.m3u8"))
        #expect(child.query?.contains("VideoCodec=copy") == true)
        #expect(JellyfinVideoCopyPolicy.copyChild(in: master.replacingOccurrences(of: "VideoCodec=copy", with: "VideoCodec=hevc"), baseURL: masterURL) == nil)
        #expect(JellyfinVideoCopyPolicy.copyChild(in: master.replacingOccurrences(of: "main.m3u8?VideoCodec=copy", with: "https://other.example/main.m3u8?VideoCodec=copy"), baseURL: masterURL) == nil)
        #expect(JellyfinVideoCopyPolicy.copyChild(in: master + "\n#EXT-X-MEDIA:TYPE=SUBTITLES,URI=subtitle.m3u8", baseURL: masterURL) == nil)
        #expect(JellyfinVideoCopyPolicy.copyChild(in: master.replacingOccurrences(of: "VideoCodec=copy", with: "VideoCodec=copy&videocodec=h264"), baseURL: masterURL) == nil)
    }
}

// MARK: - MediaBrowserForceTranscodeTests

/// GH #196: the DV P5 guard forces a server tone-map transcode by disabling the
/// direct-play / direct-stream / video-copy lanes in the PlaybackInfo body.
@Suite("MediaBrowser force-transcode PlaybackInfo")
struct MediaBrowserForceTranscodeTests {
    private let jfServer = URL(string: "https://jellyfin.example.test/base")!
    private let jfIdentity = JellyfinClientIdentity(client: "Labstream", device: "Apple Vision Pro",
                                                    deviceId: "device-123", version: "0.1.0")
    private let embyServer = URL(string: "https://emby.example.test/emby")!
    private let embyIdentity = EmbyClientIdentity(client: "Labstream", device: "Apple Vision Pro",
                                                  deviceId: "device-123", version: "0.1.0")

    private func bodyJSON(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func jellyfinForceTranscodeDisablesCopyLanes() throws {
        let request = try JellyfinPlayback.playbackInfoRequest(
            server: jfServer, token: "token-abc", identity: jfIdentity,
            itemId: "movie-1", userId: "user-1", maxStreamingBitrate: 8_000_000,
            forcePlaybackTranscode: true)
        let body = try bodyJSON(request)
        #expect(body["EnableDirectPlay"] as? Bool == false)
        #expect(body["EnableDirectStream"] as? Bool == false)
        #expect(body["AllowVideoStreamCopy"] as? Bool == false)
        // The transcode escape hatch and audio copy must stay open.
        #expect(body["EnableTranscoding"] as? Bool == true)
        #expect(body["AllowAudioStreamCopy"] as? Bool == true)
    }

    @Test func embyForceTranscodeDisablesCopyLanes() throws {
        let request = try EmbyPlayback.playbackInfoRequest(
            server: embyServer, token: "token-abc", identity: embyIdentity,
            userId: "user-1", itemId: "movie-1", maxStreamingBitrate: 8_000_000,
            forcePlaybackTranscode: true)
        let body = try bodyJSON(request)
        #expect(body["EnableDirectPlay"] as? Bool == false)
        #expect(body["EnableDirectStream"] as? Bool == false)
        #expect(body["AllowVideoStreamCopy"] as? Bool == false)
        #expect(body["EnableTranscoding"] as? Bool == true)
        #expect(body["AllowAudioStreamCopy"] as? Bool == true)
    }
}

extension MediaBrowserForceTranscodeTests {
    /// GH #196 retest: an explicit subtitles-Off (-1 sentinel) must also drop the in-manifest
    /// subtitle renditions, or AVFoundation re-shows forced/default renditions after select(nil).
    @Test func jellyfinSubtitlesOffDropsManifestRenditions() throws {
        let offReq = try JellyfinPlayback.playbackInfoRequest(
            server: jfServer, token: "token-abc", identity: jfIdentity,
            itemId: "movie-1", userId: "user-1", maxStreamingBitrate: 8_000_000,
            subtitleStreamIndex: -1)
        let offBody = try bodyJSON(offReq)
        let offProfile = try #require(offBody["DeviceProfile"] as? [String: Any])
        let offTranscoding = try #require(offProfile["TranscodingProfiles"] as? [[String: Any]])
        #expect(offTranscoding.first?["EnableSubtitlesInManifest"] as? Bool == false)

        let defaultReq = try JellyfinPlayback.playbackInfoRequest(
            server: jfServer, token: "token-abc", identity: jfIdentity,
            itemId: "movie-1", userId: "user-1", maxStreamingBitrate: 8_000_000,
            subtitleStreamIndex: 3)
        let defaultBody = try bodyJSON(defaultReq)
        let defaultProfile = try #require(defaultBody["DeviceProfile"] as? [String: Any])
        let defaultTranscoding = try #require(defaultProfile["TranscodingProfiles"] as? [[String: Any]])
        #expect(defaultTranscoding.first?["EnableSubtitlesInManifest"] as? Bool == true)
    }
}

// MARK: - MediaBrowserPlaybackCarrierTests

@Suite("MediaBrowser playback carriers")
struct MediaBrowserPlaybackCarrierTests {
    @Test func jellyfinResolverReturnsAuthoritativeNeutralResultWithEncodingCleanupFact() throws {
        let response = try JellyfinPlaybackInfoResponse.decode(from: Data(#"""
        {
          "PlaySessionId": "play-1",
          "MediaSources": [{
            "Id": "source-1",
            "Container": "mkv",
            "Bitrate": 40000000,
            "Width": 3840,
            "Height": 2160,
            "VideoCodec": "hevc",
            "AudioCodec": "truehd",
            "SupportsTranscoding": true,
            "TranscodingUrl": "/Videos/item/master.m3u8?api_key=server-token",
            "TranscodeReasons": ["VideoCodecNotSupported"],
            "RequiredHttpHeaders": { "X-Playback-Header": "required" }
          }]
        }
        """#.utf8))

        let result: MediaBrowserPlaybackOpenResult = try JellyfinPlayback.resolveMediaBrowserStream(
            response: response,
            server: try #require(URL(string: "https://jf.example.test/base")),
            identity: JellyfinClientIdentity(client: "Labstream",
                                              device: "Vision Pro",
                                              deviceId: "device-1",
                                              version: "1.0"),
            token: "token-1",
            itemId: "item"
        )

        #expect(result.playMethod == .transcode)
        #expect(result.usesServerEncoding)
        #expect(result.transcodeReasons == ["VideoCodecNotSupported"])
        #expect(result.requiredHTTPHeaders["X-Playback-Header"] == "required")
        #expect(result.sourceMetadata == MediaBrowserPlaybackSourceMetadata(
            container: "mkv",
            width: 3840,
            height: 2160,
            bitrate: 40_000,
            videoCodec: "hevc",
            audioCodec: "truehd"
        ))
    }

    @Test func embyResolverReturnsAuthoritativeNeutralResultWithoutLosingHeaderOrCleanupFacts() throws {
        let response = try EmbyPlaybackInfoResponse.decode(from: Data(#"""
        {
          "PlaySessionId": "play-9",
          "MediaSources": [{
            "Id": "source-9",
            "Container": "mp4",
            "Bitrate": 9000000,
            "Width": 1920,
            "Height": 1080,
            "VideoCodec": "h264",
            "AudioCodec": "aac",
            "SupportsDirectStream": true,
            "DirectStreamUrl": "/videos/item/stream.mp4?MediaSourceId=source-9",
            "TranscodeReasons": ["ContainerNotSupported"],
            "AddApiKeyToDirectStreamUrl": false,
            "RequiredHttpHeaders": { "X-Playback-Header": "required" }
          }]
        }
        """#.utf8))

        let result: MediaBrowserPlaybackOpenResult = try EmbyPlayback.resolveMediaBrowserStream(
            response: response,
            server: try #require(URL(string: "https://emby.example.test/base")),
            identity: EmbyClientIdentity(client: "Labstream",
                                          device: "Vision Pro",
                                          deviceId: "device-9",
                                          version: "1.0"),
            token: "token-9",
            userId: "user-9",
            itemId: "item"
        )

        #expect(result.playMethod == .directStream)
        #expect(!result.usesServerEncoding)
        #expect(result.transcodeReasons == ["ContainerNotSupported"])
        #expect(result.requiredHTTPHeaders["X-Playback-Header"] == "required")
        #expect(result.requiredHTTPHeaders["X-Emby-Token"] == "token-9")
        #expect(result.sourceMetadata == MediaBrowserPlaybackSourceMetadata(
            container: "mp4",
            width: 1920,
            height: 1080,
            bitrate: 9_000,
            videoCodec: "h264",
            audioCodec: "aac"
        ))
    }
}

// MARK: - MediaBrowserPlaybackProgressPolicyTests

@Suite("MediaBrowser playback progress policy")
struct MediaBrowserPlaybackProgressPolicyTests {
    @Test func convertsMillisecondsToServerTicks() {
        #expect(MediaBrowserPlaybackProgressPolicy.positionTicks(milliseconds: 0) == 0)
        #expect(MediaBrowserPlaybackProgressPolicy.positionTicks(milliseconds: 1) == 10_000)
        #expect(MediaBrowserPlaybackProgressPolicy.positionTicks(milliseconds: 12_345) == 123_450_000)
        #expect(MediaBrowserPlaybackProgressPolicy.positionTicks(milliseconds: -500) == 0)
    }

    @Test func firstNonStoppedReportStartsTheSession() {
        #expect(MediaBrowserPlaybackProgressPolicy.event(for: .playing,
                                                         hasStartedSession: false) == .playing)
        #expect(MediaBrowserPlaybackProgressPolicy.event(for: .paused,
                                                         hasStartedSession: false) == .playing)
        #expect(MediaBrowserPlaybackProgressPolicy.event(for: .buffering,
                                                         hasStartedSession: false) == .playing)
    }

    @Test func subsequentNonStoppedReportsAreProgressHeartbeats() {
        #expect(MediaBrowserPlaybackProgressPolicy.event(for: .playing,
                                                         hasStartedSession: true) == .progress)
        #expect(MediaBrowserPlaybackProgressPolicy.event(for: .paused,
                                                         hasStartedSession: true) == .progress)
        #expect(MediaBrowserPlaybackProgressPolicy.event(for: .buffering,
                                                         hasStartedSession: true) == .progress)
    }

    @Test func stoppedAlwaysBuildsAStoppedEvent() {
        #expect(MediaBrowserPlaybackProgressPolicy.event(for: .stopped,
                                                         hasStartedSession: false) == .stopped)
        #expect(MediaBrowserPlaybackProgressPolicy.event(for: .stopped,
                                                         hasStartedSession: true) == .stopped)
    }
}

// MARK: - MediaBrowserPlaybackSourcePinningTests

@Suite("MediaBrowser playback source pinning")
struct MediaBrowserPlaybackSourcePinningTests {
    private let server = URL(string: "https://media.example.test")!

    @Test("Jellyfin resolves only the requested non-first source")
    func jellyfinExactSource() throws {
        let response = try JellyfinPlaybackInfoResponse.decode(from: responseData)
        let result = try JellyfinPlayback.resolveMediaBrowserStream(
            response: response, server: server,
            identity: JellyfinClientIdentity(client: "Labstream", device: "Test",
                                              deviceId: "device", version: "1"),
            token: "token", itemId: "item", preferredMediaSourceId: "selected",
            audioStreamIndex: 12, subtitleStreamIndex: 19)
        #expect(result.mediaSourceId == "selected")
        #expect(result.sourceMetadata.audioCodec == "aac")
    }

    @Test("Emby resolves only the requested non-first source")
    func embyExactSource() throws {
        let response = try EmbyPlaybackInfoResponse.decode(from: responseData)
        let result = try EmbyPlayback.resolveMediaBrowserStream(
            response: response, server: server,
            identity: EmbyClientIdentity(client: "Labstream", device: "Test",
                                          deviceId: "device", version: "1"),
            token: "token", userId: "user", itemId: "item",
            preferredMediaSourceId: "selected", audioStreamIndex: 12)
        #expect(result.mediaSourceId == "selected")
        #expect(result.sourceMetadata.audioCodec == "aac")
    }

    @Test("An explicit source never falls back when PlaybackInfo omits it")
    func missingExactSourceFails() throws {
        let jellyfin = try JellyfinPlaybackInfoResponse.decode(from: responseData)
        #expect(throws: JellyfinPlaybackError.preferredMediaSourceUnavailable("missing")) {
            _ = try JellyfinPlayback.resolveMediaBrowserStream(
                response: jellyfin, server: server,
                identity: JellyfinClientIdentity(client: "Labstream", device: "Test",
                                                  deviceId: "device", version: "1"),
                token: "token", itemId: "item", preferredMediaSourceId: "missing")
        }

        let emby = try EmbyPlaybackInfoResponse.decode(from: responseData)
        #expect(throws: EmbyPlaybackError.preferredMediaSourceUnavailable("missing")) {
            _ = try EmbyPlayback.resolveMediaBrowserStream(
                response: emby, server: server,
                identity: EmbyClientIdentity(client: "Labstream", device: "Test",
                                              deviceId: "device", version: "1"),
                token: "token", userId: "user", itemId: "item",
                preferredMediaSourceId: "missing")
        }
    }

    /// The first source is intentionally the server-favored transcode. Exact selection must still
    /// choose the second source, whose stream indices and codecs belong to a different version.
    private var responseData: Data {
        Data(#"""
        {
          "PlaySessionId": "play-1",
          "MediaSources": [
            {
              "Id": "alternate",
              "Container": "mkv",
              "AudioCodec": "ac3",
              "SupportsTranscoding": true,
              "TranscodingUrl": "/Videos/item/master.m3u8?MediaSourceId=alternate",
              "MediaStreams": [
                { "Index": 2, "Type": "Audio", "Codec": "ac3" },
                { "Index": 3, "Type": "Subtitle", "Codec": "vtt" }
              ]
            },
            {
              "Id": "selected",
              "Container": "mp4",
              "AudioCodec": "aac",
              "SupportsDirectPlay": true,
              "MediaStreams": [
                { "Index": 12, "Type": "Audio", "Codec": "aac" },
                { "Index": 19, "Type": "Subtitle", "Codec": "srt" }
              ]
            }
          ]
        }
        """#.utf8)
    }
}
