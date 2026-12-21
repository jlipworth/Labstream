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
}

#if !os(tvOS)
@Suite("MetricKit diagnostics cache")
struct MetricKitDiagnosticsCacheTests {
    @Test
    func cachesDecodedSummariesAndInvalidatesOnNewPayload() throws {
        let testDefaults = TestUserDefaults()
        let diagnostics = MetricKitDiagnostics(defaults: testDefaults.defaults)

        #expect(diagnostics.storedSummaries().isEmpty)

        // Mutate UserDefaults out-of-band; the in-memory cache should keep serving the cached empty list.
        let seeded = MetricKitDiagnosticSummary(
            kind: .hang,
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            headline: "hang ~2-5s",
            topFrames: ["Labstream +0x10"]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        testDefaults.defaults.set(try encoder.encode([seeded]), forKey: "metricKitDiagnosticSummaries")
        #expect(diagnostics.storedSummaries().isEmpty)

        diagnostics.invalidateCache()
        #expect(diagnostics.storedSummaries() == [seeded])

        // Delivering a new payload updates both the in-memory cache and persisted storage.
        diagnostics.recordInputs([
            MetricKitDiagnosticInput(
                kind: .crash,
                date: Date(timeIntervalSince1970: 1_700_000_100),
                exceptionType: "EXC_BAD_ACCESS",
                signal: "SIGSEGV"
            )
        ])
        let updated = diagnostics.storedSummaries()
        #expect(updated.count == 2)
        #expect(updated.last?.kind == .crash)

        // A fresh instance reading the same defaults sees the persisted update.
        let reloaded = MetricKitDiagnostics(defaults: testDefaults.defaults)
        #expect(reloaded.storedSummaries() == updated)

        // Exceeding maxStored trims oldest entries in both cache and persistence.
        let overflowInputs = (0..<MetricKitDiagnostics.maxStored).map { index in
            MetricKitDiagnosticInput(
                kind: .cpuException,
                date: Date(timeIntervalSince1970: 1_700_000_200 + Double(index))
            )
        }
        diagnostics.recordInputs(overflowInputs)
        #expect(diagnostics.storedSummaries().count == MetricKitDiagnostics.maxStored)
        #expect(diagnostics.storedSummaries().allSatisfy { $0.kind == .cpuException })

        diagnostics.clear()
        #expect(diagnostics.storedSummaries().isEmpty)
        #expect(MetricKitDiagnostics(defaults: testDefaults.defaults).storedSummaries().isEmpty)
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

                AppDiagnostics.setEnabled(false)
                manager.recordDownloadDiagnostic("laziness.download", fields: makeDownloadFields())
                XCTAssertEqual(downloadEvaluations, 0)

                AppDiagnostics.setEnabled(true)
                manager.recordDownloadDiagnostic("laziness.download", fields: makeDownloadFields())
                XCTAssertEqual(downloadEvaluations, 1)
            }
        }
        #endif
    }
}
