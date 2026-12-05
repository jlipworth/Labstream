#if !os(tvOS)
import Foundation
import PMSKit
import Testing
@testable import Labstream

/// Field report (1.8.0 build 1667): every foreground finalize probed the body under its attempt
/// staging name (`.attempt-stage-v1-<hash>.stage`, #425). AVFoundation picks a local file's format
/// from its extension, so the first probe always failed with -11828 and the row only reached
/// complete through the follow-up revalidation of the stable path. The probe now forces the
/// stable container's MIME type. This drives the REAL AVFoundation probe, not an injected one.
@Suite(.serialized)
struct StagingNamePlaybackProbeTests {
    private func stagedCopy() throws -> (URL, URL) {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/P7/embedded-tx3g.mp4")
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("staging-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let staged = directory.appendingPathComponent(".attempt-stage-v1-\(UUID().uuidString).stage")
        try FileManager.default.copyItem(at: fixture, to: staged)
        return (directory, staged)
    }

    @Test func stagedMP4PlaysWhenTheContainerIsKnown() async throws {
        let (directory, staged) = try stagedCopy()
        defer { try? FileManager.default.removeItem(at: directory) }
        let result = await BackgroundDownloadSession.validateLocalPlaybackUsingAVFoundation(
            staged, containerExtension: "mp4", timeoutSecondsOverride: 15)
        #expect(result.played, "reason=\(result.reason) detail=\(result.detail ?? "-")")
    }

    /// Characterizes the bug the fix removes: without the container the staged name cannot open.
    @Test func stagedMP4WithoutContainerFailsToOpen() async throws {
        let (directory, staged) = try stagedCopy()
        defer { try? FileManager.default.removeItem(at: directory) }
        let result = await BackgroundDownloadSession.validateLocalPlaybackUsingAVFoundation(
            staged, containerExtension: nil, timeoutSecondsOverride: 5)
        #expect(!result.played)
    }
}
#endif
