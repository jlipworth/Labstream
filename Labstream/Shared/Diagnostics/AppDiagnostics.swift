import Foundation
import os
import PMSKit

/// App-owned opt-in diagnostics facade.
///
/// The public app call-site API accepts only typed `DiagnosticFieldValue`s. String fields are
/// checked against key-specific privacy rules by PMSKit before they enter the bounded ring buffer. The toggle is persisted,
/// but the report buffer itself is process-local and capped so it cannot grow without bound.
enum AppDiagnostics {
    static let enabledDefaultsKey = "diagnosticLoggingEnabled"
    static let maxReportEvents = 80

    private static let subsystem = "org.labstream.Labstream"
    /// Per-process correlation token. `.identifier` hashes it before persistence, so exported
    /// diagnostics can join lifecycle/download events across one launch without exposing a UUID.
    private static let processRunID = UUID().uuidString
    private static let processRunIDField = DiagnosticFieldValue.identifier(processRunID)
    private static let processIdentifierField = DiagnosticFieldValue.int(Int(ProcessInfo.processInfo.processIdentifier))
    private static let store = DiagnosticLogStore(
        capacity: 300,
        enabled: TypedPreferenceStore().value(for: .bool(enabledDefaultsKey, default: false))
    )
    private static let fileSink = DiagnosticFileLogSink()

    private static let playbackLogger = Logger(subsystem: subsystem, category: DiagnosticCategory.playback.logCategory)
    private static let transcodeLogger = Logger(subsystem: subsystem, category: DiagnosticCategory.transcode.logCategory)
    private static let downloadsLogger = Logger(subsystem: subsystem, category: DiagnosticCategory.downloads.logCategory)
    private static let musicLogger = Logger(subsystem: subsystem, category: DiagnosticCategory.music.logCategory)
    private static let timelineLogger = Logger(subsystem: subsystem, category: DiagnosticCategory.timeline.logCategory)
    private static let authLogger = Logger(subsystem: subsystem, category: DiagnosticCategory.auth.logCategory)
    private static let discoveryLogger = Logger(subsystem: subsystem, category: DiagnosticCategory.discovery.logCategory)
    private static let networkingLogger = Logger(subsystem: subsystem, category: DiagnosticCategory.networking.logCategory)
    private static let browseLogger = Logger(subsystem: subsystem, category: DiagnosticCategory.browse.logCategory)
    private static let settingsUILogger = Logger(subsystem: subsystem, category: DiagnosticCategory.settingsUI.logCategory)

    /// Pure read of the in-memory store. `setEnabled` is the single writer that keeps the store
    /// and the persisted flag in sync, so there is no need to re-read UserDefaults here.
    static var isEnabled: Bool {
        store.isEnabled
    }

    /// Single writer of the persisted `enabledDefaultsKey` flag and the in-memory store.
    static func setEnabled(_ enabled: Bool) {
        if enabled {
            TypedPreferenceStore().set(true, for: .bool(enabledDefaultsKey, default: false))
            store.setEnabled(true)
            record(.settingsUI, "diagnostics.enabled", fields: ["enabled": .bool(true)])
        } else {
            // Intentional ordering: enable the store first so the "diagnostics.disabled" event is
            // actually recorded into the ring buffer, THEN persist+apply the disable. Do NOT
            // "simplify" by recording after disabling — the event would be dropped.
            store.setEnabled(true)
            record(.settingsUI, "diagnostics.disabled", fields: ["enabled": .bool(false)])
            TypedPreferenceStore().set(false, for: .bool(enabledDefaultsKey, default: false))
            store.setEnabled(false)
        }
    }

    static func clear() {
        store.clear()
        fileSink.clear()
    }

    /// Flush the serial file buffer at a lifecycle boundary. Diagnostics are never download
    /// recovery authority.
    static func flush() {
        fileSink.flush()
    }

    @discardableResult
    static func record(_ category: DiagnosticCategory,
                       _ name: String,
                       fields: @autoclosure () -> [String: DiagnosticFieldValue] = [:]) -> DiagnosticEvent? {
        guard store.isEnabled else { return nil }
        // Pass the lazy field-merging expression into `store.record` so `fields()` runs after
        // `DiagnosticLogStore` captures `clearGeneration`.
        guard let event = store.record(category: category, name: name, fields: {
            var contextualFields = fields()
            contextualFields["process_run_id"] = processRunIDField
            contextualFields["process_id"] = processIdentifierField
            return contextualFields
        }()) else {
            return nil
        }
        logger(for: category).debug("\(event.summaryLine, privacy: .public)")
        fileSink.append(event)
        return event
    }

    /// The on-disk event log as JSON lines, oldest first. It reaches further back than the
    /// report's `maxReportEvents`, which is what a problem seen an hour into a film needs.
    static func eventLogSnapshot() -> Data {
        fileSink.snapshot()
    }

    static var eventCount: Int { store.count }

    static func events(limit: Int? = nil) -> [DiagnosticEvent] {
        store.snapshot(limit: limit)
    }

    static func report(context: DiagnosticReportContext) -> String {
        DiagnosticReportRenderer.render(context: context,
                                        events: store.snapshot(),
                                        metricKitSummaries: MetricKitDiagnostics.shared.storedSummaries(),
                                        maxEvents: maxReportEvents)
    }

    /// The same report split into its head and event lines, for the length-limited issue link.
    static func reportParts(context: DiagnosticReportContext) -> DiagnosticReportRenderer.Parts {
        DiagnosticReportRenderer.renderParts(context: context,
                                             events: store.snapshot(),
                                             metricKitSummaries: MetricKitDiagnostics.shared.storedSummaries(),
                                             maxEvents: maxReportEvents)
    }

    private static func logger(for category: DiagnosticCategory) -> Logger {
        switch category {
        case .playback: playbackLogger
        case .transcode: transcodeLogger
        case .downloads: downloadsLogger
        case .music: musicLogger
        case .timeline: timelineLogger
        case .auth: authLogger
        case .discovery: discoveryLogger
        case .networking: networkingLogger
        case .browse: browseLogger
        case .settingsUI: settingsUILogger
        }
    }
}
