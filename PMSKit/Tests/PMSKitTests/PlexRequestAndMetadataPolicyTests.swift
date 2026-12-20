import Foundation
import Testing
@testable import PMSKit

// MARK: - PlexHeadersTests

@Test func headersOmitTokenWhenNil() {
    let id = ClientIdentity(clientIdentifier: "ABC-123", product: "p", version: "1", deviceName: "d")
    let h = PlexHeaders.standard(identity: id, token: nil)
    #expect(h["X-Plex-Token"] == nil)
}

// MARK: - PlexPhotoTranscodeTests

@Suite("Plex photo transcode URL")
struct PlexPhotoTranscodeTests {
    private let server = URL(string: "https://plex.example.test:32400")!

    @Test("Absolute and relative artwork paths remain intact in the url query item")
    func artworkPathForms() throws {
        let cases = [
            "/library/metadata/42/thumb/1000",
            "library/metadata/42/thumb/1000",
        ]

        for imagePath in cases {
            let url = try #require(PlexPhotoTranscode.url(server: server,
                                                          token: "token",
                                                          imagePath: imagePath,
                                                          width: 400,
                                                          height: 600))

            #expect(try queryMap(url)["url"] == imagePath,
                    "Artwork path form changed for \(imagePath)")
        }
    }

    @Test("Artwork paths with reserved characters and an existing query are one escaped value")
    func escapingAndExistingImageQuery() throws {
        let imagePath = "/library/metadata/42/thumb/1000?title=A; B/C&lang=en US"
        let url = try #require(PlexPhotoTranscode.url(server: server,
                                                      token: "tok/en; value",
                                                      imagePath: imagePath,
                                                      width: 640,
                                                      height: 360))
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))

        #expect(components.path == "/photo/:/transcode")
        #expect(components.percentEncodedQuery ==
                "url=%2Flibrary%2Fmetadata%2F42%2Fthumb%2F1000%3Ftitle%3DA%3B%20B%2FC%26lang%3Den%20US&width=640&height=360&minSize=1&upscale=1&X-Plex-Token=tok%2Fen%3B%20value")
        #expect(try queryMap(url)["url"] == imagePath)
        #expect(try queryMap(url)["X-Plex-Token"] == "tok/en; value")
    }

    @Test("Dimensions, resize flags, and token use the production contract")
    func productionQueryContract() throws {
        let url = try #require(PlexPhotoTranscode.url(server: server,
                                                      token: "secret-token",
                                                      imagePath: "/library/metadata/7/art",
                                                      width: 1_920,
                                                      height: 1_080))
        let query = try queryMap(url)

        #expect(query == [
            "url": "/library/metadata/7/art",
            "width": "1920",
            "height": "1080",
            "minSize": "1",
            "upscale": "1",
            "X-Plex-Token": "secret-token",
        ])
    }

    @Test("A stale query on the server base does not leak into the transcode request")
    func replacesExistingServerQuery() throws {
        let serverWithQuery = URL(string: "https://plex.example.test:32400/plex?stale=value")!
        let url = try #require(PlexPhotoTranscode.url(server: serverWithQuery,
                                                      token: "token",
                                                      imagePath: "/art",
                                                      width: 100,
                                                      height: 200))

        #expect(url.path == "/plex/photo/:/transcode")
        #expect(try queryMap(url)["stale"] == nil)
        #expect(try queryMap(url)["url"] == "/art")
    }

    @Test("Invalid request inputs are rejected")
    func invalidInput() throws {
        let cases: [(server: URL, imagePath: String, width: Int, height: Int)] = [
            (URL(fileURLWithPath: "/tmp/not-a-plex-server"), "/art", 100, 200),
            (try #require(URL(string: "https://:32400")), "/art", 100, 200),
            (server, "", 100, 200),
            (server, "/art", 0, 200),
            (server, "/art", 100, -1),
        ]

        for value in cases {
            #expect(PlexPhotoTranscode.url(server: value.server,
                                           token: "token",
                                           imagePath: value.imagePath,
                                           width: value.width,
                                           height: value.height) == nil)
        }
    }
}

// MARK: - PlexRailPathPolicyTests

struct PlexRailPathPolicyTests {
    @Test func acceptsSectionAndTypedHomeRecentlyAddedPaths() {
        #expect(PlexRailPathPolicy.recentlyAddedSelection("/library/sections/12/recentlyAdded") == .init(path: "/library/sections/12/recentlyAdded", type: nil))
        #expect(PlexRailPathPolicy.recentlyAddedSelection("/hubs/home/recentlyAdded?type=1") == .init(path: "/hubs/home/recentlyAdded", type: 1))
        #expect(PlexRailPathPolicy.recentlyAddedSelection("/hubs/home/recentlyAdded?type=2") == .init(path: "/hubs/home/recentlyAdded", type: 2))
    }

    @Test(arguments: ["https://server/library/sections/1/recentlyAdded", "/library/sections/../recentlyAdded", "/library/sections/1/all", "/hubs/home/recentlyAdded", "/hubs/home/recentlyAdded?type=8", "/hubs/home/recentlyAdded?type=1&personal=1", "/library/sections/1/recentlyAdded/extra"])
    func rejectsUnsafeOrUnsupportedPaths(path: String) {
        #expect(PlexRailPathPolicy.recentlyAddedSelection(path) == nil)
    }
}

// MARK: - PlexStreamHDRDecodeTests

// GH #195 — Plex `Stream` HDR/color/Dolby Vision attribute decoding.
// Fixtures are sanitized: no real hostnames, tokens, titles, or ids.

/// Decode a single sanitized `Stream` JSON object. Wrapped in a `Part` because a bare
/// `Stream` type reference is ambiguous with `Foundation.Stream` in this file; the
/// `PlexStream` alias disambiguates.
private func decodeStream(_ json: String) throws -> PlexStream {
    let part = try JSONDecoder().decode(
        Part.self,
        from: """
        {"id":1,"key":"/library/parts/1","Stream":[\(json)]}
        """.data(using: .utf8)!)
    return try #require(part.streams?.first)
}

@Suite("Plex Stream HDR decode")
struct PlexStreamHDRDecodeTests {

    @Test func decodesDolbyVisionVideoStream() throws {
        let stream = try decodeStream("""
        {"id":1001,"streamType":1,"codec":"hevc","bitDepth":10,
         "colorPrimaries":"bt2020","colorRange":"tv","colorSpace":"bt2020nc","colorTrc":"smpte2084",
         "DOVIPresent":true,"DOVIProfile":8,"DOVILevel":6,"DOVIBLCompatID":1,
         "DOVIBLPresent":true,"DOVIELPresent":false,"DOVIRPUPresent":true}
        """)
        #expect(stream.bitDepth == 10)
        #expect(stream.colorTrc == "smpte2084")
        #expect(stream.doviPresent == true)
        #expect(stream.doviProfile == 8)
        #expect(stream.doviBLCompatID == 1)
        let hdr = try #require(stream.hdrMetadata)
        #expect(hdr.format == .dolbyVision)
        #expect(hdr.displayLabel == "Dolby Vision P8 (HDR10 fallback)")
    }

    @Test func decodesNumericBooleanDOVIFlags() throws {
        // Some PMS endpoints emit 1/0 instead of true/false for these attributes.
        let stream = try decodeStream("""
        {"id":1002,"streamType":1,"codec":"hevc",
         "DOVIPresent":1,"DOVIProfile":5,"DOVIBLCompatID":0,
         "DOVIBLPresent":"1","DOVIELPresent":"0","DOVIRPUPresent":1}
        """)
        #expect(stream.doviPresent == true)
        #expect(stream.doviBLPresent == true)
        #expect(stream.doviELPresent == false)
        #expect(stream.hdrMetadata?.format == .dolbyVision)
        #expect(stream.hdrMetadata?.displayLabel == "Dolby Vision P5 (no fallback)")
    }

    @Test func decodesHDR10VideoStream() throws {
        let stream = try decodeStream("""
        {"id":1003,"streamType":1,"codec":"hevc","bitDepth":10,
         "colorPrimaries":"bt2020","colorSpace":"bt2020nc","colorTrc":"smpte2084"}
        """)
        #expect(stream.hdrMetadata?.format == .hdr10)
        #expect(stream.hdrMetadata?.displayLabel == "HDR10 · PQ · BT.2020 · 10-bit")
    }

    @Test func plainSDRStreamStaysNilOrSDR() throws {
        let bt709 = try decodeStream("""
        {"id":1004,"streamType":1,"codec":"h264","bitDepth":8,"colorTrc":"bt709"}
        """)
        #expect(bt709.hdrMetadata?.format == .sdr)

        let bare = try decodeStream("""
        {"id":1005,"streamType":1,"codec":"h264"}
        """)
        #expect(bare.hdrMetadata == nil)
    }

    @Test func audioStreamNeverReportsHDRAndDecodesProfile() throws {
        let stream = try decodeStream("""
        {"id":1006,"streamType":2,"codec":"dca","channels":6,"profile":"ma","colorTrc":"smpte2084"}
        """)
        #expect(stream.profile == "ma")
        #expect(stream.hdrMetadata == nil)
    }

    @Test func legacyStreamWithoutNewKeysStillDecodes() throws {
        let stream = try decodeStream("""
        {"id":1007,"streamType":2,"codec":"aac","channels":2,"displayTitle":"English (AAC Stereo)"}
        """)
        #expect(stream.codec == "aac")
        #expect(stream.bitDepth == nil)
        #expect(stream.doviPresent == nil)
        #expect(stream.profile == nil)
    }
}

// MARK: - PlexURLQueryEncoderTests

@Test func plexURLQueryEncoderEscapesReservedNamesAndValues() {
    let query = PlexURLQueryEncoder.percentEncodedQuery(for: [
        .init(name: "Item[title]", value: "A; B/C:D, E"),
        .init(name: "empty", value: ""),
        .init(name: "flag", value: nil),
    ])

    #expect(query == "Item%5Btitle%5D=A%3B%20B%2FC%3AD%2C%20E&empty=&flag")
}

@Test func plexURLQueryEncoderAppendsToExistingEncodedQuery() throws {
    var components = try #require(URLComponents(string: "https://pms.example/library?existing=a%3Bb"))

    PlexURLQueryEncoder.appendQueryItems([
        .init(name: "title", value: "Vaccine Court; The Tequila Heist"),
    ], to: &components)

    #expect(components.percentEncodedQuery == "existing=a%3Bb&title=Vaccine%20Court%3B%20The%20Tequila%20Heist")
}

// MARK: - PlexVideoTranscodePolicyTests

@Suite("Plex video transcode policy")
struct PlexVideoTranscodePolicyTests {
    @Test func initialDirectPlayMaximumPreservesCopyLane() {
        #expect(!PlexVideoTranscodePolicy.shouldForceVideoTranscode(
            selectedQualityKbps: StreamingQuality.maximumOriginalKbps,
            directPlayProductionFallback: false,
            dolbyVisionGuardActive: false))
    }

    @Test func directPlayProductionFallbackCannotRepeatRejectedCopyLane() {
        #expect(PlexVideoTranscodePolicy.shouldForceVideoTranscode(
            selectedQualityKbps: StreamingQuality.maximumOriginalKbps,
            directPlayProductionFallback: true,
            dolbyVisionGuardActive: false))
    }

    @Test func maximumHLSIsAnExplicitVideoTranscode() {
        #expect(PlexVideoTranscodePolicy.shouldForceVideoTranscode(
            selectedQualityKbps: StreamingQuality.maxTranscodedKbps,
            directPlayProductionFallback: false,
            dolbyVisionGuardActive: false))
    }

    @Test func ordinaryCapReliesOnTheBitrateLimit() {
        #expect(!PlexVideoTranscodePolicy.shouldForceVideoTranscode(
            selectedQualityKbps: 20_000,
            directPlayProductionFallback: false,
            dolbyVisionGuardActive: false))
    }

    @Test func dolbyVisionGuardStillForcesEveryQuality() {
        #expect(PlexVideoTranscodePolicy.shouldForceVideoTranscode(
            selectedQualityKbps: 20_000,
            directPlayProductionFallback: false,
            dolbyVisionGuardActive: true))
    }
}

// MARK: - DetailRelatedRequestTests

@Suite("Detail More Like This and show episode request builders")
struct DetailRelatedRequestTests {
    @Test func plexSimilarAndAllLeavesAreReadEndpoints() {
        let similar = PlexBrowseRequest.similar(server: TestFixtures.plexServer, token: "tok",
                                                identity: TestFixtures.plexIdentity,
                                                ratingKey: "42", count: 12)
        #expect(similar.url.path == "/library/metadata/42/similar")
        #expect(similar.method == "GET")
        #expect(queryValue(similar, "count") == "12")
        #expect(similar.headers["X-Plex-Token"] == "tok")

        let leaves = PlexBrowseRequest.allLeaves(server: TestFixtures.plexServer, token: "tok",
                                                 identity: TestFixtures.plexIdentity, ratingKey: "7")
        #expect(leaves.url.path == "/library/metadata/7/allLeaves")
        #expect(leaves.method == "GET")
    }

    @Test func jellyfinSimilarUsesItemsSimilar() throws {
        let request = try JellyfinLibrary.similarItemsRequest(server: TestFixtures.jellyfinServer,
                                                              token: "jf-token",
                                                              identity: TestFixtures.jellyfinIdentity,
                                                              userId: "user-1", itemId: "item-1",
                                                              limit: 12)
        let url = try #require(request.url)
        #expect(url.path == "/base/Items/item-1/Similar")
        #expect(try queryValue(request, "userId") == "user-1")
        #expect(try queryValue(request, "limit") == "12")
        #expect(try queryValue(request, "fields") == JellyfinLibrary.gridItemFields)
        _ = try assertAuthHeaderContainsTokenNotInURL(request, token: "jf-token")
    }

    @Test func embySimilarUsesItemsSimilar() throws {
        let request = try EmbyLibrary.similarItemsRequest(server: TestFixtures.embyServer,
                                                          token: "emby-token",
                                                          identity: TestFixtures.embyIdentity,
                                                          userId: "user-1", itemId: "item-1")
        let url = try #require(request.url)
        #expect(url.path == "/emby/Items/item-1/Similar")
        #expect(try queryValue(request, "UserId") == "user-1")
        #expect(try queryValue(request, "Limit") == "20")
        #expect(request.value(forHTTPHeaderField: "X-Emby-Token") == "emby-token")
        #expect(!url.absoluteString.contains("emby-token"))
    }
}
