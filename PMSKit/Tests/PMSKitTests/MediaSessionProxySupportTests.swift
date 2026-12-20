import XCTest
@testable import PMSKit

// MARK: - HTTPMessageTests

final class HTTPMessageTests: XCTestCase {
    func testParsesRequestLineAndHeaders() {
        let raw = "GET /video/index.m3u8?session=abc HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=0-99\r\n\r\n"
        let parsed = HTTPRequestHead.parse(Data(raw.utf8))
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.head.method, "GET")
        XCTAssertEqual(parsed?.head.target, "/video/index.m3u8?session=abc")
        XCTAssertEqual(parsed?.head.value(for: "range"), "bytes=0-99") // case-insensitive
        XCTAssertEqual(parsed?.head.value(for: "Host"), "127.0.0.1")
    }

    func testReturnsNilWhenHeadIncomplete() {
        let raw = "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n" // no terminating blank line
        XCTAssertNil(HTTPRequestHead.parse(Data(raw.utf8)))
    }

    func testReportsHeadByteCountSoBodyCanBeSplitOff() {
        // headByteCount is a Data byte offset (so trailing bytes can be split off), NOT a
        // grapheme count — Swift collapses "\r\n" to one Character, so compare in bytes.
        let raw = "GET / HTTP/1.1\r\n\r\nLEFTOVER"
        let parsed = HTTPRequestHead.parse(Data(raw.utf8))
        XCTAssertEqual(parsed?.headByteCount, Data(raw.utf8).count - Data("LEFTOVER".utf8).count)
    }

    func testSerializesResponseWithConnectionClose() {
        let resp = HTTPResponse(status: 200,
                                reason: "OK",
                                headers: [("Content-Type", "application/vnd.apple.mpegurl")],
                                body: Data("#EXTM3U".utf8))
        let bytes = resp.serialized()
        let text = String(decoding: bytes, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 200 OK\r\n"))
        XCTAssertTrue(text.contains("Content-Type: application/vnd.apple.mpegurl\r\n"))
        XCTAssertTrue(text.contains("Content-Length: 7\r\n"))
        XCTAssertTrue(text.contains("Connection: close\r\n"))
        XCTAssertTrue(text.hasSuffix("\r\n\r\n#EXTM3U"))
    }
}

// MARK: - PlaylistRewriterTests

final class PlaylistRewriterTests: XCTestCase {
    let rewriter = PlaylistRewriter(
        upstreamBase: URL(string: "https://pms.example:32400")!,
        loopbackBase: URL(string: "http://127.0.0.1:51234")!)

    func testRewritesAbsoluteUpstreamURLsToLoopback() {
        let body = "#EXTM3U\nhttps://pms.example:32400/video/seg0.ts\n"
        let out = rewriter.rewrite(Data(body.utf8), contentType: "application/vnd.apple.mpegurl")
        XCTAssertEqual(String(decoding: out, as: UTF8.self),
                       "#EXTM3U\nhttp://127.0.0.1:51234/video/seg0.ts\n")
    }

    func testLeavesRelativeURIsUntouched() {
        let body = "#EXTM3U\nindex.m3u8\nseg0.ts\n"
        let out = rewriter.rewrite(Data(body.utf8), contentType: "application/vnd.apple.mpegurl")
        XCTAssertEqual(String(decoding: out, as: UTF8.self), body)
    }

    func testDoesNotRewriteNonPlaylistBodies() {
        // A segment body that happens to contain the upstream bytes must NOT be mangled.
        let body = "https://pms.example:32400/x"
        let out = rewriter.rewrite(Data(body.utf8), contentType: "video/mp2t")
        XCTAssertEqual(String(decoding: out, as: UTF8.self), body)
    }

    func testStripsConfiguredQueryItemsFromPlaylistURIs() {
        let rewriter = PlaylistRewriter(
            upstreamBase: URL(string: "https://pms.example:32400")!,
            loopbackBase: URL(string: "http://127.0.0.1:51234")!,
            strippedQueryItemNames: ["starttimeticks"])
        let body = "#EXTM3U\nseg0.ts?api_key=abc&StartTimeTicks=123\nseg1.ts?StartTimeTicks=123&api_key=abc\n"
        let out = rewriter.rewrite(Data(body.utf8), contentType: "application/vnd.apple.mpegurl")
        XCTAssertEqual(String(decoding: out, as: UTF8.self),
                       "#EXTM3U\nseg0.ts?api_key=abc\nseg1.ts?api_key=abc\n")
    }

    func testInjectsStartOffsetWhenMissing() {
        let rewriter = PlaylistRewriter(
            upstreamBase: URL(string: "https://pms.example:32400")!,
            loopbackBase: URL(string: "http://127.0.0.1:51234")!,
            injectedStartTimeOffsetSeconds: 1419.0)
        let body = "#EXTM3U\n#EXT-X-TARGETDURATION:3\nseg0.ts\n"
        let out = rewriter.rewrite(Data(body.utf8), contentType: "application/vnd.apple.mpegurl")
        XCTAssertEqual(String(decoding: out, as: UTF8.self),
                       "#EXTM3U\n#EXT-X-START:TIME-OFFSET=1419.000,PRECISE=NO\n#EXT-X-TARGETDURATION:3\nseg0.ts\n")
    }
}

// MARK: - UpstreamURLMapperTests

final class UpstreamURLMapperTests: XCTestCase {
    let mapper = UpstreamURLMapper(upstreamBase: URL(string: "https://pms.example:32400")!)

    func testMapsTargetOntoUpstreamSchemeHostPort() {
        let url = mapper.upstreamURL(forTarget: "/video/:/transcode/universal/index.m3u8?session=abc")
        XCTAssertEqual(url?.absoluteString,
                       "https://pms.example:32400/video/:/transcode/universal/index.m3u8?session=abc")
    }

    func testPreservesPercentEncodingInTarget() {
        let url = mapper.upstreamURL(forTarget: "/a%20b/seg.ts?x=%3D")
        XCTAssertEqual(url?.absoluteString, "https://pms.example:32400/a%20b/seg.ts?x=%3D")
    }

    func testRejectsTargetWithoutLeadingSlash() {
        XCTAssertNil(mapper.upstreamURL(forTarget: "video/index.m3u8"))
    }
}
