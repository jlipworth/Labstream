import Foundation
import PMSKit

/// Small, bounded, file-backed companion to `AppDiagnostics`' in-memory ring buffer.
///
/// The in-memory buffer is ideal for the user-exported report, but headset/off-head bugs can suspend
/// or terminate the process before a user exports anything. This sink writes the same already-redacted
/// `DiagnosticEvent` JSON lines into Application Support so `scripts/headset-evidence.sh` can copy
/// them after a repro. Rotation is intentionally tiny and local: diagnostics are a permanent feature,
/// so the file must never grow without bound.
final class DiagnosticFileLogSink: @unchecked Sendable {
    private let queue: DispatchQueue
    private let fileManager: FileManager
    private let directoryURL: URL
    private let fileURL: URL
    private let maxBytes: UInt64
    private let archiveCount: Int
    private let flushInterval: TimeInterval
    private let flushByteThreshold: Int
    private let encoder = DiagnosticEvent.makeJSONEncoder()
    private var bufferedLines: [Data] = []
    private var bufferedBytes = 0
    private var flushGeneration: UInt64 = 0
    private var isFlushScheduled = false
    private var directoryCreated = false

    init(fileManager: FileManager = .default,
         maxBytes: UInt64 = 1_000_000,
         archiveCount: Int = 3,
         flushInterval: TimeInterval = 0.5,
         flushByteThreshold: Int = 32_768,
         directoryURL providedDirectoryURL: URL? = nil,
         queue: DispatchQueue? = nil) {
        self.fileManager = fileManager
        self.maxBytes = max(64_000, maxBytes)
        self.archiveCount = max(0, archiveCount)
        self.flushInterval = max(0, flushInterval)
        self.flushByteThreshold = max(1, flushByteThreshold)
        // Apple TV hardware refuses writes to Application Support (the simulator allows them), so
        // the log lives in Caches there. tvOS may purge it under storage pressure; diagnostics
        // are best-effort and the in-memory report does not depend on the file.
        #if os(tvOS)
        let baseDirectory = FileManager.SearchPathDirectory.cachesDirectory
        #else
        let baseDirectory = FileManager.SearchPathDirectory.applicationSupportDirectory
        #endif
        let support = fileManager.urls(for: baseDirectory, in: .userDomainMask)
            .first ?? fileManager.temporaryDirectory
        self.directoryURL = providedDirectoryURL ?? support
            .appendingPathComponent("Labstream", isDirectory: true)
            .appendingPathComponent("Diagnostics", isDirectory: true)
        self.fileURL = directoryURL.appendingPathComponent("app-diagnostics.jsonl")
        self.queue = queue ?? DispatchQueue(label: "org.labstream.Labstream.diagnostics.file")
    }

    func append(_ event: DiagnosticEvent) {
        queue.async { [self] in
            let data = event.jsonLineData(using: encoder)
            bufferedLines.append(data)
            bufferedBytes += data.count
            if bufferedBytes >= flushByteThreshold {
                flushBufferedLines()
            } else {
                scheduleFlushIfNeeded()
            }
        }
    }

    /// Serial barrier used at real process inactivity. The normal crash-loss window is at most the
    /// configured interval or byte threshold; a lifecycle flush reduces that window to zero.
    func flush() {
        queue.sync { flushBufferedLines() }
    }

    /// Everything on disk as one JSON-lines blob, oldest archive first, after flushing what is
    /// buffered. Bounded by `maxBytes * (archiveCount + 1)`.
    func snapshot() -> Data {
        queue.sync {
            flushBufferedLines()
            var data = Data()
            let urls = (archiveCount > 0 ? (1...archiveCount).reversed().map(archiveURL) : []) + [fileURL]
            for url in urls {
                if let contents = try? Data(contentsOf: url) { data.append(contents) }
            }
            return data
        }
    }

    private func flushBufferedLines() {
        guard !bufferedLines.isEmpty else {
            isFlushScheduled = false
            return
        }
        let lines = bufferedLines
        bufferedLines.removeAll(keepingCapacity: true)
        bufferedBytes = 0
        isFlushScheduled = false
        do {
            // Stat the live file once per flush so external deletion, truncation, or growth
            // between flushes cannot cause stale rotation decisions or exceed `maxBytes`.
            var liveBytes = fileSize(fileURL)
            var batch = Data()
            let totalIncoming = lines.reduce(0) { $0 + $1.count }
            batch.reserveCapacity(min(Int(maxBytes), totalIncoming))

            for line in lines {
                let lineBytes = UInt64(line.count)
                // One pathological event must not defeat the file bound. Diagnostics are
                // best-effort, so discard an oversized JSONL record rather than corrupting it.
                guard lineBytes <= maxBytes else { continue }

                let projectedBytes = liveBytes + UInt64(batch.count)
                if projectedBytes >= maxBytes
                    || lineBytes > maxBytes - min(projectedBytes, maxBytes) {
                    if !batch.isEmpty {
                        try writeBatch(batch, liveBytes: &liveBytes)
                        batch.removeAll(keepingCapacity: true)
                    }
                    if liveBytes >= maxBytes
                        || lineBytes > maxBytes - min(liveBytes, maxBytes) {
                        rotateFiles()
                        liveBytes = 0
                    }
                }
                batch.append(line)
            }

            if !batch.isEmpty {
                try writeBatch(batch, liveBytes: &liveBytes)
            }
        } catch {
            directoryCreated = false
            // Diagnostics must never perturb the app. Keep failure silent; the in-memory report and
            // unified log still receive the event.
        }
    }

    private func ensureDirectoryIfNeeded() throws {
        guard !directoryCreated else { return }
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        directoryCreated = true
    }

    private func writeBatch(_ batch: Data, liveBytes: inout UInt64) throws {
        try ensureDirectoryIfNeeded()
        do {
            try appendDataToLiveFile(batch, liveBytes: liveBytes)
            liveBytes += UInt64(batch.count)
        } catch {
            // Recover once if the directory or live file was removed externally between flushes.
            directoryCreated = false
            try ensureDirectoryIfNeeded()
            liveBytes = fileSize(fileURL)
            try appendDataToLiveFile(batch, liveBytes: liveBytes)
            liveBytes += UInt64(batch.count)
        }
    }

    private func appendDataToLiveFile(_ data: Data, liveBytes: UInt64) throws {
        if liveBytes == 0 && !fileManager.fileExists(atPath: fileURL.path) {
            guard fileManager.createFile(atPath: fileURL.path, contents: data) else {
                throw CocoaError(.fileWriteUnknown)
            }
            return
        }
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    func clear() {
        queue.sync {
            flushGeneration &+= 1
            bufferedLines.removeAll(keepingCapacity: false)
            bufferedBytes = 0
            isFlushScheduled = false
            try? fileManager.removeItem(at: fileURL)
            for index in 1...max(archiveCount, 1) {
                try? fileManager.removeItem(at: archiveURL(index))
            }
        }
    }

    private func scheduleFlushIfNeeded() {
        guard !isFlushScheduled else { return }
        isFlushScheduled = true
        let generation = flushGeneration
        queue.asyncAfter(deadline: .now() + flushInterval) { [weak self] in
            guard let self, self.flushGeneration == generation else { return }
            self.flushBufferedLines()
        }
    }

    private func rotateFiles() {
        guard archiveCount > 0 else {
            try? fileManager.removeItem(at: fileURL)
            return
        }
        try? fileManager.removeItem(at: archiveURL(archiveCount))
        if archiveCount >= 2 {
            for index in stride(from: archiveCount - 1, through: 1, by: -1) {
                let source = archiveURL(index)
                guard fileManager.fileExists(atPath: source.path) else { continue }
                try? fileManager.moveItem(at: source, to: archiveURL(index + 1))
            }
        }
        if fileManager.fileExists(atPath: fileURL.path) {
            try? fileManager.moveItem(at: fileURL, to: archiveURL(1))
        }
    }

    private func archiveURL(_ index: Int) -> URL {
        directoryURL.appendingPathComponent("app-diagnostics.jsonl.\(index)")
    }

    private func fileSize(_ url: URL) -> UInt64 {
        guard let raw = try? fileManager.attributesOfItem(atPath: url.path)[.size] else { return 0 }
        if let number = raw as? NSNumber { return number.uint64Value }
        if let int = raw as? Int { return UInt64(max(0, int)) }
        if let uint64 = raw as? UInt64 { return uint64 }
        return 0
    }
}
