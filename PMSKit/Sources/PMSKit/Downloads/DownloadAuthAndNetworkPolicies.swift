import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - DownloadNetworkAccessPolicy

/// Network-cost policy for download data-plane requests (D5).
///
/// The Downloads "Use cellular data" setting governs every costly network class, not only
/// cellular radios: constrained networks (Low Data Mode) and expensive networks (for example a
/// personal hotspot) follow the same setting. The background session stays permissive and each
/// freshly created request carries the policy, so a settings change applies to new tasks without
/// recreating the session; resume-data tasks keep the policy archived with their original request.
public enum DownloadNetworkAccessPolicy {
    public static func applying(allowsCostlyNetworks: Bool, to request: URLRequest) -> URLRequest {
        var policyRequest = request
        policyRequest.allowsCellularAccess = allowsCostlyNetworks
        #if canImport(Darwin)
        // Network-class flags exist only on Apple platforms; the Linux CI build only type-checks.
        policyRequest.allowsConstrainedNetworkAccess = allowsCostlyNetworks
        policyRequest.allowsExpensiveNetworkAccess = allowsCostlyNetworks
        #endif
        return policyRequest
    }
}

// MARK: - DownloadTerminalAuthMessagePolicy

/// Maps the transfer engine's terminal "Server returned HTTP <code>." failure text to auth-dead
/// intent (audit lens 8, A-3) at the manager boundary, without touching the session file: a range
/// rehydration that exhausted on persistent 401/403 should surface a sign-in-again affordance,
/// not a generic HTTP failure the user cannot act on.
public enum DownloadTerminalAuthMessagePolicy {
    /// The exact terminal messages the background session emits for an auth-rejected transfer.
    /// Deliberately exact-match: broader parsing would risk remapping unrelated failure text.
    public static func isAuthDeadTransferMessage(_ message: String) -> Bool {
        message == "Server returned HTTP 401." || message == "Server returned HTTP 403."
    }
}

// MARK: - PostLogoutDownloadFailurePolicy

/// Pure decision for how an in-flight background download should land when its transfer fails with an
/// auth HTTP status.
///
/// Logout proactively pauses affected downloads before it clears the local session, but a
/// background remainder can still race that handoff and receive a 401/403 with the pre-revocation
/// token. That is not a real error the user must act on: the download should park in the existing
/// "waiting for a valid session" deferred/paused state and resume once the account is signed back in.
///
/// The distinction that matters: only an auth status WITH the backend session actually gone maps to a
/// deferral. A genuine 401/403 while still signed in is a real authorization error and must still
/// surface as `.failed`, so the gate is specifically HTTP 401/403 + missing live session rather than
/// a blanket remap of every error.
public enum PostLogoutDownloadFailurePolicy {
    public enum Disposition: Sendable, Equatable {
        /// Park the row in the deferred "waiting for a valid session" state (backend signed out).
        case deferAwaitingSession
        /// A real failure the user needs to see.
        case fail
    }

    /// Auth statuses an in-flight transfer can hit purely because the user signed out mid-download and
    /// the backend revoked the token. Only these are candidates for a graceful deferral. Shares the
    /// same 401/403 set the static-Range rehydration path already treats as auth rejections.
    public static func isDeferrableAuthStatus(_ statusCode: Int) -> Bool {
        BackgroundDownloadTransientRetryPolicy.rehydratableHTTPStatusCodes.contains(statusCode)
    }

    /// Defer only for an auth status when no live backend session remains; everything else fails.
    public static func disposition(httpStatus: Int, hasLiveSession: Bool) -> Disposition {
        if isDeferrableAuthStatus(httpStatus) && !hasLiveSession {
            return .deferAwaitingSession
        }
        return .fail
    }
}

// MARK: - DownloadKeepaliveTransferGate

/// B60 / IC-4: gate a Jellyfin or Emby download keepalive on the session actually tracking a
/// transfer for the row's exact attempt. Store status alone is not enough: a `.queued` row whose
/// `session.start` threw, or whose task was lost, kept POSTing keepalives every tick, holding a
/// dead encoder alive and defeating the server's idle kill.
///
/// One untracked tick is tolerated without sending anything, because the first tick can race
/// `session.start` and a stall restart briefly has no task. A second consecutive untracked tick
/// stops the loop; the ensure gate restarts it once a transfer is tracked again.
public struct DownloadKeepaliveTransferGate: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        /// Send this tick's keepalive requests.
        case send
        /// Send nothing this tick and check again on the next one.
        case skip
        /// End the keepalive loop.
        case stop
    }

    public static let untrackedTicksBeforeStop = 2

    public private(set) var consecutiveUntrackedTicks = 0

    public init() {}

    public mutating func evaluate(isTrackingTransfer: Bool) -> Action {
        guard !isTrackingTransfer else {
            consecutiveUntrackedTicks = 0
            return .send
        }
        consecutiveUntrackedTicks += 1
        return consecutiveUntrackedTicks >= Self.untrackedTicksBeforeStop ? .stop : .skip
    }

    /// The ensure (reconcile) gate: never start a keepalive for a row with no tracked transfer.
    public static func shouldStart(isTrackingTransfer: Bool) -> Bool {
        isTrackingTransfer
    }
}

// MARK: - EmbyDownloadKeepalivePolicy

public struct EmbyDownloadKeepaliveCandidate: Equatable, Sendable {
    public var ratingKey: String
    public var playSessionID: String

    public init(ratingKey: String, playSessionID: String) {
        self.ratingKey = ratingKey
        self.playSessionID = playSessionID
    }
}

/// Backend-agnostic lifecycle rules shared by the Jellyfin and Emby download keepalive loops:
/// generation-guarded self-removal (a returned task must leave the task map or `ensure*` sees a
/// live entry forever and never restarts it after recovery) and the auth-dead restart quarantine.
public enum DownloadKeepaliveLifecyclePolicy {
    /// A naturally exiting task may finish after a replacement was installed for the same row.
    /// Only the generation that still owns the dictionary slot may remove it.
    public static func shouldRemoveTask(completingGeneration: UUID,
                                        currentGeneration: UUID?) -> Bool {
        currentGeneration == completingGeneration
    }

    public enum AuthQuarantineAction: Equatable, Sendable {
        case none
        /// The same rejected credential/session generation must not be restarted on every refresh.
        case suppress
        /// Credentials, user, or server changed; discard the old sentinel and allow a new task.
        case clear
    }

    public static func authQuarantineAction(quarantinedGeneration: String?,
                                            currentGeneration: String) -> AuthQuarantineAction {
        guard let quarantinedGeneration else { return .none }
        return quarantinedGeneration == currentGeneration ? .suppress : .clear
    }
}

/// Pure eligibility gate for Emby's live compatible-remux keepalive.
///
/// Explicit bitrate presets use persistent Convert jobs and originals/existing versions are static,
/// so `.compatibleRemux` is the only Emby lane whose HTTP body is served by an idle-killable encoder.
public enum EmbyDownloadKeepalivePolicy {
    public static func candidate(for record: DownloadRecord,
                                 hasExistingTask: Bool) -> EmbyDownloadKeepaliveCandidate? {
        guard !hasExistingTask,
              record.status == .queued || record.status == .downloading,
              let metadata = record.metadata,
              metadata.resolvedBackendKind(ratingKey: record.ratingKey) == .emby,
              metadata.resolvedDownloadLane() == .compatibleRemux,
              let playSessionID = trimmedNonEmpty(metadata.playSessionID)
        else { return nil }

        return EmbyDownloadKeepaliveCandidate(ratingKey: record.ratingKey,
                                              playSessionID: playSessionID)
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
