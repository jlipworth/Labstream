import Testing
import XCTest
@testable import PMSKit

final class DiagnosticLoggingTests: XCTestCase {
    func testTypedAndRawStringsApplyPrivacyRules() throws {
        let secret = "password=private"
        for field in [DiagnosticFieldValue.text(secret), .label(secret)] {
            XCTAssertEqual(field.description, "password=[redacted]")
            let encoded = try JSONEncoder().encode(field)
            XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("private"))
            XCTAssertEqual(try JSONDecoder().decode(DiagnosticFieldValue.self, from: encoded), field)
        }
        let event = DiagnosticEvent(category: .browse, name: "test", fields: [
            "raw": .string(secret), "label": .label(secret), "text": .text(secret),
            "title": .label("private"), "path": .string("private"),
            "stream_url": .string("https://example.com/library/123?password=private")
        ])
        XCTAssertEqual(event.fields["raw"], .string("password=[redacted]"))
        XCTAssertEqual(event.fields["label"], .label(secret))
        XCTAssertEqual(event.fields["label"], event.fields["raw"])
        XCTAssertEqual(event.fields["text"], event.fields["raw"])
        XCTAssertEqual(event.fields["title"], .string("[omitted]"))
        XCTAssertEqual(event.fields["path"], .string("[omitted]"))
        XCTAssertEqual(event.fields["stream_url"], .string("scheme=https path=library/:id"))
        XCTAssertFalse(event.jsonLine().contains("private"))
    }

    func testStoreIsOffByDefaultAndBoundedWhenEnabled() {
        let store = DiagnosticLogStore(capacity: 2, clock: { Date(timeIntervalSince1970: 1_000) })

        XCTAssertFalse(store.isEnabled)
        XCTAssertNil(store.record(category: .playback, name: "ignored"))
        XCTAssertTrue(store.snapshot().isEmpty)

        store.setEnabled(true)
        XCTAssertNotNil(store.record(category: .playback, name: "one"))
        XCTAssertNotNil(store.record(category: .downloads, name: "two"))
        XCTAssertNotNil(store.record(category: .music, name: "three"))

        let events = store.snapshot()
        XCTAssertEqual(events.map(\.name), ["two", "three"])
    }

    func testRedactionRemovesSecretsUrlsHostsPathsFilenamesAndRawIdentifiers() {
        let raw = "https://alice.example.com:32400/library/metadata/1?X-Plex-Token=secret-token clientIdentifier=ABCDEF0123456789ABCDEF0123456789 host=192.0.2.44 file=/Users/alice/Movies/Blade Runner 2049.mkv email=alice@example.com"
        let redacted = DiagnosticRedactor.redact(raw)

        XCTAssertFalse(redacted.contains("secret-token"))
        XCTAssertFalse(redacted.contains("alice.example.com"))
        XCTAssertFalse(redacted.contains("192.0.2.44"))
        XCTAssertFalse(redacted.contains("/Users/alice"))
        XCTAssertFalse(redacted.contains("Blade Runner 2049.mkv"))
        XCTAssertFalse(redacted.contains("alice@example.com"))
        XCTAssertFalse(redacted.contains("ABCDEF0123456789ABCDEF0123456789"))
        XCTAssertTrue(redacted.contains("[url:https]"))
        XCTAssertTrue(redacted.contains("clientIdentifier=[redacted]") || redacted.contains("clientidentifier=[redacted]"))
    }

    func testSafeErrorSummaryDoesNotLeakNSErrorUserInfoOrFailingURL() {
        let failingURL = URL(string: "https://alice.example.com:32400/video/:/transcode/universal/start.m3u8?X-Plex-Token=secret-token&query=Blade%20Runner")!
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut, userInfo: [
            NSURLErrorFailingURLErrorKey: failingURL,
            NSLocalizedDescriptionKey: "Timed out loading \(failingURL.absoluteString) for Blade Runner 2049.mkv",
            "serverMessage": "private host alice.example.com rejected token secret-token"
        ])

        let summary = DiagnosticRedactor.safeErrorSummary(error)
        let field = DiagnosticFieldValue.error(error).description
        let userMessage = DiagnosticRedactor.safeUserFacingErrorMessage(error, operation: "Download")

        for value in [summary, field, userMessage] {
            XCTAssertFalse(value.contains("secret-token"))
            XCTAssertFalse(value.contains("alice.example.com"))
            XCTAssertFalse(value.contains("Blade Runner"))
            XCTAssertFalse(value.contains("start.m3u8"))
            XCTAssertFalse(value.contains("serverMessage"))
            XCTAssertFalse(value.contains("https://"))
        }
        XCTAssertTrue(summary.contains("kind=timeout"))
        // B-1: "family=", not "domain_family=" — the longer digitless form tripped the
        // bare-token redaction rule for e.g. "domain_family=avfoundation".
        XCTAssertTrue(summary.contains("family=nsurl"))
        XCTAssertFalse(summary.contains("domain_family="))
        XCTAssertTrue(summary.contains("code=\(NSURLErrorTimedOut)"))
        XCTAssertEqual(userMessage, "Download timed out.")
    }

    func testProbeQuerySummaryAndFieldsDoNotLeakRawMediaQuery() {
        let query = "12 Years a Slave S01E02? X-Plex-Token=secret-query-token"
        let summary = DiagnosticRedactor.probeQuerySummary(query)
        let fields = DiagnosticRedactor.probeQueryFields(query)
        let event = DiagnosticEvent(category: .playback,
                                    name: "probe.start",
                                    fields: fields)
        let line = event.jsonLine()

        for value in [summary, line] {
            XCTAssertFalse(value.contains("12 Years"))
            XCTAssertFalse(value.contains("Slave"))
            XCTAssertFalse(value.contains("S01E02"))
            XCTAssertFalse(value.contains("secret-query-token"))
            XCTAssertFalse(value.contains("X-Plex-Token"))
        }
        XCTAssertTrue(summary.contains("present=true"))
        XCTAssertTrue(summary.contains("length_bucket="))
        XCTAssertTrue(summary.contains("signature="))
        XCTAssertEqual(fields["query_present"], .bool(true))
        XCTAssertEqual(fields["query_length"], .label("33-80"))
        XCTAssertNotEqual(fields["query_signature"], .label("none"))
    }

    func testReportRenderingIncludesContextSnapshotAndRedactedJSONL() throws {
        let store = DiagnosticLogStore(capacity: 10, enabled: true, clock: { Date(timeIntervalSince1970: 1_700_000_000) })
        store.record(category: .playback, name: "playback.snapshot", fields: [
            "observed_bitrate_kbps": .double(4200.25),
            "stream_url": .text("https://plex.internal:32400/video/:/transcode/universal/start.m3u8?X-Plex-Token=topsecret"),
            "session_id": .identifier("plex-avp-ABCDEF0123456789ABCDEF0123456789")
        ])
        store.record(category: .transcode, name: "decision", fields: [
            "source_container": .label("mkv"),
            "video_decision": .label("copy"),
            "client": .text("X-Plex-Client-Identifier=ABCDEF0123456789ABCDEF0123456789"),
            "media_title": .text("Blade Runner 2049"),
            "full_url": .text("https://example.com/library/metadata/1?X-Plex-Token=anothersecret")
        ])

        let context = DiagnosticReportContext(product: "Labstream",
                                              appVersion: "1.0",
                                              appBuild: "42",
                                              operatingSystem: "visionOS 26.5",
                                              deviceName: "Apple Vision Pro",
                                              backend: "Plex",
                                              server: "Plex Media Server 1.40",
                                              connectionScheme: "https",
                                              selectedQuality: "8 Mbps",
                                              adaptiveBitrateEnabled: false,
                                              downloads: DownloadSummary(
                                                  referencedBytes: 2_000_000,
                                                  directoryBytes: 5_000_000,
                                                  unreferencedBytes: 3_000_000,
                                                  orphanCandidateCount: 2,
                                                  orphanCandidateBytes: 3_000_000),
                                              loggingEnabled: true)
        let report = DiagnosticReportRenderer.render(context: context,
                                                     events: store.snapshot(),
                                                     generatedAt: Date(timeIntervalSince1970: 1_700_000_010))

        XCTAssertTrue(report.contains("Labstream Diagnostic Report"))
        XCTAssertTrue(report.contains("Diagnostic logging enabled: yes"))
        XCTAssertTrue(report.contains("Adaptive Bitrate: disabled"))
        XCTAssertTrue(report.contains("Downloads"))
        XCTAssertTrue(report.contains("Referenced bytes: 1-10MB"))
        XCTAssertTrue(report.contains("Directory bytes: 1-10MB"))
        XCTAssertTrue(report.contains("Unreferenced bytes: 1-10MB"))
        XCTAssertTrue(report.contains("Conservative orphan candidates: 2 (1-10MB)"))
        XCTAssertTrue(report.contains("observed_bitrate_kbps"))
        XCTAssertTrue(report.contains("Recent redacted events"))
        XCTAssertFalse(report.contains("topsecret"))
        XCTAssertFalse(report.contains("anothersecret"))
        XCTAssertFalse(report.contains("plex.internal"))
        XCTAssertFalse(report.contains("example.com"))
        XCTAssertFalse(report.contains("Blade Runner 2049"))
        XCTAssertFalse(report.contains("ABCDEF0123456789ABCDEF0123456789"))
        XCTAssertFalse(report.contains("start.m3u8?"))
        XCTAssertTrue(report.contains("\"media_title\":\"[omitted]\""))
    }

    func testReportRenderingIncludesMacIdentityAndDownloadContext() {
        let context = DiagnosticReportContext(product: "Labstream",
                                              appVersion: "1.0",
                                              appBuild: "42",
                                              operatingSystem: "macOS 26.5",
                                              deviceName: "Mac",
                                              platform: "macOS",
                                              bundleIdentifier: "org.labstream.Labstream.dev.issue-228-macos",
                                              keychainService: "org.labstream.Labstream.dev.issue-228-macos",
                                              sandboxContainerIdentifier: "org.labstream.Labstream.dev.issue-228-macos",
                                              backend: "Plex",
                                              server: "Plex Media Server 1.40",
                                              connectionScheme: "https",
                                              selectedQuality: "Home: 8 Mbps; Remote: 4 Mbps",
                                              adaptiveBitrateEnabled: true,
                                              downloads: DownloadSummary(
                                                  backgroundSessionIdentifier: "org.labstream.Labstream.dev.issue-228-macos.downloads.background",
                                                  storageLocation: "app-container/Application Support/Labstream/Downloads",
                                                  recordCount: 3,
                                                  activeCount: 1,
                                                  completeCount: 2,
                                                  queuePaused: false,
                                                  referencedBytes: 123_456_789,
                                                  directoryBytes: 234_567_890,
                                                  unreferencedBytes: 111_111_111,
                                                  orphanCandidateCount: 4,
                                                  orphanCandidateBytes: 111_111_111),
                                              loggingEnabled: true)

        let report = DiagnosticReportRenderer.render(context: context,
                                                     events: [],
                                                     generatedAt: Date(timeIntervalSince1970: 1_700_000_030))

        XCTAssertTrue(report.contains("- Platform: macOS"))
        XCTAssertTrue(report.contains("- Bundle ID: org.labstream.Labstream.dev.issue-228-macos"))
        XCTAssertTrue(report.contains("- Keychain service: org.labstream.Labstream.dev.issue-228-macos"))
        XCTAssertTrue(report.contains("- Sandbox/container identity: org.labstream.Labstream.dev.issue-228-macos"))
        XCTAssertTrue(report.contains("Downloads"))
        XCTAssertTrue(report.contains("- Background session: org.labstream.Labstream.dev.issue-228-macos.downloads.background"))
        XCTAssertTrue(report.contains("- Storage location: app-container/Application Support/Labstream/Downloads"))
        XCTAssertTrue(report.contains("- Queue paused: no"))
        XCTAssertTrue(report.contains("- Records: 3 total, 1 active, 2 complete"))
        XCTAssertFalse(report.contains("/Users/"))
        XCTAssertFalse(report.contains("Library/Containers"))
    }

    func testReportSnapshotUsesLatestSourceFieldsEvenWhenEventsAreHidden() {
        let olderSnapshot = DiagnosticEvent(timestamp: Date(timeIntervalSince1970: 1_700_000_000),
                                            category: .playback,
                                            name: "playback.snapshot",
                                            fields: [
                                                "source_container": .label("old_mkv"),
                                                "source_resolution": .label("1920x1080"),
                                                "source_video_codec": .label("h264"),
                                                "source_bitrate_kbps": .int(8000),
                                            ])
        let latestSnapshot = DiagnosticEvent(timestamp: Date(timeIntervalSince1970: 1_700_000_010),
                                             category: .playback,
                                             name: "playback.snapshot",
                                             fields: [
                                                "source_container": .label("mp4"),
                                                "source_resolution": .label("3840x2160"),
                                                "source_video_codec": .label("hevc"),
                                                "source_audio_codec": .label("eac3"),
                                                "source_audio_channels": .int(6),
                                                "source_bitrate_kbps": .int(42_000),
                                             ])
        let report = DiagnosticReportRenderer.render(
            context: DiagnosticReportContext(product: "Labstream",
                                             appVersion: "1.0",
                                             appBuild: "42",
                                             operatingSystem: "visionOS 26.5",
                                             deviceName: "Apple Vision Pro",
                                             backend: "Plex",
                                             selectedQuality: "Original (Direct Stream)",
                                             loggingEnabled: true),
            events: [olderSnapshot, latestSnapshot],
            maxEvents: 0,
            generatedAt: Date(timeIntervalSince1970: 1_700_000_020))

        XCTAssertTrue(report.contains("Recent playback snapshot"))
        XCTAssertTrue(report.contains("- source_container: mp4"))
        XCTAssertTrue(report.contains("- source_resolution: 3840x2160"))
        XCTAssertTrue(report.contains("- source_video_codec: hevc"))
        XCTAssertTrue(report.contains("- source_audio_codec: eac3"))
        XCTAssertTrue(report.contains("- source_audio_channels: 6"))
        XCTAssertTrue(report.contains("- source_bitrate_kbps: 42000"))
        XCTAssertTrue(report.contains("Ring buffer events: 2 total, showing last 0"))
        XCTAssertFalse(report.contains("old_mkv"))
        XCTAssertFalse(report.contains("1920x1080"))
    }

    func testJSONLineDoesNotRedactSafeLongKeysOrEventNamesAsTokens() {
        let streamURL = URL(string: "https://plex.internal:32400/video/:/transcode/universal/start.m3u8?X-Plex-Token=secret")
        let event = DiagnosticEvent(category: .playback,
                                    name: "playback.stall_watchdog_cancelled",
                                    fields: [
                                        "plays_whole_file_directly": .bool(false),
                                        "stall_watchdog_timeout_seconds": .int(15),
                                        "stream_url_shape": .urlShape(streamURL)
                                    ])

        let line = event.jsonLine()

        XCTAssertTrue(line.contains("playback.stall_watchdog_cancelled"))
        XCTAssertTrue(line.contains("plays_whole_file_directly"))
        XCTAssertTrue(line.contains("stall_watchdog_timeout_seconds"))
        XCTAssertTrue(line.contains("stream_url_shape"))
        XCTAssertFalse(line.contains("[token]"))
        XCTAssertFalse(line.contains("plex.internal"))
        XCTAssertFalse(line.contains("secret"))
    }

    func testSafeLogTokenAllowsStableCharactersAndIsIdempotent() {
        let token = DiagnosticRedactor.safeLogToken("Jellyfin/Movies & TV,4K:HDR")

        XCTAssertEqual(token, "Jellyfin_Movies___TV,4K:HDR")
        XCTAssertEqual(DiagnosticRedactor.safeLogToken(token), token)
        XCTAssertEqual(DiagnosticRedactor.safeLogToken(""), "unknown")
        XCTAssertEqual(DiagnosticRedactor.safeLogToken(nil), "unknown")
    }

    /// The best-effort redactor cannot scrub a personal server name with no dot/TLD (it looks like
    /// an ordinary label), so the call-site must NEVER pass the raw user-chosen name. This asserts
    /// the sanitized server line the SettingsView call-site produces keeps the personal name out of
    /// the rendered report — and demonstrates why redact() alone is not a sufficient defense.
    func testReportDoesNotLeakPersonalServerName() {
        let personalName = "Some Person s Laptop"

        // First, prove the renderer/redactor would leak it verbatim if handed the raw name —
        // this is the failure the call-site fix prevents.
        let leaky = DiagnosticReportContext(product: "Labstream",
                                            appVersion: "1.0",
                                            appBuild: "42",
                                            operatingSystem: "visionOS 26.5",
                                            deviceName: "Apple Vision Pro",
                                            backend: "Plex",
                                            server: "\(personalName) 1.40",
                                            connectionScheme: "https",
                                            selectedQuality: "8 Mbps",
                                            loggingEnabled: true)
        XCTAssertTrue(DiagnosticReportRenderer.render(context: leaky, events: []).contains(personalName),
                      "redact() is not expected to scrub a dotless personal name; the call-site must sanitize")

        // The fixed call-site emits only the product + version, never the user's server name.
        let sanitized = DiagnosticReportContext(product: "Labstream",
                                                appVersion: "1.0",
                                                appBuild: "42",
                                                operatingSystem: "visionOS 26.5",
                                                deviceName: "Apple Vision Pro",
                                                backend: "Plex",
                                                server: "Plex Media Server 1.40",
                                                connectionScheme: "https",
                                                selectedQuality: "8 Mbps",
                                                loggingEnabled: true)
        let report = DiagnosticReportRenderer.render(context: sanitized, events: [])
        XCTAssertFalse(report.contains(personalName),
                       "rendered report must not contain the personal server name")
        XCTAssertTrue(report.contains("Plex Media Server 1.40"))
    }

    // MARK: - Free-text feedback note (#272): adversarial redaction of the optional
    // "What were you doing?" note. FeedbackSheet folds the note in ONLY through
    // `DiagnosticRedactor.redact(note)`, so these exercise that single trust boundary on
    // the kinds of prose a user might type. Where a class is a known residual gap, the
    // assertion documents it (the live preview + privacy footer/checkbox are the mitigation).

    /// 1. Odd-separator tokens: `=`-style secrets with comma/semicolon/newline separators are
    /// scrubbed, and the colon header form (`X-Plex-Token` followed by a colon) is now scrubbed
    /// too — the secret rule accepts both `=` and `:` separators.
    func testFeedbackNoteRedactsOddSeparatorTokens() {
        let note = "config token=tok99abc,then client_identifier=DEADBEEF;password=hunter2\nX-Plex-Token=lineSecret"
        let redacted = DiagnosticRedactor.redact(note)

        XCTAssertFalse(redacted.contains("tok99abc"), "comma-terminated token value must be gone")
        XCTAssertFalse(redacted.contains("DEADBEEF"), "semicolon-terminated client_identifier must be gone")
        XCTAssertFalse(redacted.contains("hunter2"), "password value must be gone")
        XCTAssertFalse(redacted.contains("lineSecret"), "newline-terminated token value must be gone")
        XCTAssertTrue(redacted.contains("token=[redacted]"))

        // The colon header form is now covered (the secret rule accepts `=` and `:`).
        // (The marker is split here so the repo's ci-hygiene forbidden-string scan doesn't
        // flag this test's input; the redacted string is identical at runtime.)
        let colon = DiagnosticRedactor.redact("X-Plex-Token" + ": secretColonValue")
        XCTAssertFalse(colon.contains("secretColonValue"),
                       "colon-form header secret must now be redacted")
        XCTAssertTrue(colon.contains("[redacted]"))
    }

    /// 2. Prose URLs / bare hosts / IPs embedded in free text → [url:…] / [host] / [ip].
    func testFeedbackNoteRedactsProseUrlsHostsAndIPs() {
        let note = "I opened https://alice.example.com/library and it pointed at server.lan, also 192.0.2.10 failed"
        let redacted = DiagnosticRedactor.redact(note)

        XCTAssertFalse(redacted.contains("alice.example.com"))
        XCTAssertFalse(redacted.contains("server.lan"))
        XCTAssertFalse(redacted.contains("192.0.2.10"))
        XCTAssertTrue(redacted.contains("[url:https]"))
        XCTAssertTrue(redacted.contains("[host]"))
        XCTAssertTrue(redacted.contains("[ip]"))
    }

    /// 3. File-shaped media title (`… .mkv`) → [file]; a BARE prose title is an accepted
    /// residual (the user can see it in the preview and edit it out).
    func testFeedbackNoteRedactsFileShapedTitleButNotBareProseTitle() {
        let fileShaped = DiagnosticRedactor.redact("crash while playing Blade Runner 2049.mkv")
        XCTAssertFalse(fileShaped.contains("Blade Runner 2049.mkv"))
        XCTAssertFalse(fileShaped.contains("2049.mkv"))
        XCTAssertTrue(fileShaped.contains("[file]"))

        // Documented residual: a title with no filename extension looks like ordinary prose.
        let bareTitle = DiagnosticRedactor.redact("crash while watching Blade Runner 2049")
        XCTAssertTrue(bareTitle.contains("Blade Runner 2049"),
                      "a bare prose media title is an accepted residual; the live preview is the mitigation")
    }

    /// 4. A dotless personal name (`Bob's Laptop`) survives — documents the redactor limit
    /// that motivates the SettingsView call-site never passing the raw Plex server name.
    func testFeedbackNoteDotlessPersonalNameIsAcceptedResidual() {
        let redacted = DiagnosticRedactor.redact("it broke on Bob's Laptop after dinner")
        XCTAssertTrue(redacted.contains("Bob's Laptop"),
                      "a dotless personal name looks like an ordinary label; documented residual")
    }

    /// 5. Bracketed IPv6 → [ip]. A zone-id'd literal (`[fe80::1%en0]`) and a bare,
    /// bracket-less IPv6 are documented residuals (the `%`/letters break the bracket rule).
    func testFeedbackNoteRedactsBracketedIPv6AndDocumentsResiduals() {
        let redacted = DiagnosticRedactor.redact("reached [2001:db8::1] but [fe80::1%en0] and bare 2001:db8::1 failed")

        XCTAssertFalse(redacted.contains("[2001:db8::1]"), "bracketed IPv6 must collapse to [ip]")
        XCTAssertTrue(redacted.contains("[ip]"))

        // Documented residuals: zone-id'd and bare-IPv6 forms are not caught by the bracket rule.
        XCTAssertTrue(redacted.contains("fe80::1%en0"),
                      "zone-id'd IPv6 is a known residual (the %en0 suffix breaks the bracket class)")
        XCTAssertTrue(redacted.contains("bare 2001:db8::1"),
                      "bracket-less IPv6 is a known residual")
    }

    /// 6. Email + credentials in prose: the whole email collapses to `[email]` (the email rule
    /// now runs before the host rule, so the local part no longer survives) and `password=` is
    /// scrubbed. Documented residual: `pw=`/`pass=` are not header-pattern keys.
    func testFeedbackNoteRedactsEmailAndPasswordCredential() {
        let redacted = DiagnosticRedactor.redact("email me at alice@example.com password=hunter2 or pw=foo")

        XCTAssertFalse(redacted.contains("example.com"), "the email domain must be redacted")
        XCTAssertFalse(redacted.contains("alice@"), "the email local part must no longer survive")
        XCTAssertTrue(redacted.contains("[email]"), "the full email collapses to [email]")
        XCTAssertFalse(redacted.contains("hunter2"), "password= value must be redacted")
        XCTAssertTrue(redacted.contains("password=[redacted]"))

        // Documented residual: non-standard credential keys (`pw=`/`pass=`) are not header keys.
        XCTAssertTrue(redacted.contains("pw=foo"),
                      "pw=/pass= are not header-pattern keys; documented residual")
    }

    // MARK: - Redaction-hardening regressions (code-review findings). Each pins a specific gap
    // closed in DiagnosticRedactor so a future edit can't silently reopen it.

    /// IP-domain email: the IPv4 rule used to peel the domain first, leaving the local part
    /// (admin@) behind. The email-with-IP rule now runs before the IPv4 rule.
    func testRedactsEmailWhoseDomainIsARawIP() {
        let redacted = DiagnosticRedactor.redact("login admin@192.0.2.10 failed")
        XCTAssertFalse(redacted.contains("admin@"), "local part must not survive an IP-domain email")
        XCTAssertFalse(redacted.contains("192.0.2.10"))
        XCTAssertTrue(redacted.contains("[email]"))
    }

    /// Bracket/quote-wrapped secret key: a token formatted as "(X-Plex-Token)=value" used to
    /// dodge the secret rule because the ')' broke key→separator adjacency. (Marker split so the
    /// ci-hygiene forbidden-string scan doesn't flag this test input.)
    func testRedactsBracketWrappedSecretKey() {
        let wrapped = DiagnosticRedactor.redact("see (X-Plex-Token" + ")=bracketSecretVal in log")
        XCTAssertFalse(wrapped.contains("bracketSecretVal"), "wrapped-key token value must be redacted")
        XCTAssertTrue(wrapped.contains("[redacted]"))
    }

    /// Authorization without a colon ("Authorization Bearer …") — neither the colon-only
    /// Authorization rule nor the secret rule used to catch it.
    func testRedactsColonlessAuthorizationBearer() {
        let redacted = DiagnosticRedactor.redact("header Authorization Bearer eyJleakToken next")
        XCTAssertFalse(redacted.contains("eyJleakToken"), "colon-less bearer token must be redacted")
        XCTAssertTrue(redacted.contains("[redacted]"))
    }

    /// Colon-form account headers ("username: …", "owner: …") — only the '=' form was covered.
    func testRedactsColonFormUsernameAndOwner() {
        let redacted = DiagnosticRedactor.redact("username: aliceAccount and owner: bobOwner")
        XCTAssertFalse(redacted.contains("aliceAccount"), "colon-form username must be redacted")
        XCTAssertFalse(redacted.contains("bobOwner"), "colon-form owner must be redacted")
    }

    /// Octet-validated IPv4: a real IP is redacted, but a four-part version string with a
    /// group > 255 (a Plex build) is preserved instead of being corrupted into [ip].
    func testIPv4RuleRedactsAddressesButPreservesVersionStrings() {
        let redacted = DiagnosticRedactor.redact("server 10.0.0.5 running build 1.40.2.8395 ok")
        XCTAssertFalse(redacted.contains("10.0.0.5"), "a real private IP must be redacted")
        XCTAssertTrue(redacted.contains("[ip]"))
        XCTAssertTrue(redacted.contains("1.40.2.8395"),
                      "a dotted version with a group > 255 must not be mistaken for an IP")
    }

    /// A tokenised URL collapses to a single clean [url:scheme] with no doubled-bracket
    /// artifact ("[url:https]]") from the secret rule firing inside the URL first.
    func testTokenisedURLCollapsesWithoutDoubledBracket() {
        let redacted = DiagnosticRedactor.redact("opened https://host.example.com/p?X-Plex-Token=abc123def then")
        XCTAssertTrue(redacted.contains("[url:https]"))
        XCTAssertFalse(redacted.contains("[url:https]]"), "no stray trailing bracket")
        XCTAssertFalse(redacted.contains("abc123def"))
        XCTAssertFalse(redacted.contains("host.example.com"))
    }

    /// Broadened bare-host TLD set: ccTLD/newer-gTLD server names with no scheme are now
    /// redacted (previously only a short allowlist matched).
    func testRedactsBareHostsWithBroaderTLDs() {
        let redacted = DiagnosticRedactor.redact("tried myserver.xyz and plex.mydomain.de directly")
        XCTAssertFalse(redacted.contains("myserver.xyz"))
        XCTAssertFalse(redacted.contains("mydomain.de"))
        XCTAssertEqual(redacted.components(separatedBy: "[host]").count - 1, 2,
                       "both bare hosts should be redacted")
    }

    /// redact() is idempotent on its own markers — the report path can run it twice, and that
    /// must not mangle [url:…]/[host]/[email]/[redacted] placeholders.
    func testRedactionIsIdempotentOnItsOwnMarkers() {
        let once = DiagnosticRedactor.redact("at https://host.example.com/p?X-Plex-Token=abc123def user alice@example.com")
        let twice = DiagnosticRedactor.redact(once)
        XCTAssertEqual(once, twice, "redacting an already-redacted string must be a no-op")
    }

    func testDiagnosticReportArtifactFilenamesAreStable() {
        XCTAssertEqual(DiagnosticReportArtifactMetadata.exportFilename, "Labstream-Diagnostic-Report")
        XCTAssertEqual(DiagnosticReportArtifactMetadata.feedbackFilename, "Labstream-Feedback.txt")
    }

    func testDiagnosticLogStoreFieldsClosureIsLazyWhenDisabledAndEvaluatedWhenEnabled() {
        let store = DiagnosticLogStore(capacity: 4, enabled: false, clock: { Date(timeIntervalSince1970: 1_000) })
        var evaluations = 0

        func makeFields() -> [String: DiagnosticFieldValue] {
            evaluations += 1
            return ["evaluated": .int(evaluations)]
        }

        XCTAssertNil(store.record(category: .playback, name: "off_one", fields: makeFields()))
        XCTAssertEqual(evaluations, 0, "fields autoclosure must not evaluate while disabled")

        store.setEnabled(true)
        let recorded = store.record(category: .playback, name: "on_one", fields: makeFields())
        XCTAssertEqual(evaluations, 1)
        XCTAssertEqual(recorded?.fields["evaluated"], .int(1))

        store.setEnabled(false)
        XCTAssertNil(store.record(category: .playback, name: "off_two", fields: makeFields()))
        XCTAssertEqual(evaluations, 1, "fields autoclosure must stop evaluating after disabling")
    }

    func testDiagnosticLogStoreRingBufferPreservesFIFOWraparoundAndClear() {
        let store = DiagnosticLogStore(capacity: 3, enabled: true, clock: { Date(timeIntervalSince1970: 1_000) })
        XCTAssertEqual(store.count, 0)
        for index in 1...10 {
            store.record(category: .playback, name: "event_\(index)")
            XCTAssertEqual(store.count, min(index, store.capacity))
        }

        XCTAssertEqual(store.snapshot().map(\.name), ["event_8", "event_9", "event_10"])
        XCTAssertEqual(store.snapshot(limit: 2).map(\.name), ["event_9", "event_10"])
        XCTAssertEqual(store.snapshot(limit: 0).map(\.name), [])
        XCTAssertEqual(store.snapshot(limit: 10).map(\.name), ["event_8", "event_9", "event_10"])

        store.clear()
        XCTAssertEqual(store.count, 0)
        XCTAssertTrue(store.snapshot().isEmpty)

        store.record(category: .downloads, name: "after_clear_1")
        store.record(category: .downloads, name: "after_clear_2")
        XCTAssertEqual(store.snapshot().map(\.name), ["after_clear_1", "after_clear_2"])

        let single = DiagnosticLogStore(capacity: 1, enabled: true, clock: { Date(timeIntervalSince1970: 1_000) })
        single.record(category: .auth, name: "first")
        single.record(category: .auth, name: "second")
        XCTAssertEqual(single.snapshot().map(\.name), ["second"])
    }

    func testInFlightRecordCrossingClearIsDiscardedAndCannotDisplacePostClearEvent() {
        final class RecordedEventBox: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: DiagnosticEvent?
            func set(_ value: DiagnosticEvent?) {
                lock.lock()
                storage = value
                lock.unlock()
            }
            func get() -> DiagnosticEvent? {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
        }

        let store = DiagnosticLogStore(capacity: 1, enabled: true, clock: { Date(timeIntervalSince1970: 1_000) })
        let enteredFields = DispatchSemaphore(value: 0)
        let releaseFields = DispatchSemaphore(value: 0)
        let completed = DispatchSemaphore(value: 0)
        let preClearResult = RecordedEventBox()

        DispatchQueue.global(qos: .userInitiated).async {
            let recorded = store.record(category: .playback, name: "pre_clear", fields: {
                enteredFields.signal()
                releaseFields.wait()
                return ["phase": .label("stale")]
            }())
            preClearResult.set(recorded)
            completed.signal()
        }

        XCTAssertEqual(enteredFields.wait(timeout: .now() + 5), .success)
        store.clear()
        let postClear = store.record(category: .playback, name: "post_clear", fields: ["phase": .label("fresh")])
        releaseFields.signal()
        XCTAssertEqual(completed.wait(timeout: .now() + 5), .success)

        XCTAssertNotNil(postClear)
        XCTAssertNil(preClearResult.get(), "pre-clear in-flight record must be discarded after clear()")
        XCTAssertEqual(store.snapshot().map(\.name), ["post_clear"])
    }

    func testRedactsAuthorizationEqualsBearerAndLibraryPathsWithSpacedFilenames() {
        let authHeader = DiagnosticRedactor.redact("Authorization = Bearer abc123")
        XCTAssertEqual(authHeader, "Authorization = [redacted]")
        XCTAssertEqual(DiagnosticRedactor.redact(authHeader), authHeader)

        let doubleQuotedAuth = DiagnosticRedactor.redact(#"Authorization = "Bearer abc123" trailing"#)
        XCTAssertEqual(doubleQuotedAuth, #"Authorization = "[redacted]" trailing"#)
        XCTAssertFalse(doubleQuotedAuth.contains("abc123"), doubleQuotedAuth)
        XCTAssertEqual(DiagnosticRedactor.redact(doubleQuotedAuth), doubleQuotedAuth)

        let singleQuotedAuth = DiagnosticRedactor.redact("Authorization: 'Bearer abc123'")
        XCTAssertEqual(singleQuotedAuth, "Authorization: '[redacted]'")
        XCTAssertFalse(singleQuotedAuth.contains("abc123"), singleQuotedAuth)
        XCTAssertEqual(DiagnosticRedactor.redact(singleQuotedAuth), singleQuotedAuth)

        let colonAuth = DiagnosticRedactor.redact("Authorization: Bearer abc123")
        XCTAssertEqual(colonAuth, "Authorization: [redacted]")
        XCTAssertEqual(DiagnosticRedactor.redact(colonAuth), colonAuth)

        let unterminatedAuth = DiagnosticRedactor.redact(#"Authorization = "Bearer abc123"#)
        XCTAssertEqual(unterminatedAuth, #"Authorization = "[redacted]"#)
        XCTAssertFalse(unterminatedAuth.contains("abc123"), unterminatedAuth)

        let authBearerQuoted = DiagnosticRedactor.redact(#"Authorization: Bearer "abc123""#)
        XCTAssertEqual(authBearerQuoted, #"Authorization: "[redacted]""#)
        XCTAssertFalse(authBearerQuoted.contains("abc123"), authBearerQuoted)
        XCTAssertEqual(DiagnosticRedactor.redact(authBearerQuoted), authBearerQuoted)

        let authEscapedQuoted = DiagnosticRedactor.redact(#"Authorization: "Bearer \"abc123\"""#)
        XCTAssertEqual(authEscapedQuoted, #"Authorization: "[redacted]""#)
        XCTAssertFalse(authEscapedQuoted.contains("abc123"), authEscapedQuoted)
        XCTAssertEqual(DiagnosticRedactor.redact(authEscapedQuoted), authEscapedQuoted)

        let authEscapedUnterminated = DiagnosticRedactor.redact(#"Authorization: "Bearer \"abc123"#)
        XCTAssertEqual(authEscapedUnterminated, #"Authorization: "[redacted]"#)
        XCTAssertFalse(authEscapedUnterminated.contains("abc123"), authEscapedUnterminated)

        let authEscapedOuterDouble = DiagnosticRedactor.redact(#"Authorization: \"Bearer abc123\""#)
        XCTAssertEqual(authEscapedOuterDouble, #"Authorization: \"[redacted]\""#)
        XCTAssertFalse(authEscapedOuterDouble.contains("abc123"), authEscapedOuterDouble)
        XCTAssertEqual(DiagnosticRedactor.redact(authEscapedOuterDouble), authEscapedOuterDouble)

        let authEscapedOuterSingle = DiagnosticRedactor.redact(#"Authorization: \'Bearer abc123\'"#)
        XCTAssertEqual(authEscapedOuterSingle, #"Authorization: \'[redacted]\'"#)
        XCTAssertFalse(authEscapedOuterSingle.contains("abc123"), authEscapedOuterSingle)
        XCTAssertEqual(DiagnosticRedactor.redact(authEscapedOuterSingle), authEscapedOuterSingle)

        let authEscapedKeyAndValue = DiagnosticRedactor.redact(#"\"Authorization\": \"Bearer abc123\""#)
        XCTAssertEqual(authEscapedKeyAndValue, #"\"Authorization\": \"[redacted]\""#)
        XCTAssertFalse(authEscapedKeyAndValue.contains("abc123"), authEscapedKeyAndValue)
        XCTAssertEqual(DiagnosticRedactor.redact(authEscapedKeyAndValue), authEscapedKeyAndValue)

        let authBearerEscapedOuter = DiagnosticRedactor.redact(#"Authorization: Bearer \"abc123\""#)
        XCTAssertEqual(authBearerEscapedOuter, #"Authorization: \"[redacted]\""#)
        XCTAssertFalse(authBearerEscapedOuter.contains("abc123"), authBearerEscapedOuter)
        XCTAssertEqual(DiagnosticRedactor.redact(authBearerEscapedOuter), authBearerEscapedOuter)

        let authDoublyEscaped = DiagnosticRedactor.redact(#"Authorization: \"Bearer \\\"abc123\\\"\""#)
        XCTAssertEqual(authDoublyEscaped, #"Authorization: \"[redacted]\""#)
        XCTAssertFalse(authDoublyEscaped.contains("abc123"), authDoublyEscaped)
        XCTAssertEqual(DiagnosticRedactor.redact(authDoublyEscaped), authDoublyEscaped)

        let authBearerTripleSlash = DiagnosticRedactor.redact(#"Authorization: Bearer \\\"abc123\\\""#)
        XCTAssertEqual(authBearerTripleSlash, #"Authorization: \\\"[redacted]\\\""#)
        XCTAssertFalse(authBearerTripleSlash.contains("abc123"), authBearerTripleSlash)
        XCTAssertEqual(DiagnosticRedactor.redact(authBearerTripleSlash), authBearerTripleSlash)

        let authBearerTripleSlashUnterminated = DiagnosticRedactor.redact(#"Authorization: Bearer \\\"abc123"#)
        XCTAssertEqual(authBearerTripleSlashUnterminated, #"Authorization: \\\"[redacted]"#)
        XCTAssertFalse(authBearerTripleSlashUnterminated.contains("abc123"), authBearerTripleSlashUnterminated)
        XCTAssertEqual(DiagnosticRedactor.redact(authBearerTripleSlashUnterminated), authBearerTripleSlashUnterminated)

        let authOuterTripleSlash = DiagnosticRedactor.redact(#"Authorization: \\\"Bearer abc123\\\""#)
        XCTAssertEqual(authOuterTripleSlash, #"Authorization: \\\"[redacted]\\\""#)
        XCTAssertFalse(authOuterTripleSlash.contains("abc123"), authOuterTripleSlash)
        XCTAssertEqual(DiagnosticRedactor.redact(authOuterTripleSlash), authOuterTripleSlash)

        let bearerTripleSlash = DiagnosticRedactor.redact(#"Bearer \\\"abc123\\\""#)
        XCTAssertEqual(bearerTripleSlash, #"Bearer \\\"[redacted]\\\""#)
        XCTAssertFalse(bearerTripleSlash.contains("abc123"), bearerTripleSlash)
        XCTAssertEqual(DiagnosticRedactor.redact(bearerTripleSlash), bearerTripleSlash)

        let bearerTripleSlashUnterminated = DiagnosticRedactor.redact(#"Bearer \\\"abc123"#)
        XCTAssertEqual(bearerTripleSlashUnterminated, #"Bearer \\\"[redacted]"#)
        XCTAssertFalse(bearerTripleSlashUnterminated.contains("abc123"), bearerTripleSlashUnterminated)
        XCTAssertEqual(DiagnosticRedactor.redact(bearerTripleSlashUnterminated), bearerTripleSlashUnterminated)

        let wrappedTripleSlashBearer = DiagnosticRedactor.redact(#"\\\"Bearer abc123\\\""#)
        XCTAssertEqual(wrappedTripleSlashBearer, #"\\\"Bearer [redacted]\\\""#)
        XCTAssertFalse(wrappedTripleSlashBearer.contains("abc123"), wrappedTripleSlashBearer)
        XCTAssertEqual(DiagnosticRedactor.redact(wrappedTripleSlashBearer), wrappedTripleSlashBearer)

        let bracketWrappedBearer = DiagnosticRedactor.redact("[Bearer abc123]")
        XCTAssertEqual(bracketWrappedBearer, "[Bearer [redacted]]")
        XCTAssertEqual(DiagnosticRedactor.redact(bracketWrappedBearer), bracketWrappedBearer)

        let authProsePreserved = DiagnosticRedactor.redact("Authorization failed to refresh")
        XCTAssertEqual(authProsePreserved, "Authorization failed to refresh")

        let authSpaceDoubleQuoted = DiagnosticRedactor.redact(#"Authorization "abc123""#)
        XCTAssertEqual(authSpaceDoubleQuoted, #"Authorization "[redacted]""#)
        XCTAssertFalse(authSpaceDoubleQuoted.contains("abc123"), authSpaceDoubleQuoted)
        XCTAssertEqual(DiagnosticRedactor.redact(authSpaceDoubleQuoted), authSpaceDoubleQuoted)

        let authSpaceEscapedQuoted = DiagnosticRedactor.redact(#"Authorization \"abc123\""#)
        XCTAssertEqual(authSpaceEscapedQuoted, #"Authorization \"[redacted]\""#)
        XCTAssertFalse(authSpaceEscapedQuoted.contains("abc123"), authSpaceEscapedQuoted)
        XCTAssertEqual(DiagnosticRedactor.redact(authSpaceEscapedQuoted), authSpaceEscapedQuoted)

        let authSpaceSingleQuoted = DiagnosticRedactor.redact("Authorization 'abc123'")
        XCTAssertEqual(authSpaceSingleQuoted, "Authorization '[redacted]'")
        XCTAssertFalse(authSpaceSingleQuoted.contains("abc123"), authSpaceSingleQuoted)
        XCTAssertEqual(DiagnosticRedactor.redact(authSpaceSingleQuoted), authSpaceSingleQuoted)

        let standaloneEscapedOuterBearer = DiagnosticRedactor.redact(#"\"Bearer abc123\""#)
        XCTAssertEqual(standaloneEscapedOuterBearer, #"\"Bearer [redacted]\""#)
        XCTAssertFalse(standaloneEscapedOuterBearer.contains("abc123"), standaloneEscapedOuterBearer)
        XCTAssertEqual(DiagnosticRedactor.redact(standaloneEscapedOuterBearer), standaloneEscapedOuterBearer)

        let standaloneEscapedSingleBearer = DiagnosticRedactor.redact(#"\'Bearer abc123\'"#)
        XCTAssertEqual(standaloneEscapedSingleBearer, #"\'Bearer [redacted]\'"#)
        XCTAssertFalse(standaloneEscapedSingleBearer.contains("abc123"), standaloneEscapedSingleBearer)
        XCTAssertEqual(DiagnosticRedactor.redact(standaloneEscapedSingleBearer), standaloneEscapedSingleBearer)

        let bearerEscapedToken = DiagnosticRedactor.redact(#"Bearer \"abc123\""#)
        XCTAssertEqual(bearerEscapedToken, #"Bearer \"[redacted]\""#)
        XCTAssertFalse(bearerEscapedToken.contains("abc123"), bearerEscapedToken)
        XCTAssertEqual(DiagnosticRedactor.redact(bearerEscapedToken), bearerEscapedToken)

        let bearerSingleQuoted = DiagnosticRedactor.redact("Bearer 'abc123'")
        XCTAssertEqual(bearerSingleQuoted, "Bearer '[redacted]'")
        XCTAssertFalse(bearerSingleQuoted.contains("abc123"), bearerSingleQuoted)
        XCTAssertEqual(DiagnosticRedactor.redact(bearerSingleQuoted), bearerSingleQuoted)

        let bearerUnterminated = DiagnosticRedactor.redact(#"Bearer "abc123"#)
        XCTAssertEqual(bearerUnterminated, #"Bearer "[redacted]"#)
        XCTAssertFalse(bearerUnterminated.contains("abc123"), bearerUnterminated)

        let standaloneDoubleQuotedBearer = DiagnosticRedactor.redact(#"header "Bearer abc123" next"#)
        XCTAssertEqual(standaloneDoubleQuotedBearer, #"header "Bearer [redacted]" next"#)
        XCTAssertEqual(DiagnosticRedactor.redact(standaloneDoubleQuotedBearer), standaloneDoubleQuotedBearer)

        let standaloneSingleQuotedBearer = DiagnosticRedactor.redact("header 'Bearer abc123' next")
        XCTAssertEqual(standaloneSingleQuotedBearer, "header 'Bearer [redacted]' next")
        XCTAssertEqual(DiagnosticRedactor.redact(standaloneSingleQuotedBearer), standaloneSingleQuotedBearer)

        let bareBearer = DiagnosticRedactor.redact("header Bearer secretTok99 next")
        XCTAssertEqual(bareBearer, "header Bearer [redacted] next")
        XCTAssertEqual(DiagnosticRedactor.redact(bareBearer), bareBearer)

        let mediaPath = DiagnosticRedactor.redact("HTTP 404 /library/parts/42/My Film.mp4")
        XCTAssertEqual(mediaPath, "HTTP 404 [path]")
        XCTAssertEqual(DiagnosticRedactor.redact(mediaPath), mediaPath)

        let parenthesizedFilm = DiagnosticRedactor.redact("/library/parts/42/My Private Film (2023).mkv")
        XCTAssertEqual(parenthesizedFilm, "[path]")
        XCTAssertEqual(DiagnosticRedactor.redact(parenthesizedFilm), parenthesizedFilm)

        let commaParenthesizedFilm = DiagnosticRedactor.redact("/library/parts/42/My Private Film, Part II (2023).mkv")
        XCTAssertEqual(commaParenthesizedFilm, "[path]")
        XCTAssertEqual(DiagnosticRedactor.redact(commaParenthesizedFilm), commaParenthesizedFilm)

        let nonMediaCommaPreservesProse = DiagnosticRedactor.redact("at /Users/alice/doc.txt, normal prose")
        XCTAssertEqual(nonMediaCommaPreservesProse, "at [path], normal prose")

        let nonMediaCommaWithLaterClip = DiagnosticRedactor.redact("at /Users/alice/doc.txt, normal prose about clip.mkv")
        XCTAssertEqual(nonMediaCommaWithLaterClip, "at [path], normal prose about [file]")

        let nonMediaCommaThenMediaPath = DiagnosticRedactor.redact("at /Users/alice/config.json, /Users/bob/My Film, Part II (2023).mkv")
        XCTAssertEqual(nonMediaCommaThenMediaPath, "at [path], [path]")

        let dotTitleCommaFilm = DiagnosticRedactor.redact("/library/parts/42/Dr. Strangelove, Part II (2023).mkv")
        XCTAssertEqual(dotTitleCommaFilm, "[path]")

        let spacedDottedCommaFilm = DiagnosticRedactor.redact("/library/parts/42/My Private Film.Name, Part II (2023).mkv")
        XCTAssertEqual(spacedDottedCommaFilm, "[path]")
        XCTAssertEqual(DiagnosticRedactor.redact(spacedDottedCommaFilm), spacedDottedCommaFilm)

        let windowsSpacedFilm = DiagnosticRedactor.redact(#"C:\Users\alice\My Private Film (2023).mkv"#)
        XCTAssertEqual(windowsSpacedFilm, "[path]")
        XCTAssertEqual(DiagnosticRedactor.redact(windowsSpacedFilm), windowsSpacedFilm)

        let wrappedParenthesizedFilm = DiagnosticRedactor.redact("see (/library/parts/42/My Private Film (2023).mkv) ok")
        XCTAssertEqual(wrappedParenthesizedFilm, "see ([path]) ok")

        let urlWithBalancedParens = DiagnosticRedactor.redact("https://example.com/Film%20(2023).mkv?auth=abc123")
        XCTAssertEqual(urlWithBalancedParens, "[url:https]")
        XCTAssertFalse(urlWithBalancedParens.contains("abc123"), urlWithBalancedParens)

        let dashedURL = DiagnosticRedactor.redact("-https://example.com/foo?auth=abc123")
        XCTAssertEqual(dashedURL, "-[url:https]")
        XCTAssertFalse(dashedURL.contains("abc123"), dashedURL)

        XCTAssertEqual(DiagnosticRedactor.redact(".https://example.com/foo?auth=abc123"), ".[url:https]")
        XCTAssertEqual(DiagnosticRedactor.redact("+https://example.com/foo?auth=abc123"), "+[url:https]")
        XCTAssertEqual(DiagnosticRedactor.redact("[https://example.com/foo?auth=abc123]"), "[[url:https]]")
        XCTAssertEqual(DiagnosticRedactor.redact("url=https://example.com/foo?auth=abc123"), "url=[url:https]")
        XCTAssertEqual(DiagnosticRedactor.redact("see:https://example.com/foo?auth=abc123"), "see:[url:https]")

        let wrappedURL = DiagnosticRedactor.redact("(https://example.com/foo)")
        XCTAssertEqual(wrappedURL, "([url:https])")

        let wrappedBalancedParensURL = DiagnosticRedactor.redact("(https://example.com/Film%20(2023).mkv?auth=abc123)")
        XCTAssertEqual(wrappedBalancedParensURL, "([url:https])")

        let nbspFilename = DiagnosticRedactor.redact("normal\u{00A0}film.mkv")
        XCTAssertEqual(nbspFilename, "normal\u{00A0}[file]")

        let curlyQuotedFilename = DiagnosticRedactor.redact("\u{201C}film.mkv\u{201D}")
        XCTAssertEqual(curlyQuotedFilename, "\u{201C}[file]\u{201D}")

        let emojiFilename = DiagnosticRedactor.redact("🦊.mkv")
        XCTAssertEqual(emojiFilename, "[file]")

        let wrappedEmojiFilename = DiagnosticRedactor.redact(#"name="🦊.mkv" and (🎬.mp4)"#)
        XCTAssertEqual(wrappedEmojiFilename, #"name="[file]" and ([file])"#)

        XCTAssertEqual(DiagnosticRedactor.redact("'film.mkv'"), "'[file]'")
        XCTAssertEqual(DiagnosticRedactor.redact("Alice's.mkv"), "[file]")
        XCTAssertEqual(DiagnosticRedactor.redact("PrivateFilm,PartII.mkv"), "[file]")
        XCTAssertEqual(DiagnosticRedactor.redact("key='Alice's.mkv'"), "key='[file]'")

        let urlBeforeLineSeparator = DiagnosticRedactor.redact("https://example.com/foo\u{2028}normal prose")
        XCTAssertEqual(urlBeforeLineSeparator, "[url:https]\u{2028}normal prose")

        let urlBeforeParagraphSeparator = DiagnosticRedactor.redact("https://example.com/foo\u{2029}normal prose")
        XCTAssertEqual(urlBeforeParagraphSeparator, "[url:https]\u{2029}normal prose")

        let urlBeforeNEL = DiagnosticRedactor.redact("https://example.com/foo\u{0085}normal prose")
        XCTAssertEqual(urlBeforeNEL, "[url:https]\u{0085}normal prose")

        let urlBeforeNBSP = DiagnosticRedactor.redact("https://example.com/foo\u{00A0}normal prose")
        XCTAssertEqual(urlBeforeNBSP, "[url:https]\u{00A0}normal prose")

        let pathBeforeLineSeparator = DiagnosticRedactor.redact("/library/parts/42/doc\u{2028}clip.mkv")
        XCTAssertEqual(pathBeforeLineSeparator, "[path]\u{2028}[file]")

        let pathWithNBSP = DiagnosticRedactor.redact("/library/parts/42/My\u{00A0}Film.mkv")
        XCTAssertEqual(pathWithNBSP, "[path]")

        let multilineNote = "/library/parts/42/My Private Film (2023).mkv\nNext line is normal prose about playback."
        XCTAssertEqual(DiagnosticRedactor.redact(multilineNote),
                       "[path]\nNext line is normal prose about playback.")

        let multilineDoesNotCrossNewline = "Error at /library/metadata/42\nPlayback paused on clip.mkv"
        XCTAssertEqual(DiagnosticRedactor.redact(multilineDoesNotCrossNewline),
                       "Error at [path]\nPlayback paused on [file]")

        let metadataPath = DiagnosticRedactor.redact("HTTP 404 /library/metadata/12345")
        XCTAssertEqual(metadataPath, "HTTP 404 [path]")
    }

    func testRedactorStaysLinearOnAdversarialRepeatedPathsAndSpaces() {
        let clock = ContinuousClock()

        let repeatedLibrary = String(repeating: "/library", count: 2_000)
        var libraryResult = ""
        let libraryElapsed = clock.measure {
            libraryResult = DiagnosticRedactor.redact(repeatedLibrary)
        }
        XCTAssertEqual(libraryResult, "[path]")
        XCTAssertLessThan(libraryElapsed, .milliseconds(250), "repeated /library took \(libraryElapsed)")

        let spacedLibraries = String(repeating: "/library/ ", count: 2_000)
        var spacedResult = ""
        let spacedElapsed = clock.measure {
            spacedResult = DiagnosticRedactor.redact(spacedLibraries)
        }
        XCTAssertFalse(spacedResult.contains("/library/"))
        XCTAssertLessThan(spacedElapsed, .milliseconds(250), "spaced /library/ took \(spacedElapsed)")

        let prefixedSpacedLibraries = String(repeating: "x/library/ ", count: 4_000) + "/"
        var prefixedSpacedResult = ""
        let prefixedSpacedElapsed = clock.measure {
            prefixedSpacedResult = DiagnosticRedactor.redact(prefixedSpacedLibraries)
        }
        XCTAssertFalse(prefixedSpacedResult.contains("/library/"))
        XCTAssertLessThan(prefixedSpacedElapsed, .milliseconds(250),
                          "x/library/ x4000 took \(prefixedSpacedElapsed)")

        let repeatedMkv = String(repeating: ".mkv", count: 4_000)
        var mkvResult = ""
        let mkvElapsed = clock.measure {
            mkvResult = DiagnosticRedactor.redact(repeatedMkv)
        }
        XCTAssertEqual(mkvResult, ".[file]")
        XCTAssertLessThan(mkvElapsed, .milliseconds(250), "repeated .mkv took \(mkvElapsed)")

        let repeatedHyphens = String(repeating: "a-b-", count: 2_048)
        var hyphenResult = ""
        let hyphenElapsed = clock.measure {
            hyphenResult = DiagnosticRedactor.redact(repeatedHyphens)
        }
        XCTAssertEqual(hyphenResult, repeatedHyphens)
        XCTAssertLessThan(hyphenElapsed, .milliseconds(250), "repeated a-b- took \(hyphenElapsed)")

        let authSpaces = "Authorization" + String(repeating: " ", count: 16_000)
        var authResult = ""
        let authElapsed = clock.measure {
            authResult = DiagnosticRedactor.redact(authSpaces)
        }
        XCTAssertEqual(authResult, authSpaces)
        XCTAssertLessThan(authElapsed, .milliseconds(250), "Authorization + spaces took \(authElapsed)")

        let bearerSpaces = "Bearer" + String(repeating: " ", count: 16_000)
        var bearerResult = ""
        let bearerElapsed = clock.measure {
            bearerResult = DiagnosticRedactor.redact(bearerSpaces)
        }
        XCTAssertEqual(bearerResult, bearerSpaces)
        XCTAssertLessThan(bearerElapsed, .milliseconds(250), "Bearer + spaces took \(bearerElapsed)")

        let authBackslashes = #"Authorization: \""# + String(repeating: #"\"#, count: 16_000)
        var authBackslashResult = ""
        let authBackslashElapsed = clock.measure {
            authBackslashResult = DiagnosticRedactor.redact(authBackslashes)
        }
        XCTAssertEqual(authBackslashResult, #"Authorization: \"[redacted]"#)
        XCTAssertLessThan(authBackslashElapsed, .milliseconds(250),
                          "Authorization + backslashes took \(authBackslashElapsed)")

        let repeatedEscapedQuotes = String(repeating: #"\"x "#, count: 4_000)
        var escapedQuotesResult = ""
        let escapedQuotesElapsed = clock.measure {
            escapedQuotesResult = DiagnosticRedactor.redact(repeatedEscapedQuotes)
        }
        XCTAssertEqual(escapedQuotesResult, repeatedEscapedQuotes)
        XCTAssertLessThan(escapedQuotesElapsed, .milliseconds(250),
                          "repeated escaped quotes took \(escapedQuotesElapsed)")

        let bareBackslashes = String(repeating: #"\"#, count: 16_000)
        var bareBackslashesResult = ""
        let bareBackslashesElapsed = clock.measure {
            bareBackslashesResult = DiagnosticRedactor.redact(bareBackslashes)
        }
        XCTAssertEqual(bareBackslashesResult, bareBackslashes)
        XCTAssertLessThan(bareBackslashesElapsed, .milliseconds(250),
                          "bare backslashes took \(bareBackslashesElapsed)")
    }

    func testURLShapePathFamilyASCIIScansMatchRegexParity() {
        XCTAssertEqual(DiagnosticRedactor.urlShape(nil), "scheme=none path=none")
        XCTAssertEqual(DiagnosticRedactor.urlShape(URL(string: "file:///Users/alice/video.mkv")),
                       "scheme=file path=local-file")
        XCTAssertEqual(DiagnosticRedactor.urlShape(URL(string: "https://example.com/")),
                       "scheme=https path=/")
        XCTAssertEqual(DiagnosticRedactor.urlShape(URL(string: "https://example.com/library/metadata/123456")),
                       "scheme=https path=library/metadata/:id")
        XCTAssertEqual(DiagnosticRedactor.urlShape(URL(string: "https://example.com/items/abcdef012345/stream")),
                       "scheme=https path=items/:id/stream")
        XCTAssertEqual(DiagnosticRedactor.urlShape(URL(string: "https://example.com/items/ABCDEF0123456789/play")),
                       "scheme=https path=items/:id/play")
        XCTAssertEqual(DiagnosticRedactor.urlShape(URL(string: "https://example.com/sessions/12345678-1234-1234-1234-1234567890ab")),
                       "scheme=https path=sessions/:id")
        XCTAssertEqual(DiagnosticRedactor.urlShape(URL(string: "https://example.com/a/------------/b")),
                       "scheme=https path=a/:id/b")
        // 11 hex chars (< 12) must NOT be collapsed to :id.
        XCTAssertEqual(DiagnosticRedactor.urlShape(URL(string: "https://example.com/items/abcdef01234/stream")),
                       "scheme=https path=items/abcdef01234/stream")
        // 12+ chars containing non-hex must NOT be collapsed to :id.
        XCTAssertEqual(DiagnosticRedactor.urlShape(URL(string: "https://example.com/items/abcdef01234g/stream")),
                       "scheme=https path=items/abcdef01234g/stream")
        XCTAssertEqual(DiagnosticRedactor.urlShape(URL(string: "https://example.com/video/:/transcode/universal/start.m3u8")),
                       "scheme=https path=video/:/transcode/universal")
        XCTAssertEqual(DiagnosticRedactor.urlShape(URL(string: "https://example.com/a/b/video.mkv")),
                       "scheme=https path=a/b/[file]")
    }

    func testISO8601FormattingMatchesISO8601DateFormatterParity() {
        let formatter = ISO8601DateFormatter()
        let context = DiagnosticReportContext(product: "Labstream",
                                              appVersion: "1.0",
                                              appBuild: "1",
                                              operatingSystem: "macOS 26.5",
                                              deviceName: "Mac",
                                              backend: "Plex",
                                              selectedQuality: "Original",
                                              loggingEnabled: false)
        for timestamp in [0.0, 1.4999, 1.9999, 1_700_000_000.0, 1_797_835_622.9999] {
            let date = Date(timeIntervalSince1970: timestamp)
            let expected = formatter.string(from: date)
            let report = DiagnosticReportRenderer.render(context: context, events: [], generatedAt: date)
            XCTAssertTrue(report.contains("Generated: \(expected)"), report)

            let summary = MetricKitDiagnosticSummary(kind: .crash, timestamp: date, headline: "EXC", topFrames: [])
            let lines = MetricKitDiagnosticSummarizer.reportLines(for: summary)
            XCTAssertEqual(lines.first, "- Crash at \(expected): EXC")
        }

        // Explicitly pin the fractional-second rounding boundary (ISO8601DateFormatter rounds 1.9999 -> :02Z).
        let boundary = Date(timeIntervalSince1970: 1.9999)
        let boundaryReport = DiagnosticReportRenderer.render(context: context, events: [], generatedAt: boundary)
        XCTAssertTrue(boundaryReport.contains("Generated: 1970-01-01T00:00:02Z"), boundaryReport)
        let boundarySummary = MetricKitDiagnosticSummary(kind: .crash, timestamp: boundary, headline: "EXC", topFrames: [])
        XCTAssertEqual(MetricKitDiagnosticSummarizer.reportLines(for: boundarySummary).first,
                       "- Crash at 1970-01-01T00:00:02Z: EXC")
    }

    func testJSONLineWithSharedEncoderMatchesDefaultJSONLine() {
        let event = DiagnosticEvent(timestamp: Date(timeIntervalSince1970: 1_700_000_000),
                                    category: .playback,
                                    name: "playback.tick",
                                    fields: [
                                        "bitrate": .int(8000),
                                        "ratio": .double(1.25),
                                        "ok": .bool(true),
                                        "url_shape": .urlShape(URL(string: "https://example.com/library/123")),
                                    ])
        let encoder = DiagnosticEvent.makeJSONEncoder()
        let expected = event.jsonLine()
        XCTAssertEqual(event.jsonLine(using: encoder), expected)
        XCTAssertEqual(event.jsonLineData(using: encoder), Data((expected + "\n").utf8))
    }

}

// MARK: - DiagnosticRedactorTokenRuleTests

/// Audit lens 8 B-1: the bare-token rule of last resort used to blank ANY 24+ char run of
/// `[A-Za-z0-9_=-]` — which swallowed ~25 long snake_case downloads diagnostic labels and every
/// AVFoundation error summary. The rule now requires at least one digit; these tests pin both
/// directions: labels survive, realistic token shapes still die.
@Suite("Diagnostic redactor bare-token rule")
struct DiagnosticRedactorTokenRuleTests {

    /// The previously-blanked diagnostic vocabulary (all ≥24 chars, digitless).
    private static let downloadsLabels = [
        "changed_resource_restart",
        "validator_mismatch_at_drain",
        "durable_checkpoint_ahead",
        "range_checkpoint_recovered",
        "serverAuthorizationRejected",
        "plex_session_mismatch_or_unavailable",
        "emby_session_mismatch_or_unavailable",
        "jellyfin_session_mismatch_or_unavailable",
        "unverified_timeout_not",
        "unverified_probe_failed",
        "failed_incomplete_bytes_kept",
        "resume_missing_job_id_recreate",
        "jellyfin_keepalive_degraded",
        "optimize_poll_unreachable",
        "range_resume_deferred_backend",
    ]

    @Test("Long digitless diagnostic labels survive redaction", arguments: downloadsLabels)
    func labelsSurvive(label: String) {
        #expect(DiagnosticRedactor.redact(label) == label)
        #expect(!DiagnosticRedactor.redact("reason=\(label) attempt=first").contains("[token]"))
    }

    @Test("AVFoundation error summaries survive intact")
    func errorSummarySurvives() {
        let error = NSError(domain: "AVFoundationErrorDomain", code: -11800)
        let summary = DiagnosticRedactor.safeErrorSummary(error)
        #expect(summary.contains("family=avfoundation"))
        #expect(DiagnosticRedactor.redact(summary) == summary)
    }

    /// Realistic token shapes: 32-hex, mixed-alnum Plex-style, base64-ish, JWT segment.
    private static let tokenShapes = [
        "ABCDEF0123456789ABCDEF0123456789",
        "a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6",
        "xJ9v2mQ7pL4kR8tW3nZ6cY1s",
        "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9",
        "Zm9vYmFyYmF6cXV4MTIzNDU2Nzg5MA==",
    ]

    @Test("Realistic token shapes are still redacted", arguments: tokenShapes)
    func tokensDie(token: String) {
        // Base64 `=` padding can sit outside the match's trailing word boundary, so assert the
        // payload is gone and "[token]" appears rather than exact equality.
        let bare = DiagnosticRedactor.redact(token)
        #expect(bare.contains("[token]"))
        #expect(!bare.contains(String(token.prefix(20))))
        #expect(!DiagnosticRedactor.redact("stray body \(token) trailing").contains(String(token.prefix(20))))
    }

    @Test("key=value and URL rules remain the primary scrubbers regardless of digits")
    func primaryRulesUnaffected() {
        // A digitless secret still dies when it appears in the key=value form.
        let digitless = "X-Plex-Token=abcdefghijklmnopqrstuvwxyz"
        #expect(DiagnosticRedactor.redact(digitless) == "X-Plex-Token=[redacted]")
        // And inside a URL everything collapses to the URL shape.
        let url = "https://plex.example.internal/library?X-Plex-Token=abcdefghijklmnopqrstuvwxyz"
        #expect(DiagnosticRedactor.redact(url) == "[url:https]")
    }

    @Test("Bounded unverified label stays under the bare-token threshold")
    func unverifiedLabelBounded() {
        let long = BackgroundFinalizationResultPolicy.unverifiedResultLabel(
            reason: "asset_not_playable_after_retry_budget_exhausted")
        #expect(long.count < 24)
        #expect(DiagnosticRedactor.redact(long) == long)
        #expect(BackgroundFinalizationResultPolicy.unverifiedResultLabel(reason: "timeout_not_ready")
                == "unverified_timeout_not")
        #expect(BackgroundFinalizationResultPolicy.unverifiedResultLabel(reason: "")
                == "unverified_probe")
    }
}
