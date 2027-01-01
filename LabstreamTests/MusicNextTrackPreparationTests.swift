import AVFoundation
import Foundation
import Observation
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
        let avPlayer = StatusPlayer()
        let reports = TestLockedBox<[String]>([])
        /// The positions of the pauses reported to Plex, in milliseconds.
        let pauses = TestLockedBox<[Int]>([])
        private let stub: TestURLProtocolStub
        let missing = TestLockedBox<Set<String>>([])
        /// Songs whose file isn't audio.
        let damaged = TestLockedBox<Set<String>>([])
        /// Songs the server lists without a file.
        let withoutFile = TestLockedBox<Set<String>>([])
        /// Plex addresses where nothing listens. A song from one of them really fails to connect.
        let unreachable = TestLockedBox<Set<URL>>([])
        /// The play sessions the player asked to stop, in order.
        let stops = TestLockedBox<[MusicPlaySession]>([])

        /// Songs are always local files. On Jellyfin and Emby they carry the play session of
        /// the address the app would have used.
        init(seconds: Double = 2, backend: MediaBackendKind = .plex,
             addressGate: ServerAddressGate = .shared, streamAddress: URL? = nil) throws {
            folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("music-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let wav = Fixture.silence(seconds: seconds)
            for name in ["a", "b", "c", "d"] {
                try wav.write(to: folder.appendingPathComponent("\(name).wav"))
            }
            try Data("not audio".utf8).write(to: folder.appendingPathComponent("damaged.wav"))
            let reports = reports, pauses = pauses
            stub = TestURLProtocolStub { request in
                let url = request.url!
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                func value(_ name: String) -> String { query.first { $0.name == name }?.value ?? "" }
                if url.path.hasSuffix("scrobble") {
                    reports.withValue { $0.append("play \(value("key"))") }
                } else if url.path.hasSuffix("timeline"), value("state") == "stopped" {
                    reports.withValue { $0.append("stop \(value("ratingKey")) \(value("time"))") }
                } else if url.path.hasSuffix("timeline"), value("state") == "paused" {
                    pauses.withValue { $0.append(Int(value("time")) ?? 0) }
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
            let damaged = damaged, withoutFile = withoutFile
            let folder = folder, missing = missing, stops = stops, unreachable = unreachable
            player = MusicPlayerController(
                appModel: model, artworkPipeline: ArtworkPipeline(), addressGate: addressGate,
                items: MusicItemQueue(player: avPlayer),
                resolveStream: { track, model in
                    if withoutFile.value.contains(track.ratingKey) {
                        throw MusicStreamResolver.ResolveError.noPlayableFile
                    }
                    if let streamAddress { return .init(url: streamAddress, headers: [:]) }
                    let name = missing.value.contains(track.ratingKey) ? "missing"
                        : damaged.value.contains(track.ratingKey) ? "damaged" : track.ratingKey
                    let session = model.activeBackend == .plex
                        ? nil : try MusicStreamResolver.stream(for: track, appModel: model).playSession
                    let server = model.activeBackend == .plex ? model.serverBaseURL : nil
                    let isDead = server.map { unreachable.value.contains($0) } ?? false
                    return .init(url: isDead ? URL(string: "http://127.0.0.1:9/\(name).wav")!
                                     : folder.appendingPathComponent("\(name).wav"),
                                 headers: [:], playSession: session, plexServer: server)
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

    /// The real player, except that a test can set the status it reports. The real one disagrees with
    /// `rate` for some milliseconds only, too briefly to test (#782).
    private final class StatusPlayer: AVQueuePlayer, @unchecked Sendable {
        let reported = TestLockedBox<AVPlayer.TimeControlStatus?>(nil)
        override var timeControlStatus: AVPlayer.TimeControlStatus {
            reported.value ?? super.timeControlStatus
        }
    }

    /// Notices every time `isPlaying` was false, however briefly. Polling would miss most of them.
    @MainActor
    private final class PauseLog {
        private let player: MusicPlayerController
        private var sawPause = false
        var wasEverPaused: Bool { sawPause || !player.isPlaying }

        init(_ player: MusicPlayerController) {
            self.player = player
            sawPause = !player.isPlaying
            track()
        }

        private func track() {
            withObservationTracking { _ = player.isPlaying } onChange: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Called before the change, so this is the value that ends now.
                    if !self.player.isPlaying { self.sawPause = true }
                    self.track()
                }
            }
        }
    }

    /// Writes down each change of song and of `isPlaying` as it happens. A busy Mac can hold up a polling
    /// test for longer than a song lasts.
    @MainActor
    private final class PlaybackLog {
        struct State: Equatable {
            let song: String?
            let isPlaying: Bool
            /// How far the song had got when this state ended.
            let elapsed: Double
            /// What was prepared when this state ended.
            let prepared: String?
        }

        private let player: MusicPlayerController
        private var ended: [State] = []
        var states: [State] { ended + [now] }
        /// The songs in the order they became current.
        var songs: [String] {
            states.compactMap(\.song).reduce(into: []) { if $0.last != $1 { $0.append($1) } }
        }

        init(_ player: MusicPlayerController) {
            self.player = player
            track()
        }

        private var now: State {
            State(song: player.current?.ratingKey, isPlaying: player.isPlaying, elapsed: player.elapsedSeconds,
                  prepared: player.preparation.prepared?.ratingKey)
        }

        func prepared(toFollow song: String) -> String? { states.first { $0.song == song && $0.prepared != nil }?.prepared }

        private func track() {
            withObservationTracking { _ = (player.current, player.isPlaying) } onChange: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Called before the change, so this is the state that ends now.
                    self.ended.append(self.now)
                    self.track()
                }
            }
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
        let log = PlaybackLog(f.player)
        // As long as the waits for the three songs had together.
        #expect(await until(24) { f.player.current?.ratingKey == "c" && !f.player.isPlaying })
        #expect(log.songs == ["a", "b", "c"])
        #expect(log.prepared(toFollow: "a") == "b")
        for song in ["a", "b", "c"] {
            #expect(log.states.contains { $0.song == song && $0.isPlaying }, "\(song) never played")
        }
        // The song changes just before `isPlaying` does, so a song that starts paused can look as if it played.
        #expect(!log.states.contains { !$0.isPlaying && $0.elapsed < 0.1 }, "a song started paused")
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
        // A play counts from 90% of the song, so the second one can arrive just before the repeat.
        #expect(await until { f.player.isPlaying })
        // The pause at the end of the song must not be reported for the repeat (#782).
        #expect(f.pauses.value.allSatisfy { $0 > 1000 }, "\(f.pauses.value)")
    }

    /// Values seen from the real player, see `isPlaying(was:status:rate:)`.
    @Test func onlyAPauseWithoutARateEndsPlaying() {
        typealias Player = MusicPlayerController
        #expect(Player.isPlaying(was: true, status: .paused, rate: 1), "the start of a new song")
        #expect(Player.isPlaying(was: true, status: .playing, rate: 0), "the end of a song, before the pause")
        #expect(!Player.isPlaying(was: true, status: .paused, rate: 0))
        #expect(!Player.isPlaying(was: false, status: .playing, rate: 0), "a pause isn't undone")
        #expect(Player.isPlaying(was: false, status: .waitingToPlayAtSpecifiedRate, rate: 1))
    }

    @Test func repeatAllWrapsToTheFirstSong() async throws {
        let f = try Fixture(seconds: 1.5)
        defer { f.finish() }
        f.player.cycleRepeatMode()
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 1)
        let log = PlaybackLog(f.player)
        // The queue goes round without an end, so later songs can have started by now.
        #expect(await until(16) { f.plays.count >= 2 })
        #expect(f.plays.prefix(2) == ["play b", "play a"])
        #expect(log.songs.prefix(2) == ["b", "a"])
        #expect(log.prepared(toFollow: "b") == "a")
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

    /// The player loads a stream by itself, so nothing may be loaded before the address is checked.
    @Test func aSongWaitsUntilItsServerAnswers() async throws {
        let address = try #require(URL(string: "http://127.0.0.1:9"))
        let id = TestLockedBox("other-server"), asked = TestLockedBox(0)
        let gate = ServerAddressGate { request in
            asked.withValue { $0 += 1 }
            return (Data(#"{"Id":"\#(id.value)"}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        gate.addServer("home", backend: .jellyfin, addresses: [address])
        let f = try Fixture(backend: .jellyfin, addressGate: gate, streamAddress: address.appendingPathComponent("a.wav"))
        defer { f.finish() }
        f.player.play(tracks: Fixture.tracks(["a"]), startingAt: 0)
        #expect(await until { f.player.playbackErrorMessage == "Couldn't reach the server." })
        #expect(f.player.items.current == nil)
        #expect(!f.player.isPlaying)
        #expect(f.player.current?.ratingKey == "a")

        // Play tries the same song again.
        id.withValue { $0 = "home" }
        f.player.togglePlayPause()
        #expect(await until { f.player.items.current != nil })
        #expect(asked.value == 2)
    }

    /// The new song is current at once, and what the listener does during the wait counts.
    @Test func aPauseOrVideoDuringTheServerCheckIsKept() async throws {
        let address = try #require(URL(string: "http://127.0.0.1:9"))
        for startsVideo in [false, true] {
            let answer = TestGate()
            let gate = ServerAddressGate { request in
                await answer.wait()
                return (Data(#"{"Id":"home"}"#.utf8),
                        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            gate.addServer("home", backend: .jellyfin, addresses: [address])
            let f = try Fixture(backend: .jellyfin, addressGate: gate,
                                streamAddress: address.appendingPathComponent("a.wav"))
            defer { f.finish() }
            f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 1)
            #expect(f.player.current?.ratingKey == "b")
            #expect(f.player.isPlaying)
            if startsVideo { f.player.pauseForVideo() } else { f.player.togglePlayPause() }
            #expect(!f.player.isPlaying)
            await answer.open()
            #expect(await until { gate.isReady(address) })
            try await Task.sleep(for: .milliseconds(200))
            #expect(!f.player.isPlaying)
            #expect((f.player.items.current == nil) == startsVideo)
        }
    }

    // MARK: A server that moves to another address (#687)

    private static let remote = URL(string: "https://remote.example.internal")!

    /// Sign in to a server with an identity, so another address is still the same server. `check`
    /// stands in for the test of its addresses. It waits for the gate and then moves or stays.
    private func expectMove(_ f: Fixture, moves: Bool = true) throws -> (gate: TestGate, checks: TestLockedBox<Int>) {
        let server = PlexDevice(name: "One", clientIdentifier: "server-1", provides: "server", connections: [])
        f.model.applyPlexBrowseSession(accountToken: "account", servers: [server], selectedServer: server,
                                       serverToken: "test-token",
                                       baseURL: try #require(URL(string: "https://plex.example.internal")),
                                       isLocal: true, accountProfile: nil)
        let gate = TestGate(), checks = TestLockedBox(0)
        let model = f.model
        model.onPlexConnectionFailed = { [weak model] in
            checks.withValue { $0 += 1 }
            await gate.wait()
            if moves { model?.movePlexServerAddress(to: Self.remote, isLocal: false) }
        }
        return (gate, checks)
    }

    private func preparedAddress(_ f: Fixture) -> URL? { f.player.preparation.prepared?.stream.plexServer }

    @Test func aNextSongPreparedAtTheOldAddressIsPreparedAgain() async throws {
        let f = try Fixture(seconds: 6)
        defer { f.finish() }
        _ = try expectMove(f)
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        #expect(await until { prepared(f) == "b" })
        let old = try #require(f.player.items.next)
        let current = f.player.items.current
        f.model.movePlexServerAddress(to: Self.remote, isLocal: false)
        #expect(await until { preparedAddress(f) == Self.remote })
        #expect(f.player.items.next !== old)
        #expect(f.player.items.current === current, "the song that is playing is not restarted")
        #expect(f.player.isPlaying)
    }

    /// The player goes on by itself, or the listener skips, before the next tick sees the new address.
    @Test(arguments: [true, false])
    func aSongPreparedAtTheOldAddressIsNeverStarted(byItself: Bool) async throws {
        let f = try Fixture(seconds: 6)
        defer { f.finish() }
        _ = try expectMove(f)
        f.player.play(tracks: Fixture.tracks(["a", "b", "c"]), startingAt: 0)
        #expect(await until { prepared(f) == "b" })
        let old = try #require(f.player.items.next)
        f.model.movePlexServerAddress(to: Self.remote, isLocal: false)
        if byItself {
            f.player.items.player.advanceToNextItem()
            f.player.cycleRepeatMode() // any action first catches up with the player
        } else {
            f.player.next()
        }
        #expect(f.player.current?.ratingKey == "b")
        #expect(f.player.items.current !== old)
        #expect(f.player.isPlaying)
        #expect(await until { f.player.elapsedSeconds > 0.3 })
    }

    /// The player has already gone on to the prepared song when the failure is handled.
    @Test(arguments: [true, false])
    func aFailedSongContinuesFromTheNewAddress(movedOn: Bool) async throws {
        let f = try Fixture(seconds: 6)
        defer { f.finish() }
        let (gate, checks) = try expectMove(f)
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        #expect(await until { prepared(f) == "b" && f.player.elapsedSeconds > 1.2 })
        let failed = try #require(f.player.items.current), old = try #require(f.player.items.next)
        let position = f.player.elapsedSeconds
        f.player.handleTrackFailure(URLError(.networkConnectionLost))
        if movedOn { f.player.items.player.advanceToNextItem() }
        #expect(await until { checks.value == 1 })
        // Nothing sounds during the wait, and the listener still sees the same song.
        try await Task.sleep(for: .milliseconds(700))
        #expect(f.player.items.player.rate == 0)
        #expect(f.player.current?.ratingKey == "a")
        #expect(f.player.isPlaying)
        #expect(f.player.elapsedSeconds == position)

        await gate.open()
        #expect(await until { f.player.items.current !== failed })
        #expect(f.player.current?.ratingKey == "a")
        #expect(f.player.items.current !== old)
        #expect(await until { f.player.elapsedSeconds > position + 0.3 })
        #expect(await until { preparedAddress(f) == Self.remote && prepared(f) == "b" })
        #expect(checks.value == 1)
        #expect(f.plays.isEmpty)
    }

    @Test func aFailedSongGivesWayToThePreparedOneWhenTheServerStays() async throws {
        let f = try Fixture(seconds: 6)
        defer { f.finish() }
        let (gate, checks) = try expectMove(f, moves: false)
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        #expect(await until { prepared(f) == "b" })
        let next = try #require(f.player.items.next)
        f.player.handleTrackFailure(URLError(.timedOut))
        let pauses = PauseLog(f.player)
        await gate.open()
        #expect(await until { f.player.current?.ratingKey == "b" })
        #expect(f.player.items.current === next, "it is loaded already")
        #expect(f.player.isPlaying)
        #expect(await until { f.player.elapsedSeconds > 0.3 })
        #expect(!pauses.wasEverPaused, "the new song starts without a pause (#782)")
        #expect(checks.value == 1)
    }

    /// "a" fails while "b" is prepared, and the listener removes the song before "a".
    @Test func aQueueEditDuringTheWaitKeepsTheFailedSong() async throws {
        let f = try Fixture(seconds: 6)
        defer { f.finish() }
        let (gate, _) = try expectMove(f)
        f.player.play(tracks: Fixture.tracks(["c", "a", "b"]), startingAt: 1)
        #expect(await until { prepared(f) == "b" })
        let failed = f.player.items.current
        f.player.handleTrackFailure(URLError(.timedOut))
        f.player.remove(at: 0)
        await gate.open()
        #expect(await until { f.player.items.current !== failed })
        #expect(f.player.current?.ratingKey == "a")
        #expect(f.player.queue.map(\.ratingKey) == ["a", "b"])
    }

    @Test(arguments: [true, false])
    func aPauseDuringTheWaitKeepsEverySongSilent(moves: Bool) async throws {
        let f = try Fixture(seconds: 6)
        defer { f.finish() }
        let (gate, _) = try expectMove(f, moves: moves)
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        #expect(await until { prepared(f) == "b" })
        f.player.handleTrackFailure(URLError(.timedOut))
        f.player.togglePlayPause()
        await gate.open()
        try await Task.sleep(for: .milliseconds(700))
        #expect(!f.player.isPlaying)
        #expect(f.player.items.player.rate == 0)
        #expect(f.player.current?.ratingKey == "a")
        #expect(prepared(f) == nil)
        f.player.togglePlayPause()
        #expect(f.player.isPlaying)
        #expect(f.player.current?.ratingKey == "a")
    }

    @Test func aVideoStartedDuringTheWaitKeepsMusicSilent() async throws {
        let f = try Fixture(seconds: 6)
        defer { f.finish() }
        let (gate, _) = try expectMove(f)
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        #expect(await until { prepared(f) == "b" })
        f.player.handleTrackFailure(URLError(.timedOut))
        f.player.pauseForVideo()
        await gate.open()
        try await Task.sleep(for: .milliseconds(700))
        #expect(!f.player.isPlaying)
        #expect(f.player.items.player.rate == 0)
        #expect(f.player.current?.ratingKey == "a")
    }

    /// The real failure, as the system reports it, starts the check and the song plays at the new address.
    @Test func aSongThatReallyCannotConnectPlaysFromTheNewAddress() async throws {
        let f = try Fixture(seconds: 6)
        defer { f.finish() }
        let (gate, checks) = try expectMove(f)
        f.unreachable.withValue { $0 = [URL(string: "https://plex.example.internal")!] }
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        #expect(await until { checks.value == 1 })
        #expect(f.player.items.current?.status == .failed)
        #expect(f.player.current?.ratingKey == "a")
        await gate.open()
        #expect(await until { f.player.elapsedSeconds > 0.3 })
        #expect(f.player.current?.ratingKey == "a")
        #expect(f.player.isPlaying)
        #expect(f.player.playbackErrorMessage == nil)
    }

    /// The player is empty after the wait. The report must still name where the listener was.
    @Test func stoppingAfterAFailedWaitReportsTheListenersPosition() async throws {
        let f = try Fixture(seconds: 6)
        defer { f.finish() }
        let (gate, checks) = try expectMove(f, moves: false)
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        #expect(await until { prepared(f) == "b" && f.player.elapsedSeconds > 1.2 })
        f.player.handleTrackFailure(URLError(.timedOut))
        f.player.items.player.advanceToNextItem()
        f.player.togglePlayPause()
        #expect(await until { checks.value == 1 })
        await gate.open()
        #expect(await until { prepared(f) == nil })
        f.player.stop()
        #expect(await until { f.reports.value.contains { $0.hasPrefix("stop") } })
        let stop = try #require(f.reports.value.first { $0.hasPrefix("stop") }).split(separator: " ")
        #expect(stop[1] == "a")
        #expect((1200...3000).contains(Int(stop[2]) ?? 0))
        #expect(f.plays.isEmpty)
    }

    #if !os(macOS)
    /// A new song can report paused while it starts (#782). A call then must not end the music for good.
    @Test func aCallJustAfterASongStartsLetsItPlayOnAfterwards() async throws {
        let f = try Fixture(seconds: 6)
        defer { f.finish() }
        f.avPlayer.reported.withValue { $0 = .paused }
        f.player.play(tracks: Fixture.tracks(["a"]), startingAt: 0)
        try #require(f.avPlayer.rate == 1)
        pause(f, by: .call)
        #expect(f.avPlayer.rate == 0, "the call pauses the song")
        // The system silences the player during a call in any case.
        f.avPlayer.pause()
        f.avPlayer.reported.withValue { $0 = nil }
        #expect(await until { !f.player.isPlaying })
        endCall(f)
        #expect(f.avPlayer.rate == 1)
        #expect(await until { f.player.isPlaying && f.player.elapsedSeconds > 0 })
    }

    /// The status can also be late after a pause. The listener's pause outlasts a call.
    @Test(arguments: [AVPlayer.TimeControlStatus.paused, .playing, .waitingToPlayAtSpecifiedRate])
    func aCallNeverResumesASongTheListenerPaused(status: AVPlayer.TimeControlStatus) async throws {
        let f = try Fixture(seconds: 6)
        defer { f.finish() }
        f.player.play(tracks: Fixture.tracks(["a"]), startingAt: 0)
        #expect(await until { f.player.elapsedSeconds > 0 })
        f.player.togglePlayPause()
        f.avPlayer.reported.withValue { $0 = status }
        pause(f, by: .call)
        f.avPlayer.reported.withValue { $0 = nil }
        endCall(f)
        #expect(f.avPlayer.rate == 0)
        try await Task.sleep(for: .milliseconds(300))
        #expect(f.avPlayer.rate == 0)
        #expect(!f.player.isPlaying)
    }

    /// The listener can pause during a call too: before the app shows the call's pause, or after
    /// pressing Play. The end of the call must not undo that.
    @Test(arguments: [false, true])
    func aPauseDuringACallOutlastsIt(afterPlay: Bool) async throws {
        let f = try Fixture(seconds: 6)
        defer { f.finish() }
        f.player.play(tracks: Fixture.tracks(["a"]), startingAt: 0)
        #expect(await until { f.player.elapsedSeconds > 0 })
        pause(f, by: .call)
        if afterPlay {
            try #require(await until { !f.player.isPlaying })
            f.player.togglePlayPause()
        }
        try #require(f.player.isPlaying)
        f.player.togglePlayPause()
        endCall(f)
        #expect(f.avPlayer.rate == 0)
        try await Task.sleep(for: .milliseconds(300))
        #expect(f.avPlayer.rate == 0)
        #expect(!f.player.isPlaying)
    }

    /// Headphones disconnect while a failed song waits. Music must not come out of the speaker.
    @Test(arguments: [true, false])
    func disconnectedHeadphonesDuringTheWaitKeepMusicSilent(moves: Bool) async throws {
        let f = try Fixture(seconds: 6)
        defer { f.finish() }
        let (gate, checks) = try expectMove(f, moves: moves)
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        #expect(await until { prepared(f) == "b" })
        f.player.handleTrackFailure(URLError(.timedOut))
        #expect(await until { checks.value == 1 })
        f.player.audioSession.handleRouteChange(
            reasonRaw: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue)
        #expect(!f.player.isPlaying)
        await gate.open()
        try await Task.sleep(for: .milliseconds(700))
        #expect(!f.player.isPlaying)
        #expect(f.player.items.player.rate == 0)
        #expect(f.player.current?.ratingKey == "a")
    }

    /// A call has already stopped the player when the failure arrives. Nothing may start during the call.
    @Test func aFailureDuringACallStaysSilent() async throws {
        let f = try Fixture(seconds: 6)
        defer { f.finish() }
        let (gate, checks) = try expectMove(f)
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        #expect(await until { prepared(f) == "b" })
        f.player.items.player.pause()
        f.player.audioSession.handleInterruption(
            typeRaw: AVAudioSession.InterruptionType.began.rawValue, optionsRaw: nil)
        f.player.handleTrackFailure(URLError(.timedOut))
        #expect(await until { checks.value == 1 })
        await gate.open()
        try await Task.sleep(for: .milliseconds(700))
        #expect(!f.player.isPlaying)
        #expect(f.player.items.player.rate == 0)
        #expect(f.player.current?.ratingKey == "a")
    }

    /// A call during the wait holds the song back, and its end lets it play.
    @Test(arguments: [true, false])
    func aCallDuringTheWaitIsRespected(endsDuringTheWait: Bool) async throws {
        let f = try Fixture(seconds: 6)
        defer { f.finish() }
        let (gate, checks) = try expectMove(f)
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        #expect(await until { prepared(f) == "b" })
        let failed = f.player.items.current
        f.player.handleTrackFailure(URLError(.timedOut))
        #expect(await until { checks.value == 1 })
        let session = f.player.audioSession
        session.handleInterruption(typeRaw: AVAudioSession.InterruptionType.began.rawValue, optionsRaw: nil)
        #expect(!f.player.isPlaying)
        func endCall() {
            session.handleInterruption(typeRaw: AVAudioSession.InterruptionType.ended.rawValue,
                                       optionsRaw: AVAudioSession.InterruptionOptions.shouldResume.rawValue)
        }
        if endsDuringTheWait {
            endCall()
            #expect(f.player.items.player.rate == 0, "the song is still waiting")
        }
        await gate.open()
        #expect(await until { f.player.items.current !== failed })
        if !endsDuringTheWait {
            #expect(!f.player.isPlaying)
            #expect(f.player.items.player.rate == 0)
            endCall()
        }
        #expect(await until { f.player.isPlaying })
        #expect(f.player.current?.ratingKey == "a")
    }
    #endif

    /// Jellyfin and Emby have one address. A failed song is skipped at once, as before, and the
    /// prepared song keeps the session it was prepared under.
    @Test(arguments: [MediaBackendKind.jellyfin, .emby])
    func aFailedConvertedSongIsSkippedAndSessionsStaySeparate(backend: MediaBackendKind) async throws {
        let f = try Fixture(seconds: 6, backend: backend)
        defer { f.finish() }
        let checks = TestLockedBox(0)
        f.model.onPlexConnectionFailed = { checks.withValue { $0 += 1 } }
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        #expect(await until { prepared(f) == "b" })
        let a = try #require(f.player.items.currentSession?.id)
        let b = try #require(f.player.items.nextSession?.id)
        f.player.handleTrackFailure(URLError(.networkConnectionLost))
        #expect(f.player.current?.ratingKey == "b")
        #expect(f.player.items.currentSession?.id == b)
        #expect(f.player.isPlaying)
        #expect(await until { stopped(f) == [a] })
        #expect(checks.value == 0)
    }

    // MARK: A song that fails while music is paused (#789)

    enum Pause: CaseIterable, Sendable {
        case listener
        #if !os(macOS)
        case call, headphones
        #endif
    }
    enum Fault: CaseIterable, Sendable { case missingFile, damagedFile }
    struct PausedFailure: Sendable, CustomTestStringConvertible {
        let pause: Pause, fault: Fault, backend: MediaBackendKind
        var testDescription: String { "\(pause), \(fault), \(backend.rawValue)" }
        static let all = Pause.allCases.flatMap { pause in
            Fault.allCases.flatMap { fault in
                [MediaBackendKind.plex, .jellyfin, .emby].map { Self(pause: pause, fault: fault, backend: $0) }
            }
        }
    }

    private func breakSongs(_ names: Set<String>, _ fault: Fault, in f: Fixture) {
        switch fault {
        case .missingFile: f.missing.withValue { $0 = names }
        case .damagedFile: f.damaged.withValue { $0 = names }
        }
    }

    private func pause(_ f: Fixture, by pause: Pause) {
        switch pause {
        case .listener: f.player.togglePlayPause()
        #if !os(macOS)
        case .call:
            f.player.audioSession.handleInterruption(
                typeRaw: AVAudioSession.InterruptionType.began.rawValue, optionsRaw: nil)
        case .headphones:
            f.player.audioSession.handleRouteChange(
                reasonRaw: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue)
        #endif
        }
    }

    #if !os(macOS)
    private func endCall(_ f: Fixture) {
        f.player.audioSession.handleInterruption(
            typeRaw: AVAudioSession.InterruptionType.ended.rawValue,
            optionsRaw: AVAudioSession.InterruptionOptions.shouldResume.rawValue)
    }
    #endif

    /// The end of a call resumes music. After any other pause only the listener does.
    private func resume(_ f: Fixture, after pause: Pause) {
        #if !os(macOS)
        endCall(f)
        if pause == .call { return }
        #expect(!f.player.isPlaying)
        #expect(f.player.items.player.rate == 0)
        #endif
        f.player.togglePlayPause()
    }

    /// The pause comes before the song has loaded, so the song really fails while paused.
    private func failWhilePaused(_ f: Fixture, by pause: Pause) async throws {
        self.pause(f, by: pause)
        #expect(await until { f.player.playbackErrorMessage != nil })
        try await Task.sleep(for: .milliseconds(500))
        #expect(!f.player.isPlaying)
        #expect(f.player.items.player.rate == 0)
        #expect(f.player.current?.ratingKey == "a")
        #expect(f.player.playbackErrorMessage?.contains("\u{201C}a\u{201D}") == true)
    }

    /// Several songs are broken. None is passed over in silence, and going on finds the first good one.
    @Test(arguments: PausedFailure.all)
    func aSongThatFailsWhilePausedStartsNothing(_ failure: PausedFailure) async throws {
        let f = try Fixture(seconds: 6, backend: failure.backend)
        defer { f.finish() }
        breakSongs(["a", "b"], failure.fault, in: f)
        f.player.play(tracks: Fixture.tracks(["a", "b", "c"]), startingAt: 0)
        try await failWhilePaused(f, by: failure.pause)
        resume(f, after: failure.pause)
        #expect(await until { f.player.current?.ratingKey == "c" && f.player.elapsedSeconds > 0.3 })
        #expect(f.player.playbackErrorMessage == nil)
        #expect(f.plays.isEmpty)
    }

    /// The song can be there again when music goes on. It must not have been skipped.
    @Test(arguments: Pause.allCases, [MediaBackendKind.plex, .jellyfin, .emby])
    func aSongThatFailedWhilePausedIsTriedAgain(pause: Pause, backend: MediaBackendKind) async throws {
        let f = try Fixture(seconds: 6, backend: backend)
        defer { f.finish() }
        breakSongs(["a"], .missingFile, in: f)
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        try await failWhilePaused(f, by: pause)
        breakSongs([], .missingFile, in: f)
        resume(f, after: pause)
        #expect(await until { f.player.elapsedSeconds > 0.3 })
        #expect(f.player.current?.ratingKey == "a")
        #expect(f.player.playbackErrorMessage == nil)
    }

    /// The pause is over, so a later failure skips the song as usual.
    @Test(arguments: Pause.allCases, [MediaBackendKind.plex, .jellyfin, .emby])
    func aFailureAfterMusicWentOnSkipsTheSong(pause: Pause, backend: MediaBackendKind) async throws {
        let f = try Fixture(seconds: 6, backend: backend)
        defer { f.finish() }
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        #expect(await until { f.player.elapsedSeconds > 0.3 })
        self.pause(f, by: pause)
        #expect(await until { !f.player.isPlaying })
        resume(f, after: pause)
        #expect(await until { f.player.isPlaying })
        f.player.handleTrackFailure(URLError(.badServerResponse))
        #expect(f.player.current?.ratingKey == "b")
        #expect(await until { f.player.elapsedSeconds > 0.3 && f.player.isPlaying })
    }

    /// Next is a request to play, also when music is paused on a broken song.
    @Test func nextAfterAFailureWhilePausedPlaysTheFirstSongThatWorks() async throws {
        let f = try Fixture(seconds: 6)
        defer { f.finish() }
        breakSongs(["a"], .damagedFile, in: f)
        f.withoutFile.withValue { $0 = ["b"] }
        f.player.play(tracks: Fixture.tracks(["a", "b", "c"]), startingAt: 0)
        try await failWhilePaused(f, by: .listener)
        f.player.next()
        #expect(f.player.current?.ratingKey == "c")
        #expect(await until { f.player.elapsedSeconds > 0.3 })
    }

    /// The song turns out to have no file while it waits for its server, and the listener has paused.
    @Test(arguments: [MediaBackendKind.plex, .jellyfin, .emby])
    func aSongWithoutAFileStaysPausedAfterTheServerCheck(backend: MediaBackendKind) async throws {
        let address = try #require(URL(string: "http://127.0.0.1:9"))
        let answer = TestGate()
        let gate = ServerAddressGate { request in
            await answer.wait()
            return (Data(#"{"Id":"home","MediaContainer":{"machineIdentifier":"home"}}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        gate.addServer("home", backend: backend, addresses: [address])
        let f = try Fixture(backend: backend, addressGate: gate, streamAddress: address.appendingPathComponent("a.wav"))
        defer { f.finish() }
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        #expect(f.player.items.current == nil, "it waits for the server")
        f.player.togglePlayPause()
        f.withoutFile.withValue { $0 = ["a", "b"] }
        await answer.open()
        #expect(await until { f.player.playbackErrorMessage != nil })
        #expect(f.player.playbackErrorMessage == "\u{201C}a\u{201D} has no playable file.")
        #expect(!f.player.isPlaying)
        #expect(f.player.current?.ratingKey == "a")
        f.player.togglePlayPause()
        #expect(f.player.current?.ratingKey == "b", "Play goes on past it")
    }

    #if !os(macOS)
    /// The song fails near its end, when the next one is already prepared.
    @Test(arguments: [Pause.call, .headphones], [MediaBackendKind.plex, .jellyfin, .emby])
    func aFailureAfterASystemPauseStartsNothing(pause: Pause, backend: MediaBackendKind) async throws {
        let f = try Fixture(seconds: 6, backend: backend)
        defer { f.finish() }
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        #expect(await until { prepared(f) == "b" })
        self.pause(f, by: pause)
        #expect(await until { !f.player.isPlaying })
        f.player.handleTrackFailure(URLError(.badServerResponse))
        try await Task.sleep(for: .milliseconds(500))
        #expect(!f.player.isPlaying)
        #expect(f.player.items.player.rate == 0)
        #expect(f.player.current?.ratingKey == "a")
        #expect(prepared(f) == nil)
        endCall(f)
        if pause == .call {
            #expect(await until { f.player.isPlaying })
        } else {
            try await Task.sleep(for: .milliseconds(300))
            #expect(!f.player.isPlaying)
        }
        #expect(f.player.current?.ratingKey == "a")
    }
    #endif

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
        // Long enough that a slow machine can't reach the end again during the checks.
        let f = try Fixture(seconds: 4, backend: .jellyfin)
        defer { f.finish() }
        f.player.cycleRepeatMode()
        f.player.cycleRepeatMode()
        f.player.play(tracks: Fixture.tracks(["a", "b"]), startingAt: 0)
        let first = try #require(f.player.items.currentSession?.id)
        #expect(await until { f.player.items.currentSession?.id != first })
        #expect(f.player.current?.ratingKey == "a")
        #expect(f.player.isPlaying)
        let pauses = PauseLog(f.player)
        #expect(await until { f.player.elapsedSeconds > 0.3 })
        #expect(!pauses.wasEverPaused, "the repeat starts without a pause (#782)")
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
