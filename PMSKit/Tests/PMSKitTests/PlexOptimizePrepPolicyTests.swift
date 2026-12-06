import Foundation
import Testing
@testable import PMSKit

struct PlexOptimizePrepPolicyTests {
    @Test func unavailableIsNeverAbsence() {
        #expect(PlexOptimizePrepPolicy.queueLookup(inspected: false, matchingItemPresent: false) == .unavailable)
        #expect(PlexOptimizePrepPolicy.queueLookup(inspected: true, matchingItemPresent: false) == .inspectedAbsent)
        #expect(PlexOptimizePrepPolicy.queueLookup(inspected: true, matchingItemPresent: true) == .present)
        for dispatchedAt: Double? in [nil, 1] {
            #expect(PlexOptimizePrepPolicy.action(queue: .unavailable, metadataInspected: true,
                                                 dispatchedAt: dispatchedAt, now: 1_000) == .keepInspecting)
        }
    }

    @Test func createGraceSurvivesRepeatedInspectionAndRelaunch() throws {
        var metadata = OfflineMetadata(ratingKey: "item", title: "Fixture", type: "movie")
        metadata.plexOptimizeCreateDispatchedAtEpochSeconds = 100
        let relaunched = try JSONDecoder().decode(OfflineMetadata.self, from: JSONEncoder().encode(metadata))
        for now in [100.0, 150, 279.9] {
            #expect(PlexOptimizePrepPolicy.action(queue: .inspectedAbsent, metadataInspected: true,
                                                 dispatchedAt: relaunched.plexOptimizeCreateDispatchedAtEpochSeconds,
                                                 now: now) == .keepInspecting)
        }
        #expect(PlexOptimizePrepPolicy.action(queue: .inspectedAbsent, metadataInspected: true,
                                             dispatchedAt: 100, now: 280) == .failMissingCreate)
    }

    @Test func createAndFailureRequireSuccessfulMetadataInspection() {
        #expect(PlexOptimizePrepPolicy.action(queue: .inspectedAbsent, metadataInspected: true,
                                             dispatchedAt: nil, now: 500) == .create)
        for dispatchedAt: Double? in [nil, 1] {
            #expect(PlexOptimizePrepPolicy.action(queue: .inspectedAbsent, metadataInspected: false,
                                                 dispatchedAt: dispatchedAt, now: 500) == .keepInspecting)
            #expect(PlexOptimizePrepPolicy.action(queue: .present, metadataInspected: true,
                                                 dispatchedAt: dispatchedAt, now: 500) == .keepInspecting)
        }
    }

    @Test func adoptionKeepsSourceExclusionTierAndPlayability() {
        let source = Part(id: 1, key: "/source", file: "/fixture/source.mkv", container: "mkv")
        let chosen = Part(id: 2, key: "/chosen", file: "/fixture/Plex Versions/chosen.mp4", container: "mp4")
        let low = Part(id: 3, key: "/low", file: "/fixture/Plex Versions/low.mp4", container: "mp4")
        let incompatible = Part(id: 4, key: "/incompatible", file: "/fixture/Plex Versions/incompatible.mkv", container: "mkv")
        let media = [Media(id: 1, width: 1920, height: 1080, part: [source]),
                     Media(id: 2, width: 1280, height: 720, part: [low]),
                     Media(id: 3, width: 1920, height: 1080, part: [incompatible]),
                     Media(id: 4, width: 1920, height: 1080, part: [chosen])]
        #expect(PlexOptimizePrepPolicy.candidate(from: media, baselinePartIDs: [1],
                                                targetName: "1080p", sourceHeight: 1080)?.id == 2)
        #expect(PlexOptimizePrepPolicy.candidate(from: media, baselinePartIDs: [1, 2],
                                                targetName: "1080p", sourceHeight: 1080) == nil)
    }

    /// Field case: Plex rendered our own 1080p "10 Mbps" job at 16,153 kbps (its optimizer treats
    /// maxVideoBitrate loosely). The tier matcher's 11,768 kbps ceiling rejected it, so the poll
    /// failed with "could not locate the resulting version" and a duplicate render was queued.
    /// Plex names the output folder after the queue item id, which proves ownership.
    @Test func ownJobFolderAdoptsOvershootingRenderThatTierMatchRejects() {
        let source = Part(id: 48324, key: "/source",
                          file: "/data/movies/Film (2025)/Film (2025) Remux-2160p.mkv", container: "mkv")
        let rendered = Part(id: 56619, key: "/rendered",
                            file: "/data/movies/Film (2025)/Plex Versions/Custom_ Universal TV 4964/Film (2025).mp4",
                            container: "mp4")
        let media = [Media(id: 48324, bitrate: 62649, width: 3840, height: 2160, part: [source]),
                     Media(id: 56619, bitrate: 16153, width: 1920, height: 1080, part: [rendered])]
        // Without the job id the tier matcher rejects it (the reported bug).
        #expect(PlexOptimizePrepPolicy.candidate(from: media, baselinePartIDs: [48324],
                                                targetName: "1080p 10 Mbps", sourceHeight: 2160) == nil)
        // With our queue item id the render is adopted.
        #expect(PlexOptimizePrepPolicy.candidate(from: media, baselinePartIDs: [48324],
                                                targetName: "1080p 10 Mbps", sourceHeight: 2160,
                                                ownJobID: 4964)?.id == 56619)
        // Another job's folder (e.g. 4965, or 49640) never counts as ours.
        #expect(PlexOptimizePrepPolicy.candidate(from: media, baselinePartIDs: [48324],
                                                targetName: "1080p 10 Mbps", sourceHeight: 2160,
                                                ownJobID: 4965) == nil)
        #expect(PlexOptimizePrepPolicy.candidate(from: media, baselinePartIDs: [48324],
                                                targetName: "1080p 10 Mbps", sourceHeight: 2160,
                                                ownJobID: 964) == nil)
        // Baseline exclusion and local playability still apply to the own-job lane.
        #expect(PlexOptimizePrepPolicy.candidate(from: media, baselinePartIDs: [48324, 56619],
                                                targetName: "1080p 10 Mbps", sourceHeight: 2160,
                                                ownJobID: 4964) == nil)
        let mkvRender = Part(id: 7, key: "/mkv",
                             file: "/data/movies/Film (2025)/Plex Versions/Custom_ Universal TV 4964/Film (2025).mkv",
                             container: "mkv")
        #expect(PlexOptimizePrepPolicy.candidate(from: [Media(id: 7, width: 1920, height: 1080, part: [mkvRender])],
                                                baselinePartIDs: [48324], targetName: "1080p 10 Mbps",
                                                sourceHeight: 2160, ownJobID: 4964) == nil)
    }

    @Test func ownJobFolderRequiresPlexVersionsParent() {
        #expect(OptimizedVersionMatch.isOwnJobPart(
            Part(id: 1, key: "/k", file: "/m/Film/Plex Versions/Optimized for TV 12/Film.mp4"), jobID: 12))
        #expect(OptimizedVersionMatch.isOwnJobPart(
            Part(id: 1, key: "/k", file: "C:\\Media\\Film\\Plex Versions\\Custom_ Universal TV 12\\Film.mp4"), jobID: 12))
        #expect(!OptimizedVersionMatch.isOwnJobPart(
            Part(id: 1, key: "/k", file: "/m/Film/Extras 12/Film.mp4"), jobID: 12))
        #expect(!OptimizedVersionMatch.isOwnJobPart(
            Part(id: 1, key: "/k", file: "/m/Film/Plex Versions/Custom_ Universal TV 112/Film.mp4"), jobID: 12))
        #expect(!OptimizedVersionMatch.isOwnJobPart(Part(id: 1, key: "/k", file: nil), jobID: 12))
    }

    @Test func embyPollerEndCannotRemoveSuccessor() {
        var tracker = ServerPrepAttemptTracker()
        let key = DownloadAttemptKey(ratingKey: "emby:item", attemptID: DownloadAttemptID(uuid: UUID()))
        let old = tracker.beginEmbyConvertPoller(for: key)!
        let duplicate = tracker.beginEmbyConvertPoller(for: key)
        #expect(duplicate == nil)
        tracker.releaseAll(for: key)
        let current = tracker.beginEmbyConvertPoller(for: key)!
        let staleEnd = tracker.endEmbyConvertPoller(for: key, id: old)
        #expect(!staleEnd)
        #expect(tracker.isCurrentEmbyConvertAttempt(for: key, id: current))
        let currentEnd = tracker.endEmbyConvertPoller(for: key, id: current)
        #expect(currentEnd)
    }
}
