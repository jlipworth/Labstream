#if !os(tvOS)
import Foundation
import PMSKit
import Testing
@testable import Labstream

@Suite("P6 opaque manual resume", .downloadTestFiles, .serialized)
struct P6OpaqueResumeTests {
    @Test("Opaque Resume reaches network admission; a Pause during task creation wins", arguments: [false, true])
    func pauseThenResume(pauseDuringCreation: Bool) async throws {
        let fixture = try P6Fixture()
        let store = fixture.store()
        let key = try fixture.seed(store)
        let host = TestURLProtocolStub.uniqueHost("p6-opaque")
        let requests = TestHeldURLRequests()
        let stub = TestURLProtocolStub(route: .host(host), holding: requests)
        defer { stub.invalidate() }
        let session = BackgroundDownloadSession(store: store, protocolClasses: [TestURLProtocol.self])
        defer { session.invalidateInjectedSessionForTesting() }
        _ = await withCheckedContinuation { continuation in
            session.activateCurrentStore { continuation.resume(returning: $0) }
        }
        let request = URLRequest(url: URL(string: "https://\(host)/opaque")!)
        try session.start(ratingKey: key.ratingKey, with: request, byteRangeCheckpoint: false)
        try #require(await requests.waitForCount(1).count == 1)
        let paused = DispatchSemaphore(value: 0)
        session.onChange = { if store.record(for: key)?.status == .paused { paused.signal() } }
        session.pause(ratingKey: key.ratingKey)
        try #require(await p6Signal(paused))
        // CFNetwork blob decoding is outside this pin. The factory returns a REAL suspended
        // download task, which must pass the production persistence/halt/generation admission.
        session.opaqueResumeTaskForTesting = { [weak session] transport, _ in
            if pauseDuringCreation { session?.pause(ratingKey: key.ratingKey) }
            return transport.downloadTask(with: request)
        }
        #expect(session.resume(ratingKey: key.ratingKey, resumeData: Data([1])) == !pauseDuringCreation)
        if !pauseDuringCreation { #expect(await requests.waitForCount(2).count == 2) }
    }
}
#endif
