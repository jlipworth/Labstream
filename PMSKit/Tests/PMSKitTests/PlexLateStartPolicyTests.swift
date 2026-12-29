import Foundation
import Testing
@testable import PMSKit

/// #525: which sessions a Close or a failure stops again.
struct PlexLateStartPolicyTests {
    @Test func anAnsweredStartNeedsNoRepeat() {
        var policy = PlexLateStartPolicy()
        #expect(policy.unansweredSessions(at: 0).isEmpty)
        policy.startSent(session: "a")
        policy.startAnswered()
        policy.startReplaced(at: 0)
        #expect(policy.unansweredSessions(at: 1).isEmpty)
    }

    @Test func anUnansweredStartCountsHoweverLongItHasWaited() {
        var policy = PlexLateStartPolicy()
        policy.startSent(session: "a")
        #expect(policy.unansweredSessions(at: 10_000) == ["a"])
        policy.resendDelays = []
        #expect(policy.unansweredSessions(at: 0).isEmpty)
    }

    /// #529: each restart has its own session, so the replaced ones are named too.
    @Test func aReplacedStartCountsOnlyWhileItCouldStillArrive() {
        var policy = PlexLateStartPolicy()
        policy.startSent(session: "a")
        policy.startReplaced(at: 100)
        policy.startSent(session: "b")
        policy.startReplaced(at: 110)
        policy.startSent(session: "c")
        #expect(policy.unansweredSessions(at: 129) == ["a", "b", "c"])
        policy.startAnswered() // The last one plays.
        #expect(policy.unansweredSessions(at: 129) == ["a", "b"])
        #expect(policy.unansweredSessions(at: 130) == ["b"])
        #expect(policy.unansweredSessions(at: 140).isEmpty)
        #expect(policy.neverAnswered == ["a", "b"])
    }

    /// #827: the app's own request got no answer, then AVPlayer's request for the same session worked.
    @Test func aLaterAnswerForTheSameSessionDoesNotCoverALostRequest() {
        var policy = PlexLateStartPolicy()
        policy.startSent(session: "a")
        policy.startReplaced(at: 100)
        policy.startSent(session: "a")
        policy.startAnswered()
        #expect(policy.unansweredSessions(at: 129) == ["a"])
        #expect(policy.unansweredSessions(at: 130).isEmpty)
        #expect(policy.neverAnswered == ["a"])
    }

    @Test func aFailureKeepsTheSessionsUntilCloseOrARestart() {
        var policy = PlexLateStartPolicy()
        policy.startSent(session: "a")
        policy.startReplaced(at: 0)
        policy.startSent(session: "b")
        policy.startReplaced(at: 90)
        policy.startSent(session: "c")
        policy.failed(at: 100)
        #expect(policy.unansweredSessions(at: 10_000) == ["b", "c"])
        #expect(policy.neverAnswered == ["a", "b", "c"])
        policy.startReplaced(at: 10_000) // Retry.
        #expect(policy.unansweredSessions(at: 10_029) == ["b", "c"])
        #expect(policy.unansweredSessions(at: 10_030).isEmpty)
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
