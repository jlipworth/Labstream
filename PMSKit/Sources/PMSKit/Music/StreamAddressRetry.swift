import Foundation

/// A track that failed because its server could not be reached, while the server's other addresses are
/// tested. It keeps what the listener does meanwhile.
public struct StreamAddressRetry: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        /// Load the same track from the new address.
        case resume(seconds: Double, paused: Bool)
        /// The server did not move. Go on to the next track.
        case skip
        /// The server did not move and the listener paused, so nothing may start by itself.
        case stayPaused
    }

    public private(set) var seconds: Double
    public private(set) var isPaused: Bool

    public init(seconds: Double, isPaused: Bool = false) {
        self.seconds = seconds.isFinite ? max(0, seconds) : 0
        self.isPaused = isPaused
    }

    public mutating func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        self.seconds = max(0, seconds)
    }

    public mutating func setPaused(_ paused: Bool) {
        isPaused = paused
    }

    public func outcome(serverMoved: Bool) -> Outcome {
        if serverMoved { return .resume(seconds: seconds, paused: isPaused) }
        return isPaused ? .stayPaused : .skip
    }
}
