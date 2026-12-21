import Foundation

/// Redaction helpers used at the diagnostics API boundary and again while rendering reports.
public enum DiagnosticRedactor {
    public static func redact(_ input: String) -> String {
        guard !input.isEmpty else { return input }
        var output = redactURLs(input)
        if output.utf8.contains(0x3D) || output.utf8.contains(0x3A) { // '=' or ':'
            output = apply(secretKeyValueRule, to: output)
        }
        output = redactAuthorizationAndBearer(output)
        if output.utf8.contains(0x3D) || output.utf8.contains(0x3A) { // '=' or ':'
            output = apply(accountKeyValueRule, to: output)
        }
        output = redactPaths(output)
        output = redactMediaFilenames(output)
        if output.utf8.contains(0x40) { // '@'
            output = apply(ipEmailRule, to: output)
        }
        if output.utf8.contains(0x2E) { // '.'
            output = apply(ipv4Rule, to: output)
        }
        if output.utf8.contains(0x5B) { // '['
            output = apply(ipv6Rule, to: output)
        }
        if output.utf8.contains(0x40) { // '@'
            output = apply(hostEmailRule, to: output)
        }
        if output.utf8.contains(0x2E) { // '.'
            output = apply(bareHostRule, to: output)
        }
        if output.utf8.contains(0x2D) { // '-'
            output = apply(uuidRule, to: output)
        }
        if output.utf8.contains(where: { $0 >= 0x30 && $0 <= 0x39 }) {
            output = apply(bareTokenRule, to: output)
        }
        return output
    }

    private static func apply(_ rule: (regex: NSRegularExpression, template: String),
                              to input: String) -> String {
        let range = NSRange(location: 0, length: input.utf16.count)
        return rule.regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: rule.template)
    }

    private static let fieldKeyAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-.:")
    private static let eventNameAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.:-")
    private static let sanitizedTokenTrimmed = CharacterSet(charactersIn: "_.:-")
    private static let safeLogTokenAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-.:_,")

    public static func fieldKey(_ key: String) -> String {
        let scalars = key.unicodeScalars.map { fieldKeyAllowed.contains($0) ? Character($0) : "_" }
        let sanitized = String(scalars).trimmingCharacters(in: sanitizedTokenTrimmed)
        return sanitized.isEmpty ? "field" : sanitized
    }

    public static func redactedFieldValue(_ value: DiagnosticFieldValue,
                                          forKey key: String) -> DiagnosticFieldValue {
        switch value {
        case .string, .redacted:
            let raw = value.description
            let lowerKey = key.lowercased()
            if lowerKey.contains("title")
                || lowerKey.contains("filename")
                || lowerKey.contains("file_name")
                || lowerKey.contains("library_path")
                || lowerKey == "path"
                || lowerKey.hasSuffix("_path")
                || lowerKey == "host"
                || lowerKey.contains("hostname")
                || lowerKey.contains("ip_address")
                || lowerKey.contains("username") {
                return .string("[omitted]")
            }
            if lowerKey.contains("url"), !lowerKey.contains("shape") {
                if let url = URL(string: raw) { return .string(urlShape(url)) }
            }
            if case .redacted = value { return .string(raw) }
            return .string(redact(raw))
        case .int, .double, .bool:
            return value
        }
    }

    public static func eventName(_ name: String) -> String {
        let scalars = name.unicodeScalars.map { eventNameAllowed.contains($0) ? Character($0) : "_" }
        let sanitized = String(scalars).trimmingCharacters(in: sanitizedTokenTrimmed)
        return sanitized.isEmpty ? "event" : sanitized
    }

    /// Compact token for DEBUG text logs and signpost fields that must remain human-readable but
    /// cannot carry arbitrary user/server text. Idempotent by construction.
    public static func safeLogToken(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return "unknown" }
        var output = ""
        output.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            if safeLogTokenAllowed.contains(scalar) {
                output.unicodeScalars.append(scalar)
            } else {
                output.append("_")
            }
        }
        return output.isEmpty ? "unknown" : output
    }

    public static func urlShape(_ url: URL?) -> String {
        guard let url else { return "scheme=none path=none" }
        let scheme = redact(url.scheme?.lowercased() ?? "unknown")
        if scheme == "file" { return "scheme=file path=local-file" }
        let family = pathFamily(for: url.path)
        return "scheme=\(scheme) path=\(family)"
    }

    public static func errorClass(for error: NSError) -> String {
        if error.domain == NSURLErrorDomain {
            switch error.code {
            case NSURLErrorCancelled: return "cancelled"
            case NSURLErrorTimedOut: return "timeout"
            case NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost,
                 NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet:
                return "server_unreachable"
            case NSURLErrorUserAuthenticationRequired: return "unauthorized"
            default: return "urlsession"
            }
        }
        if error.domain == CocoaError.errorDomain { return "cocoa" }
        if error.domain == POSIXError.errorDomain { return "posix" }
        return "error"
    }

    /// Broad NSError domain family used in logs and diagnostics instead of raw domains/userInfo.
    ///
    /// Raw `NSError` descriptions can include failing URLs, headers, local paths, server bodies, or
    /// other userInfo values. Public issue workflows should use this family plus the numeric code
    /// and class/kind, never `String(describing: error)` or `localizedDescription`.
    public static func errorDomainFamily(_ domain: String) -> String {
        switch domain {
        case NSURLErrorDomain:
            return "nsurl"
        // Avoid importing AVFoundation into PMSKit solely for `AVFoundationErrorDomain`; the public
        // constant's string value is stable and keeps this shared diagnostics helper lightweight.
        case "AVFoundationErrorDomain":
            return "avfoundation"
        case NSOSStatusErrorDomain:
            return "osstatus"
        case CocoaError.errorDomain:
            return "cocoa"
        case POSIXError.errorDomain:
            return "posix"
        default:
            let lower = domain.lowercased()
            if lower.contains("coremedia") { return "coremedia" }
            if lower.contains("fig") { return "fig" }
            if lower.contains("audio") { return "audio" }
            return "other"
        }
    }

    /// Redaction-safe error summary for public logs, diagnostics labels, and handoff text.
    ///
    /// The summary intentionally excludes `localizedDescription`, `debugDescription`, userInfo,
    /// failing URLs, request paths, server messages, and filenames. It keeps only structural facts
    /// useful for triage: Swift class name, broad URLSession/error kind, domain family, and code.
    public static func safeErrorSummary(_ error: Error?) -> String {
        // "family=", not "domain_family=": "domain_family=avfoundation" is a 27-char digitless
        // bare token that the redactor's rule of last resort used to blank wholesale, destroying
        // every AVFoundation error summary in the jsonl (audit lens 8, B-1).
        guard let error else { return "class=none kind=none family=none code=0" }
        let nsError = error as NSError
        return [
            "class=\(safeErrorTypeName(error))",
            "kind=\(errorClass(for: nsError))",
            "family=\(errorDomainFamily(nsError.domain))",
            "code=\(nsError.code)"
        ].joined(separator: " ")
    }

    /// Short, user-facing message that remains useful without echoing raw URLSession/server text.
    public static func safeUserFacingErrorMessage(_ error: Error?,
                                                  operation: String = "Operation") -> String {
        guard let error else { return "\(operation) failed." }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorCancelled:
                return "\(operation) was cancelled."
            case NSURLErrorTimedOut:
                return "\(operation) timed out."
            case NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost,
                 NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet:
                return "\(operation) couldn't reach the server."
            case NSURLErrorUserAuthenticationRequired:
                return "\(operation) needs authentication."
            default:
                return "\(operation) failed (network code \(nsError.code))."
            }
        }

        switch errorDomainFamily(nsError.domain) {
        case "cocoa":
            return "\(operation) failed (system code \(nsError.code))."
        case "posix":
            return "\(operation) failed (POSIX code \(nsError.code))."
        case "avfoundation", "coremedia", "fig":
            return "\(operation) failed (media code \(nsError.code))."
        default:
            return "\(operation) failed (error code \(nsError.code))."
        }
    }

    #if DEBUG
    /// Public-safe shape of a debug probe's media search query. Never includes the raw query.
    public static func probeQuerySummary(_ raw: String?) -> String {
        let normalized = normalizedProbeQuery(raw)
        guard !normalized.isEmpty else {
            return "present=false length_bucket=0 signature=none"
        }
        return "present=true length_bucket=\(probeQueryLengthBucket(normalized)) signature=\(stableIdentifier(for: normalized))"
    }

    /// Diagnostic fields for a debug probe query without storing media titles/search terms.
    public static func probeQueryFields(_ raw: String?) -> [String: DiagnosticFieldValue] {
        let normalized = normalizedProbeQuery(raw)
        guard !normalized.isEmpty else {
            return [
                "query_present": .bool(false),
                "query_length": .label("0"),
                "query_signature": .label("none")
            ]
        }
        return [
            "query_present": .bool(true),
            "query_length": .label(probeQueryLengthBucket(normalized)),
            "query_signature": .label(stableIdentifier(for: normalized))
        ]
    }

    private static func normalizedProbeQuery(_ raw: String?) -> String {
        (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func probeQueryLengthBucket(_ query: String) -> String {
        switch query.count {
        case 0: return "0"
        case 1...8: return "1-8"
        case 9...32: return "9-32"
        case 33...80: return "33-80"
        default: return "81+"
        }
    }
    #endif

    public static func byteBucket(_ bytes: Int) -> String {
        switch bytes {
        case 0..<1_000_000: return "<1MB"
        case 1_000_000..<10_000_000: return "1-10MB"
        case 10_000_000..<100_000_000: return "10-100MB"
        case 100_000_000..<1_000_000_000: return "100MB-1GB"
        case 1_000_000_000..<10_000_000_000: return "1-10GB"
        default: return "10GB+"
        }
    }

    private static func safeErrorTypeName(_ error: Error) -> String {
        let raw = String(describing: type(of: error))
        let leaf = raw.split(separator: ".").last.map(String.init) ?? raw
        let safe = fieldKey(leaf)
        return safe.count > 80 ? String(safe.prefix(80)) : safe
    }

    public static func stableIdentifier(for raw: String) -> String {
        // FNV-1a: deterministic and non-raw, used only to correlate events inside a local report.
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in raw.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(format: "%016llx", hash)
    }

    private static func pathFamily(for path: String) -> String {
        let components = path.split(separator: "/").map(String.init)
        guard !components.isEmpty else { return "/" }
        let mapped = components.prefix(4).map { component -> String in
            let trimmed = component.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == ":" { return ":" }
            if isAllASCIIDigits(trimmed) { return ":id" }
            if isLongHexOrHyphenID(trimmed) { return ":id" }
            if trimmed.contains(".") { return "[file]" }
            return redact(trimmed)
        }
        return mapped.joined(separator: "/")
    }

    private static func isAllASCIIDigits(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    private static func isLongHexOrHyphenID(_ value: String) -> Bool {
        value.utf8.count >= 12 && value.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39)
                || (byte >= 0x41 && byte <= 0x46)
                || (byte >= 0x61 && byte <= 0x66)
                || byte == 0x2D
        }
    }

    /// Strictly linear-time URL redactor with balanced-parenthesis tracking.
    ///
    /// Runs FIRST so embedded tokens/hosts/paths collapse to `[url:scheme]`. Balanced parens inside
    /// a URL (e.g. `https://example.com/Film%20(2023).mkv?auth=abc123`) are consumed completely,
    /// while an unmatched closing `)` wrapping `(https://example.com/foo)` is preserved outside.
    private static func redactURLs(_ input: String) -> String {
        guard input.utf8.contains(0x3A) else { return input }
        let bytes = Array(input.utf8)
        let count = bytes.count
        guard count >= 5 else { return input }
        var output: [UInt8]?
        var copyFrom = 0
        var i = 1

        while i + 2 < count {
            if bytes[i] == 0x3A && bytes[i + 1] == 0x2F && bytes[i + 2] == 0x2F { // "://"
                var schemeStart = i
                while schemeStart > copyFrom, isSchemeBodyByte(bytes[schemeStart - 1]) {
                    schemeStart -= 1
                }
                // Advance past leading non-letter scheme-body bytes (`-`, `+`, `.`, digits) so
                // leading punctuation such as `-https://...` still detects the `https` scheme.
                while schemeStart < i, !isASCIILetter(bytes[schemeStart]) {
                    schemeStart += 1
                }
                if schemeStart < i,
                   schemeStart == 0 || !isASCIIWordByte(bytes[schemeStart - 1]) {
                    let bodyStart = i + 3
                    var bodyEnd = bodyStart
                    var openParens = 0
                    while bodyEnd < count {
                        let b = bytes[bodyEnd]
                        if b < 0x80 {
                            if isASCIIURLStopByte(b) { break }
                            if b == 0x28 { // '('
                                openParens += 1
                            } else if b == 0x29 { // ')'
                                if openParens == 0 { break }
                                openParens -= 1
                            }
                            bodyEnd += 1
                        } else if case .none = whitespaceKind(in: bytes, at: bodyEnd) {
                            bodyEnd += utf8ScalarLength(in: bytes, at: bodyEnd)
                        } else {
                            break
                        }
                    }
                    if bodyEnd > bodyStart {
                        if output == nil {
                            output = []
                            output?.reserveCapacity(count)
                        }
                        output?.append(contentsOf: bytes[copyFrom..<schemeStart])
                        output?.append(contentsOf: urlPrefixBytes)
                        output?.append(contentsOf: bytes[schemeStart..<i])
                        output?.append(0x5D) // ']'
                        copyFrom = bodyEnd
                        i = bodyEnd
                        continue
                    }
                }
                i += 3
            } else {
                i += 1
            }
        }

        guard var out = output else { return input }
        out.append(contentsOf: bytes[copyFrom..<count])
        return String(decoding: out, as: UTF8.self)
    }

    private static let urlPrefixBytes = Array("[url:".utf8)

    private static func isASCIILetter(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
    }

    private static func isSchemeBodyByte(_ byte: UInt8) -> Bool {
        isASCIILetter(byte)
            || (byte >= 0x30 && byte <= 0x39)
            || byte == 0x2B || byte == 0x2D || byte == 0x2E // + - .
    }

    private static func isASCIIURLStopByte(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
            || byte == 0x0B || byte == 0x0C
            || byte == 0x5D || byte == 0x7D || byte == 0x3E // ] } >
            || byte == 0x22 || byte == 0x27 // " '
    }

    private enum UnicodeWhitespaceKind {
        case none
        case horizontal(byteLength: Int)
        case lineBreak(byteLength: Int)
    }

    private static func utf8ScalarLength(in bytes: [UInt8], at index: Int) -> Int {
        let b0 = bytes[index]
        if b0 < 0x80 { return 1 }
        if (b0 & 0xE0) == 0xC0, index + 1 < bytes.count { return 2 }
        if (b0 & 0xF0) == 0xE0, index + 2 < bytes.count { return 3 }
        if (b0 & 0xF8) == 0xF0, index + 3 < bytes.count { return 4 }
        return 1
    }

    private static func decodeUTF8Scalar(in bytes: [UInt8], at index: Int) -> (Unicode.Scalar, Int)? {
        let b0 = bytes[index]
        if b0 < 0x80 {
            return (Unicode.Scalar(b0), 1)
        }
        let count = bytes.count
        if (b0 & 0xE0) == 0xC0, index + 1 < count {
            let b1 = bytes[index + 1]
            guard (b1 & 0xC0) == 0x80 else { return nil }
            let codePoint = (UInt32(b0 & 0x1F) << 6) | UInt32(b1 & 0x3F)
            guard codePoint >= 0x80, let scalar = Unicode.Scalar(codePoint) else { return nil }
            return (scalar, 2)
        }
        if (b0 & 0xF0) == 0xE0, index + 2 < count {
            let b1 = bytes[index + 1], b2 = bytes[index + 2]
            guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return nil }
            let codePoint = (UInt32(b0 & 0x0F) << 12)
                | (UInt32(b1 & 0x3F) << 6)
                | UInt32(b2 & 0x3F)
            guard codePoint >= 0x800, let scalar = Unicode.Scalar(codePoint) else { return nil }
            return (scalar, 3)
        }
        if (b0 & 0xF8) == 0xF0, index + 3 < count {
            let b1 = bytes[index + 1], b2 = bytes[index + 2], b3 = bytes[index + 3]
            guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return nil }
            let codePoint = (UInt32(b0 & 0x07) << 18)
                | (UInt32(b1 & 0x3F) << 12)
                | (UInt32(b2 & 0x3F) << 6)
                | UInt32(b3 & 0x3F)
            guard codePoint >= 0x10000, let scalar = Unicode.Scalar(codePoint) else { return nil }
            return (scalar, 4)
        }
        return nil
    }

    /// Fast-paths ASCII `< 0x80` bytes in O(1) and decodes non-ASCII UTF-8 scalars only when
    /// encountered, classifying U+0085 (NEL), U+2028 (Line Separator), and U+2029 (Paragraph
    /// Separator) as hard line breaks and other `scalar.properties.isWhitespace` as horizontal.
    private static func whitespaceKind(in bytes: [UInt8], at index: Int) -> UnicodeWhitespaceKind {
        let b0 = bytes[index]
        if b0 < 0x80 {
            if b0 == 0x0A || b0 == 0x0D || b0 == 0x0B || b0 == 0x0C {
                return .lineBreak(byteLength: 1)
            }
            if b0 == 0x20 || b0 == 0x09 {
                return .horizontal(byteLength: 1)
            }
            return .none
        }
        guard let (scalar, length) = decodeUTF8Scalar(in: bytes, at: index) else {
            return .none
        }
        switch scalar.value {
        case 0x0085, 0x2028, 0x2029:
            return .lineBreak(byteLength: length)
        default:
            return scalar.properties.isWhitespace ? .horizontal(byteLength: length) : .none
        }
    }

    private static func isLineBreak(in bytes: [UInt8], at index: Int) -> Bool {
        if case .lineBreak = whitespaceKind(in: bytes, at: index) {
            return true
        }
        return false
    }

    private static let authorizationWordBytes = Array("authorization".utf8)
    private static let bearerWordBytes = Array("bearer".utf8)
    private static let redactedPlaceholderBytes = Array("[redacted]".utf8)

    private struct QuotedCredentialScan {
        let quoteIndex: Int
        let bodyStart: Int
        let contentEnd: Int
        let matchEnd: Int
        let hasClosingDelimiter: Bool
    }

    private static func matchesASCIIWordCI(_ word: [UInt8], in bytes: [UInt8], at index: Int) -> Bool {
        let end = index + word.count
        guard end <= bytes.count else { return false }
        for offset in 0..<word.count {
            if toLowerASCII(bytes[index + offset]) != word[offset] {
                return false
            }
        }
        return end == bytes.count || !isASCIIWordByte(bytes[end])
    }

    private static func skipHorizontalWhitespace(in bytes: [UInt8], from start: Int) -> Int {
        var p = start
        let count = bytes.count
        while p < count {
            let b = bytes[p]
            if b == 0x20 || b == 0x09 {
                p += 1
            } else if b >= 0x80, case .horizontal(let len) = whitespaceKind(in: bytes, at: p) {
                p += len
            } else {
                break
            }
        }
        return p
    }

    /// If `bytes[start...]` begins with an opening quote delimiter (`\*["']`) immediately followed
    /// by case-insensitive `Bearer` and horizontal whitespace, returns the index of the first byte
    /// after that whitespace. Runs in O(slashCount + whitespace) without scanning the quote body.
    private static func quotedBearerPrefixTokenStart(in bytes: [UInt8], at start: Int) -> Int? {
        let count = bytes.count
        var q = start
        while q < count, bytes[q] == 0x5C { q += 1 } // '\'
        guard q < count, bytes[q] == 0x22 || bytes[q] == 0x27 else { return nil }
        let bearerStart = q + 1
        guard matchesASCIIWordCI(bearerWordBytes, in: bytes, at: bearerStart) else { return nil }
        let afterBearer = bearerStart + bearerWordBytes.count
        let tokenStart = skipHorizontalWhitespace(in: bytes, from: afterBearer)
        guard tokenStart > afterBearer else { return nil }
        return tokenStart
    }

    /// Scans a quoted credential beginning at `start` with arbitrary backslash escape depth `d >= 0`
    /// (`"..."`, `'...'`, `\"...\"`, `\\\"...\\\"`, etc.), stopping at the matching closing quote
    /// delimiter, a shallower enclosing outer quote, a line break, or EOF. Strictly O(N).
    private static func scanQuotedCredential(in bytes: [UInt8], at start: Int) -> QuotedCredentialScan? {
        let count = bytes.count
        var q = start
        while q < count, bytes[q] == 0x5C { q += 1 } // '\'
        guard q < count, bytes[q] == 0x22 || bytes[q] == 0x27 else { return nil }

        let slashCount = q - start
        let quote = bytes[q]
        let bodyStart = q + 1
        let parityMod = 2 * (slashCount + 1)
        var p = bodyStart

        while p < count {
            let b = bytes[p]
            if b == 0x5C { // '\'
                let bsStart = p
                while p < count, bytes[p] == 0x5C { p += 1 }
                let bs = p - bsStart
                if p == count || isLineBreak(in: bytes, at: p) {
                    return QuotedCredentialScan(quoteIndex: q, bodyStart: bodyStart,
                                                contentEnd: p, matchEnd: p,
                                                hasClosingDelimiter: false)
                }
                if bytes[p] == quote {
                    if bs < slashCount {
                        // Shallower enclosing outer quote — stop before it to preserve outer structure.
                        return QuotedCredentialScan(quoteIndex: q, bodyStart: bodyStart,
                                                    contentEnd: bsStart, matchEnd: bsStart,
                                                    hasClosingDelimiter: false)
                    } else if (bs - slashCount) % parityMod == 0 {
                        // Exact matching closing delimiter (after zero or more escaped backslashes).
                        return QuotedCredentialScan(quoteIndex: q, bodyStart: bodyStart,
                                                    contentEnd: p - slashCount, matchEnd: p + 1,
                                                    hasClosingDelimiter: true)
                    } else {
                        // Deeper escaped inner quote — consume and keep scanning.
                        p += 1
                    }
                } else {
                    p += (bytes[p] < 0x80) ? 1 : utf8ScalarLength(in: bytes, at: p)
                }
            } else if b == quote {
                if slashCount == 0 {
                    return QuotedCredentialScan(quoteIndex: q, bodyStart: bodyStart,
                                                contentEnd: p, matchEnd: p + 1,
                                                hasClosingDelimiter: true)
                } else {
                    // Unescaped enclosing quote around an unterminated escaped-quote value.
                    return QuotedCredentialScan(quoteIndex: q, bodyStart: bodyStart,
                                                contentEnd: p, matchEnd: p,
                                                hasClosingDelimiter: false)
                }
            } else if b < 0x80 {
                if b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C {
                    return QuotedCredentialScan(quoteIndex: q, bodyStart: bodyStart,
                                                contentEnd: p, matchEnd: p,
                                                hasClosingDelimiter: false)
                }
                p += 1
            } else {
                if isLineBreak(in: bytes, at: p) {
                    return QuotedCredentialScan(quoteIndex: q, bodyStart: bodyStart,
                                                contentEnd: p, matchEnd: p,
                                                hasClosingDelimiter: false)
                }
                p += utf8ScalarLength(in: bytes, at: p)
            }
        }

        return QuotedCredentialScan(quoteIndex: q, bodyStart: bodyStart,
                                    contentEnd: count, matchEnd: count,
                                    hasClosingDelimiter: false)
    }

    /// Scans an unquoted credential token starting at `start`, stopping at whitespace/linebreaks,
    /// unescaped delimiters (`, ; ) } " '`, or unmatched `]`), or escaped quote delimiters.
    /// Tracks balanced `[...]` so `[redacted]` remains idempotent across repeated redaction passes.
    private static func scanUnquotedCredentialEnd(in bytes: [UInt8], from start: Int) -> Int {
        let count = bytes.count
        var p = start
        var openBrackets = 0

        while p < count {
            let b = bytes[p]
            if b == 0x5C { // '\'
                let bsStart = p
                while p < count, bytes[p] == 0x5C { p += 1 }
                let bs = p - bsStart
                if p == count || isLineBreak(in: bytes, at: p) { break }
                if bytes[p] == 0x22 || bytes[p] == 0x27 {
                    p = bsStart
                    break
                }
                if bs % 2 == 1 {
                    p += (bytes[p] < 0x80) ? 1 : utf8ScalarLength(in: bytes, at: p)
                }
            } else if b < 0x80 {
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C
                    || b == 0x2C || b == 0x3B || b == 0x29 || b == 0x7D
                    || b == 0x22 || b == 0x27 { // whitespace , ; ) } " '
                    break
                }
                if b == 0x5B { // '['
                    openBrackets += 1
                } else if b == 0x5D { // ']'
                    if openBrackets == 0 { break }
                    openBrackets -= 1
                }
                p += 1
            } else if case .none = whitespaceKind(in: bytes, at: p) {
                p += utf8ScalarLength(in: bytes, at: p)
            } else {
                break
            }
        }
        return p
    }

    /// Strictly linear-time scanner for `Authorization` headers and standalone `Bearer` credentials
    /// at arbitrary backslash-escape depths (`"`, `'`, `\"`, `\\\"`, etc.) and unterminated quotes.
    private static func redactAuthorizationAndBearer(_ input: String) -> String {
        let bytes = Array(input.utf8)
        let count = bytes.count
        guard count >= 8 else { return input }
        var output: [UInt8]?
        var copyFrom = 0
        var i = 0

        func ensureOutput() {
            if output == nil {
                output = []
                output?.reserveCapacity(count)
            }
        }

        while i < count {
            let b = bytes[i]
            let lower = b | 0x20

            // 1. `Authorization` header (tolerating optional closing key wrappers like `\"Authorization\":`).
            if lower == 0x61, // 'a' / 'A'
               (i == 0 || !isASCIIWordByte(bytes[i - 1])),
               matchesASCIIWordCI(authorizationWordBytes, in: bytes, at: i) {
                var p = i + authorizationWordBytes.count
                while p < count {
                    let c = bytes[p]
                    if c == 0x22 || c == 0x27 || c == 0x29 || c == 0x5D { // " ' ) ]
                        p += 1
                    } else if c == 0x5C { // '\'
                        var q = p
                        while q < count, bytes[q] == 0x5C { q += 1 }
                        if q < count, bytes[q] == 0x22 || bytes[q] == 0x27 {
                            p = q + 1
                        } else {
                            break
                        }
                    } else {
                        break
                    }
                }

                let sep = skipHorizontalWhitespace(in: bytes, from: p)
                let hasExplicitSep = sep < count && (bytes[sep] == 0x3A || bytes[sep] == 0x3D) // ':' or '='
                if hasExplicitSep || sep > p {
                    let prefixEnd = hasExplicitSep
                        ? skipHorizontalWhitespace(in: bytes, from: sep + 1)
                        : sep
                    if prefixEnd == count || isLineBreak(in: bytes, at: prefixEnd) {
                        i = prefixEnd
                        continue
                    }

                    var valStart = prefixEnd
                    var sawBearerPrefix = false
                    if matchesASCIIWordCI(bearerWordBytes, in: bytes, at: valStart) {
                        let afterBearer = valStart + bearerWordBytes.count
                        let afterBearerWS = skipHorizontalWhitespace(in: bytes, from: afterBearer)
                        if afterBearerWS > afterBearer {
                            if afterBearerWS < count, !isLineBreak(in: bytes, at: afterBearerWS) {
                                valStart = afterBearerWS
                                sawBearerPrefix = true
                            } else if !hasExplicitSep {
                                i = afterBearerWS
                                continue
                            }
                        }
                    }

                    let quotedAllowed = hasExplicitSep
                        || sawBearerPrefix
                        || quotedBearerPrefixTokenStart(in: bytes, at: valStart) != nil
                    if quotedAllowed, let scan = scanQuotedCredential(in: bytes, at: valStart) {
                        if scan.contentEnd > scan.bodyStart {
                            ensureOutput()
                            output?.append(contentsOf: bytes[copyFrom..<prefixEnd])
                            output?.append(contentsOf: bytes[valStart...scan.quoteIndex])
                            output?.append(contentsOf: redactedPlaceholderBytes)
                            if scan.hasClosingDelimiter {
                                output?.append(contentsOf: bytes[valStart...scan.quoteIndex])
                            }
                            copyFrom = scan.matchEnd
                        }
                        i = scan.matchEnd
                        continue
                    }

                    if hasExplicitSep || sawBearerPrefix {
                        let tokenEnd = scanUnquotedCredentialEnd(in: bytes, from: valStart)
                        if tokenEnd > valStart {
                            ensureOutput()
                            output?.append(contentsOf: bytes[copyFrom..<prefixEnd])
                            output?.append(contentsOf: redactedPlaceholderBytes)
                            copyFrom = tokenEnd
                            i = tokenEnd
                            continue
                        }
                    }
                    i = prefixEnd
                    continue
                }
                i = p
                continue
            }

            // 2. Standalone quoted Bearer (`"Bearer abc"`, `'Bearer abc'`, `\"Bearer abc\"`,
            //    `\\\"Bearer abc\\\"`, including unterminated variants).
            if b == 0x5C || b == 0x22 || b == 0x27 {
                var q = i
                while q < count, bytes[q] == 0x5C { q += 1 }
                if q < count, bytes[q] == 0x22 || bytes[q] == 0x27,
                   let tokenStart = quotedBearerPrefixTokenStart(in: bytes, at: i),
                   let scan = scanQuotedCredential(in: bytes, at: i) {
                    if scan.contentEnd > tokenStart {
                        ensureOutput()
                        output?.append(contentsOf: bytes[copyFrom..<tokenStart])
                        output?.append(contentsOf: redactedPlaceholderBytes)
                        if scan.hasClosingDelimiter {
                            output?.append(contentsOf: bytes[i...scan.quoteIndex])
                        }
                        copyFrom = scan.matchEnd
                    }
                    i = scan.matchEnd
                    continue
                }
                i = (q > i) ? q : (i + 1)
                continue
            }

            // 3. Standalone unquoted-keyword `Bearer <token>` (where `<token>` may itself be
            //    quoted at any backslash depth or unquoted).
            if lower == 0x62, // 'b' / 'B'
               (i == 0 || !isASCIIWordByte(bytes[i - 1])),
               matchesASCIIWordCI(bearerWordBytes, in: bytes, at: i) {
                let afterBearer = i + bearerWordBytes.count
                let valStart = skipHorizontalWhitespace(in: bytes, from: afterBearer)
                if valStart > afterBearer {
                    if valStart == count || isLineBreak(in: bytes, at: valStart) {
                        i = valStart
                        continue
                    }
                    if let scan = scanQuotedCredential(in: bytes, at: valStart) {
                        if scan.contentEnd > scan.bodyStart {
                            ensureOutput()
                            output?.append(contentsOf: bytes[copyFrom..<valStart])
                            output?.append(contentsOf: bytes[valStart...scan.quoteIndex])
                            output?.append(contentsOf: redactedPlaceholderBytes)
                            if scan.hasClosingDelimiter {
                                output?.append(contentsOf: bytes[valStart...scan.quoteIndex])
                            }
                            copyFrom = scan.matchEnd
                        }
                        i = scan.matchEnd
                        continue
                    }
                    let tokenEnd = scanUnquotedCredentialEnd(in: bytes, from: valStart)
                    if tokenEnd > valStart {
                        ensureOutput()
                        output?.append(contentsOf: bytes[copyFrom..<valStart])
                        output?.append(contentsOf: redactedPlaceholderBytes)
                        copyFrom = tokenEnd
                        i = tokenEnd
                        continue
                    }
                }
                i = valStart
                continue
            }

            i += 1
        }

        guard var out = output else { return input }
        out.append(contentsOf: bytes[copyFrom..<count])
        return String(decoding: out, as: UTF8.self)
    }

    /// Strictly linear-time single-line path redactor for known Unix/library prefixes and Windows
    /// drive paths (`C:\...`).
    ///
    /// Handles multi-word, comma-containing, and parenthesized media filenames
    /// (e.g. `/library/parts/42/My Private Film, Part II (2023).mkv` and
    /// `C:\Users\alice\My Private Film (2023).mkv`) without crossing newlines or backtracking
    /// quadratically on repeated path prefixes.
    private static let pathPrefixes: [[UInt8]] = [
        "/users/", "/home/", "/volumes/", "/mnt/", "/media/",
        "/storage/", "/private/", "/var/", "/tmp/", "/library/",
    ].map { Array($0.utf8) }

    private static let mediaExtensions: [[UInt8]] = [
        "mkv", "mp4", "m4v", "mov", "avi", "ts", "m3u8",
        "mp3", "flac", "srt", "ass", "jpg", "jpeg", "png", "webp",
    ].map { Array($0.utf8) }

    private static func redactPaths(_ input: String) -> String {
        guard input.utf8.contains(0x2F) || input.utf8.contains(0x5C) else { return input }
        let bytes = Array(input.utf8)
        let count = bytes.count
        var output: [UInt8]?
        var copyFrom = 0
        var i = 0
        // High-water mark of scans that proved no media extension exists before a boundary,
        // updated on EVERY non-match exit so worst-case runtime is strictly O(N).
        var noMediaExtensionBefore = 0

        while i < count {
            if let afterPrefix = matchPathStart(in: bytes, at: i) {
                var baseEnd = afterPrefix
                var openParens = 0
                while baseEnd < count {
                    let b = bytes[baseEnd]
                    if b < 0x80 {
                        if isPathBaseStopByte(b) {
                            if b == 0x29, openParens > 0 { // balanced ')' inside path component
                                openParens -= 1
                                baseEnd += 1
                                continue
                            }
                            break
                        }
                        if b == 0x28 { openParens += 1 }
                        baseEnd += 1
                    } else if case .none = whitespaceKind(in: bytes, at: baseEnd) {
                        baseEnd += utf8ScalarLength(in: bytes, at: baseEnd)
                    } else {
                        break
                    }
                }

                var matchEnd = baseEnd
                if !endsWithMediaExtension(in: bytes, range: i..<baseEnd),
                   baseEnd >= noMediaExtensionBefore {
                    var scan = baseEnd
                    var scanParens = openParens
                    var crossedHorizontalWhitespace = false
                    scanLoop: while scan < count {
                        let b = bytes[scan]
                        if b < 0x80 {
                            if b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C || b == 0x3B
                                || b == 0x3D || b == 0x3A || b == 0x22 { // \n \r \v \f ; = : "
                                noMediaExtensionBefore = max(noMediaExtensionBefore, scan)
                                break scanLoop
                            }
                            if b == 0x2C { // ',' — terminate on .ext only before crossing horizontal whitespace, or before an adjacent path
                                if (!crossedHorizontalWhitespace && endsWithFileExtension(in: bytes, range: i..<scan))
                                    || (scan + 1 < count
                                        && (bytes[scan + 1] == 0x2F || isWindowsDriveStart(in: bytes, at: scan + 1))) {
                                    noMediaExtensionBefore = max(noMediaExtensionBefore, scan)
                                    break scanLoop
                                }
                            } else if b == 0x28 { // '('
                                scanParens += 1
                            } else if b == 0x29 { // ')'
                                if scanParens == 0 {
                                    noMediaExtensionBefore = max(noMediaExtensionBefore, scan)
                                    break scanLoop
                                }
                                scanParens -= 1
                            } else if b == 0x20 || b == 0x09 {
                                if scan + 1 < count,
                                   (bytes[scan + 1] == 0x2F || isWindowsDriveStart(in: bytes, at: scan + 1)) {
                                    noMediaExtensionBefore = max(noMediaExtensionBefore, scan)
                                    break scanLoop
                                }
                                crossedHorizontalWhitespace = true
                            } else if b == 0x2E, // '.'
                                      let extEnd = matchMediaExtension(in: bytes, dotIndex: scan) {
                                matchEnd = extEnd
                                break scanLoop
                            }
                            scan += 1
                        } else {
                            switch whitespaceKind(in: bytes, at: scan) {
                            case .lineBreak:
                                noMediaExtensionBefore = max(noMediaExtensionBefore, scan)
                                break scanLoop
                            case .horizontal(let wsLen):
                                let next = scan + wsLen
                                if next < count,
                                   (bytes[next] == 0x2F || isWindowsDriveStart(in: bytes, at: next)) {
                                    noMediaExtensionBefore = max(noMediaExtensionBefore, scan)
                                    break scanLoop
                                }
                                crossedHorizontalWhitespace = true
                                scan = next
                            case .none:
                                scan += utf8ScalarLength(in: bytes, at: scan)
                            }
                        }
                    }
                    if scan == count {
                        noMediaExtensionBefore = count
                    }
                }

                if output == nil {
                    output = []
                    output?.reserveCapacity(count)
                }
                output?.append(contentsOf: bytes[copyFrom..<i])
                output?.append(contentsOf: pathPlaceholderBytes)
                copyFrom = matchEnd
                i = matchEnd
            } else {
                i += 1
            }
        }

        guard var out = output else { return input }
        out.append(contentsOf: bytes[copyFrom..<count])
        return String(decoding: out, as: UTF8.self)
    }

    /// Strictly linear-time bare media filename redactor (replaces `(?i)\b[^\s/]+\.(ext)\b`
    /// without quadratic backtracking on inputs like `.mkv` repeated thousands of times).
    private static func redactMediaFilenames(_ input: String) -> String {
        guard input.utf8.contains(0x2E) else { return input }
        let bytes = Array(input.utf8)
        let count = bytes.count
        var output: [UInt8]?
        var copyFrom = 0
        var i = 0

        while i < count {
            while i < count {
                let sepLen = filenameSeparatorLength(in: bytes, at: i)
                if sepLen == 0 { break }
                i += sepLen
            }
            guard i < count else { break }
            let runStart = i
            while i < count {
                let b = bytes[i]
                if b < 0x80 {
                    if isASCIIFilenameSeparatorByte(b) { break }
                    i += 1
                } else if filenameSeparatorLength(in: bytes, at: i) > 0 {
                    break
                } else {
                    i += utf8ScalarLength(in: bytes, at: i)
                }
            }
            let runEnd = i

            var tokenStart = runStart
            while tokenStart < runEnd {
                let b = bytes[tokenStart]
                if b < 0x80 {
                    if !isASCIIFilenameLeadingDelimiter(b) { break }
                    tokenStart += 1
                } else if let (scalar, len) = decodeUTF8Scalar(in: bytes, at: tokenStart) {
                    if !isUnicodeFilenameLeadingDelimiter(scalar) {
                        break
                    }
                    tokenStart += len
                } else {
                    tokenStart += 1
                }
            }
            guard tokenStart + 2 < runEnd else { continue }

            var matchedEnd: Int?
            var pos = runEnd - 1
            while pos > tokenStart {
                if bytes[pos] == 0x2E,
                   let extEnd = matchMediaExtension(in: bytes, dotIndex: pos),
                   extEnd <= runEnd {
                    matchedEnd = extEnd
                    break
                }
                pos -= 1
            }
            guard let extEnd = matchedEnd else { continue }

            if output == nil {
                output = []
                output?.reserveCapacity(count)
            }
            output?.append(contentsOf: bytes[copyFrom..<tokenStart])
            output?.append(contentsOf: filePlaceholderBytes)
            copyFrom = extEnd
        }

        guard var out = output else { return input }
        out.append(contentsOf: bytes[copyFrom..<count])
        return String(decoding: out, as: UTF8.self)
    }

    private static let pathPlaceholderBytes = Array("[path]".utf8)
    private static let filePlaceholderBytes = Array("[file]".utf8)

    private static func toLowerASCII(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
    }

    private static func isASCIIWordByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39)
            || (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x61 && byte <= 0x7A)
            || byte == 0x5F
    }

    private static func isASCIIFilenameSeparatorByte(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
            || byte == 0x0B || byte == 0x0C
            || byte == 0x2F || byte == 0x5C // / \
            || byte == 0x22 || byte == 0x27 // " '
            || byte == 0x2C || byte == 0x3B || byte == 0x3A || byte == 0x3D // , ; : =
            || byte == 0x7B || byte == 0x7D // { }
    }

    private static func isASCIIFilenameLeadingDelimiter(_ byte: UInt8) -> Bool {
        byte == 0x28 || byte == 0x29 || byte == 0x5B || byte == 0x5D // ( ) [ ]
            || byte == 0x3C || byte == 0x3E || byte == 0x2E // < > .
    }

    private static func isUnicodeFilenameLeadingDelimiter(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isQuotationMark { return true }
        switch scalar.properties.generalCategory {
        case .openPunctuation, .closePunctuation, .initialPunctuation, .finalPunctuation:
            return true
        default:
            return false
        }
    }

    private static func filenameSeparatorLength(in bytes: [UInt8], at index: Int) -> Int {
        let b = bytes[index]
        if b < 0x80 {
            return isASCIIFilenameSeparatorByte(b) ? 1 : 0
        }
        switch whitespaceKind(in: bytes, at: index) {
        case .horizontal(let len), .lineBreak(let len):
            return len
        case .none:
            return 0
        }
    }

    private static func isPathBaseStopByte(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
            || byte == 0x0B || byte == 0x0C
            || byte == 0x2C || byte == 0x3B || byte == 0x29 || byte == 0x22
    }

    private static func isWindowsDriveStart(in bytes: [UInt8], at index: Int) -> Bool {
        guard index + 2 < bytes.count,
              isASCIILetter(bytes[index]),
              bytes[index + 1] == 0x3A, // ':'
              index == 0 || !isASCIIWordByte(bytes[index - 1]) else {
            return false
        }
        let sep = bytes[index + 2]
        if sep == 0x5C { return true } // '\'
        if sep == 0x2F { // '/' (not "://")
            return index + 3 >= bytes.count || bytes[index + 3] != 0x2F
        }
        return false
    }

    private static func matchPathStart(in bytes: [UInt8], at index: Int) -> Int? {
        if bytes[index] == 0x2F {
            let remaining = bytes.count - index
            for prefix in pathPrefixes {
                guard remaining >= prefix.count else { continue }
                var matched = true
                for offset in 1..<prefix.count {
                    if toLowerASCII(bytes[index + offset]) != prefix[offset] {
                        matched = false
                        break
                    }
                }
                if matched { return index + prefix.count }
            }
            return nil
        }
        if isWindowsDriveStart(in: bytes, at: index) {
            return index + 3
        }
        return nil
    }

    private static func matchMediaExtension(in bytes: [UInt8], dotIndex: Int) -> Int? {
        let extStart = dotIndex + 1
        let remaining = bytes.count - extStart
        for ext in mediaExtensions {
            guard remaining >= ext.count else { continue }
            var matched = true
            for offset in 0..<ext.count {
                if toLowerASCII(bytes[extStart + offset]) != ext[offset] {
                    matched = false
                    break
                }
            }
            if matched {
                let extEnd = extStart + ext.count
                if extEnd == bytes.count || !isASCIIWordByte(bytes[extEnd]) {
                    return extEnd
                }
            }
        }
        return nil
    }

    private static func endsWithMediaExtension(in bytes: [UInt8], range: Range<Int>) -> Bool {
        let lower = max(range.lowerBound, range.upperBound - 5)
        var pos = range.upperBound - 1
        while pos >= lower {
            let b = bytes[pos]
            if b == 0x2F || b == 0x5C { return false }
            if b == 0x2E {
                return matchMediaExtension(in: bytes, dotIndex: pos) == range.upperBound
            }
            pos -= 1
        }
        return false
    }

    /// True when the trailing filename segment in `range` already ends with a file extension
    /// (1–6 ASCII alphanumerics containing at least one letter, e.g. `.txt`, `.json`, `.log`,
    /// `.sqlite`), so a following `,` terminates the path rather than bridging into prose.
    private static func endsWithFileExtension(in bytes: [UInt8], range: Range<Int>) -> Bool {
        let upper = range.upperBound
        let lower = max(range.lowerBound, upper - 7)
        var pos = upper - 1
        var extLen = 0
        var hasLetter = false
        while pos >= lower {
            let b = bytes[pos]
            if b == 0x2E { // '.'
                guard extLen >= 1 && extLen <= 6 && hasLetter,
                      pos > range.lowerBound,
                      isASCIIWordByte(bytes[pos - 1]) || bytes[pos - 1] == 0x2D else {
                    return false
                }
                return true
            }
            if isASCIILetter(b) {
                hasLetter = true
                extLen += 1
            } else if b >= 0x30 && b <= 0x39 {
                extLen += 1
            } else {
                return false
            }
            pos -= 1
        }
        return false
    }

    private static func compileRule(_ pattern: String,
                                    options: NSRegularExpression.Options = [],
                                    template: String) -> (regex: NSRegularExpression, template: String) {
        // Every pattern here is a compile-time static literal covered by unit tests.
        let regex = try! NSRegularExpression(pattern: pattern, options: options)
        return (regex, template)
    }

    /// Precompiled redaction rules in strict evaluation order. `NSRegularExpression` is immutable
    /// and thread-safe once compiled, avoiding per-call `NSCache` key construction and lookups.
    /// Possessive quantifiers and negative-lookbehind anchors prevent quadratic backtracking.
    // Header/query-style secrets and client identifiers, for bare (non-URL) occurrences.
    // Accept `key=value` and the `key: value` header form, and tolerate the key being
    // wrapped/suffixed by quotes or brackets (e.g. "(X-Plex-Token)=", token"=). The
    // separator (incl. any wrapper) is preserved via $2.
    private static let secretKeyValueRule = compileRule(
        #"(?i)\b(X-Plex-Token|tokens?|access[_-]?token|api[_-]?key|apikey|password|passwd|pwd|secret|client[_-]?identifier|X-Plex-Client-Identifier)([ \t"'\)\]]*+[=:][ \t]*+)([^\s&;,)]++)"#,
        template: "$1$2[redacted]"
    )

    // Account/owner identifiers, both `=` and `:` forms (separator preserved via $2).
    private static let accountKeyValueRule = compileRule(
        #"(?i)\b(username|user|account|owner)([ \t]*+[=:][ \t]*+)([^\s&;,)]++)"#,
        template: "$1$2[redacted]"
    )

    // Emails whose domain is a raw IP (admin@192.0.2.10) must be redacted before the
    // IPv4 rule, otherwise the IP is peeled to [ip] and the local-part survives.
    private static let ipEmailRule = compileRule(
        #"(?<![A-Z0-9._%+-])[A-Z0-9._%+-]++@(?:\d{1,3}\.){3}\d{1,3}\b"#,
        options: [.caseInsensitive],
        template: "[email]"
    )

    // IPv4, validating each octet is 0-255 so dotted version strings such as a Plex
    // build "1.40.2.8395" (4th group > 255) are not corrupted into [ip].
    private static let ipv4Rule = compileRule(
        #"(?<![\d.])(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?![\d.])"#,
        template: "[ip]"
    )

    private static let ipv6Rule = compileRule(
        #"\[[0-9A-Fa-f:]{3,}+\]"#,
        template: "[ip]"
    )

    // Emails (hostname domains) before the hostname rule, otherwise the domain is peeled
    // into [host] and the local-part survives (alice@example.com -> alice@[host]).
    private static let hostEmailRule = compileRule(
        #"(?<![A-Z0-9._%+-])[A-Z0-9._%+-]++@(?:[A-Z0-9-]++\.)+[A-Z]{2,}\b"#,
        options: [.caseInsensitive],
        template: "[email]"
    )

    // Bare hostnames (no scheme). Best-effort TLD allowlist — broad enough to cover
    // common server domains; the live preview + privacy ack are the backstop for the rest.
    private static let bareHostRule = compileRule(
        #"(?<![A-Za-z0-9.-])(?:[A-Za-z0-9-]++\.)+(?:local|lan|home|internal|plex\.direct|com|net|org|io|tv|me|dev|app|co|us|uk|ca|de|fr|es|it|nl|au|eu|se|ch|info|biz|xyz|cloud|site|online|live|pro|direct)\b"#,
        template: "[host]"
    )

    private static let uuidRule = compileRule(
        #"\b[A-Fa-f0-9]{8}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{12}\b"#,
        template: "[id]"
    )

    // Bare-token rule of last resort. Requires at least one DIGIT: real credentials
    // (hex ids, base64/JWT segments, Plex/JF/Emby tokens) virtually always carry digits,
    // while long snake_case diagnostic labels ("validator_mismatch_at_drain",
    // "plex_session_mismatch_or_unavailable", AVFoundation error summaries) never do — the
    // digitless form was blanking ~25 downloads labels into useless "[token]" lines. The
    // URL / key=value / Authorization rules above remain the primary secret scrubbers.
    private static let bareTokenRule = compileRule(
        #"(?<![A-Za-z0-9_=-])(?=[A-Za-z_=-]*+\d)[A-Za-z0-9_=-]{24,}+(?![A-Za-z0-9_=-])"#,
        template: "[token]"
    )
}
