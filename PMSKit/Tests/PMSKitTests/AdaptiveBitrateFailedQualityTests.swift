import Foundation
import Testing
@testable import PMSKit

/// #821: Adaptive Bitrate went back up to the quality that had just failed, and then was not
/// allowed to step down, so the film ended in an error.
@Suite("Adaptive Bitrate remembers what failed (#821)")
struct AdaptiveBitrateFailedQualityTests {
    /// The measured run: 8 Mbps never starts, 4 Mbps plays for 206 s and buffers 103 s, and the
    /// speed is unknown because the stream's address is local.
    @Test func theReportedSequenceStaysAtTheQualityThatPlays() {
        var policy = AdaptiveBitratePolicy()
        #expect(policy.recordStall(now: 30, currentKbps: 8_000, userSelectedMaximumKbps: 8_000)?.targetKbps == 4_000)
        for second in 31...3_600 {
            let decision = policy.recordHealthyPlayback(
                now: Double(second), currentKbps: 4_000, userSelectedMaximumKbps: 8_000,
                bufferedAheadSeconds: min(103, Double(second - 30) / 2), likelyToKeepUp: true)
            #expect(decision == nil, "went back up after \(second - 30) s")
            if decision != nil { break }
        }
    }

    /// The second half of the report: 30 s after a step up the film stands still.
    @Test func aFailedStepUpGoesBackDownInsideTheCooldown() {
        var policy = AdaptiveBitratePolicy()
        _ = policy.recordStall(now: 0, currentKbps: 8_000, userSelectedMaximumKbps: 8_000)
        var raisedAt: Double?
        for second in 1...600 where raisedAt == nil {
            if policy.recordHealthyPlayback(now: Double(second), currentKbps: 4_000, userSelectedMaximumKbps: 8_000,
                                            bufferedAheadSeconds: 103, likelyToKeepUp: true,
                                            observedBitrateKbps: 20_000)?.targetKbps == 8_000 {
                raisedAt = Double(second)
            }
        }
        guard let raisedAt else { Issue.record("a known, ample speed never allowed the step up"); return }
        #expect(policy.recordStall(now: raisedAt + 30, currentKbps: 8_000,
                                   userSelectedMaximumKbps: 8_000)?.targetKbps == 4_000)
    }

    // MARK: - Rules

    /// Steps down from 8 to 4 Mbps at 0 s.
    private func afterAFailureAt8() -> AdaptiveBitratePolicy {
        var policy = AdaptiveBitratePolicy()
        #expect(policy.recordStall(now: 0, currentKbps: 8_000, userSelectedMaximumKbps: 8_000)?.targetKbps == 4_000)
        return policy
    }

    /// Plays without trouble and returns when the policy first asks for a step up.
    private func firstUpshift(_ policy: inout AdaptiveBitratePolicy, from start: Int, for seconds: Int = 7_200,
                              at kbps: Int = 4_000, cap: Int = 8_000, speed: Double) -> Int? {
        for second in start...(start + seconds) {
            if let decision = policy.recordHealthyPlayback(
                now: Double(second), currentKbps: kbps, userSelectedMaximumKbps: cap,
                bufferedAheadSeconds: 100, likelyToKeepUp: true, observedBitrateKbps: speed) {
                #expect(decision.direction == .up)
                return second
            }
        }
        return nil
    }

    @Test(arguments: [(0.0, false), (9_999.0, false), (10_000.0, true)])
    func aFailedQualityNeedsAKnownSpeedWithRoom(speed: Double, returns: Bool) {
        var policy = afterAFailureAt8()
        #expect((firstUpshift(&policy, from: 1, speed: speed) != nil) == returns)
    }

    @Test func anUnknownSpeedStillReachesAQualityThatNeverFailed() {
        var policy = AdaptiveBitratePolicy()
        #expect(firstUpshift(&policy, from: 0, speed: 0) == 120)
    }

    /// 4 Mbps failed, so 8 Mbps can't work either.
    @Test func aFailureAlsoBlocksHigherQualities() {
        var policy = AdaptiveBitratePolicy()
        _ = policy.recordStall(now: 0, currentKbps: 4_000, userSelectedMaximumKbps: 20_000)
        #expect(firstUpshift(&policy, from: 1, at: 4_000, cap: 20_000, speed: 0) == nil)
        #expect(firstUpshift(&policy, from: 8_000, at: 2_000, cap: 20_000, speed: 0) != nil, "3 Mbps never failed")
    }

    @Test func eachFailedUpshiftDoublesTheWait() throws {
        var policy = afterAFailureAt8()
        var downAt = 0
        for wait in [180, 360, 720, 1_440] {
            let up = try #require(firstUpshift(&policy, from: downAt + 1, speed: 50_000))
            // The limit of four changes in ten minutes can add a little.
            #expect((wait..<(wait + 60)).contains(up - downAt), "\(up - downAt) s instead of \(wait)")
            downAt = up + 30
            let down = policy.recordStall(now: Double(downAt), currentKbps: 8_000, userSelectedMaximumKbps: 8_000)
            #expect(down?.targetKbps == 4_000)
            #expect(down?.reason == "failed_upshift")
        }
    }

    /// The window limit is part of the restart model, so undoing an upshift must fit inside it.
    @Test func anUpshiftLeavesRoomForItsWayBack() throws {
        var policy = AdaptiveBitratePolicy(configuration: .init(
            minimumSecondsBetweenChanges: 1, minimumSecondsAfterDownshiftBeforeUpshift: 1,
            healthyPlaybackWindowSeconds: 1, maxChangesPerWindow: 4, changeWindowSeconds: 600))
        for (now, kbps) in [(0.0, 20_000), (2, 12_000), (4, 10_000)] {
            #expect(policy.recordStall(now: now, currentKbps: kbps, userSelectedMaximumKbps: 20_000) != nil)
        }
        let up = try #require(firstUpshift(&policy, from: 5, at: 8_000, cap: 20_000, speed: 90_000))
        #expect(up > 600, "only one change was left, and the way back needs it")
        #expect(policy.recordStall(now: Double(up) + 1, currentKbps: 10_000, userSelectedMaximumKbps: 20_000) != nil)
        #expect(policy.recentChangeTimes.count <= 4)
    }

    @Test func aStreamFailureIsOnlyAnsweredSoonAfterAnUpshift() throws {
        var policy = afterAFailureAt8()
        #expect(policy.recordStreamFailure(now: 1, currentKbps: 4_000, userSelectedMaximumKbps: 8_000) == nil)
        let up = Double(try #require(firstUpshift(&policy, from: 1, speed: 50_000)))
        var late = policy
        #expect(late.recordStreamFailure(now: up + 180, currentKbps: 8_000, userSelectedMaximumKbps: 8_000) == nil)
        #expect(policy.recordStreamFailure(now: up + 5, currentKbps: 8_000,
                                           userSelectedMaximumKbps: 8_000)?.targetKbps == 4_000)
        #expect(policy.recordStreamFailure(now: up + 6, currentKbps: 4_000, userSelectedMaximumKbps: 8_000) == nil,
                "a second failure is shown")
    }

    @Test func originalNeverBecomesAConversion() {
        var policy = afterAFailureAt8()
        _ = firstUpshift(&policy, from: 1, speed: 50_000)
        #expect(policy.recordStall(now: 200, currentKbps: 0, userSelectedMaximumKbps: 0) == nil)
        #expect(policy.recordStreamFailure(now: 200, currentKbps: 0, userSelectedMaximumKbps: 0) == nil)
        #expect(firstUpshift(&policy, from: 201, at: 0, cap: 0, speed: 50_000) == nil)
    }

    // MARK: - When the memory ends

    @Test func theViewersChoiceForgetsAndRetryDoesNot() {
        var policy = afterAFailureAt8()
        policy.resetForRetry()
        #expect(firstUpshift(&policy, from: 1, speed: 0) == nil)
        #expect(policy.recordStall(now: 1, currentKbps: 4_000, userSelectedMaximumKbps: 8_000) != nil,
                "Retry may change the quality again at once")
        policy.reset()
        #expect(firstUpshift(&policy, from: 1, speed: 0) != nil)
    }

    @Test func retryKeepsTheLongerWait() throws {
        var policy = afterAFailureAt8()
        let up = try #require(firstUpshift(&policy, from: 1, speed: 50_000))
        #expect(policy.recordStall(now: Double(up), currentKbps: 8_000, userSelectedMaximumKbps: 8_000) != nil)
        policy.resetForRetry()
        #expect(try #require(firstUpshift(&policy, from: up + 1, speed: 50_000)) - up == 360)
    }

    /// The connection drops below both qualities just as the app steps up.
    @Test func theWayBackDoesNotBlockAFurtherStepDown() throws {
        var policy = afterAFailureAt8()
        let up = Double(try #require(firstUpshift(&policy, from: 1, speed: 50_000)))
        for (after, kbps, target) in [(30.0, 8_000, 4_000), (60, 4_000, 3_000)] {
            #expect(policy.recordStall(now: up + after, currentKbps: kbps,
                                       userSelectedMaximumKbps: 8_000)?.targetKbps == target)
        }
        #expect(policy.recordStall(now: up + 90, currentKbps: 3_000, userSelectedMaximumKbps: 8_000) == nil,
                "then the ordinary pause applies")
    }

    @Test func onlyAnotherNetworkForgets() {
        let home = NetworkPathSnapshot(isOnline: true, fingerprint: "home")
        var policy = afterAFailureAt8()
        policy.networkChanged(home)                                       // where the film started
        policy.networkChanged(.init(isOnline: false, fingerprint: ""))    // a short drop
        policy.networkChanged(home)
        #expect(policy.failedKbps == [8_000])
        policy.networkChanged(.init(isOnline: true, fingerprint: "away"))
        #expect(policy.failedKbps.isEmpty)
        #expect(firstUpshift(&policy, from: 1, speed: 0) == 180, "the wait after a step down still applies")
    }

    // MARK: - Long sessions

    /// What the app knows about the speed.
    enum Speed: CaseIterable, Sendable {
        case unknown, right
        /// Always ample, for example when the server and not the connection is too slow.
        case misleading
    }

    private struct Session {
        var changes: [(at: Int, kbps: Int)] = []
        var upshifts = 0
        var failedAt: Int?
        var stoodStill = 0
        var kbps: Int
    }

    /// A film on a simple player: it buffers up to two minutes, plays from 50 s of buffer, and reports a
    /// stall after standing still for `timeout` seconds. A quality change starts with an empty buffer.
    /// The film needs 70% of its setting, as measured in #685.
    private func watch(hours: Int = 3, cap: Int = 8_000, speed: Speed, timeout: Int = 30, newNetworkEvery: Int? = nil,
                       link: (Int) -> Double) -> Session {
        var policy = AdaptiveBitratePolicy()
        var session = Session(kbps: cap)
        var buffer = 0.0, waiting = 0, playing = false
        func change(_ decision: AdaptiveBitratePolicy.Decision, at now: Int) {
            session.changes.append((now, decision.targetKbps))
            session.kbps = decision.targetKbps
            if decision.direction == .up { session.upshifts += 1 }
            (buffer, waiting, playing) = (0, 0, false)
        }
        for now in 0..<(hours * 3_600) {
            if let newNetworkEvery, now.isMultiple(of: newNetworkEvery) {
                policy.networkChanged(.init(isOnline: true, fingerprint: "\(now / newNetworkEvery)"))
            }
            let kbps = link(now)
            buffer = min(120, buffer + kbps / (Double(session.kbps) * 0.7))
            if playing {
                buffer -= 1
                if buffer <= 0 { (buffer, playing, waiting) = (0, false, 0) }
            } else if buffer >= 50 {
                playing = true
            }
            guard !playing else {
                let known: Double = switch speed { case .unknown: 0; case .right: kbps; case .misleading: 50_000 }
                if let up = policy.recordHealthyPlayback(
                    now: Double(now), currentKbps: session.kbps, userSelectedMaximumKbps: cap,
                    bufferedAheadSeconds: buffer, likelyToKeepUp: true, observedBitrateKbps: known) {
                    change(up, at: now)
                }
                continue
            }
            session.stoodStill += 1
            waiting += 1
            guard waiting >= timeout else { continue }
            guard let down = policy.recordStall(now: Double(now), currentKbps: session.kbps,
                                                userSelectedMaximumKbps: cap) else {
                session.failedAt = now
                break
            }
            change(down, at: now)
        }
        return session
    }

    /// The connection from the report, for three hours, with the 30 s and 45 s limits of the servers.
    @Test(arguments: Speed.allCases, [30, 45])
    func aTooSlowConnectionSettles(speed: Speed, timeout: Int) {
        let session = watch(speed: speed, timeout: timeout) { _ in 5_000 }
        #expect(session.failedAt == nil)
        #expect(session.kbps == 4_000)
        // Three hours have room for 5 tries when the waits are 3, 6, 12, 24 and 48 minutes.
        #expect(session.upshifts == (speed == .misleading ? 5 : 0), "\(session.changes)")
    }

    @Test func aConnectionThatRecoversGetsTheQualityBack() {
        let session = watch(speed: .right) { $0 < 1_200 ? 5_000 : 20_000 }
        #expect(session.failedAt == nil)
        #expect(session.kbps == 8_000)
        #expect(session.changes.map(\.kbps) == [4_000, 8_000])
    }

    /// Ten good minutes, ten bad ones, for six hours. Without the growing wait it would switch all along.
    @Test func aConnectionThatKeepsChangingSettlesToo() {
        let session = watch(hours: 6, speed: .right, timeout: 45) { $0 / 600 % 2 == 0 ? 20_000 : 4_000 }
        #expect(session.failedAt == nil, "\(session.changes)")
        #expect((1...7).contains(session.upshifts), "\(session.changes)")
    }

    /// The memory of a failed quality ends with the network, but the growing wait does not.
    @Test func networksThatKeepChangingDoNotCauseBouncing() {
        let session = watch(hours: 6, speed: .unknown, newNetworkEvery: 300) { _ in 5_000 }
        #expect(session.failedAt == nil, "\(session.changes)")
        #expect((1...7).contains(session.upshifts), "\(session.changes)")
    }

    /// Fast for the first step down and up, then too slow for 4 Mbps as well.
    @Test func aDropDuringAStepUpDoesNotEndTheFilm() throws {
        let up = try #require(watch(speed: .right) { $0 < 60 ? 5_000 : 20_000 }.changes.last)
        #expect(up.kbps == 8_000)
        let session = watch(speed: .right) { $0 < 60 ? 5_000 : $0 <= up.at ? 20_000 : 4_000 }
        #expect(session.failedAt == nil, "\(session.changes)")
        #expect(session.kbps == 3_000)
    }

    @Test func noFilmEndsBecauseTheAppRaisedTheQuality() {
        for cap in [8_000, 12_000, 20_000, 40_000, 200_000] {
            for link in stride(from: 3_000.0, through: 39_000, by: 3_000) {
                for speed in Speed.allCases {
                    let session = watch(hours: 1, cap: cap, speed: speed) { _ in link }
                    guard session.failedAt != nil else { continue }
                    #expect(session.upshifts == 0, "cap \(cap), link \(link), \(speed): \(session.changes)")
                }
            }
        }
    }
}
