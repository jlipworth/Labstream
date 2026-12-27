import Foundation
import Testing
@testable import PMSKit

/// #510: stall and speed decisions used wall-clock `Date` values, so setting the clock could cancel a
/// stream that was moving, hide a stall, or show a wrong speed.
@Suite("Download decisions when the clock changes or the device sleeps")
struct DownloadClockChangeTests {
    /// A device whose wall clock can be set. The download clock reads only the other two fields.
    private struct Device {
        var wall = Date(timeIntervalSince1970: 1_700_000_000)
        var elapsed: TimeInterval = 0
        var asleep: TimeInterval = 0

        var reading: DownloadClockReading {
            DownloadClockReading(time: DownloadElapsedTime(seconds: elapsed), asleep: asleep)
        }

        mutating func run(_ seconds: TimeInterval) { wall += seconds; elapsed += seconds }
        mutating func sleep(_ seconds: TimeInterval) { run(seconds); asleep += seconds }
        mutating func setClock(by seconds: TimeInterval) { wall += seconds }
    }

    private let key = "jellyfin:1"

    private func record(_ bytes: Int) -> DownloadRecord {
        TestDownloadFixtures.record(
            ratingKey: key, bytes: bytes, status: .downloading,
            metadata: TestDownloadFixtures.metadata(ratingKey: key, downloadLane: .optimize))
    }

    private func check(_ tracker: inout DownloadForwardOnlyStallTracker, _ device: Device,
                       bytes: Int) -> DownloadForwardOnlyStallRestart? {
        tracker.detectRestarts(records: [record(bytes)], clock: device.reading) { _ in true }.first
    }

    /// Runs the device with the watchdog checking a silent stream every 15 s. Returns the last verdict.
    private func watch(_ tracker: inout DownloadForwardOnlyStallTracker, _ device: inout Device,
                       seconds: TimeInterval, bytes: Int) -> DownloadForwardOnlyStallRestart? {
        var left = seconds
        var verdict: DownloadForwardOnlyStallRestart?
        while left > 0 {
            let step = min(left, DownloadWatchdogPolicy.refreshIntervalSeconds)
            device.run(step)
            left -= step
            verdict = check(&tracker, device, bytes: bytes) ?? verdict
        }
        return verdict
    }

    // MARK: - Clock changes

    @Test("Setting the clock two minutes forward does not stall a stream that just moved")
    func clockForward() {
        var device = Device()
        var tracker = DownloadForwardOnlyStallTracker()
        #expect(check(&tracker, device, bytes: 1_000) == nil)
        device.run(15)
        #expect(check(&tracker, device, bytes: 2_000) == nil)
        device.setClock(by: 120)
        device.run(15)
        #expect(check(&tracker, device, bytes: 2_000) == nil)
    }

    @Test("Setting the clock back does not postpone the verdict on a real stall", arguments: [-120.0, -86_400])
    func clockBack(change: TimeInterval) {
        var device = Device()
        var tracker = DownloadForwardOnlyStallTracker()
        #expect(check(&tracker, device, bytes: 1_000) == nil)
        device.setClock(by: change)
        for _ in 0..<5 {
            device.run(15)
            #expect(check(&tracker, device, bytes: 1_000) == nil)
        }
        device.run(15)
        #expect(check(&tracker, device, bytes: 1_000)?.stalledFor == 90)
    }

    @Test("Row and total speed are the same whichever way the clock is set", arguments: [120.0, -120])
    func speedsIgnoreClockChanges(change: TimeInterval) {
        var device = Device()
        var row = DownloadRateEstimator()
        var total = DownloadAggregateRateEstimator(settlingDuration: 0)
        let attempt = DownloadAttemptKey(ratingKey: key, attemptID: .init(rawValue: "attempt")!)
        total.setActiveTransfers([attempt], at: device.reading.time)
        for second in 0...8 {
            if second == 5 { device.setClock(by: change) }
            let now = device.reading.time
            let rate = row.sample(bytes: second * 100, at: now)
            total.sample(attempt, bytes: second * 100, at: now)
            if second > 0 {
                #expect(rate == 100)
                #expect(total.rate(at: now) == 100)
                #expect(row.eta(expectedTotal: 1_000) == Double(10 - second))
            }
            device.run(1)
        }
    }

    /// The issue's example. The third sample used to answer 400 B/s: 200 bytes over half a second.
    @Test("Bytes 0, 100, 200 at 100 s, 101 s and 100.5 s never show 400 B/s")
    func backwardsTimeStartsAFreshWindow() {
        var estimator = DownloadRateEstimator()
        #expect(estimator.sample(bytes: 0, at: .init(seconds: 100)) == nil)
        #expect(estimator.sample(bytes: 100, at: .init(seconds: 101)) == 100)
        #expect(estimator.sample(bytes: 200, at: .init(seconds: 100.5)) == nil)
        #expect(estimator.eta(expectedTotal: 1_000) == nil)
        #expect(estimator.sample(bytes: 300, at: .init(seconds: 101.5)) == 100)
    }

    // MARK: - Sleep and suspension

    @Test("A stream gets a full stall timeout of observation after the device wakes", arguments: [20.0, 28_800])
    func sleepStartsAFreshInterval(slept: TimeInterval) {
        var device = Device()
        var tracker = DownloadForwardOnlyStallTracker()
        tracker.seedRestartAttempts(key, attempts: 1, highWaterBytes: 1_000)
        #expect(check(&tracker, device, bytes: 1_000) == nil)
        #expect(watch(&tracker, &device, seconds: 75, bytes: 1_000) == nil)
        device.sleep(slept)
        #expect(check(&tracker, device, bytes: 1_000) == nil)
        #expect(watch(&tracker, &device, seconds: 89, bytes: 1_000) == nil)
        // Still silent: the stream really died, and the sleep gave no restart back.
        device.run(1)
        let verdict = check(&tracker, device, bytes: 1_000)
        #expect(verdict?.stalledFor == 90)
        #expect(verdict?.attempt == 2)
    }

    @Test("Bytes that arrived during sleep count as progress when they are reported after the wake")
    func bytesFromSleepAreProgress() {
        var device = Device()
        var tracker = DownloadForwardOnlyStallTracker()
        #expect(check(&tracker, device, bytes: 1_000) == nil)
        device.sleep(3_600)
        #expect(check(&tracker, device, bytes: 1_000) == nil)
        device.run(5)
        #expect(check(&tracker, device, bytes: 900_000) == nil)
        #expect(tracker.observation(for: key)?.lastForwardProgressAt == device.reading.time)
    }

    @Test("Sleep still counts for the total speed, so late bytes are not shown as a burst")
    func sleepCountsForRates() {
        var device = Device()
        var total = DownloadAggregateRateEstimator(settlingDuration: 0)
        let attempt = DownloadAttemptKey(ratingKey: key, attemptID: .init(rawValue: "attempt")!)
        total.setActiveTransfers([attempt], at: device.reading.time)
        total.sample(attempt, bytes: 0, at: device.reading.time)
        device.run(1)
        total.sample(attempt, bytes: 100, at: device.reading.time)
        device.sleep(3_600)
        device.run(1)
        total.sample(attempt, bytes: 1_000_000, at: device.reading.time)
        #expect(total.rate(at: device.reading.time) == nil)
    }

    /// The user switches apps and the device stays awake, so no sleep is recorded. The overdue
    /// watchdog check can run before the scene callback, so the check alone must notice the gap.
    @Test("The first check after the app was suspended starts a fresh interval")
    func suspensionWithoutSleep() {
        var device = Device()
        var tracker = DownloadForwardOnlyStallTracker()
        #expect(check(&tracker, device, bytes: 1_000) == nil)
        device.run(300)
        #expect(check(&tracker, device, bytes: 1_000) == nil)
        #expect(watch(&tracker, &device, seconds: 89, bytes: 1_000) == nil)
        #expect(watch(&tracker, &device, seconds: 1, bytes: 1_000)?.stalledFor == 90)
    }

    // MARK: - Relaunch

    @Test("After a relaunch the clock starts again and a saved row gets a full interval")
    func relaunch() {
        var before = Device()
        var tracker = DownloadForwardOnlyStallTracker()
        before.run(50_000)
        #expect(check(&tracker, before, bytes: 1_000) == nil)

        // Only the record survives. The new process has a new tracker and a clock near zero.
        var after = Device()
        tracker = DownloadForwardOnlyStallTracker()
        #expect(check(&tracker, after, bytes: 1_000) == nil)
        #expect(watch(&tracker, &after, seconds: 89, bytes: 1_000) == nil)
        after.run(1)
        #expect(check(&tracker, after, bytes: 1_000)?.stalledFor == 90)
    }

    @Test("Clock readings cannot be saved, because they mean nothing to the next process")
    func readingsAreNotCodable() {
        let reading: Any = DownloadClockReading.current()
        let time: Any = DownloadClockReading.current().time
        #expect(!(reading is any Encodable) && !(time is any Encodable))
    }

    // MARK: - The real clock and its callers

    @Test("The system reading runs forwards and reports no sleep while the test is awake")
    func systemReading() {
        let first = DownloadClockReading.current()
        let second = DownloadClockReading.current()
        #expect(first.time.seconds >= 0 && second.time >= first.time)
        #expect(second.asleep - first.asleep < DownloadForwardOnlyStallTracker.minimumSleep)
    }

    /// The app target does not build on Linux, so the callers are checked by text here and by
    /// behavior in the app-hosted `DownloadManagerClockTests`.
    @Test("DownloadManager feeds its stall and speed decisions from the download clock only")
    func managerUsesTheDownloadClock() throws {
        let path = "Labstream/Capabilities/Downloads/Core/DownloadManager.swift"
        for name in ["beginDownloadRateForegroundRebaseline", "detectForwardOnlyStreamStalls",
                     "scheduleRateEvidenceExpiry", "updateDownloadWatchdog", "makeOfflineLibrarySnapshot",
                     "updateOptimizeETA"] {
            let source = try #require(DownloadsFormalModelStatusTests.appFunctionSource(named: name, in: path))
            #expect(!source.contains("Date()") && !source.contains("timeIntervalSinceNow"), "\(name)")
        }
        let refresh = try #require(DownloadsFormalModelStatusTests.appFunctionSource(named: "refreshRecords", in: path))
        #expect(!refresh.contains(".sample(bytes: sampleBytes, at: now)"))
        #expect(refresh.contains("detectForwardOnlyStreamStalls(\n            in: recoveryEligibleFresh, clock: clock)"))
        let manager = try #require(DownloadsFormalModelStatusTests.repositoryText(path))
        #expect(!manager.contains("aggregateRateEstimator.sample(key, bytes: update.rateBytes, at: update.time)"))
    }
}
