import Foundation
import Testing
@testable import Labstream

struct HLSPrewarmDiagnosticsTests {
    /// #421: a media playlist's first URI is segment 0. Treating it as a child playlist
    /// requests that segment, which starts a competing Emby transcode from zero.
    @Test func childLookupRequiresAMasterPlaylist() throws {
        let base = try #require(URL(string: "https://emby.example.internal/videos/1/main.m3u8"))
        let media = "#EXTM3U\n#EXT-X-MAP:URI=\"init.mp4\"\n#EXTINF:2,\nhls1/main/0.m4s\n#EXT-X-ENDLIST\n"
        #expect(HLSSessionPrewarmer.childPlaylistURL(inStartPlaylist: media, baseURL: base) == nil)
        let master = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000\nmain.m3u8?VideoCodec=copy\n"
        let child = HLSSessionPrewarmer.childPlaylistURL(inStartPlaylist: master, baseURL: base)
        #expect(child?.absoluteString == "https://emby.example.internal/videos/1/main.m3u8?VideoCodec=copy")
    }

    @Test func onlyEntriesOnThePlaylistsOwnServerAreWarmedUp() throws {
        let base = try #require(URL(string: "https://emby.example.internal/videos/1/main.m3u8"))
        for other in ["https://other.example.internal/x.m4s", "//other.example.internal/x.m4s",
                      "http://emby.example.internal/x.m4s"] {
            #expect(HLSSessionPrewarmer.serverURL(other, baseURL: base) == nil)
            let master = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000\n\(other)\n"
            #expect(HLSSessionPrewarmer.childPlaylistURL(inStartPlaylist: master, baseURL: base) == nil)
            let media = "#EXTM3U\n#EXT-X-MAP:URI=\"\(other)\"\n#EXTINF:2,\n\(other)\n"
            #expect(HLSSessionPrewarmer.mapURI(inChild: media, baseURL: base) == nil)
            #expect(HLSSessionPrewarmer.segmentURL(containingMs: 0, inMediaPlaylist: media, baseURL: base) == nil)
            let mixed = "#EXTINF:2,\nfirst.m4s\n#EXTINF:2,\n\(other)\n#EXTINF:2,\nlast.m4s\n"
            #expect(HLSSessionPrewarmer.segmentURL(containingMs: 2_000, inMediaPlaylist: mixed, baseURL: base) == nil)
            #expect(HLSSessionPrewarmer.segmentURL(containingMs: 4_000, inMediaPlaylist: mixed, baseURL: base)?
                .lastPathComponent == "last.m4s")
        }
        #expect(HLSSessionPrewarmer.serverURL("/videos/2.m4s", baseURL: base)?.absoluteString
            == "https://emby.example.internal/videos/2.m4s")
    }

    /// #421: the Emby copy warm must start the job at the seek target, not at segment 0.
    @Test func targetSegmentLookupWalksTheTimeline() throws {
        let base = try #require(URL(string: "https://emby.example.internal/videos/1/main.m3u8"))
        let media = """
        #EXTM3U
        #EXT-X-MAP:URI="hls1/main/init.mp4"
        #EXTINF:2.0,
        hls1/main/0.m4s
        #EXTINF:2.0,
        hls1/main/1.m4s
        #EXTINF:1.5,
        hls1/main/2.m4s
        #EXT-X-ENDLIST
        """
        func segment(_ ms: Int) -> String? {
            HLSSessionPrewarmer.segmentURL(containingMs: ms, inMediaPlaylist: media, baseURL: base)?.lastPathComponent
        }
        #expect(segment(0) == "0.m4s")
        #expect(segment(1_999) == "0.m4s")
        #expect(segment(2_000) == "1.m4s")
        #expect(segment(4_400) == "2.m4s")
        #expect(segment(99_000) == "2.m4s")
        let master = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000\nmain.m3u8\n"
        #expect(HLSSessionPrewarmer.segmentURL(containingMs: 0, inMediaPlaylist: master, baseURL: base) == nil)
        let invalid = "#EXTM3U\n#EXTINF:nan,\n0.m4s\n"
        #expect(HLSSessionPrewarmer.segmentURL(containingMs: 0, inMediaPlaylist: invalid, baseURL: base) == nil)
    }

    /// #380: an encoded Emby stream starts from a master. The warm must follow it to the child and
    /// ask for the target segment only, so the opening of the title is never converted.
    @Test func targetWarmFollowsAMasterAndRequestsOnlyTheTarget() async throws {
        let server = try await WarmServer.start()
        defer { server.stop() }
        let result = await HLSSessionPrewarmer.warmTargetSegment(playlistURL: server.url("/videos/1/master.m3u8"), targetMs: 4_500, headers: [:])
        #expect(result.outcome == .ready)
        #expect(result.polls == 1)
        #expect(server.requests.map(\.path)
            == ["/videos/1/master.m3u8", "/videos/1/main.m3u8", "/videos/1/hls1/main/2.ts"])
    }

    /// #380: Jellyfin's child address is derived so both playlists are read at once. It counts only
    /// when the master names that same child and nothing else, and no segment is requested.
    @Test func jellyfinTargetNeedsTheMasterToConfirmTheOnlyChild() async throws {
        let server = try await WarmServer.start()
        defer { server.stop() }
        func target(_ path: String) async -> String? {
            await HLSSessionPrewarmer.jellyfinTargetSegmentURL(playlistURL: server.url("/\(path)"), targetMs: 2_000, headers: [:],
                                                               budgetSeconds: 3)?.lastPathComponent
        }
        #expect(await target("one/master.m3u8?a=1") == "1.ts")
        #expect(await target("one/main.m3u8?a=1") == "1.ts")
        #expect(await target("several/master.m3u8?a=1") == nil)
        #expect(await target("one/master.m3u8?a=2") == nil)
    }

    /// #684: Jellyfin converts at the time in the address, so a guess that is off would convert the
    /// wrong part. Only equal 3-second segments can be worked out from the first one.
    @Test func jellyfinSegmentIsWorkedOutOnlyForAConvertedVideo() {
        let first = "hls1/main/0.mp4?PlaySessionId=s&Tag=0.mp4&runtimeTicks=0&actualSegmentLengthTicks=30000000"
        func segment(_ targetMs: Int, first: String = first, firstMs: Double = 3_000) -> String? {
            HLSSessionPrewarmer.convertedJellyfinSegment(first: first, firstMs: firstMs, targetMs: targetMs, durationMs: 7_200_500)
        }
        #expect(segment(6_000_000) == "hls1/main/2000.mp4?PlaySessionId=s&Tag=0.mp4&runtimeTicks=60000000000&actualSegmentLengthTicks=30000000")
        #expect(segment(5_999_999)?.hasPrefix("hls1/main/1999.mp4?") == true)
        #expect(segment(0) == first)
        #expect(segment(7_199_999)?.hasPrefix("hls1/main/2399.mp4?") == true)
        #expect(segment(7_200_100) == nil, "the last segment is shorter")
        #expect(segment(6_000_000, first: first.replacingOccurrences(of: "30000000", with: "60000000"), firstMs: 6_000) == nil)
        #expect(segment(6_000_000, first: "hls1/main/0.mp4?PlaySessionId=s") == nil)
    }

    /// #684: the rest of a long playlist is never read. A copied video has uneven segments, so for that
    /// one the playlist is read as far as the target.
    @Test func jellyfinTargetReadsNoMoreOfThePlaylistThanItNeeds() async throws {
        let server = try await WarmServer.start()
        defer { server.stop() }
        func target(_ path: String, _ targetMs: Int) async -> String? {
            await HLSSessionPrewarmer.jellyfinTargetSegmentURL(playlistURL: server.url("/\(path)/master.m3u8?a=1"), targetMs: targetMs, durationMs: 7_200_000,
                                                               headers: [:], budgetSeconds: 3)?.absoluteString
        }
        // The server never finishes either playlist, so reading on would time out and return nil.
        #expect(await target("converted", 6_000_000)
            == "\(server.baseURL.absoluteString)/converted/hls1/main/2000.mp4?a=1&runtimeTicks=60000000000&actualSegmentLengthTicks=30000000")
        #expect(await target("copied", 7_000)
            == "\(server.baseURL.absoluteString)/copied/hls1/main/1.mp4?a=1&runtimeTicks=62500000&actualSegmentLengthTicks=70000000")
    }

    @Test func queryClassificationUsesNamesNotSecretValues() {
        #expect(HLSSessionPrewarmer.hasStartTimeTicks("segment.ts?sTaRtTiMeTiCkS=PRIVATE_TICKS&api_key=PRIVATE_TOKEN"))
        #expect(!HLSSessionPrewarmer.hasStartTimeTicks("segment.ts?api_key=StartTimeTicks&keep=PRIVATE_TOKEN"))
        #expect(!HLSSessionPrewarmer.hasStartTimeTicks("segment.ts"))
    }

    @Test func topologySeparatesOrdinaryAndQuotedURIsWithoutRetainingValues() {
        let playlist = """
        #EXTM3U
        #EXT-X-MAP:URI="init.mp4?StartTimeTicks=PRIVATE_TICKS&api_key=PRIVATE_TOKEN"
        #EXT-X-KEY:METHOD=AES-128,URI="key?starttimeticks=PRIVATE_TICKS"
        #EXTINF:10,
        segment.ts?STARTTIMETICKS=PRIVATE_TICKS&api_key=PRIVATE_TOKEN
        #EXTINF:10,
        segment2.ts?api_key=StartTimeTicks
        """
        let topology = HLSSessionPrewarmer.playlistTopology(playlist)
        #expect(topology.kind == .media)
        #expect(topology.ordinary == 1)
        #expect(topology.quoted == 2)
        let observation = HLSSessionPrewarmer.Observation(
            phase: .child, elapsedMS: 12, httpStatus: 200, urlErrorCode: nil,
            success: true, startTimeTicksPresent: true,
            playlistKind: topology.kind,
            ordinaryURIsWithStartTimeTicks: topology.ordinary,
            quotedURIsWithStartTimeTicks: topology.quoted, timeline: HLSSessionPrewarmer.playlistTimeline(playlist))
        let description = String(reflecting: observation)
        #expect(!description.contains("PRIVATE_TICKS"))
        #expect(!description.contains("PRIVATE_TOKEN"))
        #expect(!description.contains("segment.ts"))
    }

    @Test func masterAndUnknownClassificationAreExplicit() {
        let master = HLSSessionPrewarmer.playlistTopology("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000\nchild.m3u8?StartTimeTicks=secret\n")
        #expect(master.kind == .master)
        #expect(master.ordinary == 1)
        #expect(master.quoted == 0)
        let unknown = HLSSessionPrewarmer.playlistTopology("#EXTM3U\n#EXT-X-ENDLIST\n")
        #expect(unknown.kind == .unknown)
        #expect(unknown.ordinary == 0)
        #expect(unknown.quoted == 0)
    }

    @Test func phaseLabelsAreFixedAndObservationIsSendable() {
        func requireSendable<T: Sendable>(_: T.Type) {}
        requireSendable(HLSSessionPrewarmer.Observation.self)
        #expect(HLSSessionPrewarmer.Observation.Phase.master.rawValue == "master")
        #expect(HLSSessionPrewarmer.Observation.Phase.child.rawValue == "child")
        #expect(HLSSessionPrewarmer.Observation.Phase.`init`.rawValue == "init")
        #expect(HLSSessionPrewarmer.Observation.Phase.segment.rawValue == "segment")
    }
    @Test func fullAndOffsetTimelinesExposeOnlyNumericStructure() {
        let full = HLSSessionPrewarmer.playlistTimeline("#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-START:TIME-OFFSET=565.25,PRECISE=NO\n#EXTINF:10,\nprivate-folder/0.ts?api_key=PRIVATE_TOKEN\n#EXTINF:9.5,\n1.ts\n#EXT-X-ENDLIST\n")
        #expect(full.mediaSequence == 0)
        #expect(full.segmentCount == 2)
        #expect(full.totalDurationMS == 19500)
        #expect(full.startOffsetMS == 565250)
        #expect(full.endList)
        #expect(full.firstSegmentExtension == .ts)
        #expect(full.firstSegmentOrdinal == 0)
        #expect(!String(reflecting: full).contains("PRIVATE_TOKEN"))
        #expect(!String(reflecting: full).contains("private-folder"))
        let offset = HLSSessionPrewarmer.playlistTimeline("#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:56\n#EXTINF:10,\n56.m4s?StartTimeTicks=PRIVATE_TICKS\n")
        #expect(offset.mediaSequence == 56)
        #expect(offset.firstSegmentOrdinal == 56)
        #expect(offset.firstSegmentExtension == .m4s)
        #expect(!offset.endList)
        #expect(offset.startOffsetMS == nil)
    }

    @Test func malformedAndNonfiniteTimelineNumbersDoNotTrap() {
        for value in ["NaN", "inf", "-inf", "bad", "1e300", "-1"] {
            let parsed = HLSSessionPrewarmer.playlistTimeline("#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:bad\n#EXT-X-START:TIME-OFFSET=\(value)\n#EXTINF:\(value),\nsecret-id.mp4?token=PRIVATE_TOKEN\n")
            #expect(parsed.mediaSequence == nil)
            #expect(parsed.totalDurationMS == nil)
            #expect(parsed.firstSegmentOrdinal == nil)
            #expect(parsed.firstSegmentExtension == .mp4)
            if value != "-1" { #expect(parsed.startOffsetMS == nil) }
        }
        let negativeStart = HLSSessionPrewarmer.playlistTimeline("#EXT-X-START:TIME-OFFSET=-1.5\n")
        #expect(negativeStart.startOffsetMS == -1500)
        let other = HLSSessionPrewarmer.playlistTimeline("#EXTINF:1,\nprivate-name.secret\n")
        #expect(other.firstSegmentExtension == .other)
        #expect(other.firstSegmentOrdinal == nil)
    }

}

private enum WarmServer {
    static func start() async throws -> TestHTTPServer {
        try await TestHTTPServer { request in
            let body = switch request.name {
            case "master.m3u8" where request.path.hasPrefix("/several/"):
                "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000\nmain.m3u8?a=1\n#EXT-X-STREAM-INF:BANDWIDTH=1000\nlow.m3u8\n"
            case "master.m3u8" where !request.path.hasPrefix("/videos/"): "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000\nmain.m3u8?a=1\n"
            case "master.m3u8": "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000\nmain.m3u8\n"
            case "main.m3u8" where request.path.hasPrefix("/converted/"):
                "#EXTM3U\n#EXTINF:3.000000, nodesc\nhls1/main/0.mp4?a=1&runtimeTicks=0&actualSegmentLengthTicks=30000000\n#EXTINF:3"
            case "main.m3u8" where request.path.hasPrefix("/copied/"):
                """
                #EXTM3U
                #EXTINF:6.250000, nodesc
                hls1/main/0.mp4?a=1&runtimeTicks=0&actualSegmentLengthTicks=62500000
                #EXTINF:7.000000, nodesc
                hls1/main/1.mp4?a=1&runtimeTicks=62500000&actualSegmentLengthTicks=70000000
                #EXTINF:6
                """
            case "main.m3u8": "#EXTM3U\n#EXTINF:2,\nhls1/main/0.ts\n#EXTINF:2,\nhls1/main/1.ts\n#EXTINF:2,\nhls1/main/2.ts\n#EXT-X-ENDLIST\n"
            default: "segment"
            }
            guard ["/converted/main.m3u8", "/copied/main.m3u8"].contains(request.path) else { return .init(body) }
            // URLSession holds back the first few hundred bytes, so send more than that.
            return .init(body + "\n#" + String(repeating: "x", count: 4_096), finishes: false)
        }
    }
}
