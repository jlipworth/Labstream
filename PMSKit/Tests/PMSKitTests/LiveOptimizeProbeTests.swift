import Testing
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import PMSKit

/// Phase 0 — LIVE optimize/background-processing DISCOVERY probe (offline-download
/// redesign). OPT-IN: runs only when PLEX_LIVE_* env vars are present, otherwise a no-op,
/// so plain `swift test` and CI stay hermetic and no secret is committed.
///
/// PURPOSE: discover the server-specific Media Optimizer contract that cannot be reached
/// from CI — the background-processing playlist key, the real target tag IDs, the POST
/// grammar PMS accepts, how a finished optimized Part appears, and that a static part's
/// `?download=1` carries a real Content-Length. It only LOGS (`>>> LIVE` lines); it does not
/// assert a contract, because the contract is exactly what we're discovering.
///
/// Run it (creds live in a gitignored env file — reuse scripts/plex-live.env):
///   ./scripts/live-optimize-probe.sh
/// or directly:
///   set -a; source scripts/plex-live.env; set +a
///   cd PMSKit && swift test --filter LiveOptimizeProbe
///
/// Faithful to the app: requests go through `URLSession.shared.data(for:)` exactly like
/// `PlexClient.send`, so the wire shape matches the visionOS app.
struct LiveOptimizeProbeTests {
    /// Send + dump status, headers of interest, and raw body. The raw body carries real media
    /// titles/paths, so it is scrubbed through `LiveProbeConfig.redact` before logging (public repo).
    /// Returns (body, status) or nil on a transport error.
    @discardableResult
    private func dump(_ label: String, _ req: PlexRequest, _ cfg: LiveProbeConfig) async -> (Data, Int)? {
        do {
            let (data, response) = try await URLSession.shared.data(for: req.urlRequest())
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? -1
            let contentLength = http?.value(forHTTPHeaderField: "Content-Length") ?? "nil"
            let rawBody = String(data: data, encoding: .utf8) ?? "<\(data.count) bytes, non-utf8>"
            let body = cfg.redact(rawBody)
            print("""
            >>> LIVE [\(label)] HTTP \(status), Content-Length=\(contentLength), \(data.count) bytes
            >>> LIVE [\(label)] body:
            \(body)
            >>> LIVE [\(label)] end body
            """)
            return (data, status)
        } catch {
            print(">>> LIVE [\(label)] ERROR: \(error)")
            return nil
        }
    }

    @Test func liveOptimizeDiscoveryDump() async throws {
        guard let cfg = LiveProbeConfig(), let metadataKey = cfg.metadataKey else {
            print(">>> LIVE skipped: set PLEX_LIVE_SERVER / PLEX_LIVE_TOKEN / PLEX_LIVE_METADATA_KEY to run.")
            return
        }
        let title = cfg.envString("PLEX_LIVE_TITLE") ?? "Labstream Probe Optimize"

        // 1. Background-processing playlist: GET /playlists?type=42 → read its `key`.
        await dump("playlists.type42",
                   cfg.plexRequest(path: "/playlists", query: [.init(name: "type", value: "42")]), cfg)

        // 2. Server's real media-processing targets (name + targetTagID). The exact path is
        //    what we're confirming; try the best-known endpoint and log whatever comes back.
        await dump("mediaProcessingTargets", cfg.plexRequest(path: "/media/processing/targets"), cfg)

        // 3. Item metadata BEFORE optimize — snapshot existing Media/Part ids. This is a
        //    deterministic authenticated GET: assert it succeeds so the probe fails loudly on an
        //    unreachable server / bad token instead of "passing" green. (The experimental optimize
        //    POSTs below stay logged-only — discovering their accepted shape is the point.)
        let before = await dump("metadata.before", cfg.plexRequest(path: metadataKey), cfg)
        #expect(before?.1 == 200, "metadata.before expected HTTP 200, got \(before?.1.description ?? "transport error")")

        // 4. Attempt to enqueue an optimize via the playlist `items` grammar. We POST to the
        //    conventional background-processing items path; READ THE STATUS/BODY to learn the
        //    accepted shape. (If step 1 reported a different `key`, re-run with that path.)
        let optimizeItems: [URLQueryItem] = [
            .init(name: "Item[type]", value: "42"),
            .init(name: "Item[title]", value: title),
            .init(name: "Item[target]", value: "Optimized for TV"),
            // targetTagID is SERVER-SPECIFIC — substitute the id from step 2 when re-running.
            .init(name: "Item[targetTagID]", value: "2"),
            .init(name: "Item[Location][uri]",
                  value: "server://\(cfg.identity.clientIdentifier)/com.plexapp.plugins.library\(metadataKey)"),
            .init(name: "Item[MediaSettings][videoQuality]", value: "100"),
            .init(name: "Item[MediaSettings][maxVideoBitrate]", value: "8000"),
            .init(name: "Item[MediaSettings][videoResolution]", value: "1920x1080"),
        ]
        await dump("optimize.post",
                   cfg.plexRequest(path: "/playlists/items", method: "POST", query: optimizeItems), cfg)

        // 5. Item metadata AFTER optimize — show how the new optimized Media/Part appears
        //    (diff its ids against step 3). May need a delay before the part materializes.
        await dump("metadata.after", cfg.plexRequest(path: metadataKey), cfg)

        // 6. Static-part Content-Length: HEAD the FIRST existing part with ?download=1 and
        //    confirm a real Content-Length (proves the static-file download premise).
        if let (data, _) = await dump("metadata.forParts", cfg.plexRequest(path: metadataKey), cfg),
           let decoded = try? JSONDecoder().decode(MetadataResponse.self, from: data),
           let partKey = decoded.mediaContainer.metadata.first?.media?.first?.part.first?.key {
            let headReq = cfg.plexRequest(
                path: partKey,
                method: "HEAD",
                query: [.init(name: "download", value: "1"),
                        .init(name: "X-Plex-Token", value: cfg.token)])
            await dump("part.download.head", headReq, cfg)
        }

        print(">>> LIVE optimize discovery complete — read the lines above for the contract.")
    }
}
