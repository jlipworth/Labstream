import Foundation

/// What `MediaSessionProxy.standUpLoopback` hands back to the renderer. No AVFoundation
/// types cross this boundary — the player just consumes `localURL`.
public struct MediaSessionHandle: Sendable, Equatable {
    /// The loopback URL to hand to `AVURLAsset`. e.g. `http://127.0.0.1:51234/video/:/...`.
    public let localURL: URL
    /// Identifies this logical stream. Bumps on each loopback open; `stop(generation:)` is a no-op
    /// for a stale generation so a late teardown can't kill a newer session.
    public let generation: Int

    public init(localURL: URL, generation: Int) {
        self.localURL = localURL
        self.generation = generation
    }
}

#if DEBUG
/// Observable session state for diagnostics/tests. No AVFoundation leakage.
struct MediaSessionStatus: Sendable, Equatable {
    let generation: Int
    let isOpen: Bool
    /// How many times the upstream socket has been rotated this session (#33 recovery count).
    let rotateCount: Int
    /// Loopback connections accepted and not finished yet.
    let openConnections: Int

    init(generation: Int, isOpen: Bool, rotateCount: Int, openConnections: Int) {
        self.generation = generation
        self.isOpen = isOpen
        self.rotateCount = rotateCount
        self.openConnections = openConnections
    }
}
#endif
