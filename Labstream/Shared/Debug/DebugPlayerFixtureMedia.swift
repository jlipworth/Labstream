#if DEBUG
import AVFoundation
import CoreVideo
import Foundation
import PMSKit

/// Generates the fixture's local video: 20 minutes of alternating solid frames, H.264, silent.
/// Written once into Caches and reused across launches.
enum DebugPlayerFixtureMedia {
    #if os(tvOS) || os(macOS)
    /// Exercise the real preflight prompt. Both the source and any attempted reopen stay local.
    @MainActor
    static func consentController(item: MediaItem, file: URL) -> PlaybackController {
        let identity = PlatformClientIdentity.make(clientIdentifier: "fixture")
        let session = MediaBrowserPlaybackSession(
            streamURL: file, backend: .emby, backendLabel: "Emby", httpHeaders: [:],
            playSessionID: "fixture", sourceMetadata: .init(videoCodec: "unsupported"),
            playMethod: .transcode, transcodeReasons: ["VideoCodecNotSupported"],
            progressSession: nil, onStop: {}, reopener: { request in
                // Retry still needs approval for the same unsupported source.
                RemoteStreamOpenResult(url: file, headers: [:],
                                       playSessionId: request.videoTranscodeApproved ? "fixture-approved" : "fixture-retry",
                                       playMethod: .transcode, onStopAcknowledged: { true })
            }, onStopAcknowledged: { true })
        return PlaybackController(item: item, sessionSource: .mediaBrowser(session),
                                  identity: identity, client: PlexClient(identity: identity),
                                  maxVideoBitrateKbps: 0)
    }
    #endif

    /// Apply the same transport and diagnostic variants on the simulators and the Mac host.
    @MainActor
    static func configure(_ controller: PlaybackController) {
        let paused = DebugUITestLaunchConfiguration.playerFixtureStartsPaused
        if paused { holdPaused(controller) }
        if DebugUITestLaunchConfiguration.playerFixtureStartsBuffering {
            #if os(iOS)
            controller.transportStatus.holdForTesting(paused ? .pausedBuffering : .buffering)
            #else
            controller.transportStatus.holdForTesting(.buffering)
            #endif
        }
        if DebugUITestLaunchConfiguration.playerFixtureStartsFailed {
            controller.transportStatus.holdForTesting(.failed(message: "Fixture playback failure"))
        }
        DebugStatsFixture.seedWhenReady(controller)
    }

    /// Pause once the local item is playing so the chrome stays revealed in the paused state.
    @MainActor
    private static func holdPaused(_ controller: PlaybackController) {
        Task { @MainActor [weak controller] in
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(250))
                guard let controller else { return }
                if controller.player.currentItem?.status == .readyToPlay {
                    try? await Task.sleep(for: .milliseconds(500))
                    controller.requestPause()
                    return
                }
            }
        }
    }

    /// Keep the tapped title and scale its resume point to the generated clip. A catalog
    /// offset (e.g. 36 minutes) can otherwise seek past the end of the 20-minute file.
    static func browseItem(_ subject: MediaItem) -> MediaItem {
        let duration = max(1, subject.duration ?? durationMs)
        let offset = subject.viewOffset.map {
            let progress = Double(max($0, 0)) / Double(duration)
            return min(Int(min(progress, 1) * Double(durationMs)), durationMs - 1)
        }
        return MediaItem(ratingKey: subject.ratingKey, title: subject.title, type: subject.type,
                         duration: durationMs, viewOffset: offset, year: subject.year,
                         grandparentTitle: subject.grandparentTitle, parentTitle: subject.parentTitle,
                         parentIndex: subject.parentIndex, index: subject.index)
    }

    static var item: MediaItem {
        MediaItem(ratingKey: "tv-player-fixture", title: "Player Fixture", type: "movie",
                  duration: durationMs, year: 2026,
                  summary: "Generated video for local playback controls.",
                  chapters: [
                      Chapter(id: 1, tag: "Opening", startTimeOffset: 0),
                      Chapter(id: 2, tag: "Middle", startTimeOffset: durationMs / 3),
                      Chapter(id: 3, tag: "Late", startTimeOffset: durationMs * 2 / 3),
                  ],
                  markers: skipMarkers)
    }

    /// Opt-in (`--ui-testing-player-skip-marker`) intro marker covering nearly the whole clip,
    /// so the Skip Intro button stays on screen for the length of a remote-focus test.
    private static var skipMarkers: [Marker]? {
        guard DebugUITestLaunchConfiguration.playerFixtureShowsSkipMarker else { return nil }
        return [Marker(id: 1, type: "intro", startTimeOffset: 0, endTimeOffset: durationMs - 60_000)]
    }

    private static let durationSeconds = 1200
    private static var durationMs: Int { durationSeconds * 1000 }
    private static let frameDurationSeconds = 2
    private static let defaultWidth = 1280
    private static let defaultHeight = 720

    enum FixtureError: Error {
        case cachesUnavailable
        case pixelBufferUnavailable
        case writerFailed(String)
    }

    static func ensureVideoFile() async throws -> URL {
        try await ensureVideoFile(width: defaultWidth, height: defaultHeight)
    }

    /// Same synthetic fixture at an explicit encoded size, so player-geometry work can compare
    /// source aspects (16:9, 2.39:1, 4:3) without any server media. Dimensions must be even.
    static func ensureVideoFile(width: Int, height: Int) async throws -> URL {
        guard let caches = FileManager.default.urls(for: .cachesDirectory,
                                                    in: .userDomainMask).first else {
            throw FixtureError.cachesUnavailable
        }
        let url = caches.appendingPathComponent("player-fixture-\(width)x\(height)-\(durationSeconds)s.mp4")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        // Write beside the cache path and move into place only after the writer completes: a
        // launch terminated mid-write (agent runners stop the app on a fixed schedule) must not
        // leave a truncated clip that every later launch reuses and fails to parse (-12848).
        let partial = url.appendingPathExtension("partial")
        try await Task.detached(priority: .userInitiated) {
            try writeVideo(to: partial, width: width, height: height)
        }.value
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: partial, to: url)
        return url
    }

    private nonisolated static func writeVideo(to url: URL, width: Int, height: Int) throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])
        writer.add(input)
        guard writer.startWriting() else {
            throw FixtureError.writerFailed(writer.error.map(String.init(describing:)) ?? "startWriting")
        }
        writer.startSession(atSourceTime: .zero)

        let frameCount = durationSeconds / frameDurationSeconds
        let frames = [try makeFrame(adaptor: adaptor, blue: 0x50, red: 0x10),
                      try makeFrame(adaptor: adaptor, blue: 0x18, red: 0x40)]
        var index = 0
        let deadline = Date().addingTimeInterval(60)
        while index < frameCount {
            guard Date() < deadline else { writer.cancelWriting(); throw FixtureError.writerFailed("timeout") }
            guard input.isReadyForMoreMediaData else {
                Thread.sleep(forTimeInterval: 0.01)
                continue
            }
            let time = CMTime(value: CMTimeValue(index * frameDurationSeconds), timescale: 1)
            if !adaptor.append(frames[index % frames.count], withPresentationTime: time) {
                throw FixtureError.writerFailed(writer.error.map(String.init(describing:)) ?? "append")
            }
            index += 1
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        guard done.wait(timeout: .now() + 60) == .success else {
            writer.cancelWriting(); throw FixtureError.writerFailed("timeout")
        }
        if writer.status != .completed {
            throw FixtureError.writerFailed(writer.error.map(String.init(describing:)) ?? "finish")
        }
    }

    private nonisolated static func makeFrame(adaptor: AVAssetWriterInputPixelBufferAdaptor,
                                              blue: UInt8, red: UInt8) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        guard let pool = adaptor.pixelBufferPool,
              CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer) == kCVReturnSuccess,
              let buffer = pixelBuffer else {
            throw FixtureError.pixelBufferUnavailable
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            throw FixtureError.pixelBufferUnavailable
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let width = CVPixelBufferGetWidth(buffer)
        for row in 0..<height {
            let rowBase = base.advanced(by: row * bytesPerRow)
            let pixels = rowBase.assumingMemoryBound(to: UInt8.self)
            for column in 0..<width {
                let offset = column * 4
                pixels[offset] = blue
                pixels[offset + 1] = 0x20
                pixels[offset + 2] = red
                pixels[offset + 3] = 0xFF
            }
        }
        return buffer
    }
}
#endif
