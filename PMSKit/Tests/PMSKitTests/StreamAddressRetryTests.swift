import Testing
@testable import PMSKit

struct StreamAddressRetryTests {
    @Test func theTrackContinuesWhereItStopped() {
        let retry = StreamAddressRetry(seconds: 42)
        #expect(retry.outcome(serverMoved: true) == .resume(seconds: 42, paused: false))
        #expect(retry.outcome(serverMoved: false) == .skip)
    }

    @Test func aPauseDuringTheWaitIsKept() {
        var retry = StreamAddressRetry(seconds: 42)
        retry.setPaused(true)
        #expect(retry.outcome(serverMoved: true) == .resume(seconds: 42, paused: true))
        #expect(retry.outcome(serverMoved: false) == .stayPaused)
        retry.setPaused(false)
        #expect(retry.outcome(serverMoved: false) == .skip)
    }

    @Test func aScrubDuringTheWaitMovesTheStart() {
        var retry = StreamAddressRetry(seconds: 42)
        retry.seek(to: 90)
        retry.seek(to: .nan)
        #expect(retry.outcome(serverMoved: true) == .resume(seconds: 90, paused: false))
        retry.seek(to: -3)
        #expect(retry.seconds == 0)
        #expect(StreamAddressRetry(seconds: .infinity).seconds == 0)
    }
}
