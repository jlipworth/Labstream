import Foundation

// MARK: - DownloadRetryStateTracker

/// IO-free owner for app-level retry presentation and handoff state.
///
/// Manual/backend retries need three related but distinct markers: an async retry guard, a visible
/// "Retrying…" overlay, and a handoff sentinel that prevents refresh cleanup from treating the
/// transient `.failed` row as truly terminal before replacement work is seeded. Keeping those sets in
/// one value makes the lifecycle operations explicit and prevents call sites from clearing only part
/// of the handoff accidentally.
public struct DownloadRetryStateTracker: Sendable, Equatable {
    /// Attempt-scoped (lens 6 F5): each `begin` mints a UUID and async retry continuations verify
    /// THEIR token via `isCurrentRetryAttempt`. A bare membership check let pause→resume revive a
    /// superseded chain — pause removed the key, resume re-inserted it, and the OLD chain's
    /// `isRetrying` went true again mid-flight.
    private var retrying: [String: UUID] = [:]
    private var presenting: Set<String> = []
    private var handoff: Set<String> = []

    public init() {}

    public var retryingKeys: Set<String> { Set(retrying.keys) }
    public var handoffKeys: Set<String> { handoff }
    public var retryingCount: Int { retrying.count }
    public var handoffCount: Int { handoff.count }

    public func isRetrying(_ ratingKey: String) -> Bool { retrying[ratingKey] != nil }
    public func isCurrentRetryAttempt(_ ratingKey: String, id: UUID) -> Bool {
        retrying[ratingKey] == id
    }
    public func isPresentingRetry(_ ratingKey: String) -> Bool { presenting.contains(ratingKey) }
    public func isRetryHandoff(_ ratingKey: String) -> Bool { handoff.contains(ratingKey) }

    @discardableResult
    public mutating func begin(_ ratingKey: String, id: UUID = UUID()) -> UUID {
        retrying[ratingKey] = id
        presenting.insert(ratingKey)
        handoff.insert(ratingKey)
        return id
    }

    public mutating func removeRetrying(_ ratingKey: String) {
        retrying.removeValue(forKey: ratingKey)
    }

    public mutating func clearHandoff(_ ratingKey: String) {
        presenting.remove(ratingKey)
        handoff.remove(ratingKey)
    }

    public mutating func markReplacementSeeded(_ ratingKey: String) {
        retrying.removeValue(forKey: ratingKey)
        clearHandoff(ratingKey)
    }

    public mutating func removeAll(_ ratingKey: String) {
        retrying.removeValue(forKey: ratingKey)
        clearHandoff(ratingKey)
    }
}

// MARK: - DownloadStaticRetryTargetPolicy

public enum DownloadStaticRetryIntent: Equatable, Sendable {
    case original
    case existingVersion
    /// A persisted exact Part id no longer exists in refreshed server metadata. Never fall back to
    /// the old array index: it may now address the raw source or a different rendered version.
    case unavailable
}

public struct DownloadStaticRetryTarget: Equatable, Sendable {
    public var intent: DownloadStaticRetryIntent
    public var mediaIndex: Int
    public var partIndex: Int

    public init(intent: DownloadStaticRetryIntent, mediaIndex: Int, partIndex: Int) {
        self.intent = intent
        self.mediaIndex = mediaIndex
        self.partIndex = partIndex
    }
}

/// Pure source-selection policy for retrying static byte-range rows after metadata refresh.
///
/// Static retries must find the same source part when the persisted `sourcePartID` is present;
/// otherwise they fall back to the original call-site indices while preserving whether the row is a
/// true original or a server-prepared/existing version. The app layer maps the returned intent to
/// its local `DownloadChoice` enum.
public enum DownloadStaticRetryTargetPolicy {
    public static func target(metadata: OfflineMetadata?,
                              item: MediaItem,
                              fallbackMediaIndex: Int,
                              fallbackPartIndex: Int) -> DownloadStaticRetryTarget {
        if let partID = metadata?.sourcePartID {
            for (mediaIndex, media) in (item.media ?? []).enumerated() {
                if let partIndex = media.part.firstIndex(where: { $0.id == partID }) {
                    let isPrimaryOriginal = mediaIndex == 0 && metadata?.isServerPreparedVersion != true
                    return DownloadStaticRetryTarget(intent: isPrimaryOriginal ? .original : .existingVersion,
                                                     mediaIndex: mediaIndex,
                                                     partIndex: partIndex)
                }
            }
            return DownloadStaticRetryTarget(intent: .unavailable,
                                             mediaIndex: fallbackMediaIndex,
                                             partIndex: fallbackPartIndex)
        }
        let isPrepared = metadata?.isServerPreparedVersion == true || (metadata?.mediaIndex ?? 0) > 0
        return DownloadStaticRetryTarget(intent: isPrepared ? .existingVersion : .original,
                                         mediaIndex: fallbackMediaIndex,
                                         partIndex: fallbackPartIndex)
    }
}

// MARK: - DownloadResumeRetrySchedulePolicy

/// Pure launch/auth-edge retry schedule for download resume scanners.
///
/// Backend authentication can arrive after URLSession reattachment on cold launch. The app layer
/// still owns `Task.sleep` and idempotent scanner calls; this policy pins the retry cadence and the
/// queue-paused routing choice so it can be tested outside `DownloadManager`.
public enum DownloadResumeRetrySchedulePolicy {
    public enum ServerPrepAction: Equatable, Sendable {
        case resumePendingServerPrep
        case resumePendingEmbyConvertOnly
    }

    /// Plex inactive-lane hydration can lag selected-backend restore; keep scanning for about two
    /// minutes without stacking duplicate tasks.
    public static let retryDelaysSeconds: [Double] = [1.0, 5.0, 15.0, 30.0, 60.0]

    public static func serverPrepAction(isQueuePaused: Bool) -> ServerPrepAction {
        isQueuePaused ? .resumePendingEmbyConvertOnly : .resumePendingServerPrep
    }
}
