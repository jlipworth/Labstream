import Darwin
import Foundation
import PMSKit

/// Disk space held back so that Delete still works on a completely full volume (#393).
///
/// Delete saves its intent before it touches a file, and every index or journal write creates a
/// new file first. On a full APFS volume that fails, and so do creating an empty file, renaming
/// and truncating. Unlinking still works, and the space it frees can be written at once. So the
/// reserve is a few ordinary files: when a write that a Delete needs runs out of space, one file is
/// removed and the write is tried again. The order of the writes and unlinks does not change.
///
/// Each file covers one write, because something else can fill the volume again between two of
/// them. A Delete normally makes at most four: the pending-deletion mark, the server-cleanup
/// journal, the deletion intent and the row's removal (`specs/downloads/cleanup`, `ReserveUnits`).
/// Two more files cover a second server-cleanup entry and a failed step queued ahead of the
/// deletion, which each add a write.
final class DownloadDeletionReserve: @unchecked Sendable {
    struct Configuration: Sendable {
        var unitCount = 6
        var minimumUnitBytes = 2 << 20
        /// Spacing between attempts to restore missing files after ordinary index writes.
        var refillInterval: TimeInterval = 60
        /// Test seams for a simulated full volume.
        var hasRoom: @Sendable () -> Bool = { true }
        var freeBytes: (@Sendable () -> UInt64)?
        var didRelease: @Sendable () -> Void = {}

        static let live = Self()
        static let none = Self(unitCount: 0)
    }

    private let directory: URL
    private let configuration: Configuration
    private let lock = NSLock()
    private var indexBytes = 0 // guarded by `lock`
    private var isComplete = false // guarded by `lock`
    private var lastRefill: UInt64? // guarded by `lock`
    /// Creating and releasing files take turns. Never held together with `lock`.
    private let fileLock = NSLock()
    private let refillQueue = DispatchQueue(
        label: "org.labstream.Labstream.download-deletion-reserve", qos: .utility)

    init(directory: URL, configuration: Configuration = .live) {
        self.directory = directory
        self.configuration = configuration
    }

    /// Run a write that a Delete depends on. While the volume is full, give up one reserved file
    /// and try again. One is normally enough; a file left short by an interrupted refill may not be.
    func write(_ body: () throws -> Void) throws {
        while true {
            do {
                return try body()
            } catch {
                guard DownloadIndexFileCommitter.isOutOfSpace(error), releaseOne() else { throw error }
            }
        }
    }

    /// An index write succeeded, so the volume has some room. Restore missing files now and then,
    /// and grow them with the index.
    func noteIndexWrite(bytes: Int) {
        guard configuration.unitCount > 0 else { return }
        let due = lock.withLock { () -> Bool in
            let grew = unitBytes(forIndexBytes: bytes) > unitBytes(forIndexBytes: indexBytes)
            indexBytes = max(indexBytes, bytes)
            if grew { isComplete = false }
            guard !isComplete else { return false }
            guard let lastRefill else { return true }
            let elapsed = DispatchTime.now().uptimeNanoseconds - lastRefill
            return Double(elapsed) / 1_000_000_000 >= configuration.refillInterval
        }
        if due { refill() }
    }

    /// Create the missing files in the background. Stops at the first one that does not fit.
    func refill() {
        guard configuration.unitCount > 0 else { return }
        lock.withLock { lastRefill = DispatchTime.now().uptimeNanoseconds }
        refillQueue.async { [self] in refillNow() }
    }

    #if DEBUG
    func waitForRefillForTesting() { refillQueue.sync {} }
    #endif

    var availableUnits: Int {
        fileLock.withLock { unitURLs.count { size(of: $0) != nil } }
    }

    private var unitURLs: [URL] {
        (0..<configuration.unitCount).map {
            directory.appendingPathComponent("download-delete-reserve-\($0)")
        }
    }

    /// Room for a whole new index beside the old one, with space over for file-system metadata.
    private func unitBytes(forIndexBytes bytes: Int) -> Int {
        var unit = configuration.minimumUnitBytes
        while unit < bytes * 2 { unit *= 2 } // Whole steps, so a growing index rarely changes it.
        return unit
    }

    private func releaseOne() -> Bool {
        let released = fileLock.withLock { () -> Bool in
            for url in unitURLs where Darwin.unlink(url.path) == 0 {
                try? DownloadIndexFileCommitter().syncContainingDirectory(of: url)
                return true
            }
            return false
        }
        if released {
            lock.withLock { isComplete = false }
            configuration.didRelease()
        }
        DownloadDiagnostics.record("downloads.delete_reserve_used", for: nil,
                                   fields: ["released": .bool(released)])
        return released
    }

    private func refillNow() {
        let target = lock.withLock { unitBytes(forIndexBytes: indexBytes) }
        let complete = configuration.hasRoom() && fileLock.withLock { () -> Bool in
            for url in unitURLs where (size(of: url) ?? 0) < target {
                guard fill(url, bytes: target) else { return false }
            }
            return true
        }
        lock.withLock {
            isComplete = complete && unitBytes(forIndexBytes: indexBytes) <= target
        }
    }

    private func size(of url: URL) -> Int? {
        var info = stat()
        guard Darwin.lstat(url.path, &info) == 0 else { return nil }
        return Int(info.st_size)
    }

    private func freeBytes() -> UInt64 {
        if let simulated = configuration.freeBytes { return simulated() }
        var info = statfs()
        guard Darwin.statfs(directory.path, &info) == 0 else { return 0 }
        return UInt64(info.f_bavail) * UInt64(info.f_bsize)
    }

    /// Create a file, or extend one left short by an interrupted refill or a smaller index.
    /// Writes real bytes: a sparse file would hold no space.
    private func fill(_ url: URL, bytes: Int) -> Bool {
        let existing = size(of: url)
        // A new file leaves room to save the index and the small files beside it (#828). An extension
        // that fails cannot be undone on a full volume, so it leaves more.
        let spare = existing == nil ? 2 * bytes : 16 << 20
        guard freeBytes() > UInt64(bytes - (existing ?? 0) + spare) else { return false }
        let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_APPEND, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return false }
        let chunk = [UInt8](repeating: 0xA5, count: 1 << 18)
        var remaining = bytes - (existing ?? 0)
        while remaining > 0 {
            let written = Darwin.write(descriptor, chunk, min(remaining, chunk.count))
            if written < 0, errno == EINTR { continue }
            guard written > 0 else { break }
            remaining -= written
        }
        let stored = remaining == 0 && Darwin.fcntl(descriptor, F_FULLFSYNC) == 0
        _ = Darwin.close(descriptor)
        // Do not use up the last free space with a new file that is too short to help.
        if !stored, existing == nil { _ = Darwin.unlink(url.path) }
        return stored
    }
}
