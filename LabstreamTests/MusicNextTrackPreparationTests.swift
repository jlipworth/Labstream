import AVFoundation
import Foundation
import PMSKit
import Testing
@testable import Labstream

/// Plays short silent files through the real player. Each song is shorter than the
/// preparation window, so the next one is prepared as soon as a song runs.
@MainActor
@Suite(.serialized)
struct MusicNextTrackPreparationTests {
    @MainActor
    private final class Fixture {
        let folder: URL
        let model: AppModel
        let player: MusicPlayerController
        let reports = TestLockedBox<[String]>([])
        private let stub: TestURLProtocolStub
        let missing = TestLockedBox<Set<String>>([])
        /// The play sessions the player asked to stop, in order.
        let stops = TestLockedBox<[MusicPlaySession]>([])

        /// Songs are always local files. On Jellyfin and Emby they carry the play session of
        /// the address the app would have used.
        init(seconds: Double = 2, backend: MediaBackendKind = .plex) throws {
            folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("music-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let wav = Fixture.silence(seconds: seconds)
            for name in ["a", "b", "c", "d"] {
                try wav.write(to: folder.appendingPathComponent("\(name).wav"))
            }
            let reports = reports
            stub = TestURLProtocolStub { request in
                let url = request.url!
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                func value(_ name: String) -> String { query.first { $0.name == name }?.value ?? "" }
                if url.path.hasSuffix("scrobble") {
                    reports.withValue { $0.append("play \(value("key"))") }
                } else if url.path.hasSuffix("timeline"), value("state") == "stopped" {
                    reports.withValue { $0.append("stop \(value("ratingKey")) \(value("time"))") }
                }
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
            }
            let identity = PlatformClientIdentity.make(clientIdentifier: "next-track")
            model = AppModel(identity: identity,
                             activeBackend: backend,
                             client: PlexClient(session: URLSession(configuration: stub.configuration),
                                                identity: identity))
            model.serverBaseURL = URL(string: "https://plex.example.internal")
            model.serverToken = "test-token"
            model.jellyfinServerBaseURL = URL(string: "https://jellyfin.example.internal")
            model.jellyfinAccessToken = "token-A"
            model.jellyfinUserID = "user-A"
            model.embyServerBaseURL = URL(string: "https://emby.example.internal")
            model.embyAccessToken = "token-A"
            model.embyUserID = "user-A"
            let folder = folder, missing = missing, stops = stops
            player = MusicPlayerController(
                appModel: model, artworkPipeline: ArtworkPipeline(),
                resolveStream: { track, model in
                    let name = missing.value.contains(track.ratingKey) ? "missing" : track.ratingKey
                    let session = model.activeBackend == .plex
                        ? nil : try MusicStreamResolver.stream(for: track, appModel: model).playSession
                    return .init(url: folder.appendingPathComponent("\(name).wav"), headers: [:], playSession: session)
                },
                stopConversion: { session, _ in
                    stops.withValue { $0.append(session) }
                    // A slow server. The player must not wait for it.
                    try? await Task.sleep(for: .seconds(3))
                })
        }

        func finish() {
            player.stop()
            stub.invalidate()
            try? FileManager.default.removeItem(at: folder)
        }

        var plays: [String] { reports.value.filter { $0.hasPrefix("play") } }

        static func tracks(_ names: [String]) -> [MediaItem] {
            names.map { MediaItem(ratingKey: $0, title: $0, type: "track") }
        }

        /// 8 kHz mono 16-bit zeros.
        static func silence(seconds: Double) -> Data {
            let bytes = UInt32(seconds * 8000) * 2
            var data = Data()
            func add<T: FixedWidthInteger>(_ value: T) {
                withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
            }
            data.append(Data("RIFF".utf8)); add(36 + bytes); data.append(Data("WAVEfmt ".utf8))
            add(UInt32(16)); add(UInt16(1)); add(UInt16(1)); add(UInt32(8000)); add(UInt32(16000))
            add(UInt16(2)); add(UInt16(16)); data.append(Data("data".utf8)); add(bytes)
            data.append(Data(count: Int(bytes)))
            return data
        }
    }

    private func until(_ seconds: Double = 8, _ condition: () -> Bool) async -> Bool {
        let deadline = Date.now.addingTimeInterval(seconds)
        while Date.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    private func prepared(_ fixture: Fixture) -> String? {
        fixture.player.preparation.prepared?.ratingKey
    }

    @Test func aQueuePlaysThroughWithOnePlayPerSong() async throws {
        let f = try Fixture()
        defer { f.finish() }
        f.player.play(tracks: Fixture.tracks(["a", "b", "c"]), startingAt: 0)
        #expect(await until { prepared(f) == "b" })
        #expect(f.player.current?.ratingKey == "a")
        #expect(await until { f.player.current?.ratingKey == "b" })
        #expect(f.player.isPlaying)
        #expect(await until { f.player.current?.ratingKey == "c" })
        #expect(await until { !f.player.isPlaying })
        #expect(f.player.current?.ratingKey == "c")
        #expect(prepared(f) == nil)
        #expect(await until { f.plays.count >= 3 })
        #expect(f.plays == ["play a", "play b", "play c"])
        #expect(f.stops.value.isEmpty, "Plex songs have no conversion to stop")
        // The final position belongs to the song that ended, not to its successor.
        #expect(await until { f.reports.value.filter { $0.hasPrefix("stop") }.count >= 3 })
        let stops = f.reports.value.filter { $0.hasPrefix("stop") }.map { $0.split(separator: " ") }
        #expect(stops.map { $0[1] } == ["a", "b", "c"])
        #expect(stops.allSatisfy { (1900...2100).contains(Int($0[2]) ?? 0) })
        // Play after the end starts from the top.
        f.player.togglePlayPause()
        #expect(f.player.current?.ratingKey == "a")
        #expect(f.player.isPlaying)
    }

    @Test func queueShuffleAndRepeatChangesReplaceThePreparedSong() async throws {
        let f = try Fixture(seconds: 6)
        defer { f.finish() }
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        #expect(await until { prepared(f) == "b" })
        f.player.playNext(Fixture.tracks(["c"]))
        #expect(prepared(f) == nil)
        #expect(await until { prepared(f) == "c" })
        f.player.remove(at: 1)
        #expect(await until { prepared(f) == "b" })
        f.player.cycleRepeatMode() // all
        #expect(prepared(f) == "b")
        f.player.cycleRepeatMode() // one
        #expect(prepared(f) == nil)
        f.player.cycleRepeatMode() // off
        #expect(await until { prepared(f) == "b" })
        f.player.clearUpcoming()
        #expect(prepared(f) == nil)
        #expect(f.player.current?.ratingKey == "a")
        #expect(f.player.isPlaying)
    }

    @Test func pauseVideoAndServerChangeReleaseThePreparedSong() async throws {
        let f = try Fixture(seconds: 6)
        defer { f.finish() }
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        #expect(await until { prepared(f) == "b" })
        f.player.togglePlayPause()
        #expect(prepared(f) == nil)
        f.player.togglePlayPause()
        #expect(await until { prepared(f) == "b" })
        f.player.pauseForVideo()
        #expect(prepared(f) == nil)
        #expect(!f.player.isPlaying)
        f.player.togglePlayPause()
        #expect(f.player.current?.ratingKey == "a")
        #expect(await until { prepared(f) == "b" })
        f.model.serverToken = "another-token"
        f.player.stopIfBrowseSessionChanged()
        #expect(prepared(f) == nil)
        #expect(f.player.queue.isEmpty)
        #expect(f.plays.isEmpty)
    }

    @Test func nextUsesThePreparedSongAndPreviousReturns() async throws {
        let f = try Fixture(seconds: 6)
        defer { f.finish() }
        f.player.play(tracks: Fixture.tracks(["a", "b", "c"]), startingAt: 0)
        #expect(await until { prepared(f) == "b" })
        f.player.next()
        #expect(f.player.current?.ratingKey == "b")
        #expect(f.player.isPlaying)
        #expect(await until { f.player.elapsedSeconds > 0.3 && prepared(f) == "c" })
        f.player.previous()
        #expect(f.player.current?.ratingKey == "a")
        #expect(await until { f.player.elapsedSeconds > 0.3 })
        #expect(f.plays.isEmpty, "a skipped song is not a play")
    }

    @Test func repeatOneReplaysAndCountsEachLoop() async throws {
        let f = try Fixture(seconds: 1.5)
        defer { f.finish() }
        f.player.cycleRepeatMode()
        f.player.cycleRepeatMode()
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        #expect(await until { f.plays.count == 2 })
        #expect(f.plays == ["play a", "play a"])
        #expect(f.player.current?.ratingKey == "a")
        #expect(prepared(f) == nil)
        #expect(f.player.isPlaying)
    }

    @Test func repeatAllWrapsToTheFirstSong() async throws {
        let f = try Fixture(seconds: 1.5)
        defer { f.finish() }
        f.player.cycleRepeatMode()
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 1)
        #expect(await until { prepared(f) == "a" })
        #expect(await until { f.player.current?.ratingKey == "a" })
        #expect(await until { f.plays == ["play b"] })
    }

    @Test func aNextSongThatCannotLoadIsSkippedWithoutStoppingTheCurrentOne() async throws {
        let f = try Fixture()
        defer { f.finish() }
        f.missing.withValue { $0 = ["b"] }
        f.player.play(tracks: Fixture.tracks(["a", "b", "c"]), startingAt: 0)
        #expect(await until { f.player.elapsedSeconds > 1 })
        #expect(f.player.current?.ratingKey == "a")
        #expect(f.player.playbackErrorMessage == nil)
        #expect(await until { f.player.current?.ratingKey == "c" })
        #expect(await until { f.plays == ["play a", "play c"] })
    }

    // MARK: Conversions on Jellyfin and Emby

    private func stopped(_ fixture: Fixture) -> [String] { fixture.stops.value.map(\.id) }

    @Test(arguments: [MediaBackendKind.jellyfin, .emby])
    func leavingASongStopsOnlyItsOwnConversion(backend: MediaBackendKind) async throws {
        let f = try Fixture(seconds: 6, backend: backend)
        defer { f.finish() }
        f.player.play(tracks: Fixture.tracks(["a", "b", "c", "d"]), startingAt: 0)
        #expect(await until { prepared(f) == "b" })
        let a = try #require(f.player.items.currentSession?.id)
        let b = try #require(f.player.items.nextSession?.id)
        #expect(a != b)
        #expect(stopped(f).isEmpty, "preparing a song leaves the current one alone")
        // Skip to the prepared song.
        f.player.next()
        #expect(f.player.items.currentSession?.id == b, "the prepared item keeps the session in its address")
        #expect(f.player.isPlaying)
        #expect(await until { stopped(f) == [a] })
        // Skip before anything is prepared.
        f.player.next()
        let c = try #require(f.player.items.currentSession?.id)
        #expect(await until { stopped(f) == [a, b] })
        // Stop ends the current song and the prepared one.
        #expect(await until { prepared(f) == "d" })
        let d = try #require(f.player.items.nextSession?.id)
        f.player.stop()
        #expect(await until { stopped(f).count == 4 })
        #expect(stopped(f) == [a, b, c, d])
        #expect(Set([a, b, c, d]).count == 4)
    }

    @Test(arguments: [MediaBackendKind.jellyfin, .emby])
    func droppingThePreparedSongLeavesTheCurrentConversion(backend: MediaBackendKind) async throws {
        let f = try Fixture(seconds: 6, backend: backend)
        defer { f.finish() }
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        #expect(await until { prepared(f) == "b" })
        let a = try #require(f.player.items.currentSession?.id)
        var dropped = [try #require(f.player.items.nextSession?.id)]
        f.player.playNext(Fixture.tracks(["c"]))
        #expect(await until { stopped(f) == dropped })
        #expect(await until { prepared(f) == "c" })
        dropped.append(try #require(f.player.items.nextSession?.id))
        // Video takes over. The song is only paused, so its conversion stays.
        f.player.pauseForVideo()
        #expect(await until { stopped(f) == dropped })
        f.player.togglePlayPause()
        #expect(await until { prepared(f) == "c" })
        #expect(f.player.items.nextSession.map { !dropped.contains($0.id) } == true, "prepared again, new session")
        #expect(f.player.items.currentSession?.id == a)
        #expect(!stopped(f).contains(a))
    }

    @Test func songsThatEndByThemselvesStopTheirConversions() async throws {
        let f = try Fixture(seconds: 1.5, backend: .emby)
        defer { f.finish() }
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        #expect(await until { prepared(f) == "b" })
        let a = try #require(f.player.items.currentSession?.id)
        let b = try #require(f.player.items.nextSession?.id)
        #expect(await until { f.player.current?.ratingKey == "b" })
        #expect(await until { stopped(f) == [a] })
        #expect(await until { !f.player.isPlaying })
        #expect(await until { stopped(f) == [a, b] })
        // Play after the end is a new start.
        f.player.togglePlayPause()
        let again = try #require(f.player.items.currentSession?.id)
        #expect(again != a && again != b)
        // The parked song leaves only now, which sends its stop once more.
        #expect(await until { stopped(f).count == 3 })
        #expect(stopped(f) == [a, b, b])
    }

    @Test func eachRepeatOfASongIsANewStart() async throws {
        let f = try Fixture(seconds: 1.5, backend: .jellyfin)
        defer { f.finish() }
        f.player.cycleRepeatMode()
        f.player.cycleRepeatMode()
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        let first = try #require(f.player.items.currentSession?.id)
        #expect(await until { f.player.items.currentSession?.id != first })
        #expect(f.player.current?.ratingKey == "a")
        #expect(f.player.isPlaying)
        #expect(await until { stopped(f) == [first] })
    }

    @Test func aPreparedSongThatFailsIsStoppedAndSkipped() async throws {
        let f = try Fixture(backend: .emby)
        defer { f.finish() }
        f.missing.withValue { $0 = ["b"] }
        f.player.play(tracks: Fixture.tracks(["a", "b", "c"]), startingAt: 0)
        let a = try #require(f.player.items.currentSession?.id)
        #expect(await until { stopped(f).count == 1 })
        #expect(f.player.current?.ratingKey == "a")
        #expect(!stopped(f).contains(a))
        #expect(await until { f.player.current?.ratingKey == "c" })
        // The failed preparation, the song before it and its own failed turn.
        #expect(await until { Set(stopped(f)).count == 3 })
        #expect(stopped(f).contains(a))
        #expect(f.player.items.currentSession.map { !stopped(f).contains($0.id) } == true)
    }

    @Test(arguments: [MediaBackendKind.jellyfin, .emby])
    func aStopReachesTheServerTheSongStartedOn(backend: MediaBackendKind) async throws {
        let f = try Fixture(seconds: 6, backend: backend)
        defer { f.finish() }
        f.player.play(tracks: Fixture.tracks(["a"]), startingAt: 0)
        let started = try #require(f.player.items.currentSession)
        f.model.jellyfinServerBaseURL = URL(string: "https://other.example.internal")
        f.model.embyServerBaseURL = URL(string: "https://other.example.internal")
        f.model.jellyfinAccessToken = nil
        f.model.embyAccessToken = nil
        f.player.stopIfBrowseSessionChanged()
        #expect(await until { f.stops.value == [started] })

        let sent = TestLockedBox<[URLRequest]>([])
        let stub = TestURLProtocolStub { request in
            sent.withValue { $0.append(request) }
            return (HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { stub.invalidate() }
        await MusicStreamResolver.stopConversion(started, appModel: f.model,
                                                 urlSession: URLSession(configuration: stub.configuration))
        let request = try #require(sent.value.first)
        let url = try #require(request.url)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(sent.value.count == 1)
        #expect(request.httpMethod == "DELETE")
        #expect(url.host == "\(backend.rawValue).example.internal")
        #expect(url.path.hasSuffix("/Videos/ActiveEncodings"))
        #expect(query.first { $0.name.lowercased() == "playsessionid" }?.value == started.id)
        #expect(query.first { $0.name.lowercased() == "deviceid" }?.value == "next-track")
        #expect(request.value(forHTTPHeaderField: "Authorization")?.contains("token-A") == true)
    }

    @Test(arguments: [MediaBackendKind.jellyfin, .emby])
    func theAddressCarriesItsSessionAndStillMatchesThePreparedSong(backend: MediaBackendKind) throws {
        let f = try Fixture(backend: backend)
        defer { f.finish() }
        let song = Fixture.tracks(["a"])[0]
        func resolve() throws -> MusicStreamResolver.Stream { try MusicStreamResolver.stream(for: song, appModel: f.model) }
        let first = try resolve(), second = try resolve()
        for stream in [first, second] {
            let query = URLComponents(url: stream.url, resolvingAgainstBaseURL: false)?.queryItems
            #expect(query?.first { $0.name == "PlaySessionId" }?.value == stream.playSession?.id)
        }
        #expect(first.playSession?.id != second.playSession?.id)
        #expect(first.hasSameSource(as: second))
        f.model.jellyfinAccessToken = "token-B"
        f.model.embyAccessToken = "token-B"
        #expect(try !first.hasSameSource(as: resolve()))
    }
}
