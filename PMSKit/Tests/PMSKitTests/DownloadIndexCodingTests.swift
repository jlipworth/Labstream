import Foundation
import Testing
@testable import PMSKit

/// #135 Stage 6 — resilient offline-index (de)serialization. Exercises the per-row
/// decode isolation (H8) and current versioned-envelope behavior with a stand-in row,
/// so the silent-data-loss surface is covered without an app
/// test target (mirrors `OfflineDownloadModelsTests`).
struct DownloadIndexCodingTests {

    /// Stand-in for `DownloadStore.Row`: a couple of required fields plus an optional
    /// one. `key` being required is what a corrupt row can violate.
    private struct StubRow: Codable, Equatable {
        let key: String
        let bytes: Int
        var note: String?
    }

    private func data(_ json: String) -> Data { Data(json.utf8) }

    @Test func startupProbeSeparatesMissingCurrentUnsupportedAndUnreadable() throws {
        #expect(DownloadIndexCoding.startupProbe(data: nil) == .missing)
        #expect(DownloadIndexCoding.startupProbe(data: try DownloadIndexCoding.encode([StubRow]())) == .current)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":5,"rows":[]}"#)) == .current)

        // Pre-1.8.0 schemas (v1 bare array, v1..v4 envelopes) and missing schemaVersion (with a
        // valid rows array) all classify as unsupported and require destructive reset.
        #expect(DownloadIndexCoding.startupProbe(data: data("[]")) == .unsupported(schemaVersion: 1))
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"[{"ratingKey":"plex:1"}]"#)) == .unsupported(schemaVersion: 1))
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":1,"rows":[]}"#)) == .unsupported(schemaVersion: 1))
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":2,"rows":[]}"#)) == .unsupported(schemaVersion: 2))
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":3,"rows":[]}"#)) == .unsupported(schemaVersion: 3))
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":4,"rows":[]}"#)) == .unsupported(schemaVersion: 4))
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"rows":[]}"#)) == .unsupported(schemaVersion: nil))

        // A newer schema (written by a later build, then downgraded) is kept and fails closed:
        // never the destructive reset that older schemas get.
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":6,"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":99,"rows":[]}"#)) == .unreadable)

        // Corrupt JSON, empty bytes, missing/non-array rows, and non-integer schemaVersion
        // (including booleans, floats, strings, and null) fail closed as unreadable.
        #expect(DownloadIndexCoding.startupProbe(data: Data()) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(data: data("not-json")) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(data: data("42")) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(data: data("{}")) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"rows":"bad"}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":"5","rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":true,"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":false,"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":4.5,"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":4.0000000000000001,"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":4.0,"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":4e0,"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":null,"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":5,"rows":"wrong"}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":5}"#)) == .unreadable)

        // Malformed syntax inside rows or extra fields must fail closed as unreadable rather than
        // authorizing destructive reset or passing as current.
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":4,"rows":[{"title":"\q"}]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":4,"rows":[{"bytes":01}]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":5,"rows":[],"x":"\q"}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"[{"title":"\q"}]"#)) == .unreadable)

        // Duplicate top-level envelope keys and trailing commas anywhere in the document must
        // fail closed as unreadable rather than authorizing destructive reset or passing as current.
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":4,"rows":[],"rows":[{"deletionPending":true}]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":6,"schemaVersion":4,"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":4,"schemaVersion":4,"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"rows":[],"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":4,"rows":[],}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":5,"rows":[],}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":4,"rows":[{"a":1,}]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"[{"title":"x"},]"#)) == .unreadable)

        // Non-UTF-8 encodings (UTF-16/UTF-32 with or without BOM) and UTF-8 BOM must fail closed
        // as unreadable rather than bypassing UTF-8 token checks.
        for encoding in [String.Encoding.utf16, .utf16LittleEndian, .utf16BigEndian,
                         .utf32, .utf32LittleEndian, .utf32BigEndian] {
            let encoded = try #require(#"[{"title":"x"},]"#.data(using: encoding))
            #expect(DownloadIndexCoding.startupProbe(data: encoded) == .unreadable)
        }
        let utf8WithBOM = Data([0xEF, 0xBB, 0xBF]) + data(#"{"schemaVersion":4,"rows":[]}"#)
        #expect(DownloadIndexCoding.startupProbe(data: utf8WithBOM) == .unreadable)
    }

    @Test func startupProbeHandlesUnicodeEscapedKeysAndExactIntegerBounds() throws {
        // Unicode-escaped top-level keys decode identically to plain ASCII keys.
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"\u0073chemaVersion":5,"rows":[]}"#)) == .current)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":5,"\u0072ows":[]}"#)) == .current)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"\u0073chemaVersion":4,"\u0072ows":[]}"#)) == .unsupported(schemaVersion: 4))
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"\u0072ows":[]}"#)) == .unsupported(schemaVersion: nil))
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"\u0073chemaVersion":6,"\u0072ows":[]}"#)) == .unreadable)

        // Duplicate top-level keys (including unicode-escaped aliases) must fail closed.
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":4,"\u0073chemaVersion":4,"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"\u0073chemaVersion":5,"schemaVersion":5,"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":5,"rows":[],"\u0072ows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"\u0072ows":"bad","schemaVersion":5}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"\u0073chemaVersion":4.0,"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"\u0073chemaVersion":5,"rows":[],"bad\q":1}"#)) == .unreadable)

        // Exact integer edge values: 0, -0, negative ints, Int.min, Int.max, overflow, leading zeros.
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":0,"rows":[]}"#)) == .unsupported(schemaVersion: 0))
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":-0,"rows":[]}"#)) == .unsupported(schemaVersion: 0))
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":-1,"rows":[]}"#)) == .unsupported(schemaVersion: -1))
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":\#(Int.min),"rows":[]}"#)) == .unsupported(schemaVersion: Int.min))
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":\#(Int.max),"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":9223372036854775808,"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":-9223372036854775809,"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":99999999999999999999999999999,"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":-99999999999999999999999999999,"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":01,"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":00,"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":-01,"rows":[]}"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":+5,"rows":[]}"#)) == .unreadable)

        // Multi-byte valid UTF-8, invalid UTF-8, raw embedded NUL, trailing garbage, and Data slices.
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":5,"rows":[{"title":"Café 映画 🎬,}"}]}"#)) == .current)
        var invalidUTF8 = data(#"{"schemaVersion":5,"rows":[{"title":""#)
        invalidUTF8.append(contentsOf: [0xFF, 0xFE])
        invalidUTF8.append(data(#""}]}"#))
        #expect(DownloadIndexCoding.startupProbe(data: invalidUTF8) == .unreadable)
        var embeddedNUL = data(#"{"schemaVersion":5,"rows":["a"#)
        embeddedNUL.append(0x00)
        embeddedNUL.append(data(#"b"]}"#))
        #expect(DownloadIndexCoding.startupProbe(data: embeddedNUL) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"{"schemaVersion":5,"rows":[]} 1"#)) == .unreadable)
        #expect(DownloadIndexCoding.startupProbe(
            data: data(#"[] 1"#)) == .unreadable)

        let padded = Data("prefix".utf8) + data(#"{"schemaVersion":5,"rows":[]}"#)
        let slice = padded[6..<padded.count]
        #expect(DownloadIndexCoding.startupProbe(data: slice) == .current)
    }

    // MARK: - Round trip + envelope

    @Test func roundTripPreservesRowsAndWritesSchemaV5() throws {
        let rows = [StubRow(key: "a", bytes: 10, note: "n"), StubRow(key: "b", bytes: 20, note: nil)]
        let encoded = try DownloadIndexCoding.encode(rows)
        let envelope = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(envelope["schemaVersion"] as? Int == 5)
        let result = DownloadIndexCoding.decode(StubRow.self, from: encoded)
        #expect(result.topLevelDecodeSucceeded)
        #expect(result.rows == rows)
        #expect(result.schemaVersion == DownloadIndexCoding.currentSchemaVersion)
        #expect(result.skippedRowCount == 0)
    }

    // MARK: - H8: per-row decode isolation

    @Test func oneCorruptRowInEnvelopeDoesNotDropTheRest() {
        let json = #"{"schemaVersion":5,"rows":[{"key":"a","bytes":1},"garbage",{"key":"c","bytes":3}]}"#
        let result = DownloadIndexCoding.decode(StubRow.self, from: data(json))
        #expect(result.topLevelDecodeSucceeded)
        #expect(result.rows.map(\.key) == ["a", "c"])
        #expect(result.schemaVersion == 5)
        #expect(result.skippedRowCount == 1)
    }

    @Test func wrongTypedFieldRowIsSkippedNotFatal() {
        // `bytes` as a string can't decode into Int — that one row drops, others survive.
        let json = #"{"schemaVersion":5,"rows":[{"key":"a","bytes":1},{"key":"b","bytes":"oops"}]}"#
        let result = DownloadIndexCoding.decode(StubRow.self, from: data(json))
        #expect(result.topLevelDecodeSucceeded)
        #expect(result.rows.map(\.key) == ["a"])
        #expect(result.schemaVersion == 5)
        #expect(result.skippedRowCount == 1)
    }

    // MARK: - Unrecoverable top level

    @Test func unreadableTopLevelYieldsEmptyNotCrash() {
        let result = DownloadIndexCoding.decode(StubRow.self, from: data("not json at all"))
        #expect(!result.topLevelDecodeSucceeded)
        #expect(result.rows.isEmpty)
        #expect(result.skippedRowCount == 0)
    }

    @Test(arguments: [1, 2, 3, 4, 6, 99])
    func nonCurrentVersionEnvelopeIsNotDecoded(version: Int) {
        let json = #"{"schemaVersion":\#(version),"rows":[{"key":"a","bytes":1},{"key":"bad","bytes":"oops"},{"key":"b","bytes":2}]}"#
        let result = DownloadIndexCoding.decode(StubRow.self, from: data(json))
        #expect(!result.topLevelDecodeSucceeded)
        #expect(result.rows.isEmpty)
        #expect(result.schemaVersion == DownloadIndexCoding.currentSchemaVersion)
        #expect(result.skippedRowCount == 0)
    }

    @Test func startupProbeMatchesJSONDecoderNestingDepthLimitAndDecodeFailsClosed() {
        // Foundation's JSONDecoder enforces a maximum total container nesting depth of 512
        // (counting the root `{` or `[` as depth 1). Verify exact parity around the boundary
        // (510, 511, 512, 513 nested arrays inside root `{`, i.e., total depths 511..514).
        for nestedInsideRootObject in [510, 511, 512, 513] {
            let nested = String(repeating: "[", count: nestedInsideRootObject)
                + String(repeating: "]", count: nestedInsideRootObject)
            let withinDecoderLimit = (nestedInsideRootObject + 1) <= 512

            let v5WithBadRow = data(#"{"schemaVersion":5,"rows":[42],"extra":\#(nested)}"#)
            let v5Empty = data(#"{"schemaVersion":5,"rows":[],"extra":\#(nested)}"#)
            let v4Legacy = data(#"{"schemaVersion":4,"rows":[],"extra":\#(nested)}"#)
            let versionless = data(#"{"rows":[],"extra":\#(nested)}"#)

            #expect(DownloadIndexCoding.startupProbe(data: v5WithBadRow)
                    == (withinDecoderLimit ? .current : .unreadable))
            #expect(DownloadIndexCoding.startupProbe(data: v5Empty)
                    == (withinDecoderLimit ? .current : .unreadable))
            #expect(DownloadIndexCoding.startupProbe(data: v4Legacy)
                    == (withinDecoderLimit ? .unsupported(schemaVersion: 4) : .unreadable))
            #expect(DownloadIndexCoding.startupProbe(data: versionless)
                    == (withinDecoderLimit ? .unsupported(schemaVersion: nil) : .unreadable))

            // `decode` must succeed iff total container depth is within JSONDecoder's limit,
            // and never confuse a top-level decode failure with a clean empty v5 index.
            let decodedWithBadRow = DownloadIndexCoding.decode(StubRow.self, from: v5WithBadRow)
            #expect(decodedWithBadRow.topLevelDecodeSucceeded == withinDecoderLimit)
            #expect(decodedWithBadRow.skippedRowCount == (withinDecoderLimit ? 1 : 0))

            let decodedEmpty = DownloadIndexCoding.decode(StubRow.self, from: v5Empty)
            #expect(decodedEmpty.topLevelDecodeSucceeded == withinDecoderLimit)
            #expect(decodedEmpty.rows.isEmpty)
            #expect(decodedEmpty.skippedRowCount == 0)
        }

        // Bare root arrays obey the exact same total container depth limit (root `[` = depth 1).
        for totalDepth in [511, 512, 513] {
            let bareArray = data(
                String(repeating: "[", count: totalDepth) + String(repeating: "]", count: totalDepth)
            )
            #expect(DownloadIndexCoding.startupProbe(data: bareArray)
                    == (totalDepth <= 512 ? .unsupported(schemaVersion: 1) : .unreadable))
        }

        // Distinguish a clean empty v5 index from top-level decode failures.
        let validEmpty = DownloadIndexCoding.decode(
            StubRow.self, from: data(#"{"schemaVersion":5,"rows":[]}"#)
        )
        #expect(validEmpty.topLevelDecodeSucceeded)
        #expect(validEmpty.rows.isEmpty)
        #expect(validEmpty.skippedRowCount == 0)

        let wrongRowsType = DownloadIndexCoding.decode(
            StubRow.self, from: data(#"{"schemaVersion":5,"rows":"bad"}"#)
        )
        #expect(!wrongRowsType.topLevelDecodeSucceeded)
        #expect(wrongRowsType.rows.isEmpty)
        #expect(wrongRowsType.skippedRowCount == 0)
    }
}
