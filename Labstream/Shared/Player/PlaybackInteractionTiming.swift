import AVFoundation
import Foundation

/// Decides when a seek or quality change is finished for the viewer: the player is playing near the
/// target and its clock has moved on from the first reading there. A clock that only jumped to the
/// target does not count, because the picture can still be frozen.
struct PlaybackLandingDetector {
    let targetMs: Int
    let toleranceMs: Int
    private var landedMs: Int?

    init(targetMs: Int, toleranceMs: Int) {
        self.targetMs = targetMs
        self.toleranceMs = toleranceMs
    }

    /// Accepts positions closer to the target than to the start, so playback that is still running
    /// at the old position is not mistaken for a landed seek.
    init(seekFromMs startMs: Int, toMs targetMs: Int) {
        self.init(targetMs: targetMs, toleranceMs: min(10_000, abs(targetMs - startMs) / 2))
    }

    mutating func observe(clockMs: Int?, isPlaying: Bool) -> Bool {
        guard isPlaying, let clockMs, abs(clockMs - targetMs) <= toleranceMs else {
            landedMs = nil
            return false
        }
        guard let landedMs, clockMs >= landedMs else {
            landedMs = clockMs
            return false
        }
        return clockMs - landedMs >= 50
    }
}

/// Measurement only. Release builds compile these to nothing.
extension PlaybackController {
    #if DEBUG || PERFORMANCE_AUDIT
    func timeUserSeek(toMs targetMs: Int) {
        guard let startMs = livePlaybackClockMs else { return }
        timeInteraction(.playbackSeek, landing: PlaybackLandingDetector(seekFromMs: startMs, toMs: targetMs))
    }

    /// Call before the restart, while the item being replaced is still current.
    func timeQualityChange(atMs positionMs: Int) {
        timeInteraction(.playbackQualityChange,
                        landing: PlaybackLandingDetector(targetMs: positionMs, toleranceMs: 10_000),
                        replacing: player.currentItem)
    }

    private func timeInteraction(_ phase: PerformanceInstrumentation.Phase,
                                 landing: PlaybackLandingDetector,
                                 replacing oldItem: AVPlayerItem? = nil) {
        interactionTimingTask?.cancel()
        interactionTimingTask = nil
        guard !userWantsPaused else { return }
        let span = PerformanceInstrumentation.begin(phase, backend: performanceBackendLabel)
        interactionTimingTask = Task { @MainActor [weak self] in
            var landing = landing
            let deadline = ProcessInfo.processInfo.systemUptime + 60
            while !Task.isCancelled, let self {
                if self.playbackError.isFailed || ProcessInfo.processInfo.systemUptime > deadline {
                    span.end(result: "failure")
                    return
                }
                let isReplaced = oldItem == nil || self.player.currentItem !== oldItem
                if isReplaced, landing.observe(clockMs: self.livePlaybackClockMs,
                                               isPlaying: self.player.timeControlStatus == .playing) {
                    span.end(fields: ["path_mode": self.performancePathMode])
                    return
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            span.end(result: "cancelled")
        }
    }
    #else
    @inline(__always) func timeUserSeek(toMs targetMs: Int) {}
    @inline(__always) func timeQualityChange(atMs positionMs: Int) {}
    #endif
}
