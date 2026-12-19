#if DEBUG
import Foundation
import os
import PMSKit

/// Shared polling for the three debug download probes.
@MainActor
enum DebugDownloadProbeSupport {
    /// Snapshot of a download record's transfer state, as the probes log/assert on it. `status` is
    /// the `DownloadStatus` description, or `"missing"` when no row exists for the key yet.
    struct Observation {
        let progress: Double
        let bytes: Int
        let status: String
        let isTerminal: Bool

        var progressed: Bool { status == "downloading" || bytes > 0 || progress > 0 }
    }

    /// Read the current `Observation` for a record key off the live manager (`.records` is
    /// `@MainActor`-isolated, so this is too).
    static func observation(forRecordKey recordKey: String, in manager: DownloadManager) -> Observation {
        let record = manager.records.first { $0.ratingKey == recordKey }
        return Observation(progress: record?.progress ?? 0,
                           bytes: record?.bytes ?? 0,
                           status: record.map { String(describing: $0.status) } ?? "missing",
                           isTerminal: record?.isComplete == true || record?.status == .failed)
    }

    @discardableResult
    static func observe(recordKey: String, manager: DownloadManager, seconds: Int,
                        backend: MediaBackendKind, log: Logger, label: String? = nil) async -> Observation {
        let prefix = "probe.\(backend.rawValue)_download"
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        var latest = observation(forRecordKey: recordKey, in: manager)
        while ContinuousClock.now < deadline {
            latest = observation(forRecordKey: recordKey, in: manager)
            var fields: [String: DiagnosticFieldValue] = [
                "status": .label(latest.status),
                "progress_pct": .int(Int((latest.progress * 100).rounded())),
                "bytes": .int(latest.bytes),
            ]
            if let label {
                fields["download_id"] = .identifier(recordKey)
                fields["label"] = .label(label)
            }
            let phase = label.map { "label=\($0) " } ?? ""
            log.notice("probe.observe \(phase, privacy: .public)status=\(latest.status, privacy: .public) progress=\(latest.progress, privacy: .public) bytes=\(latest.bytes, privacy: .public)")
            AppDiagnostics.record(.downloads, "\(prefix).observe", fields: fields)
            if latest.isTerminal || Task.isCancelled { break }
            try? await Task.sleep(for: .seconds(5))
        }
        if let label {
            AppDiagnostics.record(.downloads, "\(prefix).done", fields: [
                "download_id": .identifier(recordKey),
                "label": .label(label),
            ])
        }
        return latest
    }
}
#endif
