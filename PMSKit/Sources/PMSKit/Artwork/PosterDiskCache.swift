import Foundation
import Synchronization

/// Keeps posters on disk between launches.
///
/// There is one folder per service, because the app holds one account per service. Each file is named
/// by a digest (see `PosterCacheRequest`) and holds a small header and the picture. The header has a
/// checksum over the name, the date and the picture, so a damaged, cut-off or misplaced file counts as
/// missing. Every failure does: the caller then downloads the picture as before.
///
/// `data(for:)` reads on the caller's thread, so call it off the main thread. Everything else returns
/// at once and does its work in order on one background queue.
public final class PosterDiskCache: Sendable {
    public struct Limits: Sendable {
        /// Once the folder is larger than `totalBytes`, the least recently used pictures are removed
        /// until it is down to `bytesAfterTrim`. The gap keeps this from running on every save.
        public var totalBytes = 150 * 1_024 * 1_024
        public var bytesAfterTrim = 120 * 1_024 * 1_024
        public var fileCount = 5_000
        public var filesAfterTrim = 4_000
        public var fileBytes = 8 * 1_024 * 1_024
        /// Pictures are downloaded again after this long, in case a server changed one without
        /// changing its path.
        public var maximumAge: TimeInterval = 30 * 86_400
        /// A failed write usually means a full disk, so the next few saves are skipped.
        public var savesSkippedAfterFailure = 50

        public init() {}
    }

    /// Remembers across launches which folders still have to be removed, so a sign-out is finished
    /// even if the app ends right after it.
    public struct UnfinishedRemovals: Sendable {
        let load: @Sendable () -> [String]
        let save: @Sendable ([String]) -> Void

        public init(load: @escaping @Sendable () -> [String], save: @escaping @Sendable ([String]) -> Void) {
            self.load = load
            self.save = save
        }
    }

    struct Entry: Equatable {
        var name: String
        var bytes: Int
        var lastUsed: Date
    }

    private struct State {
        /// Sessions before this revision have signed out and may no longer read or save.
        var firstValidRevision: [MediaBackendID: Int] = [:]
        /// Folders being removed. The number tells a later removal from an earlier one.
        var removals: [MediaBackendID: Int] = [:]
        var removalCount = 0
        /// The latest removal of each folder, finished or not. Saves that began before it are dropped.
        var latestRemoval: [MediaBackendID: Int] = [:]
        /// The owner last read from each folder. `.some(nil)` means it has none.
        var owners: [MediaBackendID: String?] = [:]
    }

    /// Used only on `queue`.
    private final class Work: @unchecked Sendable {
        var totalBytes: Int?
        var fileCount = 0
        var savesToSkip = 0
        var ownerRevision: [MediaBackendID: Int] = [:]
    }

    private static let ownerFile = "owner"
    private static let touchInterval: TimeInterval = 86_400

    private let directory: URL
    private let limits: Limits
    private let now: @Sendable () -> Date
    private let unfinishedRemovals: UnfinishedRemovals?
    private let state = Mutex(State())
    private let work = Work()
    private let queue = DispatchQueue(label: "org.labstream.poster-disk-cache", qos: .utility)

    public init(directory: URL, limits: Limits = Limits(), unfinishedRemovals: UnfinishedRemovals? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.limits = limits
        self.unfinishedRemovals = unfinishedRemovals
        self.now = now
        let unfinished = (unfinishedRemovals?.load() ?? []).compactMap(MediaBackendID.init(rawValue:))
        if !unfinished.isEmpty { remove(unfinished) }
    }

    /// The saved picture, or nil. Reads a file, so call it off the main thread.
    public func data(for request: PosterCacheRequest) -> Data? {
        guard isAllowed(request), let name = request.entryName else { return nil }
        let date = now()
        if let owner = request.ownerName, let current = self.owner(of: request.backend), current != owner {
            // Another account's folder. Empty it now rather than at the next save.
            queue.async { _ = self.claimFolder(for: request, owner: owner) }
            return nil
        }
        let file = folder(request.backend).appendingPathComponent(name)
        guard let contents = try? Data(contentsOf: file), isAllowed(request) else { return nil }
        guard let picture = PosterCacheFile.picture(in: contents, name: name, now: date,
                                                    maximumAge: limits.maximumAge) else {
            queue.async { try? FileManager.default.removeItem(at: file) }
            return nil
        }
        queue.async { self.noteUse(of: file, at: date) }
        return picture
    }

    /// Saves a picture that was downloaded and decoded without errors.
    public func save(_ picture: Data, for request: PosterCacheRequest) {
        guard !picture.isEmpty, picture.count <= limits.fileBytes else { return }
        let date = now()
        let removal = state.withLock { $0.latestRemoval[request.backend] }
        queue.async { self.write(picture, for: request, date: date, latestRemoval: removal) }
    }

    /// Forgets one picture that could be read but not shown.
    public func discard(_ request: PosterCacheRequest) {
        queue.async {
            guard let name = request.entryName else { return }
            try? FileManager.default.removeItem(at: self.folder(request.backend).appendingPathComponent(name))
        }
    }

    /// Removes everything kept for a service. From this call on nothing in its folder is used, and
    /// downloads that began before the sign-out are not saved.
    ///
    /// - Parameter sessionRevision: The revision of the session that is ending.
    public func removeAfterSignOut(from backend: MediaBackendID, sessionRevision: Int) {
        state.withLock {
            $0.firstValidRevision[backend] = max($0.firstValidRevision[backend] ?? .min, sessionRevision + 1)
        }
        remove([backend])
    }

    /// Removes all posters and returns when they are gone.
    public func removeAll() async {
        remove(MediaBackendID.allCases)
        await waitForPendingWork()
    }

    /// Returns once all work started before this call is done. Tests use it to look at the files.
    public func waitForPendingWork() async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }

    // MARK: Removal

    private func remove(_ backends: [MediaBackendID]) {
        state.withLock { state in
            for backend in backends {
                state.removalCount += 1
                state.removals[backend] = state.removalCount
                state.latestRemoval[backend] = state.removalCount
                state.owners[backend] = nil
            }
            recordRemovals(state)
        }
        queue.async { for backend in backends { _ = self.finishRemoval(of: backend) } }
    }

    /// False while the folder could not be removed. It stays unused until that succeeds.
    private func finishRemoval(of backend: MediaBackendID) -> Bool {
        guard let removal = state.withLock({ $0.removals[backend] }) else { return true }
        guard deleteFolder(backend) else { return false }
        return state.withLock { state in
            // A later removal has its own turn on the queue.
            guard state.removals[backend] == removal else { return false }
            state.removals[backend] = nil
            recordRemovals(state)
            return true
        }
    }

    /// Called with the lock held, so records are written in order.
    private func recordRemovals(_ state: State) {
        unfinishedRemovals?.save(state.removals.keys.map(\.rawValue).sorted())
    }

    private func deleteFolder(_ backend: MediaBackendID) -> Bool {
        let folder = folder(backend)
        try? FileManager.default.removeItem(at: folder)
        work.totalBytes = nil
        state.withLock { $0.owners[backend] = nil }
        return !FileManager.default.fileExists(atPath: folder.path)
    }

    // MARK: Owners

    private func owner(of backend: MediaBackendID) -> String? {
        if let known = state.withLock({ $0.owners[backend] }) { return known }
        let owner = ownerOnDisk(backend)
        state.withLock { if $0.owners[backend] == nil { $0.owners[backend] = .some(owner) } }
        return owner
    }

    private func ownerOnDisk(_ backend: MediaBackendID) -> String? {
        (try? Data(contentsOf: folder(backend).appendingPathComponent(Self.ownerFile)))
            .map { String(decoding: $0, as: UTF8.self) }
    }

    /// Empties the folder if it belongs to someone other than `owner`. A folder without an owner is
    /// kept: it holds posters saved before Plex reported the account. False when a newer session's
    /// account has taken the folder over, or when it could not be emptied.
    private func claimFolder(for request: PosterCacheRequest, owner: String) -> Bool {
        let backend = request.backend
        guard isCurrent(request),
              request.sessionRevision >= work.ownerRevision[backend] ?? .min else { return false }
        work.ownerRevision[backend] = request.sessionRevision
        let current = ownerOnDisk(backend)
        state.withLock { $0.owners[backend] = .some(current) }
        return current == nil || current == owner || deleteFolder(backend)
    }

    // MARK: Files

    private func folder(_ backend: MediaBackendID) -> URL {
        directory.appendingPathComponent(backend.rawValue, isDirectory: true)
    }

    private func isAllowed(_ request: PosterCacheRequest) -> Bool {
        isCurrent(request) && state.withLock { $0.removals[request.backend] == nil }
    }

    private func isCurrent(_ request: PosterCacheRequest) -> Bool {
        state.withLock { request.sessionRevision >= $0.firstValidRevision[request.backend] ?? .min }
    }

    private func write(_ picture: Data, for request: PosterCacheRequest, date: Date, latestRemoval: Int?) {
        let backend = request.backend
        // Compare after finishing a removal. One that starts later is still waiting on this queue.
        guard isCurrent(request), finishRemoval(of: backend),
              state.withLock({ $0.latestRemoval[backend] }) == latestRemoval,
              isCurrent(request), let name = request.entryName else { return }
        guard work.savesToSkip == 0 else { work.savesToSkip -= 1; return }
        let folder = folder(backend)
        do {
            if let owner = request.ownerName {
                guard claimFolder(for: request, owner: owner) else { return }
                if ownerOnDisk(backend) != owner {
                    try write(Data(owner.utf8), to: folder.appendingPathComponent(Self.ownerFile))
                    state.withLock { $0.owners[backend] = .some(owner) }
                }
            }
            let contents = PosterCacheFile.contents(picture: picture, name: name, savedAt: date)
            let file = folder.appendingPathComponent(name)
            try write(contents, to: file)
            setLastUse(of: file, to: date)
            work.totalBytes? += contents.count
            work.fileCount += 1
        } catch {
            // The error names the file's path, so it is not logged.
            work.savesToSkip = limits.savesSkippedAfterFailure
            return
        }
        if work.totalBytes.map({ $0 > limits.totalBytes || work.fileCount > limits.fileCount }) ?? true {
            trim(now: date)
        }
    }

    /// Writes to a temporary file first, creates missing folders and keeps the file out of backups.
    private func write(_ data: Data, to file: URL) throws {
        try CredentialArtifactStorage.write(data, to: file, protection: .completeUntilFirstUserAuthentication)
    }

    private func noteUse(of file: URL, at date: Date) {
        guard let last = Self.lastUse(of: file), abs(date.timeIntervalSince(last)) > Self.touchInterval else { return }
        setLastUse(of: file, to: date)
    }

    private func setLastUse(of file: URL, to date: Date) {
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
    }

    private static func lastUse(of file: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
    }

    /// Looks through all folders, on the first save of a launch and whenever the limit is reached.
    private func trim(now: Date) {
        let files = FileManager.default
        var entries: [Entry] = []
        for backend in MediaBackendID.allCases {
            let folder = folder(backend)
            for name in (try? files.contentsOfDirectory(atPath: folder.path)) ?? [] where name != Self.ownerFile {
                let file = folder.appendingPathComponent(name)
                guard PosterCacheFile.isName(name),
                      let attributes = try? files.attributesOfItem(atPath: file.path),
                      let bytes = (attributes[.size] as? NSNumber)?.intValue,
                      let lastUsed = attributes[.modificationDate] as? Date else {
                    // Part of a write that was cut short. No write is running now.
                    try? files.removeItem(at: file)
                    continue
                }
                entries.append(Entry(name: "\(backend.rawValue)/\(name)", bytes: bytes, lastUsed: lastUsed))
            }
        }
        var total = entries.reduce(0) { $0 + $1.bytes }
        var count = entries.count
        for entry in limits.evictions(from: entries, now: now) {
            guard (try? files.removeItem(at: directory.appendingPathComponent(entry.name))) != nil else { continue }
            total -= entry.bytes
            count -= 1
        }
        work.totalBytes = total
        work.fileCount = count
    }
}

extension PosterDiskCache.Limits {
    /// The files to remove, oldest first.
    func evictions(from entries: [PosterDiskCache.Entry], now: Date) -> [PosterDiskCache.Entry] {
        // Not used for so long that the picture is too old to show again.
        let expired = { (entry: PosterDiskCache.Entry) in now.timeIntervalSince(entry.lastUsed) > maximumAge }
        var evicted = entries.filter(expired)
        let kept = entries.filter { !expired($0) }.sorted { $0.lastUsed < $1.lastUsed }
        var bytes = kept.reduce(0) { $0 + $1.bytes }
        var count = kept.count
        guard bytes > totalBytes || count > fileCount else { return evicted }
        for entry in kept {
            guard bytes > bytesAfterTrim || count > filesAfterTrim else { break }
            evicted.append(entry)
            bytes -= entry.bytes
            count -= 1
        }
        return evicted
    }
}

/// The format of one file: a mark, the date it was saved, a checksum, then the picture.
enum PosterCacheFile {
    private static let mark = Data("LSPOSTR1".utf8)
    private static let headerBytes = 8 + 8 + 32
    private static let clockTolerance: TimeInterval = 86_400

    static func isName(_ name: String) -> Bool {
        name.utf8.count == 64 && name.allSatisfy { $0.isHexDigit }
    }

    static func contents(picture: Data, name: String, savedAt: Date) -> Data {
        let date = dateBytes(savedAt)
        return mark + date + checksum(name: name, date: date, picture: picture) + picture
    }

    static func picture(in contents: Data, name: String, now: Date, maximumAge: TimeInterval) -> Data? {
        guard contents.count > headerBytes, contents.prefix(8) == mark else { return nil }
        let start = contents.startIndex
        let date = Data(contents[start + 8..<start + 16])
        let picture = Data(contents[(start + headerBytes)...])
        guard Data(contents[start + 16..<start + headerBytes])
                == checksum(name: name, date: date, picture: picture) else { return nil }
        let savedAt = Date(timeIntervalSince1970: TimeInterval(date.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }))
        let age = now.timeIntervalSince(savedAt)
        return age <= maximumAge && age >= -clockTolerance ? picture : nil
    }

    private static func dateBytes(_ date: Date) -> Data {
        withUnsafeBytes(of: UInt64(max(0, date.timeIntervalSince1970)).bigEndian) { Data($0) }
    }

    private static func checksum(name: String, date: Data, picture: Data) -> Data {
        PosterCacheDigest.bytes(Data(name.utf8) + date + picture)
    }
}
