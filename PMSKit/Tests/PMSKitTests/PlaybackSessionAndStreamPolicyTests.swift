import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import PMSKit

// MARK: - ChapterSelectionTests

// Three chapters starting at 0ms, 12_000ms, 28_000ms.
private let chapters: [Chapter] = [
    Chapter(id: 1, tag: "Cold Open", startTimeOffset: 0),
    Chapter(id: 2, tag: "The Heist",  startTimeOffset: 12_000),
    Chapter(id: 3, tag: "Aftermath",  startTimeOffset: 28_000),
]

@Test func midChapterReturnsThatChapter() {
    #expect(chapters.indexOfChapter(at: 15_000) == 1)
}

@Test func exactBoundaryReturnsThatChapter() {
    #expect(chapters.indexOfChapter(at: 12_000) == 1)
}

@Test func firstChapterStartReturnsZero() {
    #expect(chapters.indexOfChapter(at: 0) == 0)
}

@Test func pastLastStartReturnsLast() {
    #expect(chapters.indexOfChapter(at: 999_999) == 2)
}

@Test func beforeFirstChapterReturnsNil() {
    let later = [Chapter(id: 1, tag: "Late", startTimeOffset: 5_000)]
    #expect(later.indexOfChapter(at: 1_000) == nil)
}

@Test func emptyListReturnsNil() {
    #expect([Chapter]().indexOfChapter(at: 0) == nil)
}

@Test func skipsChaptersWithNilStart() {
    let mixed = [
        Chapter(id: 1, tag: "A", startTimeOffset: nil),
        Chapter(id: 2, tag: "B", startTimeOffset: 10_000),
    ]
    #expect(mixed.indexOfChapter(at: 12_000) == 1)
}

@Test func allNilStartsReturnNil() {
    let noStarts = [Chapter(id: 1, tag: "X", startTimeOffset: nil)]
    #expect(noStarts.indexOfChapter(at: 0) == nil)
}

// MARK: - DeviceProfileDVTests

/// GH #196 spike (a): experimental Dolby Vision advertising in the device profiles.
/// Default-off is a hard acceptance criterion — the shipping profiles must be unchanged.
@Suite("Device profile DV advertising (experimental)")
struct DeviceProfileDVTests {
    @Test func plexProfilesOmitDVByDefault() {
        let streaming = DeviceProfile.streaming(maxVideoBitrateKbps: 8000)
        let probe = DeviceProfile.directPlayProbe(maxVideoBitrateKbps: 8000)
        #expect(!streaming.clientProfileExtra.lowercased().contains("dvh"))
        #expect(!probe.clientProfileExtra.lowercased().contains("dvh"))
    }

    @Test func plexProfilesAdvertiseDVWhenEnabled() {
        let streaming = DeviceProfile.streaming(maxVideoBitrateKbps: 8000, advertiseDolbyVision: true)
        let probe = DeviceProfile.directPlayProbe(maxVideoBitrateKbps: 8000,
                                                  advertiseDolbyVision: true)
        for extra in [streaming.clientProfileExtra, probe.clientProfileExtra] {
            #expect(extra.contains("dvh1"))
            #expect(extra.contains("dvhe"))
            // The DV additions ride the Extra; the base profile name stays Generic
            // (enforced at the request layer) and the existing targets stay present.
            #expect(extra.contains("add-transcode-target"))
        }
    }

    private func deviceProfileJSON(_ request: URLRequest) throws -> String {
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let profile = try #require(body["DeviceProfile"])
        let profileData = try JSONSerialization.data(withJSONObject: profile)
        return String(decoding: profileData, as: UTF8.self)
    }

    @Test func jellyfinProfileOmitsDVByDefault() throws {
        let req = try JellyfinPlayback.playbackInfoRequest(
            server: TestFixtures.jellyfinServer, token: "t", identity: TestFixtures.jellyfinIdentity,
            itemId: "m1", userId: "u1", maxStreamingBitrate: 8_000_000)
        let json = try deviceProfileJSON(req)
        #expect(!json.contains("DOVI"))
        #expect(!json.lowercased().contains("dvh"))
    }

    @Test func jellyfinProfileAdvertisesDVWhenEnabled() throws {
        let req = try JellyfinPlayback.playbackInfoRequest(
            server: TestFixtures.jellyfinServer, token: "t", identity: TestFixtures.jellyfinIdentity,
            itemId: "m1", userId: "u1", maxStreamingBitrate: 8_000_000,
            advertiseDolbyVision: true)
        let json = try deviceProfileJSON(req)
        // VideoRangeType condition is the signal Jellyfin uses to keep dvcC/RPUs on remux.
        #expect(json.contains("VideoRangeType"))
        #expect(json.contains("DOVIWithHDR10"))
    }

    @Test func embyProfileOmitsDVByDefault() throws {
        let req = try EmbyPlayback.playbackInfoRequest(
            server: TestFixtures.embyServer, token: "t", identity: TestFixtures.embyIdentity,
            userId: "u1", itemId: "m1", maxStreamingBitrate: 8_000_000)
        let json = try deviceProfileJSON(req)
        #expect(!json.contains("DOVI"))
        #expect(!json.lowercased().contains("dvh"))
    }

    @Test func embyProfileAdvertisesDVWhenEnabled() throws {
        let req = try EmbyPlayback.playbackInfoRequest(
            server: TestFixtures.embyServer, token: "t", identity: TestFixtures.embyIdentity,
            userId: "u1", itemId: "m1", maxStreamingBitrate: 8_000_000,
            advertiseDolbyVision: true)
        let json = try deviceProfileJSON(req)
        #expect(json.contains("VideoRangeType"))
        #expect(json.contains("DOVIWithHDR10"))
    }
}

// MARK: - HLSPlaylistSummaryTests

@Test func hlsSummaryParsesSingleVariantMaster() {
    let body = """
    #EXTM3U
    #EXT-X-STREAM-INF:BANDWIDTH=8096000,RESOLUTION=1920x1080,CODECS="avc1.640028,mp4a.40.2"
    index.m3u8
    """

    let summary = HLSPlaylistSummary.parse(body)

    #expect(summary.isMasterPlaylist)
    #expect(!summary.isAdaptive)
    #expect(summary.variants.count == 1)
    #expect(summary.variants[0].bandwidthBps == 8_096_000)
    #expect(summary.variants[0].resolution == "1920x1080")
    #expect(summary.variants[0].codecs == "avc1.640028,mp4a.40.2")
    #expect(summary.variants[0].uri == "index.m3u8")
}

@Test func hlsSummaryDetectsAdaptiveMaster() {
    let body = """
    #EXTM3U
    #EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1280x720
    low/index.m3u8
    #EXT-X-STREAM-INF:BANDWIDTH=8000000,RESOLUTION=1920x1080
    high/index.m3u8
    """

    let summary = HLSPlaylistSummary.parse(body)

    #expect(summary.isAdaptive)
    #expect(summary.variants.map(\.bandwidthBps) == [2_500_000, 8_000_000])
    #expect(summary.variants.map(\.uri) == ["low/index.m3u8", "high/index.m3u8"])
}

@Test func hlsSummaryTreatsMediaPlaylistAsNonMaster() {
    let body = """
    #EXTM3U
    #EXT-X-TARGETDURATION:10
    #EXTINF:10.0,
    segment-0.ts
    """

    let summary = HLSPlaylistSummary.parse(body)

    #expect(!summary.isMasterPlaylist)
    #expect(!summary.isAdaptive)
    #expect(summary.variants.isEmpty)
}

// MARK: - PlaylistRewriterDVTests

/// GH #196 spike (b): inject Dolby Vision signalling attributes into master playlists so a
/// copy-remuxed DV bitstream is *signalled* as DV to AVPlayer instead of read as plain HEVC.
@Suite("PlaylistRewriter DV injection")
struct PlaylistRewriterDVTests {
    private let upstream = URL(string: "https://plex.example.internal:32400")!
    private let loopback = URL(string: "http://127.0.0.1:8888")!

    private func rewriter(_ injection: MediaSessionDolbyVisionInjection?) -> PlaylistRewriter {
        PlaylistRewriter(upstreamBase: upstream,
                         loopbackBase: loopback,
                         dolbyVisionInjection: injection)
    }

    private let masterPlaylist = """
    #EXTM3U
    #EXT-X-STREAM-INF:BANDWIDTH=62723000,CODECS="hvc1.2.4.L153.B0,ec-3",RESOLUTION=3840x2160
    video.m3u8
    """

    private let mediaPlaylist = """
    #EXTM3U
    #EXT-X-TARGETDURATION:6
    #EXTINF:6.006,
    segment0.ts
    """

    @Test func injectsSupplementalCodecsAndVideoRangeOnMaster() {
        let injection = MediaSessionDolbyVisionInjection(supplementalCodecs: "dvh1.08.06/db1p",
                                                         videoRange: "PQ")
        let out = String(decoding: rewriter(injection).rewrite(Data(masterPlaylist.utf8),
                                                               contentType: "application/vnd.apple.mpegurl"),
                         as: UTF8.self)
        let streamInf = out.split(separator: "\n").first { $0.hasPrefix("#EXT-X-STREAM-INF:") }!
        #expect(streamInf.contains(#"SUPPLEMENTAL-CODECS="dvh1.08.06/db1p""#))
        #expect(streamInf.contains("VIDEO-RANGE=PQ"))
        // URI line untouched.
        #expect(out.contains("\nvideo.m3u8"))
    }

    @Test func doesNotDuplicateExistingAttributes() {
        let already = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=1000,CODECS="hvc1",SUPPLEMENTAL-CODECS="dvh1.08.06/db1p",VIDEO-RANGE=PQ
        video.m3u8
        """
        let injection = MediaSessionDolbyVisionInjection(supplementalCodecs: "dvh1.08.06/db1p",
                                                         videoRange: "PQ")
        let out = String(decoding: rewriter(injection).rewrite(Data(already.utf8),
                                                               contentType: "application/vnd.apple.mpegurl"),
                         as: UTF8.self)
        #expect(out.components(separatedBy: "SUPPLEMENTAL-CODECS").count == 2)
        #expect(out.components(separatedBy: "VIDEO-RANGE").count == 2)
    }

    @Test func leavesMediaPlaylistsUntouched() {
        let injection = MediaSessionDolbyVisionInjection(supplementalCodecs: "dvh1.08.06/db1p",
                                                         videoRange: "PQ")
        let out = rewriter(injection).rewrite(Data(mediaPlaylist.utf8),
                                              contentType: "application/vnd.apple.mpegurl")
        #expect(out == Data(mediaPlaylist.utf8))
    }

    @Test func nilInjectionLeavesMasterUntouched() {
        let out = rewriter(nil).rewrite(Data(masterPlaylist.utf8),
                                        contentType: "application/vnd.apple.mpegurl")
        #expect(out == Data(masterPlaylist.utf8))
    }

    @Test func injectionDerivedFromDolbyVisionInfo() {
        // HDR10-compatible base layers (compat 1/6) → PQ + db1p brand.
        let p8c1 = MediaSessionDolbyVisionInjection.forDolbyVision(
            VideoDolbyVisionInfo(profile: 8, level: 6, blCompatibilityID: 1,
                                 rpuPresent: true, elPresent: false, blPresent: true))
        #expect(p8c1 == MediaSessionDolbyVisionInjection(supplementalCodecs: "dvh1.08.06/db1p",
                                                         videoRange: "PQ"))
        // HLG-compatible (compat 4) → HLG + db4h.
        let p8c4 = MediaSessionDolbyVisionInjection.forDolbyVision(
            VideoDolbyVisionInfo(profile: 8, level: 5, blCompatibilityID: 4,
                                 rpuPresent: true, elPresent: false, blPresent: true))
        #expect(p8c4 == MediaSessionDolbyVisionInjection(supplementalCodecs: "dvh1.08.05/db4h",
                                                         videoRange: "HLG"))
        // P5 (compat 0) has no supplemental/fallback form — never inject.
        let p5 = MediaSessionDolbyVisionInjection.forDolbyVision(
            VideoDolbyVisionInfo(profile: 5, level: 6, blCompatibilityID: 0,
                                 rpuPresent: true, elPresent: nil, blPresent: true))
        #expect(p5 == nil)
        // Unknown compat → never inject (claiming DV the segments may not carry causes
        // exactly the garbage this issue exists to prevent).
        let unknown = MediaSessionDolbyVisionInjection.forDolbyVision(
            VideoDolbyVisionInfo(profile: 7, level: 6, blCompatibilityID: nil,
                                 rpuPresent: true, elPresent: true, blPresent: true))
        #expect(unknown == nil)
    }
}

// MARK: - RemoteStreamLifecyclePolicyTests

@Suite("Remote stream lifecycle policy")
struct RemoteStreamLifecyclePolicyTests {
    @Test("Reopen result is accepted only for current non-cancelled generation")
    func acceptsOnlyCurrentNonCancelledGeneration() {
        #expect(RemoteStreamLifecyclePolicy.acceptsReopenResult(capturedGeneration: 7,
                                                               currentGeneration: 7,
                                                               isCancelled: false))
        #expect(!RemoteStreamLifecyclePolicy.acceptsReopenResult(capturedGeneration: 7,
                                                                currentGeneration: 8,
                                                                isCancelled: false))
        #expect(!RemoteStreamLifecyclePolicy.acceptsReopenResult(capturedGeneration: 7,
                                                                currentGeneration: 7,
                                                                isCancelled: true))
    }

    @Test("Same play session skips prior stop")
    func samePlaySessionSkipsPriorStop() {
        #expect(RemoteStreamLifecyclePolicy.priorSessionStopDecision(priorPlaySessionID: "session-1",
                                                                    reopenedPlaySessionID: "session-1") == .skip(reason: "same_play_session"))
    }

    @Test("Changed or absent play session defers prior stop")
    func changedOrAbsentPlaySessionDefersStop() {
        #expect(RemoteStreamLifecyclePolicy.priorSessionStopDecision(priorPlaySessionID: "session-1",
                                                                    reopenedPlaySessionID: "session-2") == .deferStop(reason: "after_reopen_item_detached"))
        #expect(RemoteStreamLifecyclePolicy.priorSessionStopDecision(priorPlaySessionID: nil,
                                                                    reopenedPlaySessionID: "session-2") == .deferStop(reason: "after_reopen_item_detached"))
        #expect(RemoteStreamLifecyclePolicy.priorSessionStopDecision(priorPlaySessionID: "session-1",
                                                                    reopenedPlaySessionID: nil) == .deferStop(reason: "after_reopen_item_detached"))
    }

    @Test("Final teardown stops active remote session exactly once")
    func finalTeardownStopsActiveRemoteSessionExactlyOnce() {
        #expect(RemoteStreamLifecyclePolicy.finalSessionStopDecision(hasRemoteStream: true,
                                                                    didAlreadyStop: false) == .stop)
        #expect(RemoteStreamLifecyclePolicy.finalSessionStopDecision(hasRemoteStream: true,
                                                                    didAlreadyStop: true) == .skip(reason: "already_stopped"))
        #expect(RemoteStreamLifecyclePolicy.finalSessionStopDecision(hasRemoteStream: false,
                                                                    didAlreadyStop: false) == .skip(reason: "not_remote_stream"))
    }
}

// MARK: - SessionIdentityTests

@Suite("Session identity (GH #136)")
struct SessionIdentityTests {
    @Test func stableKeyUsesServerAndUserWithoutRawHostOrToken() throws {
        let key = try #require(SessionIdentity.stableServerUserKey(
            backend: .jellyfin,
            serverID: "server-123",
            baseURL: URL(string: "https://jelly.example.internal:8096/library?api_key=secret")!,
            userID: "user-456"
        ))

        #expect(key.hasPrefix("jellyfin:sid#"))
        #expect(key.contains("server-123") == false)
        #expect(key.contains("user-456") == false)
        #expect(key.contains("jelly.example.internal") == false)
        #expect(key.contains("secret") == false)
    }

    @Test func stableKeyFallsBackToHashedCanonicalBaseURL() throws {
        let a = try #require(SessionIdentity.stableServerUserKey(
            backend: .emby,
            serverID: nil,
            baseURL: URL(string: "HTTPS://Emby.Example.Internal:8920/emby/?ApiKey=secret#frag")!,
            userID: "user-1"
        ))
        let b = try #require(SessionIdentity.stableServerUserKey(
            backend: .emby,
            serverID: nil,
            baseURL: URL(string: "https://emby.example.internal:8920/emby")!,
            userID: "user-1"
        ))

        #expect(a == b)
        #expect(a.hasPrefix("emby:url#"))
        #expect(a.contains("Emby.Example.Internal") == false)
        #expect(a.contains("emby.example.internal") == false)
        #expect(a.contains("secret") == false)
    }

    @Test func browseKeyChangesWithRevisionButStableKeyDoesNot() throws {
        let server = URL(string: "https://media.example.test")!
        let stable = try #require(SessionIdentity.stableServerUserKey(
            backend: .plex,
            serverID: "machine-1",
            baseURL: server,
            userID: "user-1"
        ))
        let rev1 = SessionIdentity.browseSessionKey(backend: .plex,
                                                    serverID: "machine-1",
                                                    baseURL: server,
                                                    userID: "user-1",
                                                    authRevision: 1)
        let rev2 = SessionIdentity.browseSessionKey(backend: .plex,
                                                    serverID: "machine-1",
                                                    baseURL: server,
                                                    userID: "user-1",
                                                    authRevision: 2)

        #expect(rev1 != rev2)
        #expect(rev1.hasPrefix(stable))
        #expect(rev2.hasPrefix(stable))
        #expect(rev1.contains("token") == false)
    }

    @Test func canonicalBaseURLDropsQueryFragmentAndTrailingSlash() {
        let url = URL(string: "https://example.test:443/emby/?X-Emby-Token=secret#frag")!
        #expect(SessionIdentity.canonicalBaseURLIdentity(url) == "https://example.test:443/emby")
    }
}

// MARK: - SharePlayPlaybackAttachmentRevisionTests

@Suite("SharePlay playback attachment revision (#198)")
struct SharePlayPlaybackAttachmentRevisionTests {
    @Test("An unchanged item must reattach when the group session is replaced")
    func replacementSessionChangesRevision() {
        let first = SharePlayPlaybackAttachmentRevision(sessionGeneration: 1, itemID: "item-a")
        let replacement = SharePlayPlaybackAttachmentRevision(sessionGeneration: 2, itemID: "item-a")

        #expect(first != replacement)
    }

    @Test("A replacement player item must reattach within the same group session")
    func replacementItemChangesRevision() {
        let first = SharePlayPlaybackAttachmentRevision(sessionGeneration: 1, itemID: "item-a")
        let replacement = SharePlayPlaybackAttachmentRevision(sessionGeneration: 1, itemID: "item-b")

        #expect(first != replacement)
    }

    @Test("A successfully attached item and session remain idempotent")
    func unchangedAttachmentIsEqual() {
        let first = SharePlayPlaybackAttachmentRevision(sessionGeneration: 7, itemID: "item-a")
        let repeated = SharePlayPlaybackAttachmentRevision(sessionGeneration: 7, itemID: "item-a")

        #expect(first == repeated)
    }
}

// MARK: - StreamRoleMappingTests

@Suite("Cross-backend stream roles")
struct StreamRoleMappingTests {
    @Test func plexExplicitRoleFlagsWinOverDisplayTitles() throws {
        let json = """
        {"id":1,"streamType":2,"languageCode":"eng","displayTitle":"English",
         "commentary":true,"visualImpaired":false}
        """
        let stream = try JSONDecoder().decode(Stream.self, from: Data(json.utf8))
        #expect(stream.audioRole == .commentary)
        #expect(stream.pickerLabel(fallback: "Track") == "English (Commentary)")

        let subtitleJSON = """
        {"id":2,"streamType":3,"languageCode":"eng","displayTitle":"English",
         "hearingImpaired":true,"forced":false,"external":true,"textSubtitle":true}
        """
        let subtitle = try JSONDecoder().decode(Stream.self, from: Data(subtitleJSON.utf8))
        #expect(subtitle.subtitleRole == .hearingImpaired)
        #expect(subtitle.pickerLabel(fallback: "Subtitle") == "English (SDH/CC) (External) (Text)")
    }

    @Test func jellyfinAndEmbyExplicitFactsBridgeToCanonicalStreams() throws {
        let jellyfin = try decodeMediaBrowser("""
        {"Index":4,"Type":"Subtitle","Codec":"srt","Language":"eng","DisplayTitle":"English",
         "IsForced":true,"IsHearingImpaired":false,"IsExternal":true,"IsTextSubtitleStream":true}
        """)
        let jellyfinStream = try #require(jellyfin.toCanonicalStream(fallbackID: 1))
        #expect(jellyfinStream.subtitleRole == .forced)
        #expect(jellyfinStream.external == true)
        #expect(jellyfinStream.textSubtitle == true)

        let emby = try decodeMediaBrowser("""
        {"Index":2,"Type":"Audio","Language":"eng","DisplayTitle":"English",
         "IsCommentary":false,"IsVisualImpaired":true,"IsDefault":true,"IsSelected":true}
        """)
        let embyStream = try #require(emby.toCanonicalStream(fallbackID: 1))
        #expect(embyStream.audioRole == .audioDescription)
        #expect(embyStream.isDefault == true)
        #expect(embyStream.selected == true)
    }

    @Test func titleParsingIsOnlyFallbackAndOfflineTrackKeepsRole() throws {
        let legacy = Stream(id: 7, streamType: StreamType.audio.rawValue,
                            languageCode: "eng", title: "Director Commentary")
        #expect(legacy.audioRole == .commentary)
        let explicit = Stream(id: 8, streamType: StreamType.audio.rawValue,
                              displayTitle: "Director Commentary", commentary: false)
        // An explicit backend fact wins over a contradictory display title.
        #expect(explicit.audioRole == .main)
        let explicitMain = Stream(id: 10, streamType: StreamType.audio.rawValue,
                                  displayTitle: "Director Commentary", visualImpaired: false,
                                  commentary: false)
        #expect(explicitMain.audioRole == .main)

        let subtitle = Stream(id: 9, streamType: StreamType.subtitle.rawValue,
                              codec: "srt", languageCode: "eng", forced: true, external: true,
                              textSubtitle: true)
        let track = try #require(OfflineTextSubtitleCachePlanner.track(
            for: subtitle, relativePath: "fixture.sub.9.srt", fallbackIndex: 0))
        #expect(track.role == .forced)
        #expect(track.displayName.contains("Forced"))
    }

    private func decodeMediaBrowser(_ json: String) throws -> MediaBrowserItemMediaStreamDto {
        try JSONDecoder().decode(MediaBrowserItemMediaStreamDto.self, from: Data(json.utf8))
    }
}

// MARK: - StreamSelectionTests

private let server = URL(string: "https://192.0.2.10:32400")!
private let id = ClientIdentity(clientIdentifier: "CID", product: "Labstream", version: "0.1.0", deviceName: "AVP")

@Test func audioStreamSelectionShape() {
    let r = StreamSelectionRequest.selectAudioStream(server: server, token: "tok", identity: id,
                                                     partID: 555, audioStreamID: 9876)
    #expect(r.url.path == "/library/parts/555")
    #expect(r.method == "PUT")
    func v(_ n: String) -> String? { r.queryItems.first { $0.name == n }?.value }
    #expect(v("audioStreamID") == "9876")
    #expect(v("allParts") == "1")
    #expect(v("X-Plex-Token") == "tok")
    #expect(r.headers["X-Plex-Token"] == "tok")
    #expect(v("X-Plex-Client-Identifier") == "CID")
}

@Test func subtitleStreamSelectionShape() {
    let r = StreamSelectionRequest.selectSubtitleStream(server: server, token: "tok", identity: id,
                                                        partID: 555, subtitleStreamID: 0)
    #expect(r.url.path == "/library/parts/555")
    #expect(r.method == "PUT")
    func v(_ n: String) -> String? { r.queryItems.first { $0.name == n }?.value }
    #expect(v("subtitleStreamID") == "0")   // 0 = subtitles off
    #expect(v("allParts") == "1")
}

// MARK: - SubtitlePresentationPolicyTests

@Suite("Subtitle presentation policies")
struct SubtitlePresentationPolicyTests {
    @Test("soft and offline text routes never claim burn-in")
    func clientRenderedRoutes() {
        for route in [SubtitleDeliveryRoute.avFoundationSoft, .offlineTextSidecar, .off] {
            #expect(SubtitleBurnRiskPolicy.verdict(route: route,
                                                   isCurrentSelection: false,
                                                   serverEvidence: .unavailable) == .none)
        }
    }

    @Test("Emby encoded-selection profile proves burn before selection")
    func embyProfileEvidence() {
        #expect(SubtitleBurnRiskPolicy.verdict(route: .embyEncodedSelection,
                                               isCurrentSelection: false,
                                               serverEvidence: .unavailable) == .required)
    }

    @Test("Plex structured burn decision proves active burn")
    func plexDecisionEvidence() {
        #expect(SubtitleBurnRiskPolicy.verdict(
            route: .plexMetadata,
            isCurrentSelection: true,
            serverEvidence: .videoTranscode(subtitleDecision: "burn", reasons: [])) == .required)
        #expect(SubtitleBurnRiskPolicy.verdict(
            route: .plexMetadata,
            isCurrentSelection: false,
            serverEvidence: .videoTranscode(subtitleDecision: "burn", reasons: [])) == .uncertain)
    }

    @Test("Jellyfin subtitle-specific transcode reason proves active burn")
    func jellyfinDecisionEvidence() {
        #expect(SubtitleBurnRiskPolicy.verdict(
            route: .jellyfinMetadata,
            isCurrentSelection: true,
            serverEvidence: .videoTranscode(
                subtitleDecision: nil,
                reasons: ["SubtitleCodecNotSupported"])) == .required)
        #expect(SubtitleBurnRiskPolicy.verdict(
            route: .jellyfinMetadata,
            isCurrentSelection: true,
            serverEvidence: .videoTranscode(
                subtitleDecision: nil,
                reasons: ["ContainerNotSupported"])) == .uncertain)
    }

    @Test("confirmation is limited to a material lane change")
    func confirmationPolicy() {
        #expect(SubtitleBurnRiskPolicy.shouldConfirm(candidate: .required,
                                                     isAlreadySelected: false,
                                                     activeVideoIsTranscoding: false))
        #expect(!SubtitleBurnRiskPolicy.shouldConfirm(candidate: .required,
                                                      isAlreadySelected: true,
                                                      activeVideoIsTranscoding: false))
        #expect(!SubtitleBurnRiskPolicy.shouldConfirm(candidate: .required,
                                                      isAlreadySelected: false,
                                                      activeVideoIsTranscoding: true))
        #expect(!SubtitleBurnRiskPolicy.shouldConfirm(candidate: .uncertain,
                                                      isAlreadySelected: false,
                                                      activeVideoIsTranscoding: false))
    }

    @Test("style ownership remains distinct from burn risk")
    func styleCapability() {
        #expect(SubtitleStyleCapabilityPolicy.capability(
            route: .avFoundationSoft, burnVerdict: .none) == .nativeAVFoundationPreview)
        #expect(SubtitleStyleCapabilityPolicy.capability(
            route: .offlineTextSidecar, burnVerdict: .none) == .offlineSystemProfile)
        #expect(SubtitleStyleCapabilityPolicy.capability(
            route: .plexMetadata, burnVerdict: .uncertain) == .unavailableUntilDeliveryIsKnown)
        #expect(SubtitleStyleCapabilityPolicy.capability(
            route: .jellyfinMetadata, burnVerdict: .required)
            == .unavailableServerOrSourceRendered)
        #expect(SubtitleStyleCapabilityPolicy.capability(
            route: .avFoundationSoft, burnVerdict: .none, isImageOrAuthoredStyle: true)
            == .unavailableServerOrSourceRendered)
    }
}
