import Foundation
import Testing
@testable import PMSKit

@Suite("Poster disk cache")
struct PosterDiskCacheTests {
    // MARK: Which images may be saved, and under which name

    @Test("only paths that change with their picture are saved", arguments: [
        (MediaBackendID.plex, "/library/metadata/42/thumb/1749500000", true),
        (.plex, "/library/metadata/42/art/1749500000", true),
        (.plex, "/library/collections/7/composite/1749500000", true),
        (.plex, "/playlists/555/composite/1749500000", true),
        // No version, so a new picture would keep the old name.
        (.plex, "/library/metadata/42/thumb", false),
        (.plex, "/library/metadata/42/thumb/", false),
        (.plex, "/library/metadata/42/thumb/latest", false),
        (.plex, "/:/resources/movie.png", false),
        // The number is a chapter's position, not a version.
        (.plex, "/library/metadata/101/chapter/2", false),
        (.plex, "/library/media/101/chapterImages/2", false),
        // Whole addresses and queries can carry credentials.
        (.plex, "https://plex.example.internal/library/metadata/42/thumb/1", false),
        (.plex, "/library/metadata/42/thumb/1?X-Plex-Token=secret", false),
        (.plex, "/library/collections/7/composite/1749500000?width=400&height=600", true),
        (.plex, "/library/collections/7/composite/1749500000?width=400&X-Plex-Token=1", false),
        (.plex, "/library/collections/7/composite/1749500000?width=secret", false),
        (.jellyfin, "jellyfin://item/abc/Primary?tag=t1", true),
        (.emby, "emby://item/12/Backdrop?tag=t1", true),
        (.jellyfin, "jellyfin://item/abc/Primary", false),
        (.jellyfin, "jellyfin://item/abc/Primary?tag=", false),
        (.jellyfin, "jellyfin://item/abc/Chapter/3?tag=t1", false),
        (.jellyfin, "emby://item/12/Primary?tag=t1", false),
    ])
    func savesOnlyVersionedPaths(backend: MediaBackendID, path: String, isSaved: Bool) {
        #expect((request(backend, path: path).entryName != nil) == isSaved)
    }

    @Test func everyPartOfTheKeyChangesTheName() throws {
        let base = try #require(request().entryName)
        #expect(base == request().entryName)
        #expect(base == request(revision: 9).entryName) // A new sign-in finds the same poster.
        let others = [
            request(server: "server-2"),
            request(user: "user-2"),
            request(path: "jellyfin://item/abc/Primary?tag=t2"),
            request(path: "jellyfin://item/abd/Primary?tag=t1"),
            request(width: 401),
            request(height: 601),
            request(width: 600, height: 400),
            request(.emby, path: "emby://item/abc/Primary?tag=t1"),
        ].map(\.entryName)
        #expect(Set(others).count == others.count)
        #expect(!others.contains(base) && !others.contains(nil))
    }

    /// A changed name would download every poster again. scripts/poster-launch-check.py computes them too.
    @Test func namesAreStable() {
        #expect(request(.plex, path: plexPath).entryName
                == "809533151ce9cecea841766316c40a0e7e5638a9cc2769484f2955c986965c9b")
        #expect(request().entryName
                == "442e1581407376beac2c3b6f8b529a838a71b69ab3e7b504a998befc8062b4c7")
    }

    @Test func fieldsCannotRunIntoEachOther() {
        #expect(request(server: "ab", user: "c").entryName != request(server: "a", user: "bc").entryName)
    }

    @Test func nothingIsSavedWithoutAServerID() {
        #expect(request(server: nil).entryName == nil)
        #expect(request(server: "").entryName == nil)
        // Jellyfin and Emby always know the user. Plex learns it after launch.
        #expect(request(user: nil).entryName == nil)
        #expect(request(.plex, user: nil, path: plexPath).entryName != nil)
    }

    @Test func plexNamesDoNotDependOnTheLateAccountID() {
        #expect(request(.plex, user: nil, path: plexPath).entryName
                == request(.plex, user: "7", path: plexPath).entryName)
    }

    @Test func requestDescriptionsAreRedacted() {
        let request = request(server: "secret-server", user: "secret-user")
        var dumped = ""
        dump(request, to: &dumped)
        for text in [String(describing: request), String(reflecting: request), dumped] {
            #expect(!text.contains("secret") && !text.contains("item/abc"))
        }
    }

    // MARK: Reading and writing

    @Test func aSecondLaunchReadsWhatTheFirstOneSaved() async throws {
        try await withDirectory { directory in
            let first = PosterDiskCache(directory: directory)
            #expect(first.data(for: request()) == nil)
            first.save(picture, for: request())
            await first.waitForPendingWork()
            #expect(first.data(for: request()) == picture)

            let second = PosterDiskCache(directory: directory)
            #expect(second.data(for: request(revision: 0)) == picture)
            #expect(second.data(for: request(path: "jellyfin://item/abc/Primary?tag=t2")) == nil)
        }
    }

    @Test func namesAndContentsRevealNoServerUserOrPath() async throws {
        try await withDirectory { directory in
            let cache = PosterDiskCache(directory: directory)
            cache.save(picture, for: request(server: "secret-server", user: "secret-user",
                                             path: "jellyfin://item/secret-item/Primary?tag=secret-tag"))
            cache.save(picture, for: request(.plex, server: "secret-server", user: "secret-user", path: plexPath))
            await cache.waitForPendingWork()
            let files = files(in: directory)
            #expect(files.count == 4) // Two pictures and two owner marks.
            for file in files {
                let name = file.lastPathComponent
                #expect(name == "owner" || (name.count == 64 && name.allSatisfy(\.isHexDigit)))
                let contents = try Data(contentsOf: file)
                for secret in ["secret", "library/metadata", "://", "Token"] {
                    #expect(contents.range(of: Data(secret.utf8)) == nil)
                    #expect(!file.path.dropFirst(directory.path.count).contains(secret))
                }
                #if canImport(Darwin)
                #expect(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
                #endif
            }
        }
    }

    @Test("a damaged file is never shown and is removed", arguments: ["short", "header", "flipped", "empty", "other"])
    func damagedFiles(kind: String) async throws {
        try await withDirectory { directory in
            let cache = PosterDiskCache(directory: directory)
            cache.save(picture, for: request())
            cache.save(Data("another".utf8), for: request(width: 1))
            await cache.waitForPendingWork()
            let file = try file(for: request(), in: directory)
            var data = try Data(contentsOf: file)
            switch kind {
            case "short": data = data.dropLast(3)
            case "header": data = data.prefix(10)
            case "flipped": data[data.count - 1] ^= 1
            case "other": data = try Data(contentsOf: self.file(for: request(width: 1), in: directory))
            default: data = Data()
            }
            try Data(data).write(to: file)

            #expect(cache.data(for: request()) == nil)
            await cache.waitForPendingWork()
            #expect(!FileManager.default.fileExists(atPath: file.path))
            cache.save(picture, for: request())
            await cache.waitForPendingWork()
            #expect(cache.data(for: request()) == picture)
        }
    }

    @Test func oldPicturesAreAskedForAgain() async throws {
        try await withDirectory { directory in
            let clock = TestClock()
            let cache = PosterDiskCache(directory: directory, now: { clock.now })
            cache.save(picture, for: request())
            await cache.waitForPendingWork()
            clock.advance(days: 29)
            #expect(cache.data(for: request()) == picture)
            clock.advance(days: 2)
            #expect(cache.data(for: request()) == nil)
            // A clock set back must not keep a picture for longer.
            cache.save(picture, for: request())
            await cache.waitForPendingWork()
            clock.advance(days: -10)
            #expect(cache.data(for: request()) == nil)
        }
    }

    @Test func theSystemMayClearTheFolderAtAnyTime() async throws {
        try await withDirectory { directory in
            let cache = PosterDiskCache(directory: directory)
            cache.save(picture, for: request())
            await cache.waitForPendingWork()
            try FileManager.default.removeItem(at: directory)
            #expect(cache.data(for: request()) == nil)
            cache.save(picture, for: request())
            await cache.waitForPendingWork()
            #expect(cache.data(for: request()) == picture)
        }
    }

    @Test func aFailedWriteIsSilentAndPausesWriting() async throws {
        try await withDirectory { directory in
            // A file where the folder should be makes every write fail, like a full disk.
            try Data().write(to: directory)
            var limits = PosterDiskCache.Limits()
            limits.savesSkippedAfterFailure = 2
            let cache = PosterDiskCache(directory: directory, limits: limits)
            cache.save(picture, for: request())
            await cache.waitForPendingWork()
            #expect(cache.data(for: request()) == nil)
            try FileManager.default.removeItem(at: directory)
            for _ in 0..<2 { cache.save(picture, for: request()) }
            await cache.waitForPendingWork()
            #expect(cache.data(for: request()) == nil)
            cache.save(picture, for: request())
            await cache.waitForPendingWork()
            #expect(cache.data(for: request()) == picture)
        }
    }

    // MARK: Size limit

    @Test func evictionRemovesTheLeastRecentlyUsedDownToTheLowerMark() {
        var limits = PosterDiskCache.Limits()
        limits.totalBytes = 100
        limits.bytesAfterTrim = 70
        let day = Date(timeIntervalSince1970: 1_000_000)
        func entry(_ name: String, _ bytes: Int, _ age: TimeInterval) -> PosterDiskCache.Entry {
            .init(name: name, bytes: bytes, lastUsed: day.addingTimeInterval(-age))
        }
        let entries = [entry("new", 30, 1), entry("oldest", 40, 9), entry("older", 20, 5), entry("mid", 20, 3)]
        #expect(limits.evictions(from: entries, now: day).map(\.name) == ["oldest"])
        limits.totalBytes = 110
        #expect(limits.evictions(from: entries, now: day).isEmpty)
        limits.fileCount = 3
        limits.filesAfterTrim = 2
        #expect(limits.evictions(from: entries, now: day).map(\.name) == ["oldest", "older"])
        // Unused for longer than a picture may be shown, so it can never be used again.
        limits.fileCount = 10
        let stale = entry("stale", 1, limits.maximumAge + 1)
        #expect(limits.evictions(from: entries + [stale], now: day).map(\.name) == ["stale"])
    }

    @Test func theFolderStaysUnderItsLimitAcrossServices() async throws {
        try await withDirectory { directory in
            let clock = TestClock()
            var limits = PosterDiskCache.Limits()
            limits.totalBytes = 5_000
            limits.bytesAfterTrim = 3_000
            let cache = PosterDiskCache(directory: directory, limits: limits, now: { clock.now })
            let big = Data(repeating: 7, count: 950) // About 1,000 with its header.
            let requests = (1...3).map { request(width: $0) }
                + (4...6).map { request(.emby, path: "emby://item/abc/Primary?tag=t1", width: $0) }
            for request in requests {
                cache.save(big, for: request)
                clock.advance(days: 0.1)
            }
            await cache.waitForPendingWork()
            #expect(requests.map { cache.data(for: $0) != nil } == [false, false, false, true, true, true])
        }
    }

    @Test func usingAPictureKeepsIt() async throws {
        try await withDirectory { directory in
            let clock = TestClock()
            var limits = PosterDiskCache.Limits()
            limits.totalBytes = 2_500
            limits.bytesAfterTrim = 2_100
            let cache = PosterDiskCache(directory: directory, limits: limits, now: { clock.now })
            let big = Data(repeating: 7, count: 950)
            cache.save(big, for: request(width: 1))
            cache.save(big, for: request(width: 2))
            await cache.waitForPendingWork()
            clock.advance(days: 2)
            #expect(cache.data(for: request(width: 1)) != nil)
            cache.save(big, for: request(width: 3))
            await cache.waitForPendingWork()
            #expect((1...3).map { cache.data(for: request(width: $0)) != nil } == [true, false, true])
        }
    }

    @Test func aHugePictureIsNotSaved() async throws {
        try await withDirectory { directory in
            var limits = PosterDiskCache.Limits()
            limits.fileBytes = 10
            let cache = PosterDiskCache(directory: directory, limits: limits)
            cache.save(Data(count: 11), for: request())
            await cache.waitForPendingWork()
            #expect(files(in: directory).isEmpty)
        }
    }

    @Test func leftoverPartsOfAWriteAreCleanedUp() async throws {
        try await withDirectory { directory in
            let lane = directory.appendingPathComponent("jellyfin")
            try FileManager.default.createDirectory(at: lane, withIntermediateDirectories: true)
            let cache = PosterDiskCache(directory: directory)
            cache.save(picture, for: request())
            await cache.waitForPendingWork()
            let part = lane.appendingPathComponent(".dat.nosync-1")
            try Data(count: 5).write(to: part)
            let next = PosterDiskCache(directory: directory)
            next.save(picture, for: request(width: 2)) // The first save of a launch looks through the folder.
            await next.waitForPendingWork()
            #expect(!FileManager.default.fileExists(atPath: part.path))
            #expect(next.data(for: request()) == picture)
        }
    }

    // MARK: Sign-out and accounts

    @Test func signingOutRemovesThatServiceOnly() async throws {
        try await withDirectory { directory in
            let cache = PosterDiskCache(directory: directory)
            let emby = request(.emby, path: "emby://item/abc/Primary?tag=t1")
            cache.save(picture, for: request())
            cache.save(picture, for: request(server: "server-1", width: 2))
            cache.save(picture, for: emby)
            await cache.waitForPendingWork()
            cache.removeAfterSignOut(from: .jellyfin, sessionRevision: 1)
            #expect(cache.data(for: request()) == nil) // At once, before the files are gone.
            await cache.waitForPendingWork()
            #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("jellyfin").path))
            #expect(cache.data(for: emby) == picture)
        }
    }

    @Test func aDownloadThatEndsAfterSignOutIsNotSaved() async throws {
        try await withDirectory { directory in
            let cache = PosterDiskCache(directory: directory)
            cache.removeAfterSignOut(from: .jellyfin, sessionRevision: 4)
            cache.save(picture, for: request(revision: 4))
            await cache.waitForPendingWork()
            #expect(files(in: directory).isEmpty)
            cache.save(picture, for: request(revision: 5)) // Signed in again.
            await cache.waitForPendingWork()
            #expect(cache.data(for: request(revision: 5)) == picture)
            #expect(cache.data(for: request(revision: 4)) == nil)
        }
    }

    @Test func aRemovalCutShortIsFinishedOnTheNextLaunch() async throws {
        try await withDirectory { directory in
            let first = PosterDiskCache(directory: directory)
            first.save(picture, for: request())
            await first.waitForPendingWork()
            // The app ended after the sign-out was recorded and before the files were removed.
            let record = TestRecord(["jellyfin"])
            let next = PosterDiskCache(directory: directory, unfinishedRemovals: record.storage)
            #expect(next.data(for: request()) == nil)
            await next.waitForPendingWork()
            #expect(files(in: directory).isEmpty)
            #expect(record.names.isEmpty)
        }
    }

    @Test func aSignOutIsRecordedUntilItsFilesAreGone() async throws {
        try await withDirectory { directory in
            let record = TestRecord([])
            let cache = PosterDiskCache(directory: directory, unfinishedRemovals: record.storage)
            cache.removeAfterSignOut(from: .plex, sessionRevision: 0)
            await cache.waitForPendingWork()
            #expect(record.history == [["plex"], []])
        }
    }

    @Test func clearingRemovesEverythingAndSavingGoesOn() async throws {
        try await withDirectory { directory in
            let cache = PosterDiskCache(directory: directory)
            cache.save(picture, for: request())
            await cache.waitForPendingWork()
            await cache.removeAll()
            #expect(files(in: directory).isEmpty)
            cache.save(picture, for: request())
            await cache.waitForPendingWork()
            #expect(cache.data(for: request()) == picture)
        }
    }

    @Test("a save that is still waiting does not outlive a removal", arguments: [false, true])
    func waitingSaves(isSignOut: Bool) async throws {
        try await withDirectory { directory in
            let cache = PosterDiskCache(directory: directory)
            let large = Data(count: 200_000) // Slow enough to checksum that saves are still waiting.
            for width in 1...20 { cache.save(large, for: request(width: width)) }
            if isSignOut {
                cache.removeAfterSignOut(from: .jellyfin, sessionRevision: 1)
                await cache.waitForPendingWork()
            } else {
                await cache.removeAll()
            }
            #expect(files(in: directory).isEmpty)
        }
    }

    @Test func anotherAccountEmptiesTheServicesFolder() async throws {
        try await withDirectory { directory in
            let cache = PosterDiskCache(directory: directory)
            cache.save(picture, for: request(user: "user-1"))
            await cache.waitForPendingWork()
            #expect(cache.data(for: request(user: "user-2", revision: 2)) == nil)
            cache.save(picture, for: request(user: "user-2", revision: 2))
            // A late download from the account before must not undo that.
            cache.save(picture, for: request(user: "user-1", revision: 1))
            await cache.waitForPendingWork()
            #expect(cache.data(for: request(user: "user-2", revision: 2)) == picture)
            #expect(cache.data(for: request(user: "user-1", revision: 1)) == nil)
            #expect(files(in: directory).count == 2)
        }
    }

    @Test func aPlexAccountIsCheckedOnceItIsKnown() async throws {
        try await withDirectory { directory in
            func plex(_ user: String?, server: String = "server-1", revision: Int = 1) -> PosterCacheRequest {
                request(.plex, server: server, user: user, path: plexPath, revision: revision)
            }
            let first = PosterDiskCache(directory: directory)
            first.save(picture, for: plex("7"))
            first.save(picture, for: plex("7", server: "server-2")) // One account may use several servers.
            await first.waitForPendingWork()
            #expect(first.data(for: plex("7")) == picture)

            let second = PosterDiskCache(directory: directory)
            #expect(second.data(for: plex(nil)) == picture)
            #expect(second.data(for: plex("7", server: "server-2")) == picture)
            // iCloud Keychain can bring a different account without a sign-out here.
            #expect(second.data(for: plex("8")) == nil)
            await second.waitForPendingWork()
            #expect(files(in: directory).filter { $0.lastPathComponent != "owner" }.isEmpty)
        }
    }

    @Test func postersSavedBeforePlexReportsTheAccountAreKept() async throws {
        try await withDirectory { directory in
            let cache = PosterDiskCache(directory: directory)
            cache.save(picture, for: request(.plex, user: nil, path: plexPath))
            await cache.waitForPendingWork()
            let known = request(.plex, user: "7", path: plexPath)
            #expect(cache.data(for: known) == picture)
            cache.save(picture, for: request(.plex, user: "7", path: plexPath, width: 2))
            await cache.waitForPendingWork()
            #expect(cache.data(for: known) == picture)
            #expect(cache.data(for: request(.plex, user: "8", path: plexPath)) == nil)
        }
    }

    @Test func concurrentUseIsSafe() async throws {
        try await withDirectory { directory in
            let cache = PosterDiskCache(directory: directory)
            await withTaskGroup(of: Void.self) { group in
                for index in 0..<200 {
                    group.addTask {
                        let request = self.request(width: index % 10 + 1)
                        if let data = cache.data(for: request) { #expect(data == self.picture) }
                        cache.save(self.picture, for: request)
                        if index % 50 == 0 { await cache.removeAll() }
                    }
                }
            }
            await cache.waitForPendingWork()
        }
    }

    // MARK: Helpers

    private let picture = Data("picture bytes".utf8)
    private let plexPath = "/library/metadata/42/thumb/1749500000"

    private func request(_ backend: MediaBackendID = .jellyfin, server: String? = "server-1",
                         user: String? = "user-1", path: String = "jellyfin://item/abc/Primary?tag=t1",
                         width: Int = 400, height: Int = 600, revision: Int = 1) -> PosterCacheRequest {
        PosterCacheRequest(backend: backend, serverID: server, userID: user, imagePath: path,
                           pixelWidth: width, pixelHeight: height, sessionRevision: revision)
    }

    private func withDirectory(_ body: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PosterDiskCacheTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory)
    }

    private func file(for request: PosterCacheRequest, in directory: URL) throws -> URL {
        directory.appendingPathComponent(request.backend.rawValue)
            .appendingPathComponent(try #require(request.entryName))
    }

    private func files(in directory: URL) -> [URL] {
        let all = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
        return (all?.allObjects as? [URL] ?? []).filter {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
        }
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { date } }
    func advance(days: Double) { lock.withLock { date += days * 86_400 } }
}

private final class TestRecord: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [[String]]
    private let initial: [String]
    init(_ names: [String]) { initial = names; values = [] }
    var history: [[String]] { lock.withLock { values } }
    var names: [String] { lock.withLock { values.last ?? initial } }
    var storage: PosterDiskCache.UnfinishedRemovals {
        .init(load: { self.names }, save: { names in self.lock.withLock { self.values.append(names) } })
    }
}
