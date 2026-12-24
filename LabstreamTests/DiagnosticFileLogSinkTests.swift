import Foundation
import PMSKit
import Testing
import XCTest
@testable import Labstream

@Suite("Buffered diagnostic file sink")
struct DiagnosticFileLogSinkTests {
    @Test
    func bestEffortEventsStayBufferedUntilExplicitLifecycleFlush() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("diagnostic-buffer-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = DiagnosticFileLogSink(
            maxBytes: 64_000,
            archiveCount: 1,
            flushInterval: 60,
            flushByteThreshold: 64_000,
            directoryURL: directory
        )

        sink.append(DiagnosticEvent(category: .downloads, name: "buffered"))
        sink.flush()

        let file = directory.appendingPathComponent("app-diagnostics.jsonl")
        let contents = try String(contentsOf: file, encoding: .utf8)
        #expect(contents.contains("buffered"))
    }

    @Test
    func clearDiscardsQueuedEventsAndCannotResurrectThem() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("diagnostic-clear-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = DiagnosticFileLogSink(
            flushInterval: 0.01,
            flushByteThreshold: 64_000,
            directoryURL: directory
        )

        sink.append(DiagnosticEvent(category: .downloads, name: "discarded"))
        sink.clear()
        Thread.sleep(forTimeInterval: 0.03)
        sink.flush()

        #expect(!FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("app-diagnostics.jsonl").path
        ))
    }

    @Test
    func lifecycleFlushRotatesBeforeCrossingTheLiveFileBound() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("diagnostic-cross-boundary-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let live = directory.appendingPathComponent("app-diagnostics.jsonl")
        try Data(repeating: 1, count: 63_990).write(to: live)
        let sink = DiagnosticFileLogSink(
            maxBytes: 64_000,
            archiveCount: 1,
            flushInterval: 60,
            flushByteThreshold: 64_000,
            directoryURL: directory)

        sink.append(DiagnosticEvent(category: .downloads, name: "crosses-boundary"))
        sink.flush()

        let liveBytes = try #require(
            FileManager.default.attributesOfItem(atPath: live.path)[.size] as? NSNumber)
            .uint64Value
        #expect(liveBytes <= 64_000)
        #expect(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("app-diagnostics.jsonl.1").path))
    }

    @Test
    func snapshotReturnsArchivesOldestFirstIncludingBufferedEvents() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("diagnostic-snapshot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("oldest\n".utf8).write(to: directory.appendingPathComponent("app-diagnostics.jsonl.2"))
        try Data("older\n".utf8).write(to: directory.appendingPathComponent("app-diagnostics.jsonl.1"))
        try Data("live\n".utf8).write(to: directory.appendingPathComponent("app-diagnostics.jsonl"))
        let sink = DiagnosticFileLogSink(
            archiveCount: 3,
            flushInterval: 60,
            flushByteThreshold: 64_000,
            directoryURL: directory)

        sink.append(DiagnosticEvent(category: .playback, name: "still-buffered"))
        let lines = String(decoding: sink.snapshot(), as: UTF8.self)
            .split(separator: "\n").map(String.init)

        #expect(lines.count == 4)
        #expect(Array(lines.prefix(3)) == ["oldest", "older", "live"])
        #expect(lines.last?.contains("still-buffered") == true)
    }

    @Test
    func snapshotIsEmptyWhenNothingWasRecorded() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("diagnostic-empty-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(DiagnosticFileLogSink(directoryURL: directory).snapshot().isEmpty)
    }

    @Test
    func multiLineBatchFlushRotatesAcrossBoundariesInFIFOOrder() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("diagnostic-batch-rotate-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let maxBytes: UInt64 = 64_000
        let sink = DiagnosticFileLogSink(
            maxBytes: maxBytes,
            archiveCount: 2,
            flushInterval: 60,
            flushByteThreshold: 512_000,
            directoryURL: directory
        )

        let pad = String(repeating: "a", count: 220)
        var expectedLines: [String] = []
        let encoder = DiagnosticEvent.makeJSONEncoder()
        for seq in 0..<450 {
            let event = DiagnosticEvent(
                timestamp: Date(timeIntervalSince1970: 1_700_000_000 + Double(seq)),
                category: .playback,
                name: "batch.event",
                fields: ["seq": .int(seq), "pad": .string(pad)]
            )
            expectedLines.append(event.jsonLine(using: encoder))
            sink.append(event)
        }
        sink.flush()

        let live = directory.appendingPathComponent("app-diagnostics.jsonl")
        let archive1 = directory.appendingPathComponent("app-diagnostics.jsonl.1")
        let archive2 = directory.appendingPathComponent("app-diagnostics.jsonl.2")
        for url in [live, archive1, archive2] {
            #expect(FileManager.default.fileExists(atPath: url.path))
            let size = try #require(
                FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
            ).uint64Value
            #expect(size > 0 && size <= maxBytes)
        }

        let snapshotLines = String(decoding: sink.snapshot(), as: UTF8.self)
            .split(separator: "\n")
            .map(String.init)
        #expect(!snapshotLines.isEmpty)
        #expect(snapshotLines.count <= expectedLines.count)
        // Snapshot must match the exact newest suffix of expected JSON lines in FIFO order.
        #expect(snapshotLines == Array(expectedLines.suffix(snapshotLines.count)))
    }

    @Test
    func externalDirectoryRemovalRecoversOnNextFlush() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("diagnostic-dir-removed-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = DiagnosticFileLogSink(
            maxBytes: 64_000,
            archiveCount: 1,
            flushInterval: 60,
            flushByteThreshold: 64_000,
            directoryURL: directory
        )

        sink.append(DiagnosticEvent(category: .downloads, name: "before.removal"))
        sink.flush()
        let live = directory.appendingPathComponent("app-diagnostics.jsonl")
        #expect(FileManager.default.fileExists(atPath: live.path))

        try FileManager.default.removeItem(at: directory)
        #expect(!FileManager.default.fileExists(atPath: directory.path))

        sink.append(DiagnosticEvent(category: .downloads, name: "after.removal"))
        sink.flush()

        let contents = try String(contentsOf: live, encoding: .utf8)
        #expect(contents.contains("after.removal"))
        #expect(!contents.contains("before.removal"))
    }

    @Test
    func oversizedEventIsSkippedWithoutCorruptingNeighboringBatchedLines() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("diagnostic-oversized-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = DiagnosticFileLogSink(
            maxBytes: 64_000,
            archiveCount: 1,
            flushInterval: 60,
            flushByteThreshold: 512_000,
            directoryURL: directory
        )

        sink.append(DiagnosticEvent(category: .playback, name: "first.normal"))
        sink.append(DiagnosticEvent(
            category: .playback,
            name: "too.big",
            fields: ["blob": .string(String(repeating: "x", count: 70_000))]
        ))
        sink.append(DiagnosticEvent(category: .playback, name: "second.normal"))
        sink.flush()

        let lines = String(decoding: sink.snapshot(), as: UTF8.self)
            .split(separator: "\n")
            .map(String.init)
        #expect(lines.count == 2)
        #expect(lines[0].contains("first.normal"))
        #expect(lines[1].contains("second.normal"))
    }

    @Test
    func externalLiveFileDeletionBetweenFlushesPreservesArchivesWithoutSpuriousRotation() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("diagnostic-live-deleted-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let live = directory.appendingPathComponent("app-diagnostics.jsonl")
        let archive1 = directory.appendingPathComponent("app-diagnostics.jsonl.1")
        let archive2 = directory.appendingPathComponent("app-diagnostics.jsonl.2")
        try Data("archive-one\n".utf8).write(to: archive1)
        try Data("archive-two\n".utf8).write(to: archive2)
        try Data(repeating: UInt8(ascii: "x"), count: 63_800).write(to: live)

        let sink = DiagnosticFileLogSink(
            maxBytes: 64_000,
            archiveCount: 2,
            flushInterval: 60,
            flushByteThreshold: 64_000,
            directoryURL: directory
        )

        // Flush once so the live file sits just below maxBytes.
        sink.append(DiagnosticEvent(category: .playback, name: "initial.near.limit"))
        sink.flush()
        #expect(try String(contentsOf: archive1, encoding: .utf8) == "archive-one\n")
        #expect(try String(contentsOf: archive2, encoding: .utf8) == "archive-two\n")

        // Delete ONLY the live file externally; next flush must stat 0 bytes and NOT rotate archives.
        try FileManager.default.removeItem(at: live)
        sink.append(DiagnosticEvent(
            category: .playback,
            name: "after.external.delete",
            fields: ["pad": .string(String(repeating: "d", count: 300))]
        ))
        sink.flush()

        #expect(try String(contentsOf: archive1, encoding: .utf8) == "archive-one\n")
        #expect(try String(contentsOf: archive2, encoding: .utf8) == "archive-two\n")
        let liveContents = try String(contentsOf: live, encoding: .utf8)
        #expect(liveContents.contains("after.external.delete"))
    }

    @Test
    func externalLiveFileTruncationBetweenFlushesPreservesArchivesWithoutSpuriousRotation() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("diagnostic-live-truncated-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let live = directory.appendingPathComponent("app-diagnostics.jsonl")
        let archive1 = directory.appendingPathComponent("app-diagnostics.jsonl.1")
        let archive2 = directory.appendingPathComponent("app-diagnostics.jsonl.2")
        try Data("archive-one\n".utf8).write(to: archive1)
        try Data("archive-two\n".utf8).write(to: archive2)
        try Data(repeating: UInt8(ascii: "x"), count: 63_800).write(to: live)

        let sink = DiagnosticFileLogSink(
            maxBytes: 64_000,
            archiveCount: 2,
            flushInterval: 60,
            flushByteThreshold: 64_000,
            directoryURL: directory
        )

        sink.append(DiagnosticEvent(category: .playback, name: "before.truncate"))
        sink.flush()

        // Externally truncate the live file down to 32 bytes; next flush must NOT rotate archives.
        try Data(repeating: UInt8(ascii: "t"), count: 32).write(to: live)
        sink.append(DiagnosticEvent(
            category: .playback,
            name: "after.external.truncate",
            fields: ["pad": .string(String(repeating: "p", count: 300))]
        ))
        sink.flush()

        #expect(try String(contentsOf: archive1, encoding: .utf8) == "archive-one\n")
        #expect(try String(contentsOf: archive2, encoding: .utf8) == "archive-two\n")
        let liveContents = try String(contentsOf: live, encoding: .utf8)
        #expect(liveContents.hasPrefix(String(repeating: "t", count: 32)))
        #expect(liveContents.contains("after.external.truncate"))
    }

    @Test
    func externalLiveFileGrowthBetweenFlushesRotatesBeforeExceedingMaxBytes() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("diagnostic-live-growth-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let live = directory.appendingPathComponent("app-diagnostics.jsonl")
        let archive1 = directory.appendingPathComponent("app-diagnostics.jsonl.1")
        let archive2 = directory.appendingPathComponent("app-diagnostics.jsonl.2")
        try Data("older-archive\n".utf8).write(to: archive1)

        let sink = DiagnosticFileLogSink(
            maxBytes: 64_000,
            archiveCount: 2,
            flushInterval: 60,
            flushByteThreshold: 64_000,
            directoryURL: directory
        )

        // First flush leaves the live file small (~100 bytes).
        sink.append(DiagnosticEvent(category: .playback, name: "small.initial"))
        sink.flush()

        // Externally enlarge the live file near maxBytes; next flush must stat and rotate first.
        let grownPayload = Data(repeating: UInt8(ascii: "g"), count: 63_950)
        try grownPayload.write(to: live)
        sink.append(DiagnosticEvent(category: .playback, name: "after.external.growth"))
        sink.flush()

        let liveSize = try #require(
            FileManager.default.attributesOfItem(atPath: live.path)[.size] as? NSNumber
        ).uint64Value
        #expect(liveSize <= 64_000)
        #expect(try String(contentsOf: live, encoding: .utf8).contains("after.external.growth"))
        #expect(try Data(contentsOf: archive1) == grownPayload)
        #expect(try String(contentsOf: archive2, encoding: .utf8) == "older-archive\n")
    }
}

#if !os(tvOS)
@Suite("MetricKit diagnostics cache")
struct MetricKitDiagnosticsCacheTests {
    @Test
    func cachesDecodedSummariesAndStaysCoherentAcrossMultipleInstances() throws {
        let testDefaults = TestUserDefaults()
        let first = MetricKitDiagnostics(defaults: testDefaults.defaults)
        let second = MetricKitDiagnostics(defaults: testDefaults.defaults)

        #expect(first.storedSummaries().isEmpty)
        #expect(second.storedSummaries().isEmpty)
        #expect(first.decodeCountForTesting == 0)
        #expect(second.decodeCountForTesting == 0)

        // Seed UserDefaults directly and verify the first read decodes once, then repeats hit cache.
        let seeded = MetricKitDiagnosticSummary(
            kind: .hang,
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            headline: "hang ~2-5s",
            topFrames: ["Labstream +0x10"]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        testDefaults.defaults.set(try encoder.encode([seeded]), forKey: "metricKitDiagnosticSummaries")

        #expect(first.storedSummaries() == [seeded])
        #expect(first.decodeCountForTesting == 1)
        #expect(first.storedSummaries() == [seeded])
        #expect(first.storedSummaries() == [seeded])
        #expect(first.decodeCountForTesting == 1, "repeated reads on unchanged data must serve from cache")

        // Second instance also observes the persisted summary coherently without manual invalidation.
        #expect(second.storedSummaries() == [seeded])
        #expect(second.decodeCountForTesting == 1)

        // Delivering a new payload via `first` immediately updates `first` AND stays coherent for `second`.
        first.recordInputs([
            MetricKitDiagnosticInput(
                kind: .crash,
                date: Date(timeIntervalSince1970: 1_700_000_100),
                exceptionType: "EXC_BAD_ACCESS",
                signal: "SIGSEGV"
            )
        ])
        let updated = first.storedSummaries()
        #expect(updated.count == 2)
        #expect(updated.last?.kind == .crash)
        #expect(first.decodeCountForTesting == 1, "writer updates its own cache without re-decoding")

        #expect(second.storedSummaries() == updated)
        #expect(second.decodeCountForTesting == 2)
        #expect(second.storedSummaries() == updated)
        #expect(second.decodeCountForTesting == 2)

        // Exceeding maxStored trims oldest entries coherently across instances.
        let overflowInputs = (0..<MetricKitDiagnostics.maxStored).map { index in
            MetricKitDiagnosticInput(
                kind: .cpuException,
                date: Date(timeIntervalSince1970: 1_700_000_200 + Double(index))
            )
        }
        first.recordInputs(overflowInputs)
        #expect(first.storedSummaries().count == MetricKitDiagnostics.maxStored)
        #expect(first.storedSummaries().allSatisfy { $0.kind == .cpuException })
        #expect(second.storedSummaries() == first.storedSummaries())

        // Clearing via `first` immediately clears `second` too.
        first.clear()
        #expect(first.storedSummaries().isEmpty)
        #expect(second.storedSummaries().isEmpty)

        // Explicit invalidateCache forces re-decode when persisted data exists.
        testDefaults.defaults.set(try encoder.encode([seeded]), forKey: "metricKitDiagnosticSummaries")
        #expect(first.storedSummaries() == [seeded])
        let countBeforeInvalidate = first.decodeCountForTesting
        first.invalidateCache()
        #expect(first.storedSummaries() == [seeded])
        #expect(first.decodeCountForTesting == countBeforeInvalidate + 1)

        // Fractional timestamps must agree identically between writer cache and reader instances.
        first.clear()
        first.recordInputs([
            MetricKitDiagnosticInput(
                kind: .crash,
                date: Date(timeIntervalSince1970: 1.9999),
                exceptionType: "EXC_BAD_ACCESS",
                signal: "SIGSEGV"
            )
        ])
        let writerSummaries = first.storedSummaries()
        let readerSummaries = second.storedSummaries()
        #expect(writerSummaries == readerSummaries)
        #expect(writerSummaries.count == 1)
        #expect(MetricKitDiagnosticSummarizer.reportLines(for: writerSummaries[0])
                == MetricKitDiagnosticSummarizer.reportLines(for: readerSummaries[0]))
    }
}
#endif

/// Runs in the XCTest phase so toggling the process-global `AppDiagnostics` flag cannot race
/// with parallel Swift Testing suites that assert diagnostic output while enabled.
final class AppDiagnosticsLazinessTests: XCTestCase {
    @MainActor
    func testAppDiagnosticsAndWrappersEvaluateFieldsClosureOnlyWhenEnabled() async throws {
        let originallyEnabled = AppDiagnostics.isEnabled
        defer { AppDiagnostics.setEnabled(originallyEnabled) }

        let identity = ClientIdentity(clientIdentifier: "device-1",
                                      product: "Labstream",
                                      version: "1",
                                      deviceName: "Test Device")
        let playback = PlaybackController(
            item: MediaItem(ratingKey: "item-1", title: "Test", type: "movie"),
            sessionSource: .offline(OfflinePlaybackSession(
                fileURL: URL(fileURLWithPath: "/tmp/offline-video.mkv"))),
            identity: identity,
            client: PlexClient(identity: identity)
        )

        var evaluations = 0
        func makeFields() -> [String: DiagnosticFieldValue] {
            evaluations += 1
            return ["count": .int(evaluations)]
        }

        AppDiagnostics.setEnabled(false)
        XCTAssertFalse(AppDiagnostics.isEnabled)

        AppDiagnostics.record(.playback, "laziness.direct", fields: makeFields())
        AuthSharedTransport.recordDiagnostic("laziness.auth", fields: makeFields())
        playback.recordPlaybackDiagnostic("laziness.playback", fields: makeFields())
        playback.recordTranscodeDiagnostic("laziness.transcode", fields: makeFields())
        XCTAssertEqual(evaluations, 0, "fields closures must not run while diagnostics are OFF")

        AppDiagnostics.setEnabled(true)
        XCTAssertTrue(AppDiagnostics.isEnabled)

        AppDiagnostics.record(.playback, "laziness.direct", fields: makeFields())
        AuthSharedTransport.recordDiagnostic("laziness.auth", fields: makeFields())
        playback.recordPlaybackDiagnostic("laziness.playback", fields: makeFields())
        playback.recordTranscodeDiagnostic("laziness.transcode", fields: makeFields())
        XCTAssertEqual(evaluations, 4, "fields closures must run once per call while diagnostics are ON")

        #if !os(tvOS)
        try await DownloadTestFiles.withScope {
            try await MainActor.run {
                let directory = try DownloadTestFiles.makeDirectory("diag-lazy")
                let store = DownloadTestFiles.store(baseDirectory: directory)
                let manager = DownloadTestFiles.manager(appModel: AppModel(identity: identity), store: store,
                                                        registerForBackgroundEvents: false)
                var downloadEvaluations = 0
                func makeDownloadFields() -> [String: DiagnosticFieldValue] {
                    downloadEvaluations += 1
                    return ["count": .int(downloadEvaluations)]
                }
                var keyEvaluations = 0
                func makeKey() -> String {
                    keyEvaluations += 1
                    return "fixture-row"
                }

                AppDiagnostics.setEnabled(false)
                manager.recordDownloadDiagnostic("laziness.download", fields: makeDownloadFields())
                manager.recordDownloadDiagnostic("laziness.row", for: makeKey(), fields: makeDownloadFields())
                XCTAssertEqual(downloadEvaluations, 0)
                XCTAssertEqual(keyEvaluations, 0)

                AppDiagnostics.setEnabled(true)
                manager.recordDownloadDiagnostic("laziness.download", fields: makeDownloadFields())
                manager.recordDownloadDiagnostic("laziness.row", for: makeKey(), fields: makeDownloadFields())
                XCTAssertEqual(downloadEvaluations, 2)
                XCTAssertEqual(keyEvaluations, 1)
                let event = try XCTUnwrap(AppDiagnostics.events().last { $0.name == "laziness.row" })
                XCTAssertEqual(event.category, .downloads)
                XCTAssertEqual(event.fields["download_id"], .identifier("fixture-row"))
                XCTAssertEqual(event.fields["count"], .int(2))
            }
        }
        #endif
    }

    #if !os(tvOS)
    func testDownloadRangeDiagnosticsKeepExactValuesAndOnlyIncludeApplicableFields() {
        XCTAssertEqual(DownloadDiagnostics.offsetMismatch(expected: 1024, server: nil, durableBytes: 700, attempt: 0), [
            "expected_offset": .bytes(1024), "expected_offset_exact": .int(1024),
            "server_offset": .bytes(nil), "server_offset_exact": .int(-1),
            "bytes": .bytes(700), "bytes_exact": .int(700), "attempt": .int(0),
        ])
        XCTAssertEqual(DownloadDiagnostics.resumedRange(
            expected: 1024, server: 1025, stashBytes: nil, expectedBodyBytes: nil, held: true), [
            "expected_offset": .bytes(1024), "expected_offset_exact": .int(1024),
            "server_offset": .bytes(1025), "server_offset_exact": .int(1025),
            "stash_bytes": .bytes(nil), "stash_bytes_exact": .int(-1),
            "expected_body_bytes": .int(-1), "held": .bool(true),
        ])
    }
    #endif
}
