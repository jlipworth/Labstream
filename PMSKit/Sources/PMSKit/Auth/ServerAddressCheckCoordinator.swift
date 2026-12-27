import Foundation

/// What the app needs to know about the device's network to notice that it changed.
/// `fingerprint` describes interfaces and gateways. It is only compared, never logged or stored.
public struct NetworkPathSnapshot: Equatable, Sendable {
    public let isOnline: Bool
    public let fingerprint: String

    public init(isOnline: Bool, fingerprint: String) {
        self.isOnline = isOnline
        // Every offline state is the same state.
        self.fingerprint = isOnline ? fingerprint : ""
    }
}

/// Decides when a server's known addresses are tested again, and how often.
///
/// A network change is checked once it settles. A failed connection is checked at once, then at most
/// every `failureCooldown`, and less often while no address answers. Nothing runs while offline.
/// Only one check exists at a time. A newer one cancels it, and its late answer is ignored.
@MainActor
public final class ServerAddressCheckCoordinator {
    public enum Outcome: Equatable, Sendable {
        /// The current address stays.
        case kept
        /// The app now uses another address of the same server.
        case moved
        /// No known address answered.
        case unreachable
        /// Sign-in or server selection is in progress, or replaced the session during the check.
        case retryLater
        /// There is no server to check.
        case noSession
    }

    public struct Timing: Sendable {
        /// Joining a network reports several changes in quick succession.
        public var settleDelay: Duration = .seconds(1)
        /// The shortest time between two checks caused by network changes.
        public var minimumSpacing: Duration = .seconds(5)
        public var failureCooldown: Duration = .seconds(15)
        public var maximumFailureCooldown: Duration = .seconds(300)
        public var retryDelay: Duration = .seconds(5)

        public init() {}
    }

    private let timing: Timing
    private let now: () -> ContinuousClock.Instant
    private let sleep: (Duration) async throws -> Void
    private let check: () async -> Outcome

    private var path: NetworkPathSnapshot?
    private var work: Task<Void, Never>?
    private var workID = 0
    private var lastCheckStarted: ContinuousClock.Instant?
    private var nextFailureCheck: ContinuousClock.Instant?
    private var unansweredChecks = 0
    /// The waiting check only repeats one that could not run, so it may not end soon.
    private var isRepeat = false

    public init(timing: Timing = Timing(),
                now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
                sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                check: @escaping () async -> Outcome) {
        self.timing = timing
        self.now = now
        self.sleep = sleep
        self.check = check
    }

    /// The first report only says where the app started.
    public func networkChanged(_ snapshot: NetworkPathSnapshot) {
        let previous = path
        path = snapshot
        guard let previous, previous != snapshot else { return }
        cancel()
        guard snapshot.isOnline else { return }
        resetBackoff()
        let sinceLastCheck = lastCheckStarted.map { $0.duration(to: now()) } ?? timing.minimumSpacing
        start(after: max(timing.settleDelay, timing.minimumSpacing - sinceLastCheck))
    }

    /// A request could not reach the server's current address.
    public func connectionFailed() {
        guard path?.isOnline != false, work == nil else { return }
        if let nextFailureCheck, now() < nextFailureCheck { return }
        start(after: nil)
    }

    /// Returns when the check that is waiting or running now has ended, or at once without one. A network
    /// change can replace that check, so this follows its replacements, up to a limit so that an unstable
    /// network cannot hold a request forever.
    public func waitForCheck() async {
        for _ in 0..<6 {
            guard let work, !isRepeat, !Task.isCancelled else { return }
            await work.value
        }
    }

    /// Forget earlier failures, because another server or session was chosen.
    public func resetBackoff() {
        unansweredChecks = 0
        nextFailureCheck = nil
    }

    /// Stop waiting and running checks, for example at sign-out.
    public func cancel() {
        work?.cancel()
        work = nil
        workID += 1
    }

    private func start(after delay: Duration?, isRepeat: Bool = false) {
        cancel()
        self.isRepeat = isRepeat
        let id = workID
        work = Task { [weak self, sleep] in
            if let delay {
                do { try await sleep(delay) } catch { return }
            }
            await self?.run(id)
        }
    }

    private func run(_ id: Int) async {
        guard id == workID, !Task.isCancelled else { return }
        lastCheckStarted = now()
        let outcome = await check()
        guard id == workID else { return }
        work = nil
        switch outcome {
        case .kept, .moved:
            unansweredChecks = 0
            nextFailureCheck = now().advanced(by: timing.failureCooldown)
        case .unreachable:
            // 15 s, 30 s, 60 s and so on. The exponent stops growing long before it could overflow.
            let cooldown = timing.failureCooldown * (1 << min(unansweredChecks, 10))
            unansweredChecks += 1
            nextFailureCheck = now().advanced(by: min(cooldown, timing.maximumFailureCooldown))
        case .retryLater:
            start(after: timing.retryDelay, isRepeat: true)
        case .noSession:
            break
        }
    }
}
