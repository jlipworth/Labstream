#if !os(tvOS)
import Foundation
import PMSKit
import Testing
@testable import Labstream

/// #688: the Emby download sheet shows its choices once they are negotiated, and looks for
/// converted copies afterwards. Time is virtual: a request costs 40 ms and a wait costs its length.
@MainActor
@Suite(.downloadTestFiles)
struct EmbyDownloadSheetSearchTests {
    private nonisolated static let requestTime: Duration = .milliseconds(40)
    private static let search = ["look", "refresh", "look", "wait", "look"]

    private struct Wire {
        var container = "mkv"
        var log: [String] = []
        var clock: Duration = .zero
        var looks = 0
        /// The look that first reports the converted copy; nil never does.
        var copyAppearsAtLook: Int?
        /// Every request with this label gets HTTP 500 until it has failed this often in a row.
        var failing: String?
        var failures = 0
        var failedInARow = 0
    }

    private struct Moment: Equatable {
        let log: [String]
        let clock: Duration
    }

    @Test("Choices appear before the search for converted copies", arguments: [
        ("mp4", ["choices"]), ("mkv", ["choices", "choices"]),
    ])
    func choicesComeBeforeTheSearch(container: String, negotiation: [String]) async throws {
        let wire = TestLockedBox(Wire(container: container))
        var shown: [Moment] = []
        var first: DownloadItemPlanningOptions?
        let finished = try await planner(wire).options(for: try item(container), backend: .emby) {
            first = $0
            shown.append(Moment(log: wire.value.log, clock: wire.value.clock))
        }
        #expect(shown == [Moment(log: negotiation, clock: Self.requestTime * negotiation.count)])
        #expect(first?.probeFailed == false)
        #expect((first?.original != nil) == (container == "mp4"))
        #expect((first?.compatibleRemux != nil) == (container == "mkv"))
        #expect(first?.existingVersions.isEmpty == true)

        // The search itself is unchanged: four requests and one five-second wait.
        #expect(wire.value.log == negotiation + Self.search)
        #expect(wire.value.clock == Self.requestTime * (negotiation.count + 4) + .seconds(5))
        #expect(finished.existingVersions.isEmpty)
        #expect(finished.original == first?.original)
        #expect(finished.compatibleRemux == first?.compatibleRemux)
    }

    @Test("A copy found late is added without changing the pick", arguments: [1, 2, 3])
    func lateCopyKeepsThePick(look: Int) async throws {
        let wire = TestLockedBox(Wire(copyAppearsAtLook: look))
        var model = DownloadOptionsModel()
        let finished = try await planner(wire).options(for: try item("mkv"), backend: .emby) {
            model.show($0, preferredSelection: .optimizeCompatible)
            #expect(model.selection == .optimizeCompatible)
            model.selection = .optimize("720p 4 Mbps") // The person picks while the search runs.
        }
        let before = try #require(ready(model))
        model.show(finished, preferredSelection: .optimizeCompatible)
        let after = try #require(ready(model))

        #expect(model.selection == .optimize("720p 4 Mbps"))
        #expect(before.versions.isEmpty)
        #expect(after.versions.map(\.target) == [.embyMediaSource(id: "converted", sizeBytes: 64)])
        // Every row above the new section stays as it was.
        #expect(after.presets == before.presets)
        #expect(after.remux == before.remux)
        #expect(after.original == before.original)
        #expect(wire.value.looks == look)
    }

    @Test("Stopping the search ends its wait and sends nothing more")
    func stoppedSearchSendsNothing() async throws {
        let wire = TestLockedBox(Wire(copyAppearsAtLook: 3))
        let waiting = TestGate()
        let planner = try planner(wire) { _ in
            await waiting.open()
            try await Task.sleep(for: .seconds(3_600))
        }
        let item = try item("mkv")
        let search = Task { await planner.options(for: item, backend: .emby) { _ in } }
        await waiting.waitUntilOpen()
        search.cancel()
        let result = await search.value
        #expect(result.existingVersions.isEmpty)
        #expect(wire.value.log == ["choices", "choices", "look", "refresh", "look"])
    }

    @Test("Season planning still looks once and never waits")
    func seasonPlanningLooksOnce() async throws {
        let wire = TestLockedBox(Wire())
        _ = try await planner(wire).options(for: try item("mkv"), existingVersionDiscovery: .fetchOnce,
                                        backend: .emby)
        #expect(wire.value.log == ["choices", "choices", "look"])
        #expect(wire.value.clock == Self.requestTime * 3)
    }

    @Test("Plex and Jellyfin report their choices once, when everything is known",
          arguments: [DownloadBackendKind.plex, .jellyfin])
    func otherBackendsReportOnce(backend: DownloadBackendKind) async throws {
        let wire = TestLockedBox(Wire())
        var early = 0
        let options = try await planner(wire).options(for: try item("mp4"), backend: backend) { _ in early += 1 }
        #expect(early == 0)
        #expect(!options.presets.isEmpty)
        #expect(!wire.value.log.contains("look"))
    }

    @Test("A stray server error doesn't hide choices or converted copies", arguments: ["choices", "look"])
    func oneServerErrorIsAskedAgain(failing: String) async throws {
        let wire = TestLockedBox(Wire(copyAppearsAtLook: 1, failing: failing, failures: 1))
        let options = try await planner(wire).options(for: try item("mkv"), backend: .emby)
        #expect(!options.probeFailed)
        #expect(options.compatibleRemux != nil)
        #expect(options.existingVersions.count == 1)
        #expect(wire.value.log == (failing == "choices"
            ? ["choices", "choices", "choices", "choices", "look"] : ["choices", "choices", "look", "look"]))
    }

    @Test("A lasting server error is reported after the second try")
    func lastingServerErrorIsReported() async throws {
        let wire = TestLockedBox(Wire(failing: "choices", failures: .max))
        let options = try await planner(wire).options(for: try item("mkv"), existingVersionDiscovery: .fetchOnce,
                                                      backend: .emby)
        #expect(options.probeFailed)
        #expect(wire.value.log == ["choices", "choices", "look"])
    }

    @Test("The item refresh changes something, so it is sent once")
    func refreshIsNeverRepeated() async throws {
        let wire = TestLockedBox(Wire(failing: "refresh", failures: .max))
        _ = try await planner(wire).options(for: try item("mkv"), backend: .emby)
        #expect(wire.value.log == ["choices", "choices", "look", "refresh"])
    }

    // MARK: - Fixture

    private func ready(_ model: DownloadOptionsModel)
        -> (original: DownloadOptionsModel.OriginalOption?, remux: DownloadOptionsModel.CompatibleRemuxOption?,
            presets: [String], versions: [DownloadExistingVersionOption])? {
        guard case .ready(let original, let remux, let presets, _, _, let versions) = model.probeState else {
            return nil
        }
        return (original, remux, presets, versions)
    }

    private func item(_ container: String) throws -> MediaItem {
        try JSONDecoder().decode(MediaItem.self, from: Data("""
            {"ratingKey":"film","title":"Fixture","type":"movie","Media":[{"id":1,"width":1920,"height":1080,\
            "container":"\(container)","Part":[{"id":1,"key":"/media/source","container":"\(container)","Stream":[]}]}]}
            """.utf8))
    }

    private func planner(_ wire: TestLockedBox<Wire>,
                         sleep: (@Sendable (Duration) async throws -> Void)? = nil) throws -> DownloadItemPlanner {
        let model = AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "sheet-search-fixture"))
        model.embyServerBaseURL = URL(string: "https://media.invalid")
        model.embyAccessToken = "fixture"
        model.embyUserID = "fixture-user"
        model.embyServerID = "fixture-server"
        let store = DownloadTestFiles.store(baseDirectory: try DownloadTestFiles.makeDirectory("sheet-search"))
        let manager = DownloadTestFiles.manager(
            appModel: model, store: store,
            session: BackgroundDownloadSession(store: store, protocolClasses: []),
            registerForBackgroundEvents: false)
        let executor = DownloadPlanningRequestExecutor { request in
            let url = try #require(request.url)
            let payload = try request.httpBody.map { try JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            func record(_ state: inout Wire) -> Bool {
                state.clock += Self.requestTime
                if url.path.hasSuffix("/Refresh") {
                    state.log.append("refresh")
                    return false
                }
                // Negotiation names the chosen source. The search asks for every source.
                guard payload?["MediaSourceId"] == nil else {
                    state.log.append("choices")
                    return false
                }
                state.looks += 1
                state.log.append("look")
                return state.copyAppearsAtLook.map { state.looks >= $0 } ?? false
            }
            let (hasCopy, status) = wire.withValue { state -> (Bool, Int) in
                let hasCopy = record(&state)
                guard state.log.last == state.failing, state.failedInARow < state.failures else {
                    state.failedInARow = 0
                    return (hasCopy, 200)
                }
                state.failedInARow += 1
                return (hasCopy, 500)
            }
            let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                                        headerFields: nil))
            return (Self.playbackInfo(container: wire.value.container, hasCopy: hasCopy), response)
        }
        return DownloadItemPlanner(
            appModel: model, downloadManager: manager, requestExecutor: executor,
            sleep: sleep ?? { delay in wire.withValue { $0.log.append("wait"); $0.clock += delay } })
    }

    private nonisolated static func playbackInfo(container: String, hasCopy: Bool) -> Data {
        let copy = hasCopy ? #",{"Id":"converted","Protocol":"File","Container":"mp4","VideoCodec":"h264","Width":1280,"Height":720,"Size":64,"SupportsDirectPlay":true,"MediaStreams":[]}"# : ""
        return Data(#"{"PlaySessionId":"fixture","MediaSources":[{"Id":"source","Protocol":"File","Container":"\#(container)","VideoCodec":"hevc","AudioCodec":"aac","SupportsDirectPlay":\#(container == "mp4"),"MediaStreams":[]}\#(copy)]}"#.utf8)
    }
}
#endif
