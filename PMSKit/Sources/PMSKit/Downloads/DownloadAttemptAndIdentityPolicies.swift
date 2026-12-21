import Foundation

// MARK: - DownloadAttemptID

/// Durable identity for one attempt to download a rating key.
///
/// The raw representation is intentionally a non-empty `String`, not a `UUID`. Existing download
/// indexes and background-task descriptions may contain arbitrary legacy tokens; preserving them
/// verbatim is required when they are promoted to the typed schema-v3 authority.
public struct DownloadAttemptID: RawRepresentable, Codable, Hashable, Sendable {
    public let rawValue: String

    public init?(rawValue: String) {
        guard !rawValue.isEmpty else { return nil }
        self.rawValue = rawValue
    }

    /// Create an ID from a specific UUID. The injectable value keeps migration and marker tests
    /// deterministic while production callers can use `generated()`.
    public init(uuid: UUID) {
        rawValue = uuid.uuidString
    }

    public static func generated() -> Self {
        Self(uuid: UUID())
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        guard let value = Self(rawValue: rawValue) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "A download attempt ID must not be empty."
            )
        }
        self = value
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Complete ownership key for asynchronous download work. A rating key can be reused after delete
/// or retry, so neither component is sufficient on its own.
public struct DownloadAttemptKey: Codable, Hashable, Sendable {
    public let ratingKey: String
    public let attemptID: DownloadAttemptID

    public init(ratingKey: String, attemptID: DownloadAttemptID) {
        self.ratingKey = ratingKey
        self.attemptID = attemptID
    }
}

// MARK: - DownloadRecordIdentity

/// Canonical identity rules for rows in the offline download index.
///
/// Download rows live in one shared store even though Plex, Jellyfin, and Emby item ids come from
/// different namespaces. Plex keeps its historical bare ratingKey for compatibility; MediaBrowser
/// backends are prefixed so their item ids cannot collide with Plex rows or each other.
public enum DownloadRecordIdentity {
    public static let jellyfinPrefix = "jellyfin:"
    public static let embyPrefix = "emby:"

    /// Stable row key for a specific backend/item pair.
    public static func recordKey(for itemID: String, backend: DownloadBackendKind) -> String {
        switch backend {
        case .plex:
            return itemID
        case .jellyfin:
            return namespaced(itemID, prefix: jellyfinPrefix)
        case .emby:
            return namespaced(itemID, prefix: embyPrefix)
        }
    }

    /// Prefix-derived backend fallback for legacy rows without persisted `backendKind`.
    public static func backendKind(forRecordKey recordKey: String) -> DownloadBackendKind {
        if isJellyfinRecordKey(recordKey) { return .jellyfin }
        if isEmbyRecordKey(recordKey) { return .emby }
        return .plex
    }

    public static func isJellyfinRecordKey(_ recordKey: String) -> Bool {
        recordKey.hasPrefix(jellyfinPrefix)
    }

    public static func isEmbyRecordKey(_ recordKey: String) -> Bool {
        recordKey.hasPrefix(embyPrefix)
    }

    /// Backend-local item id carried by a row key. Passing a bare id is intentionally idempotent for
    /// Jellyfin/Emby retry paths that may be handed either an item id or a persisted row key.
    public static func itemID(fromRecordKey recordKey: String, backend: DownloadBackendKind) -> String {
        switch backend {
        case .plex:
            return recordKey
        case .jellyfin:
            return strip(prefix: jellyfinPrefix, from: recordKey)
        case .emby:
            return strip(prefix: embyPrefix, from: recordKey)
        }
    }

    public static func jellyfinItemID(fromRecordKey recordKey: String) -> String {
        itemID(fromRecordKey: recordKey, backend: .jellyfin)
    }

    public static func embyItemID(fromRecordKey recordKey: String) -> String {
        itemID(fromRecordKey: recordKey, backend: .emby)
    }

    private static func namespaced(_ itemID: String, prefix: String) -> String {
        itemID.hasPrefix(prefix) ? itemID : "\(prefix)\(itemID)"
    }

    private static func strip(prefix: String, from recordKey: String) -> String {
        recordKey.hasPrefix(prefix)
            ? String(recordKey.dropFirst(prefix.count))
            : recordKey
    }
}

// MARK: - DownloadStartAttemptTracker

/// IO-free identity for download ENTRY-POINT start attempts.
///
/// The backend entry points (`download`, `downloadJellyfin`, `downloadEmby`) all contain long
/// negotiation awaits (PlaybackInfo POSTs, the Plex `.original` AVPlayer preflight) BETWEEN
/// acquiring the per-key in-flight slot and the first store write / `session.start`. A delete or
/// pause landing during such an await releases the slot and removes/parks the row — but the
/// resumed chain used to re-seed the row and start the transfer anyway, resurrecting a deleted
/// download with a live server encoder.
///
/// This tracker mints the SAME typed ID that becomes the row's durable owner; the coordinator
/// clears it whenever the
/// in-flight slot is released (terminal transition, pause, delete) and re-mints on the next
/// accepted start. A chain that captured its token at acquisition can therefore detect, after
/// every await, that it has been superseded — even when the same key has since been re-downloaded
/// (which re-populates `activeJobs` but with a NEW token).
public struct DownloadStartAttemptTracker: Sendable, Equatable {
    private var attemptByKey: [String: DownloadAttemptID] = [:]

    public init() {}

    /// Mint (or replace) the current start-attempt token for `recordKey`.
    @discardableResult
    public mutating func begin(
        _ recordKey: String,
        id: DownloadAttemptID = .generated()
    ) -> DownloadAttemptID {
        attemptByKey[recordKey] = id
        return id
    }

    /// Whether `id` is still the live attempt for `recordKey`.
    public func isCurrent(_ recordKey: String, id: DownloadAttemptID) -> Bool {
        attemptByKey[recordKey] == id
    }

    /// Drop the current attempt (release/delete/pause). Any outstanding chain holding the old
    /// token becomes stale immediately.
    @discardableResult
    public mutating func clear(_ recordKey: String) -> Bool {
        attemptByKey.removeValue(forKey: recordKey) != nil
    }
}

/// Pure decision for the post-await entry-point currency check.
///
/// A start chain may only proceed to a store write or `session.start` when:
///   token current ∧ in-flight slot still held ∧ (if it entered with an existing row) that row is
///   still present ∧ the row (if any) has not been parked `.paused` in the meantime.
///
/// On any failure the chain must exit WITHOUT upserting — notably it must NOT clobber a row a
/// pause parked `.paused` back to `.queued`, and must not re-seed a row a delete removed.
public enum DownloadStartGuardPolicy {
    public enum Reason: String, Sendable, Equatable {
        /// A newer start attempt replaced this chain's token (delete→re-download, retry churn).
        case tokenSuperseded = "token_superseded"
        /// The in-flight slot was released (delete, pause, terminal sweep) and not re-minted.
        case slotReleased = "slot_released"
        /// The chain entered with a visible row that has since been removed.
        case rowRemoved = "row_removed"
        /// The row was parked `.paused` during the await (user pause / queue-pause parking);
        /// proceeding would clobber it back to an active status.
        case rowPaused = "row_paused"
    }

    public enum Verdict: Sendable, Equatable {
        case proceed
        case superseded(reason: Reason)
    }

    public static func verdict(tokenIsCurrent: Bool,
                               hasActiveSlot: Bool,
                               enteredWithExistingRow: Bool,
                               rowIsPresent: Bool,
                               rowStatus: DownloadStatus?) -> Verdict {
        guard tokenIsCurrent else { return .superseded(reason: .tokenSuperseded) }
        guard hasActiveSlot else { return .superseded(reason: .slotReleased) }
        if enteredWithExistingRow, !rowIsPresent {
            return .superseded(reason: .rowRemoved)
        }
        if rowStatus == .paused {
            return .superseded(reason: .rowPaused)
        }
        return .proceed
    }
}

// MARK: - DownloadInFlightAttemptTracker

/// Exact authority for the one current in-flight slot associated with a visible rating key.
/// Compare-release prevents a delayed attempt A from clearing replacement attempt B.
public struct DownloadInFlightAttemptTracker: Sendable, Equatable {
    private var ownerByRatingKey: [String: DownloadAttemptKey] = [:]

    public init() {}

    public var count: Int { ownerByRatingKey.count }

    public func owner(forRatingKey ratingKey: String) -> DownloadAttemptKey? {
        ownerByRatingKey[ratingKey]
    }

    public func owns(_ key: DownloadAttemptKey) -> Bool {
        ownerByRatingKey[key.ratingKey] == key
    }

    public mutating func acquire(_ key: DownloadAttemptKey) {
        ownerByRatingKey[key.ratingKey] = key
    }

    @discardableResult
    public mutating func release(ifOwnedBy key: DownloadAttemptKey) -> Bool {
        guard owns(key) else { return false }
        ownerByRatingKey.removeValue(forKey: key.ratingKey)
        return true
    }
}

// MARK: - DownloadStartSlotPolicy

/// Pure admission decision for the app-level per-download in-flight slot.
///
/// `DownloadManager` owns the mutable `activeJobs` set and diagnostics; this policy pins the
/// important distinction between a real duplicate active row, a duplicate active slot, and stale
/// bookkeeping left behind after a retry removed the only visible row.
public enum DownloadStartSlotPolicy {
    public enum Decision: Equatable, Sendable {
        case accept
        case rejectExistingActiveRow(status: DownloadStatus)
        case rejectAlreadyActive
        case recoverStaleSlotAndAccept
    }

    public static func decision(existingRecordStatus: DownloadStatus?,
                                hasActiveSlot: Bool,
                                allowReplacingExistingActiveRow: Bool = false) -> Decision {
        if let existingRecordStatus, existingRecordStatus.isActiveWork {
            if allowReplacingExistingActiveRow && !hasActiveSlot {
                return .accept
            }
            return .rejectExistingActiveRow(status: existingRecordStatus)
        }
        if hasActiveSlot {
            return existingRecordStatus == nil ? .recoverStaleSlotAndAccept : .rejectAlreadyActive
        }
        return .accept
    }
}

// MARK: - DownloadAttemptReleasePolicy

/// Pure ownership decision for releasing asynchronous download work.
///
/// A rating key is reusable: attempt A can finish unwinding after attempt B has already acquired
/// the same visible row/slot. Teardown must therefore always target A's exact resources, while
/// rating-key presentation and admission state may only be cleared when A is still its owner.
/// Ownerless legacy recovery is deliberately outside this policy and must use an explicit repair
/// path rather than making an exact release behave like an unconditional rating-key clear.
public enum DownloadAttemptReleasePolicy {
    public struct Plan: Sendable, Equatable {
        /// The only owner whose task/session/keepalive/finalizer resources may be torn down.
        public let exactResourceOwner: DownloadAttemptKey

        /// Whether rating-key admission/presentation state is still owned by the released attempt.
        public let releaseCurrentState: Bool
    }

    public static func plan(
        releasing releasedAttempt: DownloadAttemptKey,
        currentOwner: DownloadAttemptKey?
    ) -> Plan {
        Plan(
            exactResourceOwner: releasedAttempt,
            releaseCurrentState: currentOwner == releasedAttempt
        )
    }
}

// MARK: - DownloadTerminalReleasePolicy

/// Pure policy for releasing app-level in-flight protection from persisted row state.
///
/// `DownloadManager` owns the actual side effects (active job slot, poller teardown, encoder cleanup),
/// but the terminal-row predicate is nuanced enough to pin here: a visible failed row that is still
/// inside the retry handoff window must not release until the replacement start has safely taken over.
public enum DownloadTerminalReleasePolicy {
    public static func terminalReleaseKeys(records: [DownloadRecord],
                                           retryHandoffKeys: Set<String>,
                                           retryingKeys: Set<String>) -> Set<String> {
        Set(records.filter { shouldReleaseInFlight(record: $0,
                                                   retryHandoffKeys: retryHandoffKeys,
                                                   retryingKeys: retryingKeys) }
            .map(\.ratingKey))
    }

    public static func shouldReleaseInFlight(record: DownloadRecord,
                                             retryHandoffKeys: Set<String>,
                                             retryingKeys: Set<String>) -> Bool {
        if record.status == .failed,
           retryHandoffKeys.contains(record.ratingKey),
           retryingKeys.contains(record.ratingKey) {
            return false
        }
        return record.status == .complete
            || record.status == .unverified
            || record.status == .failed
            || record.status == .paused
    }
}
