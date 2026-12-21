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

    /// Matches Foundation's `JSONDecoder` (`swift-foundation` `JSONScanner`) maximum container
    /// nesting depth across Darwin and Linux so `startupProbe` never accepts a deep payload that
    /// `JSONDecoder` subsequently rejects (unlike legacy `JSONSerialization`, which can accept
    /// empty containers at total depth 513).
    private static let maxJSONNestingDepth = 512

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

    private enum ZeroCopyProbeScan {
        case bareArray
        case envelope(schemaVersion: Int?)
        case unreadable
    }

    public static func startupProbe(data: Data?) -> StartupProbe {
        guard let data else { return .missing }
        guard !data.isEmpty else { return .unreadable }
        // Single zero-copy pass over the raw buffer: reject UTF-8 BOM, raw NUL bytes (including
        // UTF-16/UTF-32), invalid UTF-8, trailing commas anywhere in the document, duplicate
        // top-level envelope keys (including unicode-escaped duplicates), non-array `rows`, and
        // non-exact-integer `schemaVersion` tokens (floats, exponents, leading zeros, overflow,
        // booleans, strings, null) without allocating `String` or `[UInt8]` copies.
        let scanResult: ZeroCopyProbeScan = data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            guard !bytes.isEmpty else { return .unreadable }
            if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
                return .unreadable
            }
            guard isValidNULFreeUTF8(bytes) else {
                return .unreadable
            }
            return scanEnvelopeAndTrailingCommas(bytes)
        }
        guard case .unreadable = scanResult else {
            // Full-document RFC 8259 syntax backstop: rejects malformed escapes (e.g. `\q`),
            // invalid numbers (`01`) inside `rows` or extra fields, unescaped control chars,
            // mismatched delimiters, and any other syntax error anywhere in the document.
            guard (try? JSONSerialization.jsonObject(with: data)) != nil else {
                return .unreadable
            }
            switch scanResult {
            case .bareArray:
                // The former bare-array schema is deliberately unsupported now.
                return .unsupported(schemaVersion: 1)
            case .envelope(let version):
                guard let version else {
                    return .unsupported(schemaVersion: nil)
                }
                if version == currentSchemaVersion { return .current }
                if version > currentSchemaVersion { return .unreadable }
                return .unsupported(schemaVersion: version)
            case .unreadable:
                return .unreadable
            }
        }
        return .unreadable
    }

    /// Validates that `bytes` is strictly valid UTF-8 and contains no raw NUL (`0x00`) bytes,
    /// scanning ASCII directly and delegating any multi-byte tail to `Unicode.UTF8.ForwardParser`
    /// with zero heap allocations.
    private static func isValidNULFreeUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        var i = 0
        let count = bytes.count
        while i < count {
            let b = bytes[i]
            if b == 0x00 { return false }
            if b < 0x80 {
                i += 1
                continue
            }
            var iterator = bytes[i...].makeIterator()
            var parser = Unicode.UTF8.ForwardParser()
            while true {
                switch parser.parseScalar(from: &iterator) {
                case .valid(let encoded):
                    if encoded.count == 1 && encoded[encoded.startIndex] == 0x00 {
                        return false
                    }
                case .emptyInput:
                    return true
                case .error:
                    return false
                }
            }
        }
        return true
    }

    /// Single-pass zero-copy structural scan over `bytes` that simultaneously:
    /// 1. Rejects non-RFC-8259 trailing commas anywhere in the document (Foundation's
    ///    `JSONSerialization` can tolerate trailing commas in objects and arrays).
    /// 2. Classifies a bare root JSON array as `.bareArray`.
    /// 3. Validates a root JSON object envelope has exactly one `"rows"` key whose value starts
    ///    with `[` and zero or one `"schemaVersion"` key whose value is an exact RFC 8259 integer
    ///    representable as `Int`, rejecting duplicate keys (including unicode-escaped keys),
    ///    decimals (`4.0`, `4.0000000000000001`), exponents (`4e0`), leading zeros (`01`), and
    ///    overflow identically across Darwin and Linux.
    private static func scanEnvelopeAndTrailingCommas(
        _ bytes: UnsafeBufferPointer<UInt8>
    ) -> ZeroCopyProbeScan {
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

        func scanString() -> (range: Range<Int>, hasEscape: Bool)? {
            guard i < count, bytes[i] == 0x22 else { return nil }
            let start = i
            var hasEscape = false
            i += 1
            while i < count {
                let b = bytes[i]
                if b == 0x5C { // backslash escape
                    hasEscape = true
                    guard i + 1 < count else { return nil }
                    i += 2
                    continue
                }
                if b == 0x22 { // closing quote
                    i += 1
                    return (start..<i, hasEscape)
                }
                i += 1
            }
            return nil
        }

        /// Scans a `{...}` or `[...]` value starting at `i` while rejecting any trailing comma
        /// (`,` followed by optional JSON whitespace and `}` or `]`) or nesting deeper than
        /// `maxJSONNestingDepth` at any point in the document.
        func scanContainerCheckingTrailingCommas(initialDepth: Int) -> Range<Int>? {
            guard i < count, bytes[i] == 0x7B || bytes[i] == 0x5B else { return nil }
            let start = i
            var depth = initialDepth
            while i < count {
                let b = bytes[i]
                if b == 0x22 {
                    guard scanString() != nil else { return nil }
                    continue
                }
                if b == 0x2C { // ','
                    var j = i + 1
                    while j < count {
                        switch bytes[j] {
                        case 0x20, 0x09, 0x0A, 0x0D: j += 1
                        default:
                            if bytes[j] == 0x7D || bytes[j] == 0x5D { // '}' or ']'
                                return nil
                            }
                            j = count
                        }
                    }
                    i += 1
                    continue
                }
                if b == 0x7B || b == 0x5B {
                    depth += 1
                    guard depth <= Self.maxJSONNestingDepth else { return nil }
                } else if b == 0x7D || b == 0x5D {
                    depth -= 1
                    if depth == initialDepth {
                        i += 1
                        return start..<i
                    }
                }
                i += 1
            }
            return nil
        }

        func scanValueCheckingTrailingCommas(parentDepth: Int) -> Range<Int>? {
            guard i < count else { return nil }
            let start = i
            switch bytes[i] {
            case 0x22:
                return scanString()?.range
            case 0x7B, 0x5B:
                return scanContainerCheckingTrailingCommas(initialDepth: parentDepth)
            default:
                while i < count {
                    switch bytes[i] {
                    case 0x20, 0x09, 0x0A, 0x0D, 0x2C, 0x7D, 0x5D:
                        return i > start ? start..<i : nil
                    default:
                        i += 1
                    }
                }
                return i > start ? start..<i : nil
            }
        }

        enum TopLevelKey {
            case schemaVersion
            case rows
            case other
            case invalid
        }

        func matchASCIIContent(_ content: Range<Int>, _ literal: StaticString) -> Bool {
            guard content.count == literal.utf8CodeUnitCount else { return false }
            return literal.withUTF8Buffer { expected in
                for offset in 0..<content.count {
                    if bytes[content.lowerBound + offset] != expected[offset] {
                        return false
                    }
                }
                return true
            }
        }

        func classifyKey(range: Range<Int>, hasEscape: Bool) -> TopLevelKey {
            if !hasEscape {
                let content = (range.lowerBound + 1)..<(range.upperBound - 1)
                if matchASCIIContent(content, "schemaVersion") { return .schemaVersion }
                if matchASCIIContent(content, "rows") { return .rows }
                return .other
            }
            guard let base = bytes.baseAddress else { return .invalid }
            let sliceData = Data(bytes: base.advanced(by: range.lowerBound), count: range.count)
            guard let decoded = try? JSONDecoder().decode(String.self, from: sliceData) else {
                return .invalid
            }
            if decoded == "schemaVersion" { return .schemaVersion }
            if decoded == "rows" { return .rows }
            return .other
        }

        /// Parses a raw RFC 8259 exact integer (`-?(0|[1-9][0-9]*)`) into `Int` with strict
        /// overflow checks, rejecting floats, exponents, leading zeros, booleans, strings, null.
        func parseExactInt(_ range: Range<Int>) -> Int? {
            guard !range.isEmpty else { return nil }
            var idx = range.lowerBound
            let end = range.upperBound
            var isNegative = false
            if bytes[idx] == 0x2D { // '-'
                isNegative = true
                idx += 1
                guard idx < end else { return nil }
            }
            let first = bytes[idx]
            guard first >= 0x30 && first <= 0x39 else { return nil }
            if first == 0x30 { // '0' — RFC 8259 forbids leading zeros like `01` or `-01`
                return idx + 1 == end ? 0 : nil
            }
            var value = 0
            while idx < end {
                let b = bytes[idx]
                guard b >= 0x30 && b <= 0x39 else { return nil }
                let digit = Int(b - 0x30)
                let (scaled, mulOverflow) = value.multipliedReportingOverflow(by: 10)
                guard !mulOverflow else { return nil }
                let (next, addOverflow) = isNegative
                    ? scaled.subtractingReportingOverflow(digit)
                    : scaled.addingReportingOverflow(digit)
                guard !addOverflow else { return nil }
                value = next
                idx += 1
            }
            return value
        }

        skipWhitespace()
        guard i < count else { return .unreadable }
        if bytes[i] == 0x5B { // '[' bare array
            guard scanContainerCheckingTrailingCommas(initialDepth: 0) != nil else { return .unreadable }
            skipWhitespace()
            return i == count ? .bareArray : .unreadable
        }
        guard bytes[i] == 0x7B else { return .unreadable } // '{'
        i += 1
        skipWhitespace()
        if i < count, bytes[i] == 0x7D { // empty `{}` lacks `"rows"`
            return .unreadable
        }

        var schemaVersionCount = 0
        var parsedSchemaVersion: Int?
        var rowsCount = 0

        while i < count {
            skipWhitespace()
            guard let (keyRange, keyHasEscape) = scanString() else { return .unreadable }
            let keyKind = classifyKey(range: keyRange, hasEscape: keyHasEscape)
            if case .invalid = keyKind { return .unreadable }
            skipWhitespace()
            guard i < count, bytes[i] == 0x3A else { return .unreadable } // ':'
            i += 1
            skipWhitespace()
            // Root `{` is already container depth 1.
            guard let valRange = scanValueCheckingTrailingCommas(parentDepth: 1) else { return .unreadable }

            switch keyKind {
            case .schemaVersion:
                schemaVersionCount += 1
                guard schemaVersionCount == 1,
                      let version = parseExactInt(valRange) else { return .unreadable }
                parsedSchemaVersion = version
            case .rows:
                rowsCount += 1
                guard rowsCount == 1,
                      bytes[valRange.lowerBound] == 0x5B else { return .unreadable } // must be '['
            case .other:
                break
            case .invalid:
                return .unreadable
            }

            skipWhitespace()
            guard i < count else { return .unreadable }
            if bytes[i] == 0x2C { // ','
                i += 1
                skipWhitespace()
                // Reject top-level trailing comma (`{"rows":[],}`).
                guard i < count, bytes[i] != 0x7D else { return .unreadable }
                continue
            }
            if bytes[i] == 0x7D { // '}'
                i += 1
                skipWhitespace()
                guard i == count, rowsCount == 1 else { return .unreadable }
                return .envelope(schemaVersion: parsedSchemaVersion)
            }
            return .unreadable
        }
        return .unreadable
    }

    /// Outcome of a current-envelope load: the rows that decoded, the schema version, how many
    /// rows were skipped because they failed to decode, and whether top-level envelope decoding
    /// succeeded. Callers must fail closed when `topLevelDecodeSucceeded == false` rather than
    /// mistaking a top-level decode error for a legitimate empty v5 index.
    public struct DecodeResult<Row> {
        public let rows: [Row]
        public let schemaVersion: Int
        public let skippedRowCount: Int
        public let topLevelDecodeSucceeded: Bool

        public init(
            rows: [Row],
            schemaVersion: Int,
            skippedRowCount: Int,
            topLevelDecodeSucceeded: Bool = true
        ) {
            self.rows = rows
            self.schemaVersion = schemaVersion
            self.skippedRowCount = skippedRowCount
            self.topLevelDecodeSucceeded = topLevelDecodeSucceeded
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
                                skippedRowCount: envelope.rows.count - rows.count,
                                topLevelDecodeSucceeded: true)
        }
        return DecodeResult(rows: [],
                            schemaVersion: currentSchemaVersion,
                            skippedRowCount: 0,
                            topLevelDecodeSucceeded: false)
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
