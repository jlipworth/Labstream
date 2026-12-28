import Foundation
import Testing
@testable import PMSKit

/// #525: which Closes repeat their Plex stop, and when.
struct PlexLateStartPolicyTests {
    private let delays = PlexLateStartPolicy.defaultResendDelays

    @Test func aCloseWithNoUnansweredStartRepeatsNothing() {
        var policy = PlexLateStartPolicy()
        #expect(policy.resends(closingAt: 0).isEmpty)
        policy.startSent()
        policy.startAnswered()
        #expect(policy.resends(closingAt: 0).isEmpty)
        policy.startReplaced(at: 0)
        #expect(policy.resends(closingAt: 1).isEmpty)
    }

    @Test func anUnansweredStartRepeatsTheStopHoweverLongItHasWaited() {
        var policy = PlexLateStartPolicy()
        policy.startSent()
        #expect(policy.resends(closingAt: 0) == delays)
        #expect(policy.resends(closingAt: 10_000) == delays)
    }

    @Test func aReplacedStartCountsOnlyWhileItCouldStillArrive() {
        var policy = PlexLateStartPolicy()
        policy.startSent()
        policy.startReplaced(at: 100)
        policy.startSent()
        policy.startAnswered() // The replacement plays.
        #expect(policy.resends(closingAt: 129) == delays)
        #expect(policy.resends(closingAt: 130).isEmpty)
    }

    @Test func aFailureKeepsAnUnansweredStartUntilClose() {
        var policy = PlexLateStartPolicy()
        policy.failed(at: 0)
        #expect(policy.resends(closingAt: 0).isEmpty)
        policy.startSent()
        policy.startReplaced(at: 100)
        policy.failed(at: 110)
        #expect(policy.resends(closingAt: 10_000) == delays)
    }

    @Test func resendsRunInOrderAndEndWithCancellation() async {
        let count = Counter()
        await PlexLateStartPolicy.resend(after: [0, 0.01, 0.02]) { await count.increment() }
        #expect(await count.value == 3)
        let task = Task { await PlexLateStartPolicy.resend(after: [60]) { await count.increment() } }
        task.cancel()
        await task.value
        #expect(await count.value == 3)
    }

    private actor Counter {
        private(set) var value = 0
        func increment() { value += 1 }
    }
}
