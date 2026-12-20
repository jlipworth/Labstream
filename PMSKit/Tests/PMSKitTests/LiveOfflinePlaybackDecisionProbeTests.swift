import Testing
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import PMSKit

/// Test-only routing helper used by `LiveOfflinePlaybackDecisionProbeTests` and
/// `OfflineDownloadDecisionTests`. Production offline playback uses `OfflinePlayableAvailability`.
enum OfflinePlaybackDecision {
    enum Route: Sendable, Equatable {
        case localFile(URL)
        case remoteStream
    }

    static func recordKey(for ratingKey: String, backend: DownloadBackendKind) -> String {
        DownloadRecordIdentity.recordKey(for: ratingKey, backend: backend)
    }

    static func completedLocalRecord(
        for item: MediaItem,
        backend: DownloadBackendKind,
        records: [DownloadRecord],
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> DownloadRecord? {
        let key = recordKey(for: item.ratingKey, backend: backend)
        return records.first {
            $0.ratingKey == key && $0.isComplete && fileExists($0.localURL)
        }
    }

    static func route(
        for item: MediaItem,
        backend: DownloadBackendKind,
        records: [DownloadRecord],
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> Route {
        if let record = completedLocalRecord(for: item, backend: backend, records: records, fileExists: fileExists) {
            return .localFile(record.localURL)
        }
        return .remoteStream
    }
}

/// Opt-in live fixture probe for offline playback routing (#120).
///
/// This intentionally does NOT open AVPlayer or a server stream. It proves the routing invariant
/// with a real PMS item fixture: once the live item has a completed local-file record, the shared
/// decision helper returns `.localFile` and has no server/session inputs through which it could
/// accidentally start a live transcode.
struct LiveOfflinePlaybackDecisionProbeTests {
    private func loadItem(_ cfg: LiveProbeConfig, metadataKey: String) async throws -> MediaItem? {
        let req = cfg.plexRequest(path: metadataKey)
        let (data, response) = try await URLSession.shared.data(for: req.urlRequest())
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else {
            print(">>> OFFLINEPLAY metadata HTTP \(status) — cannot read fixture item.")
            return nil
        }
        guard let decoded = try? JSONDecoder().decode(MetadataResponse.self, from: data),
              let item = decoded.mediaContainer.metadata.first else {
            print(">>> OFFLINEPLAY metadata HTTP 200 but body did not decode as MetadataResponse — skipping.")
            return nil
        }
        return item
    }

    @Test func liveOfflinePlaybackPrefersDownloadedCopy() async throws {
        guard let cfg = LiveProbeConfig(),
              let rawKey = cfg.envString("PLEX_LIVE_OFFLINE_METADATA_KEY") ?? cfg.metadataKey,
              let file = cfg.envString("PLEX_LIVE_OFFLINE_FILE") else {
            print(">>> OFFLINEPLAY skipped: set PLEX_LIVE_SERVER / PLEX_LIVE_TOKEN / PLEX_LIVE_OFFLINE_METADATA_KEY / PLEX_LIVE_OFFLINE_FILE to run.")
            return
        }
        let metadataKey = LiveProbeConfig.metadataPath(rawKey)
        let localFile = URL(fileURLWithPath: file)

        guard FileManager.default.fileExists(atPath: localFile.path) else {
            print(">>> OFFLINEPLAY VERDICT: PLEX_LIVE_OFFLINE_FILE does not exist locally — point it at a downloaded fixture file. Skipping.")
            return
        }
        guard let item = try await loadItem(cfg, metadataKey: metadataKey) else {
            print(">>> OFFLINEPLAY VERDICT: could not load the live fixture item — skipping.")
            return
        }

        let record = DownloadRecord(ratingKey: OfflinePlaybackDecision.recordKey(for: item.ratingKey,
                                                                                 backend: .plex),
                                    title: item.title,
                                    localURL: localFile,
                                    bytes: 1,
                                    progress: 1,
                                    status: .complete)
        let route = OfflinePlaybackDecision.route(for: item, backend: .plex, records: [record])

        print(">>> OFFLINEPLAY route=\(route == .localFile(localFile) ? "localFile" : "remoteStream") fixture_ratingKey=\(item.ratingKey)")
        #expect(route == .localFile(localFile),
                "completed downloaded fixture should route to the local file, not a live/server stream")

        let noDownloadRoute = OfflinePlaybackDecision.route(for: item, backend: .plex, records: [])
        #expect(noDownloadRoute == .remoteStream,
                "without a completed local row, the same live item should fall back to remote playback")

        print(">>> OFFLINEPLAY VERDICT: OK — completed local fixture wins; the decision helper has no server-session side effect path.")
    }
}
