import Foundation

/// Redaction helpers used at the diagnostics API boundary and again while rendering reports.
public enum DiagnosticRedactor {
    public static func redact(_ input: String) -> String {
        guard !input.isEmpty else { return input }
        var output = input
        for rule in rules {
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

    /// Precompiled redaction rules in strict evaluation order. `NSRegularExpression` is immutable
    /// and thread-safe once compiled, avoiding per-call `NSCache` key construction and lookups.
    private static let rules: [(regex: NSRegularExpression, template: String)] = {
        let definitions: [(pattern: String, options: NSRegularExpression.Options, template: String)] = [
            // Full URLs FIRST: collapse the whole URL (scheme://…) to [url:scheme] so any
            // embedded token/host/path goes with it. Running the secret rules first would
            // rewrite an inline ?X-Plex-Token=… to [redacted]; the URL terminator below then
            // stops on the ']' of [redacted] and leaves a malformed "[url:https]]".
            (#"\b([A-Za-z][A-Za-z0-9+.-]*)://[^\s)\]}>\"']+"#, [], "[url:$1]"),
            // Header/query-style secrets and client identifiers, for bare (non-URL) occurrences.
            // Accept `key=value` and the `key: value` header form, and tolerate the key being
            // wrapped/suffixed by quotes or brackets (e.g. "(X-Plex-Token)=", token"=). The
            // separator (incl. any wrapper) is preserved via $2.
            (#"(?i)\b(X-Plex-Token|tokens?|access[_-]?token|api[_-]?key|apikey|password|passwd|pwd|secret|client[_-]?identifier|X-Plex-Client-Identifier)([\s"'\)\]]*[=:]\s*)([^\s&;,)]+)"#, [], "$1$2[redacted]"),
            // Authorization header, with `=`, `:`, or whitespace ("Authorization: Bearer x",
            // "Authorization = Bearer x", "Authorization Bearer x", "authorization = x").
            (#"(?i)\b(Authorization\b[\s"'\)\]]*[=:]?\s*)(Bearer\s+)?[^\s,;)]+"#, [], "$1[redacted]"),
            // Standalone Bearer tokens when the header name is omitted or separated.
            (#"(?i)\b(Bearer\s+)[^\s,;)]+"#, [], "$1[redacted]"),
            // Account/owner identifiers, both `=` and `:` forms (separator preserved via $2).
            (#"(?i)\b(username|user|account|owner)(\s*[=:]\s*)([^\s&;,)]+)"#, [], "$1$2[redacted]"),
            // Common local/library paths ending in a media filename (including spaces in the filename)
            // before generic path/filename rules so multi-word titles after `/library/...` cannot survive.
            (#"(?i)(?:/Users/|/home/|/Volumes/|/mnt/|/media/|/storage/|/private/|/var/|/tmp/|/library/)(?:[^\s,;)]*/)?(?:[^\s/,;)=:]+\s+){0,8}[^\s/,;)=:]+\.(?:mkv|mp4|m4v|mov|avi|ts|m3u8|mp3|flac|srt|ass|jpg|jpeg|png|webp)\b"#, [], "[path]"),
            // Common local/library paths and anything that looks like a media filename.
            (#"(?i)(?:/Users/|/home/|/Volumes/|/mnt/|/media/|/storage/|/private/|/var/|/tmp/|/library/)[^\s,;)]*"#, [], "[path]"),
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
        ]
        return definitions.compactMap { definition in
            guard let regex = try? NSRegularExpression(pattern: definition.pattern,
                                                       options: definition.options) else {
                return nil
            }
            return (regex, definition.template)
        }
    }()
}
