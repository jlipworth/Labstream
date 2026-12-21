import XCTest
@testable import PMSKit

final class FeedbackIssueLinkTests: XCTestCase {
    private let base = "https://github.com/example/app/issues/new"

    private func context(serverVersion: String? = nil, server: String? = "Emby") -> DiagnosticReportContext {
        DiagnosticReportContext(product: "Labstream", appVersion: "1.8.0", appBuild: "1657",
                                operatingSystem: "Version 27.1 (Build 24B80)", deviceName: "iPhone",
                                deviceModel: "iPhone17,1", installSource: "TestFlight",
                                backend: "Emby", server: server, serverVersion: serverVersion,
                                connectionScheme: "https", selectedQuality: "Original", loggingEnabled: false)
    }

    func testFourPartServerVersionIsNotRedactedAsAnAddress() {
        let report = DiagnosticReportRenderer.render(context: context(serverVersion: "4.8.11.0"), events: [])
        XCTAssertTrue(report.contains("- Server: Emby 4.8.11.0"), report)
        XCTAssertTrue(report.contains("- Device model: iPhone17,1"), report)
        XCTAssertTrue(report.contains("- Install source: TestFlight"), report)
    }

    func testServerVersionCannotCarryAHostOrPath() {
        XCTAssertEqual(DiagnosticReportRenderer.safeVersion("10.9.11 https://nas.example.com:8096/x"),
                       "10.9.11")
        let line = DiagnosticReportRenderer.environmentLine(context: context(serverVersion: "1/2:3 4"))
        XCTAssertTrue(line.contains("· Emby 1 ·"), line)
    }

    func testEnvironmentLineNamesBuildDeviceSourceServerAndScheme() {
        XCTAssertEqual(DiagnosticReportRenderer.environmentLine(context: context(serverVersion: "4.8.11.0")),
                       "Labstream 1.8.0 (1657) · Version 27.1 (Build 24B80) · iPhone17,1 · TestFlight · Emby 4.8.11.0 · https")
    }

    func testRenderMatchesHeadPlusEvents() {
        let parts = DiagnosticReportRenderer.renderParts(context: context(), events: [])
        XCTAssertEqual(DiagnosticReportRenderer.render(context: context(), events: [],
                                                       generatedAt: Date(timeIntervalSince1970: 0)).hasSuffix("\n(none)"), true)
        XCTAssertTrue(parts.head.hasSuffix("Recent redacted events (JSONL, oldest to newest)"))
        XCTAssertEqual(parts.eventLines, [])
    }

    func testLinkAlwaysCarriesTheHeadAndFitsNewestEvents() throws {
        let head = "HEAD"
        let events = (1...200).map { #"{"n":\#($0),"name":"playback.tick","pad":"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"}"# }
        let result = FeedbackIssueLink.make(base: base, note: "Video froze\nafter a seek", environment: "ENV",
                                            parts: .init(head: head, eventLines: events), maxLength: 3000)
        XCTAssertLessThanOrEqual(result.url.count, 3000)
        XCTAssertTrue(result.includesReport)
        XCTAssertGreaterThan(result.includedEvents, 0)
        XCTAssertLessThan(result.includedEvents, 200)
        let items = try XCTUnwrap(URLComponents(string: result.url)?.queryItems)
        let value = { (name: String) in items.first { $0.name == name }?.value }
        XCTAssertEqual(value("template"), "app_report.yml")
        XCTAssertEqual(value("title"), "Video froze")
        XCTAssertEqual(value("what-happened"), "Video froze\nafter a seek")
        XCTAssertEqual(value("environment"), "ENV")
        let report = try XCTUnwrap(value("report"))
        XCTAssertTrue(report.hasPrefix("HEAD\n("), report)
        XCTAssertTrue(report.contains("older events omitted"))
        XCTAssertTrue(report.hasSuffix(events[199]), "the newest event must be kept")
        XCTAssertFalse(report.contains(#""n":1,"#), "the oldest event must be dropped first")
    }

    func testLinkDropsTheReportOnlyWhenTheHeadCannotFit() {
        let result = FeedbackIssueLink.make(base: base, note: "x", environment: "ENV",
                                            parts: .init(head: String(repeating: "h", count: 500), eventLines: ["e"]),
                                            maxLength: 300)
        XCTAssertFalse(result.includesReport)
        XCTAssertFalse(result.url.contains("report="))
        XCTAssertTrue(result.url.contains("environment=ENV"))
    }

    func testNoPartsBuildsTheShortLinkForAQRCode() {
        let result = FeedbackIssueLink.make(base: base, note: "", environment: "ENV", parts: nil)
        XCTAssertEqual(result.url, "\(base)?template=app_report.yml&environment=ENV")
    }

    func testReservedCharactersAreEscaped() {
        XCTAssertEqual(FeedbackIssueLink.encoded("a&b=c+d #e"), "a%26b%3Dc%2Bd%20%23e")
        XCTAssertEqual(FeedbackIssueLink.title(from: String(repeating: "word ", count: 30)).count, 72)
    }

    func testLinearMakeMatchesReferenceAcrossEventCountsAndBudgets() {
        func referenceMake(base: String,
                           note: String,
                           environment: String,
                           parts: DiagnosticReportRenderer.Parts?,
                           maxLength: Int) -> FeedbackIssueLink.Result {
            func buildURL(_ fields: [(String, String)]) -> String {
                let query = fields.map { "\(FeedbackIssueLink.encoded($0.0))=\(FeedbackIssueLink.encoded($0.1))" }
                    .joined(separator: "&")
                return "\(base)?\(query)"
            }
            var fields: [(String, String)] = [("template", FeedbackIssueLink.template)]
            let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedNote.isEmpty {
                fields.append(("title", FeedbackIssueLink.title(from: trimmedNote)))
                fields.append(("what-happened", trimmedNote))
            }
            if !environment.isEmpty { fields.append(("environment", environment)) }
            let bare = buildURL(fields)
            guard let parts else { return .init(url: bare, includedEvents: 0, includesReport: false) }

            let headOnly = buildURL(fields + [("report", parts.head + "\n(events omitted: link length)")])
            guard headOnly.count <= maxLength else {
                return .init(url: bare, includedEvents: 0, includesReport: false)
            }
            var included: [String] = []
            var best = parts.eventLines.isEmpty
                ? buildURL(fields + [("report", parts.head + "\n(none)")])
                : headOnly
            if best.count > maxLength { best = headOnly }
            for line in parts.eventLines.reversed() {
                let candidate = [line] + included
                let omitted = parts.eventLines.count - candidate.count
                let prefix = omitted > 0 ? "\n(\(omitted) older events omitted: link length)\n" : "\n"
                let text = parts.head + prefix + candidate.joined(separator: "\n")
                let link = buildURL(fields + [("report", text)])
                guard link.count <= maxLength else { break }
                included = candidate
                best = link
            }
            return .init(url: best, includedEvents: included.count, includesReport: true)
        }

        let head = "Labstream Diagnostic Report\nApp: 1.8.0+beta & notes=1 #tag"
        let environment = "Labstream 1.8.0 (1669) · macOS 26.5 · Mac15,6 · Plex 1.40"
        let note = "Playback stalled & froze + audio dropped\nline two — résumé"

        XCTAssertEqual(
            FeedbackIssueLink.make(base: base, note: note, environment: environment, parts: nil, maxLength: 6000),
            referenceMake(base: base, note: note, environment: environment, parts: nil, maxLength: 6000)
        )

        for count in [0, 1, 10, 90] {
            let events = (1...max(count, 1)).prefix(count).map { idx in
                #"{"idx":\#(idx),"msg":"a&b=c+d #\#(idx) — café","pad":"xxxxxxxxxxxxxxxxxxxxxxxx"}"#
            }
            let parts = DiagnosticReportRenderer.Parts(head: head, eventLines: events)

            // Sweep both coarse budgets and exact boundary lengths around headOnly, 1-event,
            // 9->10 omitted-digit transitions, and full-fit thresholds.
            var budgets: [Int] = [100, 300, 450, 600, 900, 1500, 3000, 6000, 25_000]
            let full = referenceMake(base: base, note: note, environment: environment, parts: parts, maxLength: 100_000)
            for delta in [-5, -1, 0, 1, 5] {
                budgets.append(max(1, full.url.count + delta))
            }
            if count == 10 {
                // Probe around fitting 1..10 events so omitted counts 9 -> 1 -> 0 are all hit.
                let baseLen = referenceMake(base: base, note: note, environment: environment,
                                            parts: .init(head: head, eventLines: []), maxLength: 100_000).url.count
                for step in stride(from: 0, through: 1400, by: 25) {
                    budgets.append(baseLen + step)
                }
            }

            for maxLength in budgets {
                let actual = FeedbackIssueLink.make(base: base, note: note, environment: environment,
                                                    parts: parts, maxLength: maxLength)
                let expected = referenceMake(base: base, note: note, environment: environment,
                                             parts: parts, maxLength: maxLength)
                XCTAssertEqual(actual, expected,
                               "Mismatch for count=\(count), maxLength=\(maxLength)")
            }
        }
    }
}
