/// Remembers which Emby play sessions of one viewing were reported and never stopped.
///
/// A quality change, a far jump or a track change opens a new play session. If the old one is not
/// stopped, Emby times it out about a minute after its last report and saves that older position,
/// even when the viewer has closed the film further on (#810).
///
/// The caller stops every session from `takeDue` before it reports the next one. A stop is offered
/// again before the following report until `recordStopped`, at most `maxAttempts` times, and once
/// more before a final stop, after which nothing would correct the position.
/// Jellyfin keeps the newer position by itself, and a stop that arrives late there hides the new
/// session, so only Emby uses this.
public struct MediaBrowserReplacedSessions<Session: Sendable>: Sendable {
    public struct Entry: Sendable {
        public let playSessionID: String
        public let session: Session
        /// The session's own last report. Using the new position could mark the film watched.
        public let positionMs: Int
        fileprivate var attempts = 0
    }

    public static var maxAttempts: Int { 3 }

    private var open: [Entry] = []

    public init() {}

    /// The sessions to stop before `playSessionID` reports. Counts as one attempt for each, so send
    /// them all.
    public mutating func takeDue(before playSessionID: String, isFinalStop: Bool) -> [Entry] {
        var due: [Entry] = []
        for index in open.indices where open[index].playSessionID != playSessionID
            && (isFinalStop || open[index].attempts < Self.maxAttempts) {
            open[index].attempts += 1
            due.append(open[index])
        }
        return due
    }

    /// A report is being sent. Whether it is accepted doesn't matter: its answer can be lost, and a
    /// stop for a session Emby doesn't know adds no play.
    public mutating func recordReport(_ session: Session, playSessionID: String, positionMs: Int) {
        open.removeAll { $0.playSessionID == playSessionID }
        open.append(Entry(playSessionID: playSessionID, session: session, positionMs: positionMs))
    }

    /// The server confirmed this session's stop.
    public mutating func recordStopped(playSessionID: String) {
        open.removeAll { $0.playSessionID == playSessionID }
    }
}
