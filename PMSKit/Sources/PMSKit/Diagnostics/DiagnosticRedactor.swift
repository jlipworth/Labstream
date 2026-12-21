import Foundation

/// Redaction helpers used at the diagnostics API boundary and again while rendering reports.
public enum DiagnosticRedactor {
    public static func redact(_ input: String) -> String {
        guard !input.isEmpty else { return input }
        var output = input
        for rule in prePathRules {
            let range = NSRange(location: 0, length: output.utf16.count)
            output = rule.regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: rule.template)
        }
        output = redactPaths(output)
        for rule in postPathRules {
            let range = NSRange(location: 0, length: output.utf16.count)
            output = rule.regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: rule.template)
        }
        return output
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

    /// Strictly linear-time single-line path redactor for known local/library prefixes.
    ///
    /// Handles multi-word and parenthesized media filenames (e.g. `/library/parts/42/My Private Film (2023).mkv`)
    /// without crossing newlines or backtracking quadratically on repeated `/library` inputs.
    private static let pathPrefixes: [[UInt8]] = [
        "/users/", "/home/", "/volumes/", "/mnt/", "/media/",
        "/storage/", "/private/", "/var/", "/tmp/", "/library/",
    ].map { Array($0.utf8) }

    private static let mediaExtensions: [[UInt8]] = [
        "mkv", "mp4", "m4v", "mov", "avi", "ts", "m3u8",
        "mp3", "flac", "srt", "ass", "jpg", "jpeg", "png", "webp",
    ].map { Array($0.utf8) }

    private static func redactPaths(_ input: String) -> String {
        guard input.utf8.contains(0x2F) else { return input }
        let bytes = Array(input.utf8)
        let count = bytes.count
        var output: [UInt8]?
        var copyFrom = 0
        var i = 0
        // High-water mark of scans that proved no media extension exists before a line/delimiter
        // boundary, keeping worst-case runtime O(N) even with many prefixes on one line.
        var noMediaExtensionBefore = 0

        while i < count {
            if bytes[i] == 0x2F, let afterPrefix = matchPathPrefix(in: bytes, at: i) {
                var baseEnd = afterPrefix
                var openParens = 0
                while baseEnd < count {
                    let b = bytes[baseEnd]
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
                }

                var matchEnd = baseEnd
                if !endsWithMediaExtension(in: bytes, range: i..<baseEnd),
                   baseEnd >= noMediaExtensionBefore {
                    var scan = baseEnd
                    var scanParens = openParens
                    while scan < count {
                        let b = bytes[scan]
                        if b == 0x0A || b == 0x0D || b == 0x2C || b == 0x3B
                            || b == 0x3D || b == 0x3A || b == 0x22 { // \n \r , ; = : "
                            noMediaExtensionBefore = max(noMediaExtensionBefore, scan)
                            break
                        }
                        if b == 0x28 { // '('
                            scanParens += 1
                        } else if b == 0x29 { // ')'
                            if scanParens == 0 {
                                noMediaExtensionBefore = max(noMediaExtensionBefore, scan)
                                break
                            }
                            scanParens -= 1
                        } else if (b == 0x20 || b == 0x09),
                                  scan + 1 < count,
                                  bytes[scan + 1] == 0x2F { // horizontal space before next /path
                            break
                        } else if b == 0x2E, // '.'
                                  let extEnd = matchMediaExtension(in: bytes, dotIndex: scan) {
                            matchEnd = extEnd
                            break
                        }
                        scan += 1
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

    private static let pathPlaceholderBytes = Array("[path]".utf8)

    private static func toLowerASCII(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
    }

    private static func isASCIIWordByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39)
            || (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x61 && byte <= 0x7A)
            || byte == 0x5F
    }

    private static func isPathBaseStopByte(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
            || byte == 0x0B || byte == 0x0C
            || byte == 0x2C || byte == 0x3B || byte == 0x29 || byte == 0x22
    }

    private static func matchPathPrefix(in bytes: [UInt8], at index: Int) -> Int? {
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
            if b == 0x2F { return false }
            if b == 0x2E {
                return matchMediaExtension(in: bytes, dotIndex: pos) == range.upperBound
            }
            pos -= 1
        }
        return false
    }

    private static func compileRules(
        _ definitions: [(pattern: String, options: NSRegularExpression.Options, template: String)]
    ) -> [(regex: NSRegularExpression, template: String)] {
        definitions.compactMap { definition in
            guard let regex = try? NSRegularExpression(pattern: definition.pattern,
                                                       options: definition.options) else {
                return nil
            }
            return (regex, definition.template)
        }
    }

    /// Precompiled redaction rules in strict evaluation order. `NSRegularExpression` is immutable
    /// and thread-safe once compiled, avoiding per-call `NSCache` key construction and lookups.
    /// Possessive quantifiers prevent quadratic backtracking on pathological inputs.
    private static let prePathRules: [(regex: NSRegularExpression, template: String)] = compileRules([
        // Full URLs FIRST: collapse the whole URL (scheme://…) to [url:scheme] so any
        // embedded token/host/path goes with it. Running the secret rules first would
        // rewrite an inline ?X-Plex-Token=… to [redacted]; the URL terminator below then
        // stops on the ']' of [redacted] and leaves a malformed "[url:https]]".
        (#"\b([A-Za-z][A-Za-z0-9+.-]*+)://[^\s)\]}>\"']++"#, [], "[url:$1]"),
        // Header/query-style secrets and client identifiers, for bare (non-URL) occurrences.
        // Accept `key=value` and the `key: value` header form, and tolerate the key being
        // wrapped/suffixed by quotes or brackets (e.g. "(X-Plex-Token)=", token"=). The
        // separator (incl. any wrapper) is preserved via $2.
        (#"(?i)\b(X-Plex-Token|tokens?|access[_-]?token|api[_-]?key|apikey|password|passwd|pwd|secret|client[_-]?identifier|X-Plex-Client-Identifier)([ \t"'\)\]]*+[=:][ \t]*+)([^\s&;,)]++)"#, [], "$1$2[redacted]"),
        // Authorization header (quoted double/single values first, then unquoted/unterminated)
        // with `=`, `:`, or horizontal whitespace. Possessive quantifiers guarantee linear time.
        (#"(?i)\b(Authorization\b["'\)\]]*+(?:[ \t]*+[=:][ \t]*+|[ \t]++))\"[^\"\r\n]++\""#, [], #"$1"[redacted]""#),
        (#"(?i)\b(Authorization\b["'\)\]]*+(?:[ \t]*+[=:][ \t]*+|[ \t]++))'[^'\r\n]++'"#, [], "$1'[redacted]'"),
        (#"(?i)\b(Authorization\b["'\)\]]*+(?:[ \t]*+[=:][ \t]*+|[ \t]++))([\"']?+)(?:Bearer[ \t]++)?+[^\s,;)\"']++"#, [], "$1$2[redacted]"),
        // Standalone Bearer tokens (including quoted `"Bearer x"` / `'Bearer x'`).
        (#"(?i)\b(Bearer[ \t]++)[^\s,;)\"']++"#, [], "$1[redacted]"),
        // Account/owner identifiers, both `=` and `:` forms (separator preserved via $2).
        (#"(?i)\b(username|user|account|owner)([ \t]*+[=:][ \t]*+)([^\s&;,)]++)"#, [], "$1$2[redacted]"),
    ])

    private static let postPathRules: [(regex: NSRegularExpression, template: String)] = compileRules([
        // Bare media filenames (not already collapsed as part of a `/...` path above).
        (#"(?i)\b[^\s/]+\.(mkv|mp4|m4v|mov|avi|ts|m3u8|mp3|flac|srt|ass|jpg|jpeg|png|webp)\b"#, [], "[file]"),
        // Emails whose domain is a raw IP (admin@192.0.2.10) must be redacted before the
        // IPv4 rule, otherwise the IP is peeled to [ip] and the local-part survives.
        (#"\b[A-Z0-9._%+-]+@(?:\d{1,3}\.){3}\d{1,3}\b"#, [.caseInsensitive], "[email]"),
        // IPv4, validating each octet is 0-255 so dotted version strings such as a Plex
        // build "1.40.2.8395" (4th group > 255) are not corrupted into [ip].
        (#"(?<![\d.])(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?![\d.])"#, [], "[ip]"),
        (#"\[[0-9A-Fa-f:]{3,}\]"#, [], "[ip]"),
        // Emails (hostname domains) before the hostname rule, otherwise the domain is peeled
        // into [host] and the local-part survives (alice@example.com -> alice@[host]).
        (#"\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b"#, [.caseInsensitive], "[email]"),
        // Bare hostnames (no scheme). Best-effort TLD allowlist — broad enough to cover
        // common server domains; the live preview + privacy ack are the backstop for the rest.
        (#"\b(?:[A-Za-z0-9-]+\.)+(?:local|lan|home|internal|plex\.direct|com|net|org|io|tv|me|dev|app|co|us|uk|ca|de|fr|es|it|nl|au|eu|se|ch|info|biz|xyz|cloud|site|online|live|pro|direct)\b"#, [], "[host]"),
        (#"\b[A-Fa-f0-9]{8}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{12}\b"#, [], "[id]"),
        // Bare-token rule of last resort. Requires at least one DIGIT: real credentials
        // (hex ids, base64/JWT segments, Plex/JF/Emby tokens) virtually always carry digits,
        // while long snake_case diagnostic labels ("validator_mismatch_at_drain",
        // "plex_session_mismatch_or_unavailable", AVFoundation error summaries) never do — the
        // digitless form was blanking ~25 downloads labels into useless "[token]" lines. The
        // URL / key=value / Authorization rules above remain the primary secret scrubbers.
        (#"\b(?=[A-Za-z0-9_=-]*\d)[A-Za-z0-9_=-]{24,}\b"#, [], "[token]"),
    ])
}
