#if DEBUG || PERFORMANCE_AUDIT
import Foundation
import os
import PMSKit
#endif

/// Lightweight, privacy-preserving performance instrumentation for Debug and PerformanceAudit.
///
/// The signpost names are intentionally generic and stable so Instruments' Points of
/// Interest can compare Plex vs. Jellyfin runs without exposing library titles, server
/// URLs, account names, tokens, client identifiers, or local paths.
enum PerformanceInstrumentation {
    #if DEBUG || PERFORMANCE_AUDIT
    enum Phase: String {
        case runtimeComposition = "runtime.composition"
        case runtimeDownloadManager = "runtime.download_manager"
        case runtimeDownloadStore = "runtime.download_store"
        case runtimeDownloadTransportConstruct = "runtime.download_transport_construct"
        case runtimeDownloadTransportSubmission = "runtime.download_transport_submission"
        case sessionRestore = "session.restore"
        case homeFirstContent = "home.first_content"
        case homeLoad = "home.load"
        case librariesLoad = "libraries.load"
        case libraryGridFirstContent = "library_grid.first_content"
        case libraryGridComplete = "library_grid.complete"
        case libraryGridInitialPage = "library_grid.initial_page"
        case libraryGridPage = "library_grid.page"
        case searchLoad = "search.load"
        case detailMetadata = "detail.metadata"
        case playbackResolve = "playback.resolve"
        case playbackStartup = "playback.startup"
        case playbackItemLoad = "playback.item_load"
        case playbackSeek = "playback.seek"
        case playbackQualityChange = "playback.quality_change"
        case artworkLoad = "artwork.load"

        var signpostName: StaticString {
            switch self {
            case .runtimeComposition: return "runtime.composition"
            case .runtimeDownloadManager: return "runtime.download_manager"
            case .runtimeDownloadStore: return "runtime.download_store"
            case .runtimeDownloadTransportConstruct: return "runtime.download_transport_construct"
            case .runtimeDownloadTransportSubmission: return "runtime.download_transport_submission"
            case .sessionRestore: return "session.restore"
            case .homeFirstContent: return "home.first_content"
            case .homeLoad: return "home.load"
            case .librariesLoad: return "libraries.load"
            case .libraryGridFirstContent: return "library_grid.first_content"
            case .libraryGridComplete: return "library_grid.complete"
            case .libraryGridInitialPage: return "library_grid.initial_page"
            case .libraryGridPage: return "library_grid.page"
            case .searchLoad: return "search.load"
            case .detailMetadata: return "detail.metadata"
            case .playbackResolve: return "playback.resolve"
            case .playbackStartup: return "playback.startup"
            case .playbackItemLoad: return "playback.item_load"
            case .playbackSeek: return "playback.seek"
            case .playbackQualityChange: return "playback.quality_change"
            case .artworkLoad: return "artwork.load"
            }
        }

        var osLog: OSLog {
            switch self {
            case .runtimeComposition, .runtimeDownloadManager, .runtimeDownloadStore,
                    .runtimeDownloadTransportConstruct, .runtimeDownloadTransportSubmission,
                    .sessionRestore:
                return Self.launchLog
            case .homeFirstContent, .homeLoad:
                return Self.homeLog
            case .librariesLoad, .libraryGridFirstContent, .libraryGridComplete,
                    .libraryGridInitialPage, .libraryGridPage, .detailMetadata, .searchLoad:
                return Self.libraryLog
            case .playbackResolve, .playbackStartup, .playbackItemLoad, .playbackSeek, .playbackQualityChange:
                return Self.playbackLog
            case .artworkLoad:
                return Self.artworkLog
            }
        }

        private static let launchLog = OSLog(subsystem: PerformanceInstrumentation.subsystem,
                                             category: "Launch")
        private static let homeLog = OSLog(subsystem: PerformanceInstrumentation.subsystem,
                                           category: "Home")
        private static let libraryLog = OSLog(subsystem: PerformanceInstrumentation.subsystem,
                                              category: "LibraryGrid")
        private static let playbackLog = OSLog(subsystem: PerformanceInstrumentation.subsystem,
                                               category: "Playback")
        private static let artworkLog = OSLog(subsystem: PerformanceInstrumentation.subsystem,
                                              category: "Artwork")
    }
    #else
    enum Phase {
        case runtimeComposition
        case runtimeDownloadManager
        case runtimeDownloadStore
        case runtimeDownloadTransportConstruct
        case runtimeDownloadTransportSubmission
        case sessionRestore
        case homeFirstContent
        case homeLoad
        case librariesLoad
        case libraryGridFirstContent
        case libraryGridComplete
        case libraryGridInitialPage
        case libraryGridPage
        case searchLoad
        case detailMetadata
        case playbackResolve
        case playbackStartup
        case playbackItemLoad
        case playbackSeek
        case playbackQualityChange
        case artworkLoad
    }
    #endif
}

#if DEBUG || PERFORMANCE_AUDIT
extension PerformanceInstrumentation {
    static let subsystem = "org.labstream.Labstream"
    private static let logger = Logger(subsystem: subsystem, category: "Performance")

    static func begin(_ phase: Phase,
                      backend: @autoclosure () -> String,
                      fields: @autoclosure () -> [String: Any] = [:]) -> PerformanceSpan {
        let log = phase.osLog
        let signpostID = OSSignpostID(log: log)
        let backendLabel = sanitize(backend())
        let formattedFields = format(fields())
        os_signpost(.begin, log: log, name: phase.signpostName, signpostID: signpostID)
        logger.debug("perf.begin phase=\(phase.rawValue, privacy: .public) backend=\(backendLabel, privacy: .public) \(formattedFields, privacy: .public)")
        return PerformanceSpan(phase: phase,
                               backend: backendLabel,
                               log: log,
                               signpostID: signpostID,
                               startedAt: CFAbsoluteTimeGetCurrent())
    }

    static func span(_ phase: Phase,
                     backend: @autoclosure () -> String,
                     fields: @autoclosure () -> [String: Any] = [:],
                     operation: () async throws -> Void) async rethrows {
        let span = begin(phase, backend: backend(), fields: fields())
        do {
            try await operation()
            span.end()
        } catch {
            span.end(result: "failure", fields: ["error": errorLabel(error)])
            throw error
        }
    }

    static func logEnd(_ span: PerformanceSpan,
                       result: String,
                       durationMs: Int,
                       fields: [String: Any]) {
        logger.info("perf.span phase=\(span.phase.rawValue, privacy: .public) backend=\(span.backend, privacy: .public) result=\(sanitize(result), privacy: .public) duration_ms=\(durationMs, privacy: .public) \(format(fields), privacy: .public)")
    }

    static func errorLabel(_ error: Error) -> String {
        let raw = String(describing: type(of: error))
        return raw.isEmpty ? "error" : sanitize(raw)
    }

    static func sanitize(_ value: String) -> String {
        DiagnosticRedactor.safeLogToken(value)
    }

    private static func format(_ fields: [String: Any]) -> String {
        fields
            .sorted { $0.key < $1.key }
            .map { "\(sanitize($0.key))=\(sanitize(String(describing: $0.value)))" }
            .joined(separator: " ")
    }
}

/// One shared gate follows a span across value copies and makes its terminal event atomic.
/// Claiming before formatting the terminal fields also prevents duplicate callers from doing
/// privacy-sensitive/logging work after another caller has already ended the span.
final class PerformanceSpanEndGate: @unchecked Sendable {
    private let lock = NSLock()
    private var ended = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !ended else { return false }
        ended = true
        return true
    }
}

struct PerformanceSpan {
    let phase: PerformanceInstrumentation.Phase
    let backend: String
    let log: OSLog
    let signpostID: OSSignpostID
    let startedAt: CFAbsoluteTime
    private let endGate = PerformanceSpanEndGate()

    func end(result: @autoclosure () -> String = "success",
             fields: @autoclosure () -> [String: Any] = [:]) {
        guard endGate.claim() else { return }
        let terminalResult = result()
        let durationMs = max(0, Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0))
        os_signpost(.end, log: log, name: phase.signpostName, signpostID: signpostID)
        PerformanceInstrumentation.logEnd(self,
                                          result: terminalResult,
                                          durationMs: durationMs,
                                          fields: fields())
    }
}

#else
/// No-op performance instrumentation outside Debug and PerformanceAudit builds so release/user apps do not
/// emit profiling logs or pay signpost/logging overhead.
extension PerformanceInstrumentation {
    @inline(__always)
    static func begin(_ phase: Phase,
                      backend: @autoclosure () -> String,
                      fields: @autoclosure () -> [String: Any] = [:]) -> PerformanceSpan {
        PerformanceSpan()
    }

    @inline(__always)
    static func span(_ phase: Phase,
                     backend: @autoclosure () -> String,
                     fields: @autoclosure () -> [String: Any] = [:],
                     operation: () async throws -> Void) async rethrows {
        try await operation()
    }

    @inline(__always)
    static func errorLabel(_ error: Error) -> String { "error" }
}

struct PerformanceSpan {
    @inline(__always)
    func end(result: @autoclosure () -> String = "success",
             fields: @autoclosure () -> [String: Any] = [:]) {}
}

#endif

extension MediaBackendKind {
    var performanceLabel: String { displayName }
}

#if DEBUG || PERFORMANCE_AUDIT
/// Pure measurement semantics shared by Home and Library instrumentation. This deliberately
/// decides only span outcomes; callers retain their existing UI-state and error behavior.
enum BrowsePerformanceMeasurementPolicy {
    static func aggregateCounts(_ itemCounts: [Int]) -> (containerCount: Int, itemCount: Int) {
        (itemCounts.count, itemCounts.reduce(0, +))
    }

    static func firstContentResult(itemCount: Int) -> String {
        itemCount > 0 ? "success" : "partial"
    }

    static func caughtErrorResult(isCurrentIdentity: Bool,
                                  taskIsCancelled: Bool,
                                  errorIsCancellation: Bool) -> String {
        if taskIsCancelled || errorIsCancellation { return "cancelled" }
        return isCurrentIdentity ? "failure" : "superseded"
    }
}
#endif
