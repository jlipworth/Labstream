import Foundation
import Testing
@testable import PMSKit

/// A clock that moves only when a test says so.
@MainActor
private final class ManualClock {
    private(set) var now = ContinuousClock.now
    private var sleepers: [UUID: (deadline: ContinuousClock.Instant, wake: CheckedContinuation<Void, Error>)] = [:]

    func sleep(_ duration: Duration) async throws {
        let id = UUID()
        let deadline = now.advanced(by: duration)
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { sleepers[id] = (deadline, $0) }
        } onCancel: {
            Task { @MainActor in self.sleepers.removeValue(forKey: id)?.wake.resume(throwing: CancellationError()) }
        }
    }

    func advance(by duration: Duration) async {
        await settle()
        now = now.advanced(by: duration)
        for (id, sleeper) in sleepers where sleeper.deadline <= now {
            sleepers.removeValue(forKey: id)
            sleeper.wake.resume()
        }
        await settle()
    }

    /// Let work already queued on the main actor run.
    func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }
}

/// Counts checks and answers them, at once or when the test releases them.
@MainActor
private final class FakeServer {
    var outcome = ServerAddressCheckCoordinator.Outcome.kept
    var holdsAnswers = false
    private(set) var checks = 0
    private(set) var cancelledChecks = 0
    private var held: [CheckedContinuation<Void, Never>] = []

    func check() async -> ServerAddressCheckCoordinator.Outcome {
        checks += 1
        if holdsAnswers { await withCheckedContinuation { held.append($0) } }
        if Task.isCancelled { cancelledChecks += 1 }
        return outcome
    }

    func releaseOldest() { held.removeFirst().resume() }
}

@MainActor
private final class Waiter {
    var checksWhenReleased: Int?
}

@MainActor
private struct Fixture {
    let clock = ManualClock()
    let server = FakeServer()
    let coordinator: ServerAddressCheckCoordinator

    init() {
        let clock = clock, server = server
        coordinator = ServerAddressCheckCoordinator(now: { clock.now },
                                                    sleep: { try await clock.sleep($0) },
                                                    check: { await server.check() })
    }

    nonisolated static let home = NetworkPathSnapshot(isOnline: true, fingerprint: "wifi-home")
    nonisolated static let mobile = NetworkPathSnapshot(isOnline: true, fingerprint: "cellular")
    nonisolated static let vpn = NetworkPathSnapshot(isOnline: true, fingerprint: "wifi-home+vpn")
    nonisolated static let offline = NetworkPathSnapshot(isOnline: false, fingerprint: "")
}

@MainActor
struct ServerAddressCheckCoordinatorTests {
    @Test func theFirstPathReportIsTheStartingPointAndNotAChange() async {
        let f = Fixture()
        f.coordinator.networkChanged(Fixture.home)
        f.coordinator.networkChanged(Fixture.home)
        await f.clock.advance(by: .seconds(60))
        #expect(f.server.checks == 0)
    }

    @Test(arguments: [Fixture.mobile, Fixture.vpn])
    fileprivate func aNetworkChangeIsCheckedOnceAfterItSettles(_ next: NetworkPathSnapshot) async {
        let f = Fixture()
        f.coordinator.networkChanged(Fixture.home)
        f.coordinator.networkChanged(next)
        await f.clock.advance(by: .milliseconds(900))
        #expect(f.server.checks == 0)
        await f.clock.advance(by: .milliseconds(100))
        #expect(f.server.checks == 1)
        await f.clock.advance(by: .seconds(600))
        #expect(f.server.checks == 1)
    }

    @Test func severalQuickChangesCauseOneCheck() async {
        let f = Fixture()
        f.coordinator.networkChanged(Fixture.home)
        for path in [Fixture.mobile, Fixture.home, Fixture.vpn, Fixture.mobile] {
            f.coordinator.networkChanged(path)
            await f.clock.advance(by: .milliseconds(300))
        }
        #expect(f.server.checks == 0)
        await f.clock.advance(by: .seconds(1))
        #expect(f.server.checks == 1)
    }

    @Test func aFlappingNetworkIsCheckedAtMostOncePerFiveSeconds() async {
        let f = Fixture()
        f.coordinator.networkChanged(Fixture.home)
        for index in 0..<15 {
            f.coordinator.networkChanged(index.isMultiple(of: 2) ? Fixture.mobile : Fixture.home)
            await f.clock.advance(by: .seconds(2))
        }
        #expect(f.server.checks <= 6)
        await f.clock.advance(by: .seconds(5))
        #expect(f.server.checks >= 1)
    }

    @Test func nothingIsCheckedWhileOfflineAndComingBackIsCheckedOnce() async {
        let f = Fixture()
        f.coordinator.networkChanged(Fixture.home)
        f.coordinator.networkChanged(Fixture.offline)
        for _ in 0..<10 {
            f.coordinator.connectionFailed()
            await f.clock.advance(by: .seconds(60))
        }
        #expect(f.server.checks == 0)
        // The same network again: the server may have moved meanwhile, so look once.
        f.coordinator.networkChanged(Fixture.home)
        await f.clock.advance(by: .seconds(60))
        #expect(f.server.checks == 1)
    }

    @Test func goingOfflineCancelsTheCheckInProgress() async {
        let f = Fixture()
        f.server.holdsAnswers = true
        f.coordinator.networkChanged(Fixture.home)
        f.coordinator.networkChanged(Fixture.mobile)
        await f.clock.advance(by: .seconds(1))
        f.coordinator.networkChanged(Fixture.offline)
        f.server.releaseOldest()
        await f.clock.advance(by: .seconds(60))
        #expect(f.server.checks == 1)
        #expect(f.server.cancelledChecks == 1)
    }

    @Test func aNewerChangeCancelsTheOlderCheckAndItsLateAnswerIsIgnored() async {
        let f = Fixture()
        f.server.holdsAnswers = true
        f.coordinator.networkChanged(Fixture.home)
        f.coordinator.networkChanged(Fixture.mobile)
        await f.clock.advance(by: .seconds(1))
        f.coordinator.networkChanged(Fixture.vpn)
        await f.clock.advance(by: .seconds(5))
        #expect(f.server.checks == 2)

        // The older answer asks for a retry. Only the newer check may schedule work.
        f.server.outcome = .retryLater
        f.server.releaseOldest()
        await f.clock.settle()
        #expect(f.server.cancelledChecks == 1)
        f.server.outcome = .kept
        f.server.releaseOldest()
        await f.clock.advance(by: .seconds(600))
        #expect(f.server.checks == 2)
    }

    @Test func failedConnectionsAreCheckedAtOnceThenAtMostEveryFifteenSeconds() async {
        let f = Fixture()
        f.coordinator.networkChanged(Fixture.home)
        for _ in 0..<20 { f.coordinator.connectionFailed() }
        await f.clock.settle()
        #expect(f.server.checks == 1)
        await f.clock.advance(by: .seconds(14))
        f.coordinator.connectionFailed()
        await f.clock.settle()
        #expect(f.server.checks == 1)
        await f.clock.advance(by: .seconds(1))
        f.coordinator.connectionFailed()
        await f.clock.settle()
        #expect(f.server.checks == 2)
    }

    @Test func checksBackOffWhileNoAddressAnswersAndANetworkChangeResetsThat() async {
        let f = Fixture()
        f.server.outcome = .unreachable
        f.coordinator.networkChanged(Fixture.home)
        // A failure every five seconds for an hour: 15, 30, 60, 120, 240, then every 300 seconds.
        for _ in 0..<720 {
            f.coordinator.connectionFailed()
            await f.clock.advance(by: .seconds(5))
        }
        #expect((14...18).contains(f.server.checks))
        let before = f.server.checks
        f.coordinator.networkChanged(Fixture.mobile)
        await f.clock.advance(by: .seconds(1))
        #expect(f.server.checks == before + 1)
        await f.clock.advance(by: .seconds(15))
        f.coordinator.connectionFailed()
        await f.clock.settle()
        #expect(f.server.checks == before + 2)
    }

    @Test func aCheckThatCouldNotRunYetIsRepeatedUntilItCan() async {
        let f = Fixture()
        f.server.outcome = .retryLater
        f.coordinator.networkChanged(Fixture.home)
        f.coordinator.networkChanged(Fixture.mobile)
        await f.clock.advance(by: .seconds(1))
        await f.clock.advance(by: .seconds(5))
        #expect(f.server.checks == 2)
        f.server.outcome = .moved
        await f.clock.advance(by: .seconds(5))
        await f.clock.advance(by: .seconds(600))
        #expect(f.server.checks == 3)
    }

    /// Joining a network reports several changes. A request that failed after the first one must wait
    /// for the check that the last one causes.
    @Test func aWaitingRequestFollowsTheCheckThatReplacesItsOwn() async {
        let f = Fixture()
        f.coordinator.networkChanged(Fixture.home)
        f.coordinator.networkChanged(Fixture.mobile)
        let waiter = Waiter()
        let task = Task { await f.coordinator.waitForCheck(); waiter.checksWhenReleased = f.server.checks }
        await f.clock.advance(by: .milliseconds(300))
        f.coordinator.networkChanged(Fixture.vpn)
        await f.clock.advance(by: .milliseconds(300))
        #expect(waiter.checksWhenReleased == nil)
        await f.clock.advance(by: .seconds(1))
        await task.value
        #expect(waiter.checksWhenReleased == 1)
    }

    @Test(arguments: [true, false])
    func aWaitingRequestIsReleasedByGoingOfflineOrSigningOut(offline: Bool) async {
        let f = Fixture()
        f.coordinator.networkChanged(Fixture.home)
        f.coordinator.networkChanged(Fixture.mobile)
        let task = Task { await f.coordinator.waitForCheck() }
        await f.clock.settle()
        if offline { f.coordinator.networkChanged(Fixture.offline) } else { f.coordinator.cancel() }
        await task.value
        #expect(f.server.checks == 0)
    }

    @Test func aWaitingRequestDoesNotSitThroughRepeatedAttempts() async {
        let f = Fixture()
        f.server.outcome = .retryLater
        f.coordinator.networkChanged(Fixture.home)
        f.coordinator.connectionFailed()
        await f.coordinator.waitForCheck()
        #expect(f.server.checks == 1)
        f.coordinator.cancel()
    }

    @Test func choosingAnotherServerClearsTheWaitAfterFailures() async {
        let f = Fixture()
        f.server.outcome = .unreachable
        f.coordinator.networkChanged(Fixture.home)
        f.coordinator.connectionFailed()
        await f.clock.settle()
        f.coordinator.connectionFailed()
        await f.clock.settle()
        #expect(f.server.checks == 1)
        f.coordinator.resetBackoff()
        f.coordinator.connectionFailed()
        await f.clock.settle()
        #expect(f.server.checks == 2)
    }

    @Test func signingOutStopsPendingAndRunningChecks() async {
        let f = Fixture()
        f.coordinator.networkChanged(Fixture.home)
        f.coordinator.networkChanged(Fixture.mobile)
        f.coordinator.cancel()
        await f.clock.advance(by: .seconds(60))
        #expect(f.server.checks == 0)

        f.server.holdsAnswers = true
        f.server.outcome = .retryLater
        f.coordinator.networkChanged(Fixture.home)
        await f.clock.advance(by: .seconds(5))
        f.coordinator.cancel()
        f.server.releaseOldest()
        await f.clock.advance(by: .seconds(60))
        #expect(f.server.checks == 1)
        #expect(f.server.cancelledChecks == 1)
    }
}
