/// Small ordering/coalescing helper for playback timeline sends.
///
/// The app still owns the network transport and diagnostics, but this pure helper pins the
/// lifecycle rules in PMSKit tests:
/// - timeline heartbeats waiting behind an in-flight request coalesce to the newest state;
/// - scrobble requests are ordering barriers and are never dropped here;
/// - the first `.stopped` timeline request is terminal for the playback attempt, drops any
///   older queued heartbeat, and rejects later timeline states until `beginAttempt()`.
public struct TimelineSendCoalescer<Event: Sendable>: Sendable {
    public enum Kind: Sendable, Equatable {
        case timeline(TimelineRequest.State)
        case scrobble

        var isCoalescibleTimeline: Bool {
            switch self {
            case .timeline(.stopped), .scrobble:
                return false
            case .timeline:
                return true
            }
        }
    }

    public struct Queued: Sendable {
        public let event: Event
        public let kind: Kind

        init(event: Event, kind: Kind) {
            self.event = event
            self.kind = kind
        }
    }

    private var queued: [Queued] = []
    private var hasFinalStoppedTimeline = false

    public init() {}

    /// Enqueue an event, applying heartbeat coalescing and final-stopped semantics.
    ///
    /// - Returns: `true` when the event was accepted; `false` when it was ignored because a
    ///   final `.stopped` timeline request has already been accepted for this attempt.
    @discardableResult
    public mutating func enqueue(_ event: Event, kind: Kind) -> Bool {
        switch kind {
        case .timeline(.stopped):
            guard !hasFinalStoppedTimeline else { return false }
            hasFinalStoppedTimeline = true
            // An earlier attempt's stop can still be waiting behind a slow request. Keep it.
            queued.removeAll { $0.kind.isCoalescibleTimeline }
            queued.append(Queued(event: event, kind: kind))
            return true

        case .timeline:
            guard !hasFinalStoppedTimeline else { return false }
            coalesceTimeline(event, kind: kind)
            return true

        case .scrobble:
            queued.append(Queued(event: event, kind: kind))
            return true
        }
    }

    /// Accept timeline states again for a new playback attempt (Retry, or playing on after the
    /// end). Requests already queued, including the previous attempt's stop, stay in order.
    ///
    /// - Returns: `false`, changing nothing, when the current attempt has not stopped.
    @discardableResult
    public mutating func beginAttempt() -> Bool {
        guard hasFinalStoppedTimeline else { return false }
        hasFinalStoppedTimeline = false
        return true
    }

    /// Put a failed scrobble back ahead of everything queued since. Sent after a newer attempt's
    /// stop, it would clear the position that stop saved.
    public mutating func retryScrobbleFirst(_ event: Event) {
        queued.insert(Queued(event: event, kind: .scrobble), at: 0)
    }

    /// Pop the next serialized send, if any.
    public mutating func popFirst() -> Queued? {
        guard !queued.isEmpty else { return nil }
        return queued.removeFirst()
    }

    public var isEmpty: Bool { queued.isEmpty }
    public var count: Int { queued.count }

    private mutating func coalesceTimeline(_ event: Event, kind: Kind) {
        let new = Queued(event: event, kind: kind)
        let barrierIndex = queued.lastIndex { !$0.kind.isCoalescibleTimeline }
        let searchStart = barrierIndex.map { queued.index(after: $0) } ?? queued.startIndex
        if searchStart < queued.endIndex,
           let existingIndex = queued[searchStart...].lastIndex(where: { $0.kind.isCoalescibleTimeline }) {
            queued[existingIndex] = new
        } else {
            queued.append(new)
        }
    }
}
