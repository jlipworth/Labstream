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

        init(seconds: Double = 2) throws {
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
                             client: PlexClient(session: URLSession(configuration: stub.configuration),
                                                identity: identity))
            model.serverBaseURL = URL(string: "https://plex.example.internal")
            model.serverToken = "test-token"
            let folder = folder, missing = missing
            player = MusicPlayerController(appModel: model, artworkPipeline: ArtworkPipeline()) { track, _ in
                let name = missing.value.contains(track.ratingKey) ? "missing" : track.ratingKey
                return .init(url: folder.appendingPathComponent("\(name).wav"), headers: [:])
            }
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
}
