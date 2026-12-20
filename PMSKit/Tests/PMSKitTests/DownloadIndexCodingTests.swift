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

    // MARK: - Round trip + envelope

    @Test func roundTripPreservesRowsAndWritesSchemaV5() throws {
        let rows = [StubRow(key: "a", bytes: 10, note: "n"), StubRow(key: "b", bytes: 20, note: nil)]
        let encoded = try DownloadIndexCoding.encode(rows)
        let envelope = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(envelope["schemaVersion"] as? Int == 5)
        let result = DownloadIndexCoding.decode(StubRow.self, from: encoded)
        #expect(result.rows == rows)
        #expect(result.schemaVersion == DownloadIndexCoding.currentSchemaVersion)
        #expect(result.skippedRowCount == 0)
    }

    // MARK: - H8: per-row decode isolation

    @Test func oneCorruptRowInEnvelopeDoesNotDropTheRest() {
        let json = #"{"schemaVersion":5,"rows":[{"key":"a","bytes":1},"garbage",{"key":"c","bytes":3}]}"#
        let result = DownloadIndexCoding.decode(StubRow.self, from: data(json))
        #expect(result.rows.map(\.key) == ["a", "c"])
        #expect(result.schemaVersion == 5)
        #expect(result.skippedRowCount == 1)
    }

    @Test func wrongTypedFieldRowIsSkippedNotFatal() {
        // `bytes` as a string can't decode into Int — that one row drops, others survive.
        let json = #"{"schemaVersion":5,"rows":[{"key":"a","bytes":1},{"key":"b","bytes":"oops"}]}"#
        let result = DownloadIndexCoding.decode(StubRow.self, from: data(json))
        #expect(result.rows.map(\.key) == ["a"])
        #expect(result.schemaVersion == 5)
        #expect(result.skippedRowCount == 1)
    }

    // MARK: - Unrecoverable top level

    @Test func unreadableTopLevelYieldsEmptyNotCrash() {
        let result = DownloadIndexCoding.decode(StubRow.self, from: data("not json at all"))
        #expect(result.rows.isEmpty)
        #expect(result.skippedRowCount == 0)
    }

    @Test(arguments: [1, 2, 3, 4, 6, 99])
    func nonCurrentVersionEnvelopeIsNotDecoded(version: Int) {
        let json = #"{"schemaVersion":\#(version),"rows":[{"key":"a","bytes":1},{"key":"bad","bytes":"oops"},{"key":"b","bytes":2}]}"#
        let result = DownloadIndexCoding.decode(StubRow.self, from: data(json))
        #expect(result.rows.isEmpty)
        #expect(result.schemaVersion == DownloadIndexCoding.currentSchemaVersion)
        #expect(result.skippedRowCount == 0)
    }
}
