#if DEBUG
import Foundation
import PMSKit

/// Downloads rows in every state (`--ui-testing-download-rows`, on the offline launch screen or a
/// fixture-server launch). A real transfer from a local server finishes too quickly to test or
/// capture an unfinished row. Rows are display values only; no record exists, so actions are inert.
@MainActor
enum DebugDownloadRowsFixture {
    static let snapshot: OfflineLibrarySnapshot? = {
        guard DebugUITestLaunchConfiguration.fixtureKind == .offline || DebugFixtureServerSession.current != nil,
              ProcessInfo.processInfo.arguments.contains("--ui-testing-download-rows") else { return nil }
        let rows: [(String, DownloadStatus, Double?, String)] = [
            ("Harbor Lights", .complete, nil, "Ready"),
            ("Atlas Station", .downloading, 0.42, "42% • 6 min left"),
            ("Quiet Current", .queued, nil, "Queued"),
            ("Paper Moons", .failed, nil, "Failed"),
            ("Glass River", .complete, nil, "Ready"),
            ("Low Tide", .complete, nil, "Ready"),
        ]
        return OfflineLibrarySnapshot(
            rows: rows.enumerated().map { index, row in
                OfflineDownloadRowSnapshot(id: "fixture-download-\(index)", attemptID: nil,
                                           title: row.0, subtitle: "2026 · 1h 59m",
                                           qualityText: "Original", status: row.1,
                                           routeBadge: .original, artwork: nil,
                                           showBackendBadge: false, backendName: "Plex",
                                           errorMessage: nil, displayProgress: row.2,
                                           statusCaption: row.3, isRetrying: false)
            },
            queueToolbarAction: nil, isQueuePaused: false, aggregateStats: .empty)
    }()
}
#endif
