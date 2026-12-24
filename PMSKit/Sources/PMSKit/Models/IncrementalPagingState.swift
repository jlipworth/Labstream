/// Pure request-admission and stale-result state for bounded, incremental feeds.
public struct IncrementalPagingState: Equatable, Sendable {
    public struct RequestToken: Equatable, Sendable {
        public let identity: String
        public let generation: Int
        public let offset: Int
        public let limit: Int
    }

    public private(set) var identity: String
    public private(set) var generation: Int = 0
    public private(set) var loadedIDs: [String] = []
    // Membership is incremental. Rehashing the entire rail for each new page is quadratic.
    private var knownIDs: Set<String> = []
    public private(set) var nextOffset: Int = 0
    public private(set) var inFlightOffset: Int?
    public private(set) var failedOffset: Int?
    public private(set) var reportedTotal: Int?
    public private(set) var isTerminal = false
    public private(set) var pageSize: Int

    public init(identity: String, pageSize: Int) {
        self.identity = identity
        self.pageSize = max(pageSize, 1)
    }

    public mutating func beginRequest(offset: Int) -> RequestToken? {
        guard offset >= 0,
              !isTerminal,
              inFlightOffset == nil,
              offset == nextOffset || offset == failedOffset else { return nil }
        inFlightOffset = offset
        if failedOffset == offset { failedOffset = nil }
        return RequestToken(identity: identity,
                            generation: generation,
                            offset: offset,
                            limit: pageSize)
    }

    @discardableResult
    public mutating func acceptPage(_ ids: [String],
                                    reportedTotal: Int?,
                                    token: RequestToken) -> Bool {
        guard accepts(token) else { return false }
        inFlightOffset = nil
        failedOffset = nil
        self.reportedTotal = reportedTotal

        for id in ids where knownIDs.insert(id).inserted {
            loadedIDs.append(id)
        }
        nextOffset = token.offset + ids.count
        isTerminal = ids.count < token.limit
        if let reportedTotal {
            isTerminal = isTerminal || nextOffset >= max(reportedTotal, 0)
        }
        // No further page can be admitted until refresh. Keep the ordered IDs
        // for display and release the membership index while the list stays open.
        if isTerminal { knownIDs = [] }
        return true
    }

    /// Accept a positional (non-deduplicating) page such as a playlist, where duplicate item IDs
    /// at distinct positions are valid and a server-clamped short page is not terminal while
    /// `reportedTotal` indicates more positions remain.
    @discardableResult
    public mutating func acceptPositionalPage(count: Int,
                                              reportedTotal: Int?,
                                              token: RequestToken) -> Bool {
        guard accepts(token) else { return false }
        inFlightOffset = nil
        failedOffset = nil
        self.reportedTotal = reportedTotal ?? self.reportedTotal
        nextOffset = token.offset + count
        if let reportedTotal {
            isTerminal = count == 0 || nextOffset >= max(reportedTotal, 0)
        } else {
            isTerminal = count < token.limit
        }
        return true
    }

    @discardableResult
    public mutating func acceptFailure(token: RequestToken) -> Bool {
        guard accepts(token) else { return false }
        inFlightOffset = nil
        failedOffset = token.offset
        return true
    }

    public mutating func refresh(identity: String, pageSize: Int? = nil) {
        self.identity = identity
        if let pageSize { self.pageSize = max(1, pageSize) }
        generation &+= 1
        loadedIDs = []
        knownIDs = []
        nextOffset = 0
        inFlightOffset = nil
        failedOffset = nil
        reportedTotal = nil
        isTerminal = false
    }

    private func accepts(_ token: RequestToken) -> Bool {
        token.identity == identity
            && token.generation == generation
            && token.offset == inFlightOffset
            && token.limit == pageSize
    }
}
