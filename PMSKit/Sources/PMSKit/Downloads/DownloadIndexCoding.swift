import Foundation

/// Resilient (de)serialization for the offline download index (`index.json`).
///
/// Current-schema serialization for the offline download index (`index.json`).
/// Kept in PMSKit so the envelope and per-row fail-closed behavior are unit-testable.
///
///   • Per-row decode isolation — the array is decoded element-by-element; a row that
///     fails to decode is skipped and counted, and every healthy row still loads.
///   • Versioned envelope — writes wrap rows in `{ schemaVersion, rows }`; unsupported
///     top-level shapes are classified by `startupProbe` and never decoded as rows.
///
/// The type is generic over the row so the persistence struct can stay private to
/// `DownloadStore`; the tests exercise the isolation/versioning with a stand-in row.
public enum DownloadIndexCoding {

    /// Current on-disk index schema version. Bump when the on-disk row shape changes in a way a
    /// loader must branch on.
    public static let currentSchemaVersion = 5

    /// A mutation-free startup classification. The app must run this before constructing any
    /// persistence writer, cleaning temporary files, or creating/protecting the Downloads root.
    /// Only an absent index and a current (v5) envelope are admissible. Older schemas are reset
    /// as one opaque root. A NEWER schema (written by a later app version, then downgraded) is
    /// classified unreadable: it is kept in place and fails closed, never reset, so reinstalling
    /// the newer app recovers every download.
    public enum StartupProbe: Sendable, Equatable {
        case missing
        case current
        case unsupported(schemaVersion: Int?)
        case unreadable
    }

    private enum ProbeDocument: Decodable {
        case bareArray
        case envelope(schemaVersion: Int?)

        private enum CodingKeys: String, CodingKey {
            case schemaVersion
            case rows
        }

        init(from decoder: Decoder) throws {
            if (try? decoder.unkeyedContainer()) != nil {
                self = .bareArray
                return
            }
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // Every object envelope must carry `"rows"` as a JSON array before it can be
            // classified as admissible or eligible for destructive reset.
            _ = try container.nestedUnkeyedContainer(forKey: .rows)
            if container.contains(.schemaVersion) {
                // `JSONDecoder` strictly rejects JSON booleans (`true`/`false`), strings,
                // floats, `null`, arrays, and objects when decoding `Int` on both Darwin and Linux.
                let version = try container.decode(Int.self, forKey: .schemaVersion)
                self = .envelope(schemaVersion: version)
            } else {
                self = .envelope(schemaVersion: nil)
            }
        }
    }

    public static func startupProbe(data: Data?) -> StartupProbe {
        guard let data else { return .missing }
        // RFC 8259 mandates UTF-8 without BOM; reject non-UTF-8 encodings (including UTF-16/UTF-32
        // which carry raw NUL bytes or BOMs) before running UTF-8 byte-level token checks.
        guard !data.contains(0x00),
              !data.starts(with: [0xEF, 0xBB, 0xBF]),
              String(data: data, encoding: .utf8) != nil else {
            return .unreadable
        }
        // Validate the entire JSON document before classifying or authorizing reset. `JSONDecoder`
        // skips unparsed fields and can silently accept malformed syntax inside `rows` or extra
        // keys, and rounds near-integer decimals like `4.0000000000000001`.
        guard let jsonObject = try? JSONSerialization.jsonObject(with: data),
              !containsTrailingComma(in: data) else {
            return .unreadable
        }
        if jsonObject is [Any] {
            // The former bare-array schema is deliberately unsupported now.
            return .unsupported(schemaVersion: 1)
        }
        guard let object = jsonObject as? [String: Any], object["rows"] is [Any] else {
            return .unreadable
        }
        guard let document = try? JSONDecoder().decode(ProbeDocument.self, from: data) else {
            return .unreadable
        }
        switch document {
        case .bareArray:
            return .unsupported(schemaVersion: 1)
        case .envelope(let version):
            guard validateTopLevelEnvelope(in: data, expectSchemaVersion: version != nil) else {
                return .unreadable
            }
            guard let version else {
                return .unsupported(schemaVersion: nil)
            }
            if version == currentSchemaVersion { return .current }
            if version > currentSchemaVersion { return .unreadable }
            return .unsupported(schemaVersion: version)
        }
    }

    /// Rejects non-RFC-8259 trailing commas anywhere in an already-parsed JSON document
    /// (Foundation's `JSONSerialization` can tolerate trailing commas in objects and arrays).
    private static func containsTrailingComma(in data: Data) -> Bool {
        let bytes = Array(data)
        let count = bytes.count
        var i = 0
        while i < count {
            let b = bytes[i]
            if b == 0x22 { // '"'
                i += 1
                while i < count {
                    let c = bytes[i]
                    if c == 0x5C { // backslash escape
                        i += 2
                        continue
                    }
                    if c == 0x22 {
                        i += 1
                        break
                    }
                    i += 1
                }
                continue
            }
            if b == 0x2C { // ','
                var j = i + 1
                while j < count
                    && (bytes[j] == 0x20 || bytes[j] == 0x09 || bytes[j] == 0x0A || bytes[j] == 0x0D) {
                    j += 1
                }
                if j < count && (bytes[j] == 0x7D || bytes[j] == 0x5D) { // '}' or ']'
                    return true
                }
            }
            i += 1
        }
        return false
    }

    /// Verifies that an already-validated JSON object envelope has exactly one `"rows"` key,
    /// zero or one `"schemaVersion"` key (matching `expectSchemaVersion`), and that any
    /// `"schemaVersion"` value token is a raw integer (`^-?[0-9]+$`), rejecting duplicate keys,
    /// decimals (`4.0`, `4.0000000000000001`), and exponents (`4e0`) identically on Darwin/Linux.
    private static func validateTopLevelEnvelope(
        in data: Data, expectSchemaVersion: Bool
    ) -> Bool {
        let bytes = Array(data)
        let count = bytes.count
        var i = 0

        func skipWhitespace() {
            while i < count {
                switch bytes[i] {
                case 0x20, 0x09, 0x0A, 0x0D: i += 1
                default: return
                }
            }
        }

        func scanString() -> Range<Int>? {
            guard i < count, bytes[i] == 0x22 else { return nil }
            let start = i
            i += 1
            while i < count {
                let b = bytes[i]
                if b == 0x5C { // backslash escape
                    i += 2
                    continue
                }
                if b == 0x22 { // closing quote
                    i += 1
                    return start..<i
                }
                i += 1
            }
            return nil
        }

        func scanValue() -> Range<Int>? {
            guard i < count else { return nil }
            let start = i
            switch bytes[i] {
            case 0x22:
                return scanString()
            case 0x7B, 0x5B: // '{' or '['
                var depth = 0
                while i < count {
                    let b = bytes[i]
                    if b == 0x22 {
                        guard scanString() != nil else { return nil }
                        continue
                    }
                    if b == 0x7B || b == 0x5B {
                        depth += 1
                    } else if b == 0x7D || b == 0x5D {
                        depth -= 1
                        if depth == 0 {
                            i += 1
                            return start..<i
                        }
                    }
                    i += 1
                }
                return nil
            default:
                while i < count {
                    switch bytes[i] {
                    case 0x20, 0x09, 0x0A, 0x0D, 0x2C, 0x7D, 0x5D:
                        return start..<i
                    default:
                        i += 1
                    }
                }
                return start..<i
            }
        }

        func isExactIntegerToken(_ slice: ArraySlice<UInt8>) -> Bool {
            guard !slice.isEmpty else { return false }
            var idx = slice.startIndex
            if slice[idx] == 0x2D { // '-'
                idx = slice.index(after: idx)
                guard idx < slice.endIndex else { return false }
            }
            while idx < slice.endIndex {
                let b = slice[idx]
                guard b >= 0x30 && b <= 0x39 else { return false }
                idx = slice.index(after: idx)
            }
            return true
        }

        skipWhitespace()
        guard i < count, bytes[i] == 0x7B else { return false } // '{'
        i += 1
        var schemaVersionCount = 0
        var rowsCount = 0
        let expectedSchemaVersionCount = expectSchemaVersion ? 1 : 0
        while i < count {
            skipWhitespace()
            if i < count, bytes[i] == 0x7D { // '}'
                return rowsCount == 1 && schemaVersionCount == expectedSchemaVersionCount
            }
            guard let keyRange = scanString() else { return false }
            skipWhitespace()
            guard i < count, bytes[i] == 0x3A else { return false } // ':'
            i += 1
            skipWhitespace()
            guard let valRange = scanValue() else { return false }
            if let key = try? JSONDecoder().decode(String.self, from: Data(bytes[keyRange])) {
                if key == "schemaVersion" {
                    schemaVersionCount += 1
                    guard schemaVersionCount == 1,
                          isExactIntegerToken(bytes[valRange]) else { return false }
                } else if key == "rows" {
                    rowsCount += 1
                    guard rowsCount == 1 else { return false }
                }
            }
            skipWhitespace()
            if i < count, bytes[i] == 0x2C { // ','
                i += 1
                continue
            }
            if i < count, bytes[i] == 0x7D {
                return rowsCount == 1 && schemaVersionCount == expectedSchemaVersionCount
            }
            return false
        }
        return false
    }

    /// Outcome of a current-envelope load: the rows that decoded, the schema version, and how many rows were
    /// skipped because they failed to decode. A non-zero `skippedRowCount` is the
    /// caller's cue to log — silent truncation is exactly the failure this guards against.
    public struct DecodeResult<Row> {
        public let rows: [Row]
        public let schemaVersion: Int
        public let skippedRowCount: Int

        public init(rows: [Row], schemaVersion: Int, skippedRowCount: Int) {
            self.rows = rows
            self.schemaVersion = schemaVersion
            self.skippedRowCount = skippedRowCount
        }
    }

    /// Per-element wrapper that swallows a row's decode error instead of aborting the
    /// whole array. Decoding each element through a `singleValueContainer` advances the
    /// outer unkeyed container's cursor even when the inner `Row` decode fails, so one
    /// bad row never derails the rows that follow it.
    private struct LenientRow<Row: Decodable>: Decodable {
        let row: Row?
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            row = try? container.decode(Row.self)
        }
    }

    private struct DecodeEnvelope<Row: Decodable>: Decodable {
        let schemaVersion: Int
        let rows: [LenientRow<Row>]
    }

    private struct EncodeEnvelope<Row: Encodable>: Encodable {
        let schemaVersion: Int
        let rows: [Row]
    }

    /// Decode the on-disk index, skipping (and counting) any row that fails to decode.
    ///
    /// Only the current versioned envelope is decoded. Startup probing owns unsupported-shape reset.
    public static func decode<Row: Decodable>(_ type: Row.Type, from data: Data) -> DecodeResult<Row> {
        let decoder = JSONDecoder()
        if let envelope = try? decoder.decode(DecodeEnvelope<Row>.self, from: data),
           envelope.schemaVersion == currentSchemaVersion {
            let rows = envelope.rows.compactMap(\.row)
            return DecodeResult(rows: rows,
                                schemaVersion: envelope.schemaVersion,
                                skippedRowCount: envelope.rows.count - rows.count)
        }
        return DecodeResult(rows: [], schemaVersion: currentSchemaVersion, skippedRowCount: 0)
    }

    /// Encode rows into the current versioned envelope (`schemaVersion == currentSchemaVersion`).
    public static func encode<Row: Encodable>(_ rows: [Row]) throws -> Data {
        let encoder = JSONEncoder()
        // Store recovery compares an ambiguous post-replace canonical file with the exact
        // candidate submitted to the persistence writer. JSON object key order is otherwise
        // unspecified, so two encodes of the same snapshot can produce different bytes.
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(EncodeEnvelope(schemaVersion: currentSchemaVersion, rows: rows))
    }
}
