import Testing
@testable import PMSKit

@Suite("Offline download file inventory")
struct OfflineDownloadFileInventoryTests {

    @Test("referenced paths include main media side assets subtitles and resume blobs")
    func referencedPathsIncludeKnownAssets() {
        let metadata = OfflineMetadata(
            ratingKey: "plex:1",
            title: "Episode",
            type: "episode",
            posterRelativePath: "plex_1.poster.jpg",
            plexBIFRelativePath: "plex_1.plex-sd.bif",
            embyBIFRelativePath: "plex_1.emby.bif",
            jellyfinTrickPlayPlaylistRelativePath: "plex_1.jf-trickplay.m3u8",
            jellyfinTrickPlayTileRelativePaths: ["plex_1.jf-trickplay-0.jpg"],
            chapterImageRelativePaths: [0: "plex_1.chapter-0.jpg"],
            offlineTextSubtitles: [
                OfflineTextSubtitleTrack(id: 1, displayName: "English", language: "en",
                                         codec: "vtt", relativePath: "plex_1.sub-1.vtt")
            ],
            resumeDataRelativePath: "plex_1.resume",
            heldRangeSegments: [
                OfflineHeldRangeSegment(offset: 1_024, length: 512,
                                        relativePath: "plex_1.range-held-1024-abc")
            ]
        )

        let paths = OfflineDownloadFileInventory.referencedRelativePaths(
            mainRelativePaths: ["plex_1.mp4"],
            metadata: [metadata]
        )

        #expect(paths == [
            "plex_1.mp4",
            "plex_1.poster.jpg",
            "plex_1.plex-sd.bif",
            "plex_1.emby.bif",
            "plex_1.jf-trickplay.m3u8",
            "plex_1.jf-trickplay-0.jpg",
            "plex_1.chapter-0.jpg",
            "plex_1.sub-1.vtt",
            "plex_1.resume",
            "plex_1.range-held-1024-abc",
        ])
    }

    @Test("audit reports directory referenced and orphan candidate bytes")
    func auditReportsOrphanCandidates() {
        let files = [
            OfflineDownloadFileSnapshot(relativePath: "index.json", byteCount: 50),
            OfflineDownloadFileSnapshot(relativePath: "plex_1.mp4", byteCount: 1_000),
            OfflineDownloadFileSnapshot(relativePath: "plex_1.poster.jpg", byteCount: 100),
            OfflineDownloadFileSnapshot(relativePath: "plex_2.poster.jpg", byteCount: 200),
            OfflineDownloadFileSnapshot(relativePath: "tmp-random", byteCount: 300),
        ]

        let audit = OfflineDownloadFileInventory.audit(
            directoryFiles: files,
            referencedRelativePaths: ["plex_1.mp4", "plex_1.poster.jpg"]
        )

        #expect(audit.referencedBytes == 1_100)
        #expect(audit.directoryBytes == 1_650)
        #expect(audit.unreferencedBytes == 550)
        #expect(audit.orphanCandidates == [
            OfflineDownloadFileSnapshot(relativePath: "plex_2.poster.jpg", byteCount: 200)
        ])
    }

    @Test("in flight files and unsafe paths are not orphan candidates")
    func inFlightAndUnsafePathsAreNotCandidates() {
        let files = [
            OfflineDownloadFileSnapshot(relativePath: "plex_1.mp4", byteCount: 1_000),
            OfflineDownloadFileSnapshot(relativePath: "../escape.mp4", byteCount: 1_000),
            OfflineDownloadFileSnapshot(relativePath: "nested/file.mp4", byteCount: 1_000),
            OfflineDownloadFileSnapshot(relativePath: "unowned.tmp", byteCount: 1_000),
        ]

        let audit = OfflineDownloadFileInventory.audit(directoryFiles: files,
                                                       referencedRelativePaths: [],
                                                       inFlightRelativePaths: ["plex_1.mp4"])

        #expect(audit.orphanCandidates.isEmpty)
        #expect(OfflineDownloadFileInventory.isLabstreamOwnedDownloadFilename("plex_1.resume"))
        #expect(OfflineDownloadFileInventory.isLabstreamOwnedDownloadFilename("emby_1.emby.bif"))
        #expect(OfflineDownloadFileInventory.isLabstreamOwnedDownloadFilename("plex_1.sub-2.srt"))
        #expect(OfflineDownloadFileInventory.isLabstreamOwnedDownloadFilename("plex_1.range-held-1024-abc"))
        #expect(!OfflineDownloadFileInventory.isLabstreamOwnedDownloadFilename("index.json"))
        #expect(!OfflineDownloadFileInventory.isLabstreamOwnedDownloadFilename("../escape.mp4"))
        #expect(!OfflineDownloadFileInventory.isLabstreamOwnedDownloadFilename("unowned.tmp"))
    }
    @Test("P6-pin-12: existing hidden attempt staging grammar is recognized")
    func p6HiddenStagingGrammar() {
        let path = ".attempt-stage-v1-" + String(repeating: "a", count: 64) + ".stage"
        #expect(OfflineDownloadFileInventory.isLabstreamOwnedDownloadFilename(path))

        #expect(!OfflineDownloadFileInventory.isLabstreamOwnedDownloadFilename(".index.json.commit-fixture"))
        #expect(!OfflineDownloadFileInventory.isLabstreamOwnedDownloadFilename("foreign.bin"))
    }

    @Test("existing generation resume and checkpoint temp grammar is accounted for")
    func generationAndTemporaryGrammar() {
        let generation = "fixture.resume-" + String(repeating: "a", count: 24) + "-00000000-0000-0000-0000-000000000001"
        let temporary = "." + generation + ".commit-00000000-0000-0000-0000-000000000002"
        let checkpoint = "..attempt-stage-v1-" + String(repeating: "b", count: 64) + ".stage.checkpoint-00000000-0000-0000-0000-000000000003"
        #expect(OfflineDownloadFileInventory.isLabstreamOwnedDownloadFilename(generation))
        #expect(OfflineDownloadFileInventory.isLabstreamOwnedDownloadFilename(checkpoint))
        #expect(OfflineDownloadFileInventory.isInfrastructureFilename(temporary))
        #expect(!OfflineDownloadFileInventory.isInfrastructureFilename(generation))
        #expect(!OfflineDownloadFileInventory.isInfrastructureFilename(checkpoint))
        let audit = OfflineDownloadFileInventory.audit(directoryFiles: [
            .init(relativePath: generation, byteCount: 3), .init(relativePath: temporary, byteCount: 2),
            .init(relativePath: checkpoint, byteCount: 1)], referencedRelativePaths: [])
        #expect(audit.directoryBytes == 6)
        #expect(audit.unreferencedBytes == 6)
        #expect(audit.orphanCandidateBytes == 4)
        #expect(Set(audit.orphanCandidates.map(\.relativePath)) == [generation, checkpoint])
    }

}
