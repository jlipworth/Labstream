import Foundation
import Observation
import PMSKit

#if DEBUG || PERFORMANCE_AUDIT
enum SessionRestorePerformanceOutcome: Equatable {
    case usable
    case credentialRetainedButUnavailable
    case unavailable

    static func resolve(reportedRestored: Bool, hasUsableSession: Bool) -> Self {
        if hasUsableSession { return .usable }
        return reportedRestored ? .credentialRetainedButUnavailable : .unavailable
    }

    var result: String {
        switch self {
        case .usable: "success"
        case .credentialRetainedButUnavailable: "partial"
        case .unavailable: "failure"
        }
    }

    var restoredField: Int { self == .usable ? 1 : 0 }
}
#endif

/// Drives the Plex PIN-OAuth login flow and persists the result.
///
/// Flow:
///   1. `createPin()` — POST /pins, returns the 4-char code + the auth URL to open.
///   2. The UI opens `authAppURL` (Safari / web auth) so the user signs in.
///   3. `pollForToken()` — GET /pins/<id> every second until `authToken` arrives.
///   4. On token: persist to Keychain, set `AppModel.token`, run discovery, pick
///      the best connection, and set `AppModel.selectedServer` / `serverBaseURL`.
///
/// A 401 anywhere in the app should call `signOut()` to clear state and return
/// to login.
@MainActor
@Observable
final class AuthManager {
    enum State: Equatable {
        case idle
        case awaitingAuthorization(code: String, url: URL)
        case awaitingJellyfinQuickConnect(code: String)
        case awaitingEmbyConnectPin(code: String)
        case awaitingEmbyServerSelection(servers: [EmbyConnectServerChoice])
        case authenticated
        case failed(String)
    }

    /// One linked server shown to the user when an Emby Connect account has more than one.
    /// Carries only display data + an opaque selection id (the stable `SystemId` when Emby
    /// supplies one). The Connect token and per-server access key stay private inside
    /// `EmbyConnectAuthFlow` and are never surfaced or logged.
    struct EmbyConnectServerChoice: Equatable, Identifiable, Sendable {
        let id: String
        let name: String
        let addressLabel: String
    }

    private(set) var state: State = .idle
    /// Why the saved Jellyfin or Emby session could not be restored, until the next attempt. The sign-in
    /// screen can open after that happened.
    private(set) var restoreFailure: String?
    /// Typed result of the most recent selected-session restore (#259); `nil` until the first
    /// restore completes. Explicit sign-out resets it to `.missingCredential`.
    private(set) var sessionRestoreOutcome: SessionRestoreOutcome?

    private let appModel: AppModel
    private let keychain: KeychainStore
    private let authDataLoader: (URLRequest) async throws -> (Data, URLResponse)
    private let plexSessionDiscoverer: ((String) async throws -> PlexSessionDiscovery)?
    private let plexConnectionResolver: (([PlexConnection], String) async -> (url: URL, isLocal: Bool)?)?
    private let plexIdentityLoader: @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private let plexProfileLoader: ((String) async -> PlexAccountProfile?)?
    private let authNow: () -> ContinuousClock.Instant
    private let authSleep: (Duration) async throws -> Void
    private let embyConnectFlow: EmbyConnectAuthFlow

    /// App-lifetime collaborators that must stop credential-bearing work before this manager
    /// clears the active backend's runtime session. The callback carries only the backend kind;
    /// it must never receive credentials. `AppRuntime` wires the download manager here.
    @ObservationIgnored var onBackendWillSignOut: ((MediaBackendKind) -> Void)?

    /// Poll cadence and ceiling for the PIN flow.
    private let pollInterval: Duration = .seconds(1)
    private let pollTimeout: Duration = .seconds(300)
    /// Jellyfin's SDK guidance recommends refreshing Quick Connect state about
    /// every 5 seconds while the user authorizes the displayed code.
    private let jellyfinQuickConnectPollInterval: Duration = .seconds(5)
    private let jellyfinQuickConnectPollTimeout: Duration = .seconds(300)
    /// Emby Connect PIN poll cadence and ceiling (matches Emby's own TV clients: ~5s).
    private let embyConnectPollInterval: Duration = .seconds(5)
    private let embyConnectPollTimeout: Duration = .seconds(300)
    /// PINs being polled for the current login attempt (#16): the non-strong
    /// "link" PIN (its 4-char code is shown for plex.tv/link) and the strong
    /// PIN (its long code backs the on-device web-auth URL). Whichever the
    /// user completes authorizes first; both clear when the attempt ends.
    private var authorizationPolling = AuthorizationPollingCoordinator()
    private var authAttemptAuthority = AuthAttemptAuthority()
    private var plexSessionGeneration = UUID()
    private var downloadHydrationTasks: [MediaBackendKind: DownloadAuthHydrationWork] = [:]
    /// Decides when the selected Plex server's addresses are tested again (#687).
    @ObservationIgnored private var addressChecks: ServerAddressCheckCoordinator?
    @ObservationIgnored private var networkWatcher: NetworkPathWatcher?
    private let addressGate: ServerAddressGate
    /// Asks an address for its server's public details, without a sign-in.
    private let serverInfoLoader: ServerAddressGate.Load

    init(appModel: AppModel,
         keychain: KeychainStore = KeychainStore(),
         authDataLoader: ((URLRequest) async throws -> (Data, URLResponse))? = nil,
         plexSessionDiscoverer: ((String) async throws -> PlexSessionDiscovery)? = nil,
         plexConnectionResolver: (([PlexConnection], String) async -> (url: URL, isLocal: Bool)?)? = nil,
         plexIdentityLoader: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = {
             try await AuthSharedTransport.probeSession.data(for: $0)
         },
         plexProfileLoader: ((String) async -> PlexAccountProfile?)? = nil,
         addressGate: ServerAddressGate = .shared,
         serverInfoLoader: ServerAddressGate.Load? = nil,
         authNow: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
         authSleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.appModel = appModel
        self.keychain = keychain
        let resolvedAuthDataLoader = authDataLoader ?? { request in
            // Signing in can be about to replace the server the gate knows, so only restoring and
            // signing out ask it.
            try await AuthSharedTransport.mediaBrowserAuthSession.data(for: request,
                                                                       delegate: ServerRedirectPolicy.shared)
        }
        self.authDataLoader = resolvedAuthDataLoader
        self.plexSessionDiscoverer = plexSessionDiscoverer
        self.plexConnectionResolver = plexConnectionResolver
        self.plexIdentityLoader = plexIdentityLoader
        self.plexProfileLoader = plexProfileLoader
        self.addressGate = addressGate
        if let serverInfoLoader {
            self.serverInfoLoader = serverInfoLoader
        } else if authDataLoader == nil {
            self.serverInfoLoader = {
                try await AuthSharedTransport.mediaBrowserAuthSession.data(for: $0, delegate: PublicRedirectPolicy.shared)
            }
        } else {
            // A test that supplies its own answers must not reach the network.
            self.serverInfoLoader = { _ in throw URLError(.notConnectedToInternet) }
        }
        self.authNow = authNow
        self.authSleep = authSleep
        self.embyConnectFlow = EmbyConnectAuthFlow(appModel: appModel,
                                                   keychain: keychain,
                                                   dataLoader: resolvedAuthDataLoader)
        addressChecks = ServerAddressCheckCoordinator(now: authNow, sleep: authSleep) { [weak self] in
            await self?.recheckPlexServerAddress() ?? .noSession
        }
        appModel.onPlexConnectionFailed = { [weak self] in
            self?.addressChecks?.connectionFailed()
            await self?.addressChecks?.waitForCheck()
        }
    }
}

// MARK: - Plex address changes

extension AuthManager {
    /// Test the Plex server's addresses again whenever the device's network changes.
    func watchNetwork() {
        // Downloads can continue before a session is restored, so the saved servers are known at once.
        for backend in [MediaBackendKind.jellyfin, .emby] {
            guard let saved = readMediaBrowserSessionSnapshot(for: backend) else { continue }
            addressGate.addServer(saved.serverID, backend: backend, addresses: [saved.server])
        }
        addressGate.activate()
        networkWatcher = NetworkPathWatcher(
            onChange: { [weak self] in self?.networkChanged($0) },
            onReturn: { [addressGate] in addressGate.networkMayHaveChanged() })
    }

    func networkChanged(_ snapshot: NetworkPathSnapshot) {
        addressGate.networkMayHaveChanged()
        addressChecks?.networkChanged(snapshot)
    }

    /// Test the selected server's known addresses and move to another only if the current one fails or
    /// a better one answers. The account, server and tokens never change here, and the current address
    /// stays when nothing answers.
    private func recheckPlexServerAddress() async -> ServerAddressCheckCoordinator.Outcome {
        // Restoring or signing in picks an address itself.
        guard authAttemptAuthority.isIdle else { return .retryLater }
        guard let accountToken = appModel.token,
              let session = appModel.backendSession(for: .plex),
              let server = appModel.selectedServer else { return .noSession }
        let generation = plexSessionGeneration
        let order = ResourceDiscovery.recheckOrder(server.connections,
                                                   current: session.baseURL,
                                                   currentIsLocal: appModel.selectedServerConnectionIsLocal)
        let found = await resolvePlexConnection(order,
                                                expectedMachineIdentifier: server.clientIdentifier,
                                                inUse: session.baseURL)
        // A sign-out, server change, rediscovery or newer check during the test wins over it.
        guard isCurrentPlexSession(token: accountToken, generation: generation),
              appModel.backendSession(for: .plex) == session else { return .retryLater }
        let outcome: ServerAddressCheckCoordinator.Outcome
        if let found, found.url != session.baseURL {
            appModel.movePlexServerAddress(to: found.url, isLocal: found.isLocal)
            outcome = .moved
        } else {
            outcome = found == nil ? .unreachable : .kept
        }
        recordAuthDiagnostic("auth.plex.address_check", fields: [
            "outcome": .label("\(outcome)"),
            "address_count": .int(order.count),
            "is_local": .bool(appModel.selectedServerConnectionIsLocal),
        ])
        return outcome
    }
}

extension AuthManager {
    /// Complete saved authenticated profiles, used by Settings/menu presentation. Reading this
    /// never hydrates a session or changes the selected backend.
    var savedAuthenticatedBackends: [MediaBackendKind] {
        keychain.mediaBackendCredentialSnapshot.savedAuthenticatedBackends
    }

    @discardableResult
    func selectBackend(_ backend: MediaBackendKind) -> Bool {
        cancelPendingLogin()
        guard keychain.saveSelectedBackend(backend) else {
            state = .failed("Couldn’t securely save the selected backend.")
            return false
        }
        appModel.activeBackend = backend
        state = .idle
        // The Spotlight domain is shared across backends and system-entry routing only
        // resolves against the ACTIVE backend, so entries indexed under the previous
        // backend would surface as dead taps. Drop them; the new backend re-indexes as
        // the user browses.
        SpotlightIndexer.deleteAll()
        return true
    }

    func switchBackend(_ backend: MediaBackendKind) async {
        let resolution = MediaBackendSwitch.resolve(active: appModel.activeBackend,
                                                    target: backend,
                                                    credentials: keychain.mediaBackendCredentialSnapshot)
        guard resolution != .alreadyActive else { return }

        cancelPendingLogin()
        guard keychain.saveSelectedBackend(backend) else {
            state = .failed("Couldn’t securely save the selected backend.")
            return
        }
        appModel.activeBackend = backend
        // Same stale-entry sweep as `selectBackend` — routing rejects the old backend's
        // Spotlight results the moment the active backend changes.
        SpotlightIndexer.deleteAll()

        // The guard above already returned for `.alreadyActive`, so only the two
        // session-transition cases reach here at runtime. The `.alreadyActive` arm
        // is retained solely to keep this switch exhaustive.
        switch resolution {
        case .alreadyActive:
            break
        case .restoreSavedSession:
            appModel.isSwitchingBackend = true
            defer { appModel.isSwitchingBackend = false }
            _ = await restoreSession()
        case .requireLogin:
            clearRuntimeState(for: backend)
            // The newly selected backend has no saved credential; a prior transient outcome
            // must not keep the Offline launch surface admitted for it.
            sessionRestoreOutcome = .missingCredential
            appModel.isSwitchingBackend = false
            state = .idle
        }
    }

    /// Restore the selected session at launch/switch time. This user-facing restore always
    /// finishes before any download-owned inactive lane can be admitted.
    @discardableResult
    func restoreSession() async -> Bool {
        cancelPendingLogin()
        let attemptID = beginAuthAttempt(.sessionRestore)
        defer { cleanupCancelledAuthAttempt(attemptID) }
        let selected = keychain.selectedBackend
        let restoreSpan = PerformanceInstrumentation.begin(.sessionRestore,
                                                            backend: selected.performanceLabel)
        appModel.activeBackend = selected

        let helperOutcome: SessionRestoreOutcome?
        switch selected {
        case .plex:
            helperOutcome = await restorePlexSession(updateState: true, attemptID: attemptID)
        case .jellyfin, .emby:
            helperOutcome = await restoreMediaBrowserSession(backend: selected,
                                                             validateReachability: true,
                                                             updateState: true,
                                                             attemptID: attemptID)
        }

        guard isCurrentAuthAttempt(attemptID), let helperOutcome else {
            restoreSpan.end(result: Task.isCancelled ? "cancelled" : "superseded",
                            fields: ["restored": 0])
            return false
        }
        finishAuthAttempt(attemptID)
        let hasUsableSession = appModel.backendSession(for: selected) != nil
        let selectedRestored = helperOutcome.retainsSavedCredential
        sessionRestoreOutcome = helperOutcome.reconciled(hasUsableSession: hasUsableSession)
        #if DEBUG || PERFORMANCE_AUDIT
        let performanceOutcome = SessionRestorePerformanceOutcome.resolve(
            reportedRestored: selectedRestored,
            hasUsableSession: hasUsableSession
        )
        restoreSpan.end(result: performanceOutcome.result,
                        fields: ["restored": performanceOutcome.restoredField])
        #endif
        // Boolean contract for existing callers: the selected session is live or its saved
        // credential was preserved for retry.
        return selectedRestored
    }

    /// Background/system entry points may need to restore before a scene connects, but must not
    /// steal the unified auth authority from a login code the user is actively completing.
    /// Returning `nil` means admission was declined and leaves that attempt untouched; the caller
    /// can keep waiting for it. A non-nil value is the admitted restore's ordinary success result.
    @discardableResult
    func restoreSessionIfNoAuthorizationInProgress() async -> Bool? {
        guard authAttemptAuthority.isIdle else { return nil }
        return await restoreSession()
    }

    /// Demand-driven inactive session hydration for download orchestration. It never changes
    /// the selected backend or UI state, and it refuses to steal authority from an interactive
    /// login/restore. The caller should retry after the current authorization finishes.
    @discardableResult
    func hydrateSavedSessionForDownloads(backend: MediaBackendKind) async -> Bool {
        #if os(tvOS)
        return false
        #else
        if let existing = downloadHydrationTasks[backend] {
            return await existing.task.value
        }
        let selected = keychain.selectedBackend
        guard AuthBackendHydrationPolicy.shouldHydrateInactiveBackend(
            backend, selected: selected, downloadsAvailable: true
        ) else {
            return appModel.backendSession(for: backend) != nil
        }
        guard authAttemptAuthority.isIdle else { return false }
        if appModel.backendSession(for: backend) != nil { return true }

        let workID = UUID()
        let task = Task { [weak self] in
            guard let self else { return false }
            return await self.performDownloadSessionHydration(backend: backend)
        }
        downloadHydrationTasks[backend] = DownloadAuthHydrationWork(id: workID, task: task)
        let result = await task.value
        if downloadHydrationTasks[backend]?.id == workID {
            downloadHydrationTasks[backend] = nil
        }
        return result
        #endif
    }

    #if !os(tvOS)
    private func performDownloadSessionHydration(backend: MediaBackendKind) async -> Bool {
        // Recheck after the coalescing task obtains the main actor: an interactive operation
        // may have started between admission and execution.
        guard authAttemptAuthority.isIdle else { return false }
        if appModel.backendSession(for: backend) != nil { return true }
        let attemptID = beginAuthAttempt(.downloadSessionHydration(backend))
        defer { cleanupCancelledAuthAttempt(attemptID) }
        let outcome: SessionRestoreOutcome?
        switch backend {
        case .plex:
            outcome = await restorePlexSession(updateState: false, attemptID: attemptID)
        case .jellyfin, .emby:
            outcome = await restoreMediaBrowserSession(backend: backend,
                                                       validateReachability: false,
                                                       updateState: false,
                                                       attemptID: attemptID)
        }
        guard isCurrentAuthAttempt(attemptID) else { return false }
        finishAuthAttempt(attemptID)
        return outcome?.retainsSavedCredential == true && appModel.backendSession(for: backend) != nil
    }
    #endif

    /// Returns `nil` when the attempt was superseded or cancelled; the caller discards it.
    private func restorePlexSession(updateState: Bool = true,
                                    attemptID: AuthAttemptID) async -> SessionRestoreOutcome? {
        func restoreFields() -> [String: DiagnosticFieldValue] {
            ["update_state": .bool(updateState)]
        }
        guard let saved = keychain.token else {
            // A background URLSession task can outlive the process that performed sign-out.
            // Keychain is the durable authority at restore time: no saved token means any
            // surviving Plex task must be parked before it can keep streaming a retired request.
            onBackendWillSignOut?(.plex)
            recordAuthDiagnostic("auth.plex.restore.missing_token", fields: restoreFields())
            return .missingCredential
        }
        // A saved account token is a valid authenticated milestone even before a PMS connection
        // is resolved. Publish it before suspension so discovery failure reaches the signed-in
        // Retry UI instead of presenting a fresh-login screen.
        appModel.token = saved
        clearResolvedPlexServerState()
        recordAuthDiagnostic("auth.plex.restore.start", fields: restoreFields())
        do {
            let discovery = try await loadPlexSessionDiscovery(token: saved, attemptID: attemptID)
            guard isCurrentAuthAttempt(attemptID) else { return nil }
            // The account token is already durable. A transient inability to update the preferred
            // server must not invalidate an otherwise healthy restored session.
            if !keychain.saveSelectedPlexServerID(discovery.selectedServer.clientIdentifier) {
                recordAuthDiagnostic("auth.plex.restore.preferred_server_write_failed",
                                     fields: restoreFields())
            }
            applyPlexSession(discovery, token: saved)
            if updateState { state = .authenticated }
            schedulePlexProfileRefreshIfNeeded(discovery)
            recordAuthDiagnostic("auth.plex.restore.success", fields: restoreFields())
            return .restored
        } catch {
            guard isCurrentAuthAttempt(attemptID) else { return nil }
            let outcome = Self.plexRestoreFailureOutcome(for: error)
            guard outcome == .invalidCredential else {
                if AppDiagnostics.isEnabled {
                    var fields = restoreFields()
                    fields.merge(authErrorFields(error)) { _, new in new }
                    recordAuthDiagnostic("auth.plex.restore.discovery_failed", fields: fields)
                }
                if updateState { state = .failed("Signed in, but server discovery failed.") }
                return outcome
            }
            // Only wipe the Plex lane when it is the ACTIVE, user-facing backend. On the inactive
            // hydration path (a JF/Emby session warming Plex for cross-backend downloads), a transient
            // discovery 401 must NOT silently sign the user out of Plex — leave the saved token in
            // place and let the lane stay unhydrated until they switch back, where `updateState: true`
            // handles a genuine sign-out with the proper UI teardown. Either way the outcome is
            // `.invalidCredential`: a 401 never classifies as transient.
            recordAuthDiagnostic("auth.plex.restore.unauthorized", fields: restoreFields())
            guard updateState else { return outcome }
            SpotlightIndexer.deleteAll()
            appModel.isSwitchingBackend = false
            onBackendWillSignOut?(.plex)
            signOutPlex()
            state = .idle
            return outcome
        }
    }

    /// Classification of a Plex restore/discovery failure (#259), shared by the selected and
    /// inactive-hydration paths: 401 is a rejected credential; 403 is an unconfirmed credential;
    /// everything else (transport, discovery, 429, 5xx, decoding) is temporarily unavailable.
    static func plexRestoreFailureOutcome(for error: Error) -> SessionRestoreOutcome {
        switch error {
        case PlexError.unauthorized:
            return .invalidCredential
        case PlexError.http(let status):
            return .preservedFailure(httpStatus: status)
        default:
            return .preservedFailure(httpStatus: nil)
        }
    }

    /// Unified MediaBrowser (Jellyfin / Emby) session restore.
    ///
    /// Only a 401 proves the credential was revoked (wiping saved credentials). Both a 403 and
    /// a 2xx response reporting a different user id are ambiguous, so both Jellyfin and Emby
    /// preserve saved credentials and report `.unconfirmedCredential` while clearing runtime state.
    /// Returns `nil` when the attempt was superseded or cancelled.
    private func restoreMediaBrowserSession(backend: MediaBackendKind,
                                            validateReachability: Bool = true,
                                            updateState: Bool = true,
                                            attemptID: AuthAttemptID) async -> SessionRestoreOutcome? {
        let isEmby = backend == .emby
        let backendName = backend.displayName
        func restoreFields() -> [String: DiagnosticFieldValue] {
            [
                "validate_reachability": .bool(validateReachability),
                "update_state": .bool(updateState)
            ]
        }
        guard let snapshot = readMediaBrowserSessionSnapshot(for: backend) else {
            onBackendWillSignOut?(backend)
            if isEmby { recordAuthDiagnostic("auth.emby.restore.missing_snapshot", fields: restoreFields()) }
            return .missingCredential
        }
        guard validateReachability else {
            applyMediaBrowserSessionSnapshot(snapshot, for: backend)
            if isEmby { recordAuthDiagnostic("auth.emby.restore.snapshot_loaded", fields: restoreFields()) }
            return .restored
        }
        if isEmby { recordAuthDiagnostic("auth.emby.restore.start", fields: restoreFields()) }
        do {
            // Only the user's own server can say whether the saved sign-in is still valid.
            addressGate.addServer(snapshot.serverID, backend: backend, addresses: [snapshot.server])
            // A sleeping server can need longer than one question allows.
            if (try? await addressGate.check(snapshot.server)) == nil {
                async let newAddress: Void = checkForNewAddress(of: snapshot)
                let answersNow = (try? await addressGate.check(snapshot.server)) != nil
                if !answersNow {
                    try await newAddress
                    throw URLError(.cannotConnectToHost)
                }
            }
            do {
                try await validateMediaBrowserSession(backend: backend,
                                                      server: snapshot.server,
                                                      token: snapshot.token,
                                                      expectedUserID: snapshot.userID)
            } catch MediaBrowserAuthError.http(let status) where (300..<400).contains(status) {
                try await checkForNewAddress(of: snapshot)
                throw MediaBrowserAuthError.http(status)
            }
            guard isCurrentAuthAttempt(attemptID) else { return nil }
            applyMediaBrowserSessionSnapshot(snapshot, for: backend)
            if updateState { state = .authenticated }
            if isEmby { recordAuthDiagnostic("auth.emby.restore.success", fields: restoreFields()) }
            return .restored
        } catch MediaBrowserAuthError.unauthorized {
            guard isCurrentAuthAttempt(attemptID) else { return nil }
            if !isEmby {
                NSLog("[#93] restoreJellyfinSession wiping creds: probe returned unauthorized (updateState=%@)",
                      updateState ? "true" : "false")
            }
            onBackendWillSignOut?(backend)
            signOutMediaBrowser(backend)
            if updateState { state = .idle }
            if isEmby { recordAuthDiagnostic("auth.emby.restore.unauthorized", fields: restoreFields()) }
            return .invalidCredential
        } catch MediaBrowserAuthError.identityMismatch {
            guard isCurrentAuthAttempt(attemptID) else { return nil }
            // Ambiguous, not a proven-bad credential: the 2xx probe returned a different user id.
            // Preserve the keychain snapshot for retry (only a 401 wipes), but clear runtime state
            // so browse/download paths never act on an unconfirmed session.
            if !isEmby {
                NSLog("[#93] restoreJellyfinSession preserving creds: probe user id mismatch (updateState=%@)",
                      updateState ? "true" : "false")
            }
            clearRuntimeState(for: backend)
            if updateState { failRestore("Signed in, but the \(backendName) session could not be confirmed.") }
            if isEmby { recordAuthDiagnostic("auth.emby.restore.identity_mismatch", fields: restoreFields()) }
            return .unconfirmedCredential
        } catch {
            guard isCurrentAuthAttempt(attemptID) else { return nil }
            clearRuntimeState(for: backend)
            if updateState {
                if case MediaBrowserAuthError.addressChanged(let address) = error {
                    failRestore("Your \(backendName) server’s address now leads to \(address). "
                        + "Sign in again with that address.")
                } else {
                    failRestore("Signed in, but the \(backendName) server could not be reached.")
                }
            }
            var httpStatus: Int?
            if case MediaBrowserAuthError.http(let status) = error {
                httpStatus = status
                if isEmby, AppDiagnostics.isEnabled {
                    var fields = restoreFields()
                    fields["status"] = .int(status)
                    recordAuthDiagnostic("auth.emby.restore.http", fields: fields)
                }
            } else if isEmby, AppDiagnostics.isEnabled {
                var fields = restoreFields()
                fields.merge(authErrorFields(error)) { _, new in new }
                recordAuthDiagnostic("auth.emby.restore.transport", fields: fields)
            }
            return .preservedFailure(httpStatus: httpStatus)
        }
    }

    private func failRestore(_ message: String) {
        restoreFailure = message
        state = .failed(message)
    }

    /// Throws `.addressChanged` if the saved address now redirects to the same server on another host. The
    /// saved sign-in stays as it is, and the user decides whether to sign in there.
    private func checkForNewAddress(of saved: MediaBrowserSessionSnapshot) async throws {
        guard case .server(let address, let id) = await MediaBrowserServerAddress.find(at: saved.server,
                                                                                       load: serverInfoLoader),
              address.host?.lowercased() != saved.server.host?.lowercased(),
              MediaBrowserIdentityCheck.isSameServer(id, saved.serverID ?? "") else { return }
        throw MediaBrowserAuthError.addressChanged(MediaBrowserServerAddress.displayText(address))
    }

    /// Signing in met a redirect that the question before it had not resolved.
    private static func redirectMessage(_ status: Int) -> String? {
        guard (300..<400).contains(status) else { return nil }
        return "This address redirects, and the server behind it didn’t answer in time. "
            + "Try again, or enter the server’s own address."
    }

    /// The address to sign in at. If the entered one redirects to the server's own address, that one is
    /// used and saved. Returns `nil` when the attempt ended here.
    private func signInAddress(for entered: URL, backend: MediaBackendKind, attemptID: AuthAttemptID) async -> URL? {
        let answer = await MediaBrowserServerAddress.find(at: entered, load: serverInfoLoader)
        guard isCurrentAuthAttempt(attemptID) else { return nil }
        let message: String
        switch answer {
        case .server(let address, _): return address
        case .unknown: return entered
        case .otherSite(let host):
            message = "This address leads to \(host), which didn’t answer as a \(backend.displayName) server. "
                + "If your server is there, enter its full address."
        case .withoutHTTPS(let host):
            message = "This https address leads to \(host) without https. To use it, enter its http address."
        }
        finishAuthAttempt(attemptID)
        state = .failed(message)
        return nil
    }

    /// Validate a saved MediaBrowser session with a live current-user identity probe
    /// (`/Users/Me` on Jellyfin; `/Users/{id}` on Emby).
    private func validateMediaBrowserSession(backend: MediaBackendKind,
                                             server: URL,
                                             token: String,
                                             expectedUserID: String) async throws {
        let dialect: MediaBrowserLibraryQueryDialect = backend == .emby ? .emby : .jellyfin
        let request = try MediaBrowserAuth.currentUserRequest(
            dialect: dialect,
            server: server,
            token: token,
            identity: mediaBrowserIdentity(for: backend),
            userId: backend == .emby ? expectedUserID : nil
        )
        let (data, response) = try await authDataLoader(request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        switch CredentialValidationPolicy.decision(httpStatus: status) {
        case .valid:
            let user = try JSONDecoder().decode(MediaBrowserAuthenticatedUser.self, from: data)
            guard MediaBrowserUserIdentity.sameUser(user.id, expectedUserID) else {
                throw MediaBrowserAuthError.identityMismatch
            }
        case .invalidCredential:
            throw MediaBrowserAuthError.unauthorized
        case .preserveCredential, .refreshExpiredCredential:
            throw MediaBrowserAuthError.http(status)
        }
    }

    private func readMediaBrowserSessionSnapshot(for backend: MediaBackendKind) -> MediaBrowserSessionSnapshot? {
        guard let stored = keychain.readMediaBrowserSession(for: backend) else { return nil }
        return MediaBrowserSessionSnapshot(server: stored.server,
                                           token: stored.token,
                                           userID: stored.userID,
                                           serverID: stored.serverID)
    }

    private func applyMediaBrowserSessionSnapshot(_ snapshot: MediaBrowserSessionSnapshot,
                                                  for backend: MediaBackendKind) {
        appModel.applyMediaBrowserSession(backend: backend,
                                          server: snapshot.server,
                                          token: snapshot.token,
                                          userID: snapshot.userID,
                                          serverID: snapshot.serverID)
    }

    /// Start a fresh login. Creates TWO PINs (#16): a non-strong one whose
    /// 4-character code the UI displays for plex.tv/link, and a strong one whose
    /// long code backs the `app.plex.tv/auth` web URL (a strong code cannot be
    /// typed at plex.tv/link, and the auth web page needs the strong one).
    /// Both are polled; whichever the user completes wins.
    /// Returns the URL the UI should present for the on-device browser path.
    func createPin() async throws -> URL {
        guard selectBackend(.plex) else { throw AuthCoordinationError.secureStorageFailed }
        cancelPendingLogin()
        let attemptID = beginAuthAttempt(.plexPIN)
        defer { cleanupCancelledAuthAttempt(attemptID) }
        async let linkReq = appModel.client.send(
            PinAuth.createPinRequest(identity: appModel.identity, strong: false),
            as: PinResponse.self)
        async let strongReq = appModel.client.send(
            PinAuth.createPinRequest(identity: appModel.identity, strong: true),
            as: PinResponse.self)
        let (linkPin, strongPin): (PinResponse, PinResponse)
        do {
            (linkPin, strongPin) = try await (linkReq, strongReq)
        } catch {
            finishAuthAttempt(attemptID)
            throw error
        }
        guard isCurrentAuthAttempt(attemptID) else { throw CancellationError() }

        let authURL = PinAuth.authAppURL(code: strongPin.code, identity: appModel.identity)
        let pinIDs: Set<Int> = [linkPin.id, strongPin.id]
        state = .awaitingAuthorization(code: linkPin.code, url: authURL)

        // Kick off polling in the background; UI observes `state`.
        let task = Task { await pollForToken(pinIDs: pinIDs, attemptID: attemptID) }
        authorizationPolling.install(ownerID: attemptID, plexPINIDs: pinIDs, task: task)
        return authURL
    }

    /// Poll the attempt's PINs until one carries an `authToken` or we time out.
    private func pollForToken(pinIDs: Set<Int>, attemptID: AuthAttemptID) async {
        let deadline = authNow().advanced(by: pollTimeout)
        while authNow() < deadline {
            try? await authSleep(pollInterval)
            if Task.isCancelled { return }
            guard authorizationPolling.ownsPlexPINs(pinIDs, ownerID: attemptID),
                  isCurrentAuthAttempt(attemptID) else { return }

            for pinID in pinIDs {
                let pollReq = PinAuth.pollPinRequest(pinID: pinID, identity: appModel.identity)
                do {
                    let poll = try await appModel.client.send(pollReq, as: PinPollResponse.self)
                    guard isCurrentAuthAttempt(attemptID) else { return }
                    if let token = poll.authToken, !token.isEmpty {
                        await finishLogin(token: token, attemptID: attemptID)
                        return
                    }
                } catch {
                    guard isCurrentAuthAttempt(attemptID) else { return }
                    // Transient errors are expected while the user is still authorizing;
                    // keep polling until the deadline.
                    continue
                }
            }
        }
        guard authorizationPolling.ownsPlexPINs(pinIDs, ownerID: attemptID),
              isCurrentAuthAttempt(attemptID) else { return }
        authorizationPolling.finish(ownerID: attemptID)
        finishAuthAttempt(attemptID)
        state = .failed("Authorization timed out.")
    }

    /// Persist the token, update the model, and discover servers.
    private func finishLogin(token: String, attemptID: AuthAttemptID) async {
        guard isCurrentAuthAttempt(attemptID) else { return }
        // Authorization and server discovery are separate milestones. Preserve the account token
        // as soon as Plex authorizes the PIN so a transient discovery outage exposes Retry rather
        // than throwing away a sign-in the user just completed.
        guard keychain.saveToken(token) else {
            authorizationPolling.finish(ownerID: attemptID)
            finishAuthAttempt(attemptID)
            state = .failed("Couldn’t securely save the Plex session.")
            return
        }
        appModel.token = token
        do {
            let discovery = try await loadPlexSessionDiscovery(token: token, attemptID: attemptID)
            guard isCurrentAuthAttempt(attemptID) else { return }
            if !keychain.saveSelectedPlexServerID(discovery.selectedServer.clientIdentifier) {
                recordAuthDiagnostic("auth.plex.login.preferred_server_write_failed")
            }
            applyPlexSession(discovery, token: token)
            schedulePlexProfileRefreshIfNeeded(discovery)
            authorizationPolling.finish(ownerID: attemptID)
            finishAuthAttempt(attemptID)
            state = .authenticated
        } catch {
            guard isCurrentAuthAttempt(attemptID) else { return }
            authorizationPolling.finish(ownerID: attemptID)
            finishAuthAttempt(attemptID)
            state = .failed("Signed in, but server discovery failed.")
        }
    }

    /// Username/password sign-in answered HTTP 403: the server refused this account rather
    /// than the password (for example a disabled or locked-out user, or one not allowed remote
    /// access). A 401 keeps the "invalid username or password" message.
    static func forbiddenSignInMessage(backendName: String) -> String {
        "This \(backendName) account isn’t allowed to sign in. Ask the server owner to check that "
            + "it’s enabled and allows remote access."
    }

    func loginToJellyfin(server: URL, username: String, password: String) async {
        await loginToMediaBrowser(backend: .jellyfin, server: server, username: username, password: password)
    }

    func loginToEmby(server: URL, username: String, password: String) async {
        await loginToMediaBrowser(backend: .emby, server: server, username: username, password: password)
    }

    private func loginToMediaBrowser(backend: MediaBackendKind,
                                     server: URL,
                                     username: String,
                                     password: String) async {
        let isEmby = backend == .emby
        let backendName = backend.displayName
        cancelPendingLogin()
        guard keychain.saveSelectedBackend(backend) else {
            state = .failed("Couldn’t securely save the selected backend.")
            return
        }
        let attemptID = beginAuthAttempt(isEmby ? .embyCredentials : .jellyfinCredentials)
        defer { cleanupCancelledAuthAttempt(attemptID) }
        appModel.activeBackend = backend
        state = .idle
        if isEmby { recordAuthDiagnostic("auth.emby.login.start") }
        guard let server = await signInAddress(for: server, backend: backend, attemptID: attemptID) else { return }
        do {
            let dialect: MediaBrowserLibraryQueryDialect = isEmby ? .emby : .jellyfin
            let request = try MediaBrowserAuth.authenticateByNameRequest(
                dialect: dialect,
                server: server,
                username: username,
                password: password,
                identity: mediaBrowserIdentity(for: backend)
            )
            let (data, response) = try await authDataLoader(request)
            if let http = response as? HTTPURLResponse {
                switch http.statusCode {
                case 200..<300:
                    break
                case 401:
                    throw MediaBrowserAuthError.unauthorized
                case 403:
                    // The server refused this account (disabled or locked out, remote access not
                    // allowed, outside its access schedule) rather than the password.
                    throw MediaBrowserAuthError.forbidden
                default:
                    throw MediaBrowserAuthError.http(http.statusCode)
                }
            }
            let result = try JSONDecoder().decode(MediaBrowserAuthenticationResult.self, from: data)
            guard isCurrentAuthAttempt(attemptID) else { return }
            try persistMediaBrowserAuthentication(result, backend: backend, server: server)
            finishAuthAttempt(attemptID)
            state = .authenticated
            if isEmby { recordAuthDiagnostic("auth.emby.login.success") }
        } catch MediaBrowserAuthError.unauthorized {
            guard isCurrentAuthAttempt(attemptID) else { return }
            finishAuthAttempt(attemptID)
            if isEmby { recordAuthDiagnostic("auth.emby.login.unauthorized") }
            state = .failed("Invalid \(backendName) username or password.")
        } catch MediaBrowserAuthError.forbidden {
            guard isCurrentAuthAttempt(attemptID) else { return }
            finishAuthAttempt(attemptID)
            if isEmby { recordAuthDiagnostic("auth.emby.login.forbidden") }
            state = .failed(Self.forbiddenSignInMessage(backendName: backendName))
        } catch MediaBrowserAuthError.http(let status) {
            guard isCurrentAuthAttempt(attemptID) else { return }
            finishAuthAttempt(attemptID)
            if isEmby { recordAuthDiagnostic("auth.emby.login.http", fields: ["status": .int(status)]) }
            state = .failed(Self.redirectMessage(status)
                ?? "\(backendName) sign-in failed (HTTP \(status)).")
        } catch MediaBrowserAuthError.missingCredentials {
            guard isCurrentAuthAttempt(attemptID) else { return }
            finishAuthAttempt(attemptID)
            if isEmby { recordAuthDiagnostic("auth.emby.login.failed", fields: ["reason": .string("missing_credentials")]) }
            state = .failed("\(backendName) did not return a usable session.")
        } catch MediaBrowserAuthError.secureStorageFailed {
            guard isCurrentAuthAttempt(attemptID) else { return }
            finishAuthAttempt(attemptID)
            if isEmby { recordAuthDiagnostic("auth.emby.login.failed", fields: ["reason": .string("secure_storage")]) }
            state = .failed("Couldn’t securely save the \(backendName) session.")
        } catch {
            guard isCurrentAuthAttempt(attemptID) else { return }
            finishAuthAttempt(attemptID)
            if isEmby { recordAuthDiagnostic("auth.emby.login.transport", fields: authErrorFields(error)) }
            state = .failed("Couldn’t reach \(backendName) server.")
        }
    }

    private func persistMediaBrowserAuthentication(_ result: MediaBrowserAuthenticationResult,
                                                   backend: MediaBackendKind,
                                                   server: URL) throws {
        guard let token = result.accessToken, !token.isEmpty,
              let userID = result.user?.id, !userID.isEmpty else {
            throw MediaBrowserAuthError.missingCredentials
        }
        guard keychain.saveMediaBrowserSession(backend: backend,
                                               serverURLString: server.absoluteString,
                                               accessToken: token,
                                               userID: userID,
                                               serverID: result.serverId) else {
            throw MediaBrowserAuthError.secureStorageFailed
        }
        appModel.applyMediaBrowserSession(backend: backend,
                                          server: server,
                                          token: token,
                                          userID: userID,
                                          serverID: result.serverId)
    }

    func startJellyfinQuickConnect(server: URL) async {
        cancelPendingLogin()
        guard keychain.saveSelectedBackend(.jellyfin) else {
            state = .failed("Couldn’t securely save the selected backend.")
            return
        }
        let attemptID = beginAuthAttempt(.jellyfinQuickConnect)
        defer { cleanupCancelledAuthAttempt(attemptID) }
        appModel.activeBackend = .jellyfin
        state = .idle
        guard let server = await signInAddress(for: server, backend: .jellyfin, attemptID: attemptID) else { return }

        do {
            if let enabled = try await jellyfinQuickConnectEnabled(server: server), enabled == false {
                guard isCurrentAuthAttempt(attemptID) else { return }
                finishAuthAttempt(attemptID)
                state = .failed("Jellyfin Quick Connect is disabled on this server. Use username and password instead.")
                return
            }
            guard isCurrentAuthAttempt(attemptID) else { return }

            let request = JellyfinAuth.initiateQuickConnectRequest(server: server,
                                                                   identity: jellyfinIdentity)
            let data = try await jellyfinData(for: request, disabledMeansUnauthorized: true)
            guard isCurrentAuthAttempt(attemptID) else { return }
            let result = try JSONDecoder().decode(JellyfinQuickConnectResult.self, from: data)
            guard let code = result.code, !code.isEmpty,
                  let secret = result.secret, !secret.isEmpty else {
                throw MediaBrowserAuthError.missingCredentials
            }

            guard isCurrentAuthAttempt(attemptID) else { return }
            state = .awaitingJellyfinQuickConnect(code: code)
            let task = Task { await pollJellyfinQuickConnect(server: server,
                                                             secret: secret,
                                                             attemptID: attemptID) }
            authorizationPolling.install(ownerID: attemptID, task: task)
        } catch MediaBrowserAuthError.quickConnectDisabled {
            guard isCurrentAuthAttempt(attemptID) else { return }
            finishAuthAttempt(attemptID)
            state = .failed("Jellyfin Quick Connect is disabled on this server. Use username and password instead.")
        } catch MediaBrowserAuthError.unauthorized {
            guard isCurrentAuthAttempt(attemptID) else { return }
            finishAuthAttempt(attemptID)
            state = .failed("Jellyfin Quick Connect is disabled on this server. Use username and password instead.")
        } catch MediaBrowserAuthError.http(let status) {
            guard isCurrentAuthAttempt(attemptID) else { return }
            finishAuthAttempt(attemptID)
            state = .failed(Self.redirectMessage(status)
                ?? "Jellyfin Quick Connect failed (HTTP \(status)).")
        } catch MediaBrowserAuthError.missingCredentials {
            guard isCurrentAuthAttempt(attemptID) else { return }
            finishAuthAttempt(attemptID)
            state = .failed("Jellyfin did not return a Quick Connect code. Use username and password instead.")
        } catch {
            guard isCurrentAuthAttempt(attemptID) else { return }
            finishAuthAttempt(attemptID)
            state = .failed("Couldn’t reach Jellyfin server.")
        }
    }

    func cancelCurrentAuthorization() {
        cancelPendingLogin()
        state = .idle
    }

    private func jellyfinQuickConnectEnabled(server: URL) async throws -> Bool? {
        let request = JellyfinAuth.quickConnectEnabledRequest(server: server,
                                                              identity: jellyfinIdentity)
        let data = try await jellyfinData(for: request, disabledMeansUnauthorized: false)
        return try JSONDecoder().decode(Bool.self, from: data)
    }

    private func pollJellyfinQuickConnect(server: URL, secret: String, attemptID: UUID) async {
        let deadline = authNow().advanced(by: jellyfinQuickConnectPollTimeout)
        while authNow() < deadline {
            try? await authSleep(jellyfinQuickConnectPollInterval)
            if Task.isCancelled { return }
            guard isCurrentAuthAttempt(attemptID) else { return }

            do {
                let request = try JellyfinAuth.quickConnectStateRequest(server: server,
                                                                        secret: secret,
                                                                        identity: jellyfinIdentity)
                let data = try await jellyfinData(for: request, disabledMeansUnauthorized: false)
                guard isCurrentAuthAttempt(attemptID) else { return }
                let result = try JSONDecoder().decode(JellyfinQuickConnectResult.self, from: data)
                guard result.authenticated else { continue }
                do {
                    try await finishJellyfinQuickConnect(server: server, secret: secret, attemptID: attemptID)
                } catch MediaBrowserAuthError.http(let status) {
                    guard isCurrentAuthAttempt(attemptID) else { return }
                    finishAuthAttempt(attemptID)
                    authorizationPolling.finish(ownerID: attemptID)
                    state = .failed("Jellyfin Quick Connect sign-in failed (HTTP \(status)). Use username and password instead.")
                } catch MediaBrowserAuthError.missingCredentials {
                    guard isCurrentAuthAttempt(attemptID) else { return }
                    finishAuthAttempt(attemptID)
                    authorizationPolling.finish(ownerID: attemptID)
                    state = .failed("Jellyfin did not return a usable session. Use username and password instead.")
                } catch MediaBrowserAuthError.secureStorageFailed {
                    guard isCurrentAuthAttempt(attemptID) else { return }
                    finishAuthAttempt(attemptID)
                    authorizationPolling.finish(ownerID: attemptID)
                    state = .failed("Couldn’t securely save the Jellyfin session.")
                } catch {
                    guard isCurrentAuthAttempt(attemptID) else { return }
                    finishAuthAttempt(attemptID)
                    authorizationPolling.finish(ownerID: attemptID)
                    state = .failed("Jellyfin Quick Connect sign-in failed. Use username and password instead.")
                }
                return
            } catch MediaBrowserAuthError.http(404) {
                guard isCurrentAuthAttempt(attemptID) else { return }
                finishAuthAttempt(attemptID)
                authorizationPolling.finish(ownerID: attemptID)
                state = .failed("Jellyfin Quick Connect code expired or was cancelled. Try again or use username and password.")
                return
            } catch {
                continue
            }
        }

        guard isCurrentAuthAttempt(attemptID) else { return }
        finishAuthAttempt(attemptID)
        authorizationPolling.finish(ownerID: attemptID)
        state = .failed("Jellyfin Quick Connect timed out. Try again or use username and password.")
    }

    private func finishJellyfinQuickConnect(server: URL, secret: String, attemptID: UUID) async throws {
        guard isCurrentAuthAttempt(attemptID) else { return }
        let request = try JellyfinAuth.authenticateWithQuickConnectRequest(server: server,
                                                                          secret: secret,
                                                                          identity: jellyfinIdentity)
        let data = try await jellyfinData(for: request, disabledMeansUnauthorized: false)
        let result = try JSONDecoder().decode(MediaBrowserAuthenticationResult.self, from: data)
        guard isCurrentAuthAttempt(attemptID) else { return }
        try persistMediaBrowserAuthentication(result, backend: .jellyfin, server: server)
        finishAuthAttempt(attemptID)
        authorizationPolling.finish(ownerID: attemptID)
        state = .authenticated
    }

    // MARK: - Emby Connect PIN sign-in (GH #72)

    /// Starts the backend-owned Connect flow while retaining global attempt and polling-task
    /// ownership in this manager.
    func startEmbyConnect() async {
        cancelPendingLogin()
        guard keychain.saveSelectedBackend(.emby) else {
            state = .failed("Couldn’t securely save the selected backend.")
            return
        }
        let attemptID = beginAuthAttempt(.embyConnect)
        defer { cleanupCancelledAuthAttempt(attemptID) }
        appModel.activeBackend = .emby
        state = .idle
        recordAuthDiagnostic("auth.emby_connect.start")

        do {
            let code = try await embyConnectFlow.createPIN()
            guard isCurrentAuthAttempt(attemptID) else { return }
            recordAuthDiagnostic("auth.emby_connect.pin_created")
            state = .awaitingEmbyConnectPin(code: code)
            let task = Task { await pollEmbyConnectPin(pin: code, attemptID: attemptID) }
            authorizationPolling.install(ownerID: attemptID, task: task)
        } catch EmbyAuthError.http(let status) {
            guard isCurrentAuthAttempt(attemptID) else { return }
            finishAuthAttempt(attemptID)
            recordAuthDiagnostic("auth.emby_connect.start_http", fields: ["status": .int(status)])
            state = .failed("Emby Connect sign-in failed (HTTP \(status)).")
        } catch EmbyAuthError.missingCredentials {
            guard isCurrentAuthAttempt(attemptID) else { return }
            finishAuthAttempt(attemptID)
            recordAuthDiagnostic("auth.emby_connect.start_failed", fields: ["reason": .string("missing_pin")])
            state = .failed("Emby Connect did not return a code. Use a server URL instead.")
        } catch {
            guard isCurrentAuthAttempt(attemptID) else { return }
            finishAuthAttempt(attemptID)
            recordAuthDiagnostic("auth.emby_connect.start_transport", fields: authErrorFields(error))
            state = .failed("Couldn’t reach Emby Connect.")
        }
    }

    /// Resumes the exact Connect attempt after a non-secret server choice. The flow keeps the
    /// corresponding access key and Connect identity private.
    func selectEmbyConnectServer(id: String) async {
        guard let attemptID = currentAuthAttemptID(for: .embyConnect) else {
            recordAuthDiagnostic("auth.emby_connect.server_selection_stale")
            if case .awaitingEmbyServerSelection = state { state = .idle }
            return
        }
        do {
            let result = try await embyConnectFlow.selectServer(
                id: id,
                attemptID: attemptID,
                isCurrent: { [weak self] in self?.isCurrentAuthAttempt(attemptID) == true }
            )
            switch result {
            case .stale:
                recordAuthDiagnostic("auth.emby_connect.server_selection_stale")
                if case .awaitingEmbyServerSelection = state { state = .idle }
            case .ignored:
                recordAuthDiagnostic("auth.emby_connect.server_selection_ignored",
                                     fields: ["reason": .string("selection_in_progress")])
            case .superseded:
                return
            case .authenticated:
                guard isCurrentAuthAttempt(attemptID) else { return }
                finishAuthAttempt(attemptID)
                authorizationPolling.finish(ownerID: attemptID)
                state = .authenticated
            }
        } catch {
            failEmbyConnect(attemptID, error: error, stage: .exchange)
        }
    }

    private func pollEmbyConnectPin(pin: String, attemptID: AuthAttemptID) async {
        let deadline = authNow().advanced(by: embyConnectPollTimeout)
        var recordedTransientPollFailure = false
        while authNow() < deadline {
            try? await authSleep(embyConnectPollInterval)
            if Task.isCancelled { return }
            guard isCurrentAuthAttempt(attemptID) else { return }

            do {
                let status = try await embyConnectFlow.pollPIN(pin)
                guard isCurrentAuthAttempt(attemptID) else { return }
                if status.isExpired {
                    failEmbyConnect(attemptID,
                                    message: "Emby Connect code expired. Try again.",
                                    reason: "poll_expired")
                    return
                }
                guard status.isConfirmed else { continue }
                recordAuthDiagnostic("auth.emby_connect.poll_confirmed")
                await completeEmbyConnectAfterConfirmation(pin: pin, attemptID: attemptID)
                return
            } catch EmbyAuthError.http(404) {
                failEmbyConnect(attemptID,
                                message: "Emby Connect code expired or was cancelled. Try again.",
                                reason: "poll_not_found",
                                fields: ["status": .int(404)])
                return
            } catch EmbyAuthError.http(let status) {
                if !recordedTransientPollFailure {
                    recordedTransientPollFailure = true
                    recordAuthDiagnostic("auth.emby_connect.poll_http", fields: ["status": .int(status)])
                }
                continue
            } catch EmbyAuthError.unauthorized {
                failEmbyConnect(attemptID,
                                message: "Emby Connect rejected this device. Try again or use a server URL.",
                                reason: "poll_unauthorized")
                return
            } catch {
                if !recordedTransientPollFailure {
                    recordedTransientPollFailure = true
                    recordAuthDiagnostic("auth.emby_connect.poll_transport", fields: authErrorFields(error))
                }
                continue
            }
        }
        failEmbyConnect(attemptID,
                        message: "Emby Connect timed out. Try again or use a server URL.",
                        reason: "poll_timeout")
    }

    private func completeEmbyConnectAfterConfirmation(pin: String,
                                                       attemptID: AuthAttemptID) async {
        guard isCurrentAuthAttempt(attemptID) else { return }
        do {
            let completion = try await embyConnectFlow.completeConfirmedPIN(
                pin,
                isCurrent: { [weak self] in self?.isCurrentAuthAttempt(attemptID) == true }
            )
            guard isCurrentAuthAttempt(attemptID) else { return }
            switch completion {
            case .superseded:
                return
            case .serverSelectionRequired(let choices):
                authorizationPolling.finish(ownerID: attemptID)
                state = .awaitingEmbyServerSelection(servers: choices)
            case .authenticated:
                finishAuthAttempt(attemptID)
                authorizationPolling.finish(ownerID: attemptID)
                state = .authenticated
            }
        } catch {
            failEmbyConnect(attemptID, error: error, stage: .confirmation)
        }
    }

    private enum EmbyConnectFailureStage: Equatable {
        case confirmation
        case exchange
    }

    private func failEmbyConnect(_ attemptID: AuthAttemptID,
                                 error: Error,
                                 stage: EmbyConnectFailureStage) {
        if let failure = error as? EmbyConnectAuthFlow.Failure {
            failEmbyConnect(attemptID,
                            message: failure.message,
                            reason: failure.reason,
                            fields: failure.fields)
            return
        }
        switch error {
        case EmbyAuthError.http(let status):
            let message = stage == .confirmation
                ? "Emby Connect sign-in failed (HTTP \(status))."
                : "Emby server exchange failed (HTTP \(status))."
            failEmbyConnect(attemptID, message: message,
                            reason: stage == .confirmation ? "confirm_http" : "exchange_http",
                            fields: ["status": .int(status)])
        case EmbyAuthError.missingCredentials:
            let message = stage == .confirmation
                ? "Emby Connect did not return a usable session."
                : "The Emby server did not return a usable session."
            failEmbyConnect(attemptID, message: message,
                            reason: stage == .confirmation
                                ? "confirm_missing_credentials" : "exchange_missing_credentials")
        case EmbyAuthError.secureStorageFailed:
            failEmbyConnect(attemptID,
                            message: "Couldn’t securely save the Emby session.",
                            reason: "secure_storage")
        default:
            let message = stage == .confirmation
                ? "Couldn’t complete Emby Connect sign-in."
                : "Couldn’t complete Emby sign-in with the selected server."
            failEmbyConnect(attemptID, message: message,
                            reason: stage == .confirmation ? "confirm_failed" : "exchange_failed",
                            fields: authErrorFields(error))
        }
    }

    private func failEmbyConnect(_ attemptID: AuthAttemptID,
                                 message: String,
                                 reason: String,
                                 fields: @autoclosure () -> [String: DiagnosticFieldValue] = [:]) {
        guard isCurrentAuthAttempt(attemptID) else { return }
        if AppDiagnostics.isEnabled {
            var diagnosticFields = fields()
            diagnosticFields["reason"] = .string(reason)
            recordAuthDiagnostic("auth.emby_connect.failed", fields: diagnosticFields)
        }
        finishAuthAttempt(attemptID)
        embyConnectFlow.reset()
        authorizationPolling.finish(ownerID: attemptID)
        state = .failed(message)
    }

    private func recordAuthDiagnostic(_ name: String,
                                      fields: @autoclosure () -> [String: DiagnosticFieldValue] = [:]) {
        guard AppDiagnostics.isEnabled else { return }
        AuthSharedTransport.recordDiagnostic(name, fields: fields())
    }

    private func authErrorFields(_ error: Error) -> [String: DiagnosticFieldValue] {
        AuthSharedTransport.errorFields(error)
    }

    private func jellyfinData(for request: URLRequest, disabledMeansUnauthorized: Bool) async throws -> Data {
        let (data, response) = try await authDataLoader(request)
        if let http = response as? HTTPURLResponse {
            switch http.statusCode {
            case 200..<300:
                break
            case 401, 403:
                if disabledMeansUnauthorized {
                    throw MediaBrowserAuthError.quickConnectDisabled
                }
                throw MediaBrowserAuthError.unauthorized
            default:
                throw MediaBrowserAuthError.http(http.statusCode)
            }
        }
        return data
    }

    /// Run resource discovery and select the best server/connection.
    func refreshServers() async throws {
        guard let accountToken = appModel.token else { throw PlexError.unauthorized }
        let generation = plexSessionGeneration
        let discovery: PlexSessionDiscovery
        do {
            if let plexSessionDiscoverer {
                discovery = try await plexSessionDiscoverer(accountToken)
            } else {
                discovery = try await discoverPlexSession(token: accountToken,
                                                           sessionGeneration: generation)
            }
        } catch {
            guard isCurrentPlexSession(token: accountToken, generation: generation) else {
                throw CancellationError()
            }
            clearResolvedPlexServerState()
            throw error
        }
        guard isCurrentPlexSession(token: accountToken, generation: generation) else {
            throw CancellationError()
        }
        guard keychain.saveSelectedPlexServerID(discovery.selectedServer.clientIdentifier) else {
            throw AuthCoordinationError.secureStorageFailed
        }
        applyPlexSession(discovery, token: accountToken)
        schedulePlexProfileRefreshIfNeeded(discovery)
    }

    /// Clear only the server-scoped portion of Plex runtime state. The account token remains
    /// available for retry/sign-out UI, while `isBrowseReady` honestly reports that discovery
    /// did not produce a usable server.
    private func clearResolvedPlexServerState() {
        appModel.clearResolvedPlexBrowseSession()
    }

    /// Maximum candidate servers whose connections are probed at once during discovery.
    static let plexServerProbeWindow = 4

    /// How long better-ranked connections of one server may still answer after a direct
    /// connection has answered (see `firstReachable`).
    nonisolated static let plexConnectionProbeGrace: Duration = .milliseconds(500)

    /// Performs all suspension-prone Plex work without touching runtime or secure state.
    /// Callers can generation-check the result and then commit synchronously on MainActor.
    private func discoverPlexSession(token accountToken: String,
                                     attemptID: AuthAttemptID? = nil,
                                     sessionGeneration: UUID? = nil) async throws -> PlexSessionDiscovery {
        let req = ResourceDiscovery.resourcesRequest(token: accountToken, identity: appModel.identity)
        let resources = try await appModel.client.send(req, as: ResourcesResponse.self)
        guard isPlexAuthorityCurrent(attemptID: attemptID, token: accountToken,
                                     sessionGeneration: sessionGeneration) else { throw CancellationError() }

        // Only devices that act as a media server.
        let servers = resources.devices.filter {
            ($0.provides ?? "").contains("server")
                && $0.serverToken(accountToken: accountToken) != nil
        }
        let preferredID = keychain.selectedPlexServerID
            ?? appModel.selectedServer?.clientIdentifier

        let candidates: [PlexDevice]
        if let preferredID, let preferred = servers.first(where: { $0.clientIdentifier == preferredID }) {
            candidates = [preferred] + servers.filter { $0.clientIdentifier != preferredID }
        } else {
            candidates = servers
        }

        // Resolve candidate servers concurrently (a few at a time, in preference order, so a
        // large shared-server list does not open every server's connections at once) and
        // keep preference order: the preferred server still wins whenever it is reachable,
        // and an unreachable preferred server no longer costs a full probe timeout before the
        // next is tried. Servers past the window are never contacted once one is decided.
        let winner = await PreferredProbe.firstSuccess(count: candidates.count,
                                                       maxConcurrent: Self.plexServerProbeWindow) { [weak self] index in
            let server = candidates[index]
            let ranked = ResourceDiscovery.rankedConnections(server.connections)
            return await self?.resolvePlexConnection(ranked,
                                                     expectedMachineIdentifier: server.clientIdentifier)
        }
        guard isPlexAuthorityCurrent(attemptID: attemptID, token: accountToken,
                                     sessionGeneration: sessionGeneration) else { throw CancellationError() }
        guard let winner else { throw PlexError.serverUnreachable }
        let server = candidates[winner.index]
        guard let serverToken = server.serverToken(accountToken: accountToken) else { throw PlexError.serverUnreachable }
        return PlexSessionDiscovery(servers: servers,
                                    selectedServer: server,
                                    serverToken: serverToken,
                                    baseURL: winner.value.url,
                                    isLocal: winner.value.isLocal,
                                    accountProfile: nil)
    }

    private func loadPlexSessionDiscovery(token: String,
                                          attemptID: AuthAttemptID) async throws -> PlexSessionDiscovery {
        if let plexSessionDiscoverer {
            let result = try await plexSessionDiscoverer(token)
            guard isCurrentAuthAttempt(attemptID) else { throw CancellationError() }
            return result
        }
        return try await discoverPlexSession(token: token, attemptID: attemptID)
    }

    private func applyPlexSession(_ discovery: PlexSessionDiscovery, token: String) {
        appModel.applyPlexBrowseSession(accountToken: token,
                                        servers: discovery.servers,
                                        selectedServer: discovery.selectedServer,
                                        serverToken: discovery.serverToken,
                                        baseURL: discovery.baseURL,
                                        isLocal: discovery.isLocal,
                                        accountProfile: discovery.accountProfile)
        addressChecks?.resetBackoff()
        plexSessionGeneration = UUID()
    }

    /// Account display metadata is explicitly secondary to a usable PMS connection. A slow
    /// or unavailable plex.tv profile endpoint must never hold browse readiness behind it.
    private func schedulePlexProfileRefreshIfNeeded(_ discovery: PlexSessionDiscovery) {
        guard discovery.accountProfile == nil else { return }
        // A custom discovery seam owns its complete fixture unless it also supplies an
        // explicit profile seam; do not let focused tests accidentally reach plex.tv.
        guard plexSessionDiscoverer == nil || plexProfileLoader != nil else { return }
        Task { [weak self] in
            await self?.refreshPlexAccountProfile()
        }
    }

    /// Select a Plex server from Settings and persist that server identity for future launches.
    func selectPlexServer(id serverID: String) async throws {
        guard let server = appModel.plexServers.first(where: { $0.clientIdentifier == serverID }) else {
            throw PlexError.serverUnreachable
        }
        guard let accountToken = appModel.token else { throw PlexError.unauthorized }
        let generation = plexSessionGeneration
        guard let serverToken = server.serverToken(accountToken: accountToken) else {
            throw PlexError.serverUnreachable
        }
        let ranked = ResourceDiscovery.rankedConnections(server.connections)
        guard let connection = await resolvePlexConnection(ranked,
                                                           expectedMachineIdentifier: server.clientIdentifier) else {
            throw PlexError.serverUnreachable
        }
        guard isCurrentPlexSession(token: accountToken, generation: generation) else {
            throw CancellationError()
        }
        guard keychain.saveSelectedPlexServerID(server.clientIdentifier) else {
            throw AuthCoordinationError.secureStorageFailed
        }
        appModel.applySelectedPlexServer(server,
                                         serverToken: serverToken,
                                         baseURL: connection.url,
                                         isLocal: connection.isLocal)
        addressChecks?.resetBackoff()
        plexSessionGeneration = UUID()
    }

    /// Fetch non-secret Plex account display metadata for Settings. Failure is non-fatal:
    /// browsing and playback are server-token driven, and Settings can show "Unavailable".
    func refreshPlexAccountProfile() async {
        guard let token = appModel.token else {
            appModel.plexAccountProfile = nil
            return
        }
        let generation = plexSessionGeneration
        let profile = await fetchPlexAccountProfile(token: token)
        guard isCurrentPlexSession(token: token, generation: generation) else { return }
        appModel.plexAccountProfile = profile
    }

    private func fetchPlexAccountProfile(token: String) async -> PlexAccountProfile? {
        if let plexProfileLoader { return await plexProfileLoader(token) }
        do {
            let req = PlexAccount.profileRequest(token: token, identity: appModel.identity)
            return try await appModel.client.send(req, as: PlexAccountProfile.self)
        } catch {
            return nil
        }
    }

    /// Probe every candidate connection in parallel by hitting `<uri>/identity`
    /// and return the highest-priority one (lowest index in `ranked`) that
    /// responds with a 2xx within the timeout. The request carries no token, and the
    /// answer must identify the expected Plex server; this prevents selecting a
    /// stale/reverse-proxy URL that answers as some other server and then browsing the
    /// wrong libraries. Returns nil if no candidate matches. The answer is returned as
    /// soon as it is decided and the remaining probes are cancelled, so an unreachable
    /// lower-priority interface no longer holds a preferred success behind its probe timeout.
    private func firstReachable(_ ranked: [PlexConnection],
                                expectedMachineIdentifier: String,
                                inUse: URL? = nil) async -> (url: URL, isLocal: Bool)? {
        let candidates: [(base: URL, isLocal: Bool, relay: Bool)] = ranked.compactMap { conn in
            URL(string: conn.uri).map { ($0, conn.local, conn.relay) }
        }
        // Prefer local over remote, but do not let an advertised LAN address that is not
        // routable from this network hold every launch for the full probe timeout: once a
        // direct connection answers, better-ranked ones get a short grace to answer too.
        // A working LAN answers well inside it. Relays (bandwidth-limited) never win early.
        // While an address is in use, a worse one also waits until that one has failed.
        let mayWinEarly = inUse.map { inUse in
            ResourceDiscovery.recheckEarlyWinners(ranked.filter { URL(string: $0.uri) != nil }, current: inUse)
        } ?? candidates.map { !$0.relay }
        let earlyAcceptance = PreferredProbe.EarlyAcceptance(grace: Self.plexConnectionProbeGrace) { index in
            mayWinEarly[index]
        }
        let load = plexIdentityLoader
        let winner = await PreferredProbe.firstSuccess(count: candidates.count,
                                                       earlyAcceptance: earlyAcceptance) { index -> (URL, Bool)? in
            let (base, isLocal, _) = candidates[index]
            do {
                let (data, response) = try await load(PlexIdentityCheck.request(at: base))
                guard PlexIdentityCheck.confirms(serverID: expectedMachineIdentifier, at: base,
                                                 data: data, response: response) else { return nil }
                return (base, isLocal)
            } catch { /* unreachable / timed out / cancelled */ }
            return nil
        }
        guard let winner else { return nil }
        return (winner.value.0, winner.value.1)
    }

    private func resolvePlexConnection(_ ranked: [PlexConnection],
                                       expectedMachineIdentifier: String,
                                       inUse: URL? = nil) async -> (url: URL, isLocal: Bool)? {
        if let plexConnectionResolver {
            return await plexConnectionResolver(ranked, expectedMachineIdentifier)
        }
        return await firstReachable(ranked,
                                    expectedMachineIdentifier: expectedMachineIdentifier,
                                    inUse: inUse)
    }

    /// One-shot reachability check for a discovered Plex server. Used by the Settings picker
    /// to show healthy/unreachable state without exposing candidate connection URLs.
    func probePlexServer(id serverID: String) async -> Bool {
        guard let server = appModel.plexServers.first(where: { $0.clientIdentifier == serverID }),
              appModel.token != nil else {
            return false
        }
        return await firstReachable(ResourceDiscovery.rankedConnections(server.connections),
                                    expectedMachineIdentifier: server.clientIdentifier) != nil
    }

    /// Clear all auth state and return to login. Call on sign-out or any 401.
    func signOut() {
        cancelPendingLogin()
        // Library titles must not linger in system search after sign-out (#24).
        SpotlightIndexer.deleteAll()
        appModel.isSwitchingBackend = false
        let backend = appModel.activeBackend
        // A URLSession request retains its auth header after it has been created. Pause every
        // affected download synchronously while the backend session is still available so the
        // range task can produce resume data and its server-side encoder can be torn down. The
        // local credential clear immediately below then prevents a new authenticated request.
        onBackendWillSignOut?(backend)
        switch backend {
        case .plex:
            signOutPlex()
        case .jellyfin, .emby:
            revokeMediaBrowserSessionIfPossible(for: backend)
            signOutMediaBrowser(backend)
        }
        state = .idle
        sessionRestoreOutcome = .missingCredential
    }

    /// Coordinated local sign-out for every backend. Remote revocation remains best effort and
    /// cannot prevent credential deletion in another lane. Downloads are only paused; their
    /// records and files remain recoverable after the corresponding backend is authenticated.
    func signOutAll() {
        cancelPendingLogin()
        let affectedBackends = savedAuthenticatedBackends
        let jellyfinSnapshot = readMediaBrowserSessionSnapshot(for: .jellyfin)
        let embySnapshot = readMediaBrowserSessionSnapshot(for: .emby)

        appModel.isSwitchingBackend = false
        for backend in affectedBackends {
            // Preserve the single-backend lifecycle ordering: credential-bearing work stops
            // while that backend's runtime session is still available.
            onBackendWillSignOut?(backend)
            switch backend {
            case .plex:
                break
            case .jellyfin:
                revokeMediaBrowserSessionIfPossible(for: .jellyfin, snapshot: jellyfinSnapshot)
            case .emby:
                revokeMediaBrowserSessionIfPossible(for: .emby, snapshot: embySnapshot)
            }
        }

        // Clear every lane, not only the complete profiles listed in the dialog. This also
        // retires partial credential remnants and makes repeated invocation idempotent.
        signOutPlex()
        signOutMediaBrowser(.jellyfin)
        signOutMediaBrowser(.emby)
        if !keychain.resetSelectedBackend() {
            _ = keychain.saveSelectedBackend(.plex)
        }
        appModel.activeBackend = .plex
        state = .idle
        sessionRestoreOutcome = .missingCredential

        // Shared system integration is intentionally updated once after the coordinated clear.
        SpotlightIndexer.deleteAll()
    }

    /// Remote revocation is deliberately best effort. Capture the live values before local
    /// clearing, then always complete the local sign-out synchronously from the caller's view.
    private func revokeMediaBrowserSessionIfPossible(for backend: MediaBackendKind,
                                                     snapshot: MediaBrowserSessionSnapshot? = nil) {
        let isEmby = backend == .emby
        let server = snapshot?.server ?? (isEmby ? appModel.embyServerBaseURL : appModel.jellyfinServerBaseURL)
        let token = snapshot?.token ?? (isEmby ? appModel.embyAccessToken : appModel.jellyfinAccessToken)
        let userID = snapshot?.userID ?? (isEmby ? appModel.embyUserID : appModel.jellyfinUserID)
        guard let server, let token, (!isEmby || userID != nil) else { return }
        let dialect: MediaBrowserLibraryQueryDialect = isEmby ? .emby : .jellyfin
        guard let request = try? MediaBrowserAuth.logoutRequest(
            dialect: dialect,
            server: server,
            token: token,
            identity: mediaBrowserIdentity(for: backend),
            userId: isEmby ? userID : nil
        ) else { return }
        let serverID = snapshot?.serverID ?? (isEmby ? appModel.embyServerID : appModel.jellyfinServerID)
        Task { [addressGate, authDataLoader] in
            guard await addressGate.confirms(serverID: serverID, backend: backend, at: server) else { return }
            _ = try? await authDataLoader(request)
        }
    }

    private func signOutPlex() {
        addressChecks?.cancel()
        addressChecks?.resetBackoff()
        plexSessionGeneration = UUID()
        keychain.token = nil
        keychain.selectedPlexServerID = nil
        clearRuntimeState(for: .plex)
    }

    private func signOutMediaBrowser(_ backend: MediaBackendKind) {
        if backend == .jellyfin {
            // #93: log every Jellyfin credential wipe so a future live repro of the unexpected
            // sign-out shows which path fired (manual Settings sign-out vs restore probe).
            NSLog("[#93] signOutJellyfin: clearing saved Jellyfin session")
        }
        keychain.clearMediaBrowserSession(for: backend)
        clearRuntimeState(for: backend)
    }

    private func clearRuntimeState(for backend: MediaBackendKind) {
        appModel.clearBrowseSession(for: backend)
    }

    /// Starts the single authority generation shared by Plex, Jellyfin, Emby,
    /// selected-session restore, and download-demand hydration.
    /// Attempt identities are deliberately ephemeral and never enter Keychain state.
    private func beginAuthAttempt(_ operation: AuthOperation) -> AuthAttemptID {
        if case .downloadSessionHydration = operation {} else { restoreFailure = nil }
        return authAttemptAuthority.begin(operation)
    }

    private func isCurrentAuthAttempt(_ id: AuthAttemptID) -> Bool {
        authAttemptAuthority.isCurrent(id, taskIsCancelled: Task.isCancelled)
    }

    private func currentAuthAttemptID(for operation: AuthOperation) -> AuthAttemptID? {
        authAttemptAuthority.currentID(for: operation)
    }

    private func finishAuthAttempt(_ id: AuthAttemptID) {
        authAttemptAuthority.finish(id)
    }

    private func isCurrentPlexSession(token: String, generation: UUID) -> Bool {
        !Task.isCancelled && plexSessionGeneration == generation && appModel.token == token
    }

    private func isPlexAuthorityCurrent(attemptID: AuthAttemptID?,
                                        token: String,
                                        sessionGeneration: UUID?) -> Bool {
        if let attemptID { return isCurrentAuthAttempt(attemptID) }
        if let sessionGeneration {
            return isCurrentPlexSession(token: token, generation: sessionGeneration)
        }
        return true
    }

    private func cleanupCancelledAuthAttempt(_ id: AuthAttemptID) {
        guard Task.isCancelled, authAttemptAuthority.cancel(id) else { return }
        authorizationPolling.cancel(ownerID: id)
        embyConnectFlow.reset()
        state = .idle
    }

    func cancelPendingLogin() {
        authorizationPolling.cancelAll()
        downloadHydrationTasks.values.forEach { $0.task.cancel() }
        downloadHydrationTasks.removeAll()
        authAttemptAuthority.cancelAll()
        embyConnectFlow.reset()
    }

    private var jellyfinIdentity: JellyfinClientIdentity {
        appModel.identity.jellyfin
    }

    private func mediaBrowserIdentity(for backend: MediaBackendKind) -> MediaBrowserClientIdentity {
        backend == .emby ? appModel.identity.emby : appModel.identity.jellyfin
    }
}

/// Shared URLSessions and privacy-safe diagnostic helpers used by `AuthManager` and
/// `EmbyConnectAuthFlow`.
enum AuthSharedTransport {
    static let probeSession: URLSession = makeEphemeralSession(requestTimeout: 3, resourceTimeout: 3)
    static let mediaBrowserAuthSession: URLSession = makeEphemeralSession(requestTimeout: 15, resourceTimeout: 30)

    private static func makeEphemeralSession(requestTimeout: TimeInterval,
                                             resourceTimeout: TimeInterval) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = requestTimeout
        cfg.timeoutIntervalForResource = resourceTimeout
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }

    static func recordDiagnostic(_ name: String,
                                 fields: @autoclosure () -> [String: DiagnosticFieldValue] = [:]) {
        guard AppDiagnostics.isEnabled else { return }
        AppDiagnostics.record(.auth, name, fields: fields())
    }

    static func errorFields(_ error: Error) -> [String: DiagnosticFieldValue] {
        let nsError = error as NSError
        return [
            "error_class": .string(DiagnosticRedactor.errorClass(for: nsError)),
            "error_domain": .string(DiagnosticRedactor.errorDomainFamily(nsError.domain)),
            "error_code": .int(nsError.code)
        ]
    }
}

private struct DownloadAuthHydrationWork {
    let id: UUID
    let task: Task<Bool, Never>
}

private enum AuthCoordinationError: Error {
    case secureStorageFailed
}

private struct MediaBrowserSessionSnapshot {
    let server: URL
    let token: String
    let userID: String
    let serverID: String?
}

struct PlexSessionDiscovery {
    let servers: [PlexDevice]
    let selectedServer: PlexDevice
    let serverToken: String
    let baseURL: URL
    let isLocal: Bool
    let accountProfile: PlexAccountProfile?
}

enum MediaBrowserAuthError: Error {
    case unauthorized
    /// Username/password sign-in refused with HTTP 403 (account not allowed), not a bad password.
    case forbidden
    /// A 2xx identity probe returned a different (normalized) user id than the saved session.
    /// Ambiguous, not a revoked credential — restore preserves the keychain snapshot.
    case identityMismatch
    /// The saved address redirects to the same server on another host.
    case addressChanged(String)
    case quickConnectDisabled
    case http(Int)
    case missingCredentials
    case secureStorageFailed
}

typealias EmbyAuthError = MediaBrowserAuthError

private extension KeychainStore {
    var mediaBackendCredentialSnapshot: MediaBackendCredentialSnapshot {
        MediaBackendCredentialSnapshot(plexToken: token,
                                       jellyfinServerURLString: jellyfinServerURLString,
                                       jellyfinAccessToken: jellyfinAccessToken,
                                       jellyfinUserID: jellyfinUserID,
                                       embyServerURLString: embyServerURLString,
                                       embyAccessToken: embyAccessToken,
                                       embyUserID: embyUserID)
    }
}
