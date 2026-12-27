import Foundation
import Observation
import PMSKit

/// App-domain compatibility name for PMSKit's canonical backend identifier.
typealias MediaBackendKind = MediaBackendID

/// Opaque, process-local authority for one authenticated browse lane.
///
/// Repository and in-flight work may compare this value, but must never derive cache identity
/// from a credential, request URL, server hostname, or user identifier. A new value is minted
/// whenever any input that can change authenticated browse results changes.
struct BrowseSessionAuthority: Hashable, Sendable {
    fileprivate let value = UUID()
}

/// Immutable credentials, request identity, and authority captured for one browse operation.
///
/// `session` deliberately remains private data-plane material: callers may execute requests with
/// it, while cache/provenance code keys only on `backend` plus the opaque `authority`.
struct AuthenticatedBrowseSessionContext: Equatable, Sendable {
    let backend: MediaBackendKind
    let session: BackendSession
    let clientIdentity: ClientIdentity
    let authority: BrowseSessionAuthority
}

/// SwiftUI task/publication identity for authenticated browse surfaces. The display/session key
/// preserves existing navigation behavior, while the opaque authority also restarts work for
/// credential context changes (such as client-identity replacement) that intentionally do not
/// expose themselves in that key.
struct AuthenticatedBrowseLoadIdentity: Hashable {
    let sessionKey: String
    let authority: BrowseSessionAuthority?

    @MainActor
    init(appModel: AppModel) {
        sessionKey = appModel.activeBrowseSessionKey
        authority = appModel.activeAuthenticatedBrowseSession?.authority
    }
}
/// Central app state, observed by SwiftUI.
///
/// Holds the stable client identity, the current auth token, the selected server
/// and its resolved base URL, and the shared `PlexClient` used for all API calls.
///
/// Deliberately does NOT own the player or download controllers: the UI layer
/// instantiates a single `DownloadManager` at the root and creates `CustomPlayerView`s
/// on demand. Keeping those out of `AppModel` avoids reference cycles (the
/// download/player controllers themselves reference back into `AppModel`).
@MainActor
@Observable
final class AppModel {
    /// Active media backend. Plex remains the default for existing installs; Jellyfin
    /// carries separate credentials/session state so the two modes do not overwrite each other.
    var activeBackend: MediaBackendKind {
        didSet {
            if activeBackend != oldValue { refreshHomeNetwork(for: activeBackend) }
        }
    }

    /// True while Settings is restoring a saved session for a different backend.
    var isSwitchingBackend = false

    /// Stable client identity (clientIdentifier from Keychain, fixed product/version).
    var identity: ClientIdentity {
        didSet {
            guard identity != oldValue else { return }
            invalidateBrowseAuthorities(for: Set(MediaBackendKind.allCases))
        }
    }

    /// Current Plex auth token; `nil` means signed out.
    var token: String? {
        didSet {
            if token != oldValue {
                plexAuthSessionRevision += 1
                noteBrowseAuthorityChange(for: .plex)
            }
        }
    }

    /// Token to use against the selected PMS resource. Plex discovery can return
    /// a resource-specific access token for shared/token-scoped servers; fall
    /// back to the account token when discovery does not provide one.
    var serverToken: String? {
        didSet {
            if serverToken != oldValue {
                plexAuthSessionRevision += 1
                noteBrowseAuthorityChange(for: .plex)
            }
        }
    }

    /// The server the user has selected from discovery.
    var selectedServer: PlexDevice? {
        didSet {
            if selectedServer?.clientIdentifier != oldValue?.clientIdentifier {
                noteBrowseAuthorityChange(for: .plex)
            }
        }
    }

    /// Plex servers discovered for the signed-in account. Kept in app state so
    /// Settings can present a real picker instead of forcing first-reachable.
    var plexServers: [PlexDevice] = []

    /// The resolved base URL for `selectedServer` (best-ranked connection).
    var serverBaseURL: URL? {
        didSet {
            guard serverBaseURL != oldValue else { return }
            // Another address of the same server is not another server (#687). Caches, navigation and
            // music stay valid. A different server is noted by `selectedServer`.
            if serverBaseURL != nil, oldValue != nil, selectedServer != nil { return }
            noteBrowseAuthorityChange(for: .plex)
        }
    }

    /// Non-secret display metadata for the signed-in Plex account.
    var plexAccountProfile: PlexAccountProfile? {
        didSet {
            if plexAccountProfile?.stableUserID != oldValue?.stableUserID {
                noteBrowseAuthorityChange(for: .plex)
            }
        }
    }

    /// Whether the resolved Plex connection is advertised as local/LAN. Used to choose
    /// between Home/Local and Internet/Remote quality caps without re-probing on playback.
    var selectedServerConnectionIsLocal = false

    /// Asks for the server's addresses to be tested after a browse request could not reach it, and
    /// returns once that test has ended. `AuthManager` sets this.
    @ObservationIgnored var onPlexConnectionFailed: (@MainActor () async -> Void)?

    /// Jellyfin and Emby servers last found on the home network. They don't report this the way
    /// Plex does, so `refreshHomeNetwork(for:)` works it out. Until it answers they count as remote.
    private(set) var homeNetworkBackends: Set<MediaBackendKind> = []
    @ObservationIgnored private var homeNetworkChecks: [MediaBackendKind: Task<Void, Never>] = [:]
    @ObservationIgnored private let isOnHomeNetwork: @Sendable (URL) async -> Bool

    /// Raw backing storage for Jellyfin and Emby lanes, deliberately `@ObservationIgnored` so
    /// every field is tracked independently via its computed property's `access(keyPath:)` and
    /// equality-guarded `withMutation(keyPath:)`. That guarantees:
    /// - writing an identical value never fires `withObservationTracking`,
    /// - mutating one field (e.g. rotating an access token) never invalidates sibling-field
    ///   observers (e.g. `jellyfinUserID`), and
    /// - mutating Jellyfin never invalidates Emby observers (and vice versa).
    private struct MediaBrowserLaneStorage {
        var serverBaseURL: URL?
        var accessToken: String?
        var userID: String?
        var serverID: String?
    }

    @ObservationIgnored private var jellyfinLaneStorage = MediaBrowserLaneStorage()
    @ObservationIgnored private var embyLaneStorage = MediaBrowserLaneStorage()

    /// Per-backend, process-local non-secret auth/session revisions and browse authorities.
    private var plexAuthSessionRevision = 0
    private var jellyfinAuthSessionRevision = 0
    private var embyAuthSessionRevision = 0
    private var plexBrowseAuthority = BrowseSessionAuthority()
    private var jellyfinBrowseAuthority = BrowseSessionAuthority()
    private var embyBrowseAuthority = BrowseSessionAuthority()
    @ObservationIgnored private var browseAuthorityMutationDepth = 0
    @ObservationIgnored private var pendingBrowseAuthorityChanges: Set<MediaBackendKind> = []

    /// Shared live executor for all Plex API requests.
    let client: PlexClient

    /// Episode lists of recently opened shows. Owned here so every authority change drops them.
    let showEpisodes: ShowEpisodeRepository

    /// The session the Jellyfin and Emby browse services, and Jellyfin download negotiation, use
    /// unless they are given another. Tests supply their own to observe those requests.
    let mediaBrowserSession: URLSession

    init(identity: ClientIdentity,
         activeBackend: MediaBackendKind = .plex,
         token: String? = nil,
         client: PlexClient? = nil,
         watchState: WatchStateRevision = .shared,
         mediaBrowserSession: URLSession = ServerSession.shared,
         isOnHomeNetwork: @escaping @Sendable (URL) async -> Bool = HomeNetworkResolver.isOnHomeNetwork) {
        showEpisodes = ShowEpisodeRepository(watchState: watchState)
        self.activeBackend = activeBackend
        self.identity = identity
        self.token = token
        self.isOnHomeNetwork = isOnHomeNetwork
        self.client = client ?? PlexClient(identity: identity)
        self.mediaBrowserSession = mediaBrowserSession
    }
}

extension AppModel {
    /// Jellyfin session state. Separate from Plex and Emby so backend sessions never clobber
    /// each other.
    var jellyfinServerBaseURL: URL? {
        get {
            access(keyPath: \.jellyfinServerBaseURL)
            return jellyfinLaneStorage.serverBaseURL
        }
        set {
            setMediaBrowserField(.jellyfin,
                                 storageKeyPath: \.serverBaseURL,
                                 observationKeyPath: \.jellyfinServerBaseURL,
                                 to: newValue)
        }
    }
    var jellyfinAccessToken: String? {
        get {
            access(keyPath: \.jellyfinAccessToken)
            return jellyfinLaneStorage.accessToken
        }
        set { setMediaBrowserAccessToken(.jellyfin, to: newValue) }
    }
    var jellyfinUserID: String? {
        get {
            access(keyPath: \.jellyfinUserID)
            return jellyfinLaneStorage.userID
        }
        set {
            setMediaBrowserField(.jellyfin,
                                 storageKeyPath: \.userID,
                                 observationKeyPath: \.jellyfinUserID,
                                 to: newValue)
        }
    }
    var jellyfinServerID: String? {
        get {
            access(keyPath: \.jellyfinServerID)
            return jellyfinLaneStorage.serverID
        }
        set {
            setMediaBrowserField(.jellyfin,
                                 storageKeyPath: \.serverID,
                                 observationKeyPath: \.jellyfinServerID,
                                 to: newValue)
        }
    }

    /// Emby session state. Separate lane from Jellyfin (different auth header scheme,
    /// base-path preservation, PlaybackInfo semantics).
    var embyServerBaseURL: URL? {
        get {
            access(keyPath: \.embyServerBaseURL)
            return embyLaneStorage.serverBaseURL
        }
        set {
            setMediaBrowserField(.emby,
                                 storageKeyPath: \.serverBaseURL,
                                 observationKeyPath: \.embyServerBaseURL,
                                 to: newValue)
        }
    }
    var embyAccessToken: String? {
        get {
            access(keyPath: \.embyAccessToken)
            return embyLaneStorage.accessToken
        }
        set { setMediaBrowserAccessToken(.emby, to: newValue) }
    }
    var embyUserID: String? {
        get {
            access(keyPath: \.embyUserID)
            return embyLaneStorage.userID
        }
        set {
            setMediaBrowserField(.emby,
                                 storageKeyPath: \.userID,
                                 observationKeyPath: \.embyUserID,
                                 to: newValue)
        }
    }
    var embyServerID: String? {
        get {
            access(keyPath: \.embyServerID)
            return embyLaneStorage.serverID
        }
        set {
            setMediaBrowserField(.emby,
                                 storageKeyPath: \.serverID,
                                 observationKeyPath: \.embyServerID,
                                 to: newValue)
        }
    }

    func mediaBrowserServerBaseURL(for backend: MediaBackendKind) -> URL? {
        switch backend {
        case .jellyfin: jellyfinServerBaseURL
        case .emby: embyServerBaseURL
        case .plex: nil
        }
    }

    func mediaBrowserUserID(for backend: MediaBackendKind) -> String? {
        switch backend {
        case .jellyfin: jellyfinUserID
        case .emby: embyUserID
        case .plex: nil
        }
    }

    var isAuthenticated: Bool {
        switch activeBackend {
        case .plex:
            return token != nil
        case .jellyfin:
            return jellyfinAccessToken != nil
        case .emby:
            return embyAccessToken != nil
        }
    }

    /// Whether the active server gets the Home rather than the Internet / Remote quality setting.
    /// Only the quality setting may depend on this. Chapter and seek preview pacing never does.
    private var usesHomeQuality: Bool {
        switch activeBackend {
        case .plex: selectedServerConnectionIsLocal
        case .jellyfin, .emby: homeNetworkBackends.contains(activeBackend)
        }
    }

    var activeStreamingQualityDefaultsKey: String {
        usesHomeQuality ? PlaybackPreferences.Keys.homeQualityKbps : PlaybackPreferences.Keys.remoteQualityKbps
    }

    var activeStreamingQualityKbps: Int {
        PlaybackPreferences.qualityKbps(forDefaultsKey: activeStreamingQualityDefaultsKey)
    }

    /// The value and the setting it came from, read together for one playback.
    var activeStreamingQuality: StreamingQualitySelection {
        let key = activeStreamingQualityDefaultsKey
        return StreamingQualitySelection(kbps: PlaybackPreferences.qualityKbps(forDefaultsKey: key),
                                         defaultsKey: key)
    }

    var activeStreamingQualityScopeLabel: String {
        usesHomeQuality ? "Home/Local" : "Internet/Remote"
    }

    /// Checks again whether this Jellyfin or Emby server is on the home network. Runs on sign-in,
    /// session restore and backend switch. A network change can call it too (#687). A playback
    /// that is already open keeps the quality it started with.
    func refreshHomeNetwork(for backend: MediaBackendKind) {
        guard backend != .plex else { return }
        homeNetworkChecks.removeValue(forKey: backend)?.cancel()
        setOnHomeNetwork(false, for: backend)
        guard let server = mediaBrowserServerBaseURL(for: backend) else { return }
        homeNetworkChecks[backend] = Task { [weak self, isOnHomeNetwork] in
            let isHome = await isOnHomeNetwork(server)
            guard !Task.isCancelled, let self else { return }
            self.setOnHomeNetwork(isHome, for: backend)
            AppDiagnostics.record(.playback, "playback.home_network_checked", fields: [
                "backend": .label(backend.rawValue),
                "home": .bool(isHome),
            ])
        }
    }

    /// The quality for a playback that is about to start. Right after launch or a switch the home
    /// network check may still be running, so this waits for it briefly, then settles for Remote.
    func settledStreamingQuality(timeout: Duration = .seconds(2)) async -> StreamingQualitySelection {
        if let check = homeNetworkChecks[activeBackend] {
            let done = AsyncStream<Void>.makeStream()
            let waiter = Task { await check.value; done.continuation.finish() }
            let timer = Task { try? await Task.sleep(for: timeout); done.continuation.finish() }
            for await _ in done.stream {}
            waiter.cancel()
            timer.cancel()
        }
        return activeStreamingQuality
    }

    private func setOnHomeNetwork(_ isHome: Bool, for backend: MediaBackendKind) {
        guard homeNetworkBackends.contains(backend) != isHome else { return }
        if isHome { homeNetworkBackends.insert(backend) } else { homeNetworkBackends.remove(backend) }
    }

    /// Stable, token-free identity used for preferences that should survive re-authentication.
    /// `nil` for an unresolvable identity, which callers treat as "all libraries visible".
    var activeStableServerUserKey: String? {
        stableServerUserKey(for: activeBackend)
    }

    /// Runtime, token-free identity for browse UI, search, and music state. It changes with
    /// backend/server/user changes and with the per-backend non-secret auth/session revision.
    var activeBrowseSessionKey: String {
        browseSessionKey(for: activeBackend)
    }

    /// Token-free, per-backend identity used to scope library-visibility persistence (#104).
    /// Survives re-auth (the auth revision changes, the server/user identity does not).
    var libraryVisibilityBackendKey: String? {
        activeStableServerUserKey
    }

    var libraryVisibilityLegacyBackendKeys: [String] {
        switch activeBackend {
        case .plex:
            return LibraryVisibility.legacyRawBackendKeys(backend: .plex,
                                                          serverID: selectedServer?.clientIdentifier,
                                                          baseURLHost: serverBaseURL?.host)
        case .jellyfin:
            return LibraryVisibility.legacyRawBackendKeys(backend: .jellyfin,
                                                          serverID: jellyfinServerID,
                                                          baseURLHost: jellyfinServerBaseURL?.host)
        case .emby:
            return LibraryVisibility.legacyRawBackendKeys(backend: .emby,
                                                          serverID: embyServerID,
                                                          baseURLHost: embyServerBaseURL?.host)
        }
    }

    func migrateLibraryVisibilityKeysIfNeeded(store: LibraryVisibilityStore = LibraryVisibilityStore()) {
        #if DEBUG
        if DebugUITestLaunchConfiguration.isScreenCapture {
            store.markPromptShown(forBackendKey: libraryVisibilityBackendKey)
        }
        #endif
        store.migrateLegacyBackendKeys(libraryVisibilityLegacyBackendKeys,
                                       toBackendKey: libraryVisibilityBackendKey)
    }

    var isBrowseReady: Bool {
        switch activeBackend {
        case .plex:
            return token != nil && serverToken != nil && serverBaseURL != nil
        case .jellyfin:
            return jellyfinServerBaseURL != nil && jellyfinAccessToken != nil && jellyfinUserID != nil
        case .emby:
            return embyServerBaseURL != nil && embyAccessToken != nil && embyUserID != nil
        }
    }

    /// Vend the live session for a SPECIFIC backend, regardless of `activeBackend`.
    /// Returns nil when that backend lane is not configured (no creds yet). This is
    /// the single entry point the download pipeline uses instead of reading
    /// `serverToken` / `jellyfinAccessToken` / `embyAccessToken` directly, so a job
    /// always authenticates against its own backend even after the user switches.
    func backendSession(for kind: DownloadBackendKind) -> BackendSession? {
        switch kind {
        case .plex:
            guard let server = serverBaseURL, let srvToken = serverToken else { return nil }
            return BackendSession(kind: .plex,
                                  baseURL: server,
                                  token: srvToken,
                                  userID: nil,
                                  serverID: selectedServer?.clientIdentifier)
        case .jellyfin:
            guard let server = jellyfinServerBaseURL,
                  let token = jellyfinAccessToken,
                  let userID = jellyfinUserID else { return nil }
            return BackendSession(kind: .jellyfin, baseURL: server, token: token,
                                  userID: userID, serverID: jellyfinServerID)
        case .emby:
            guard let server = embyServerBaseURL,
                  let token = embyAccessToken,
                  let userID = embyUserID else { return nil }
            return BackendSession(kind: .emby, baseURL: server, token: token,
                                  userID: userID, serverID: embyServerID)
        }
    }

    /// Capture one coherent authenticated browse context for a specific backend lane.
    ///
    /// The returned authority changes on credential, server, base-URL, authenticated-user, or
    /// client-identity replacement. Changing another backend lane does not disturb it.
    func authenticatedBrowseSession(for kind: MediaBackendKind) -> AuthenticatedBrowseSessionContext? {
        guard let session = backendSession(for: kind) else { return nil }
        return AuthenticatedBrowseSessionContext(
            backend: kind,
            session: session,
            clientIdentity: identity,
            authority: browseAuthority(for: kind)
        )
    }

    /// The exact context selected for user-facing browse work right now.
    var activeAuthenticatedBrowseSession: AuthenticatedBrowseSessionContext? {
        authenticatedBrowseSession(for: activeBackend)
    }

    /// Publish a complete Plex browse lane as one authority transition. Property observation may
    /// still report the individual display fields, but no repository context minted after this
    /// synchronous method returns can combine old credentials with a new server (or vice versa).
    func applyPlexBrowseSession(accountToken: String,
                                servers: [PlexDevice],
                                selectedServer: PlexDevice,
                                serverToken: String,
                                baseURL: URL,
                                isLocal: Bool,
                                accountProfile: PlexAccountProfile?) {
        withCoherentBrowseAuthorityMutation {
            token = accountToken
            plexServers = servers
            self.selectedServer = selectedServer
            self.serverToken = serverToken
            serverBaseURL = baseURL
            selectedServerConnectionIsLocal = isLocal
            plexAccountProfile = accountProfile
        }
        // A download can belong to a server that is not selected.
        for server in servers { rememberPlexAddresses(of: server) }
        rememberPlexAddresses(of: selectedServer, inUse: baseURL)
    }

    /// Replace only the resolved Plex resource while retaining the authenticated account.
    func applySelectedPlexServer(_ server: PlexDevice,
                                 serverToken: String,
                                 baseURL: URL,
                                 isLocal: Bool) {
        withCoherentBrowseAuthorityMutation {
            selectedServer = server
            self.serverToken = serverToken
            serverBaseURL = baseURL
            selectedServerConnectionIsLocal = isLocal
        }
        rememberPlexAddresses(of: server, inUse: baseURL)
    }

    private func rememberPlexAddresses(of server: PlexDevice, inUse: URL? = nil) {
        ServerAddressGate.shared.addServer(
            server.clientIdentifier, backend: .plex,
            addresses: [inUse].compactMap(\.self) + server.connections.compactMap { URL(string: $0.uri) })
    }

    func clearResolvedPlexBrowseSession() {
        withCoherentBrowseAuthorityMutation {
            serverToken = nil
            selectedServer = nil
            plexServers = []
            serverBaseURL = nil
            selectedServerConnectionIsLocal = false
        }
    }

    func applyMediaBrowserSession(backend: MediaBackendKind,
                                  server: URL,
                                  token: String,
                                  userID: String,
                                  serverID: String?) {
        precondition(backend != .plex, "Use applyPlexBrowseSession for Plex")
        ServerAddressGate.shared.addServer(serverID, backend: backend, addresses: [server])
        withCoherentBrowseAuthorityMutation {
            switch backend {
            case .jellyfin:
                jellyfinServerBaseURL = server
                jellyfinAccessToken = token
                jellyfinUserID = userID
                jellyfinServerID = serverID
            case .emby:
                embyServerBaseURL = server
                embyAccessToken = token
                embyUserID = userID
                embyServerID = serverID
            case .plex:
                preconditionFailure("Use applyPlexBrowseSession for Plex")
            }
        }
        refreshHomeNetwork(for: backend)
    }

    func clearBrowseSession(for backend: MediaBackendKind) {
        withCoherentBrowseAuthorityMutation {
            switch backend {
            case .plex:
                token = nil
                serverToken = nil
                selectedServer = nil
                plexServers = []
                serverBaseURL = nil
                selectedServerConnectionIsLocal = false
                plexAccountProfile = nil
            case .jellyfin:
                jellyfinServerBaseURL = nil
                jellyfinAccessToken = nil
                jellyfinUserID = nil
                jellyfinServerID = nil
            case .emby:
                embyServerBaseURL = nil
                embyAccessToken = nil
                embyUserID = nil
                embyServerID = nil
            }
        }
        refreshHomeNetwork(for: backend)
    }

    func stableServerUserKey(for kind: MediaBackendKind) -> String? {
        let input = sessionIdentityInput(for: kind)
        return SessionIdentity.stableServerUserKey(backend: kind,
                                                   serverID: input.serverID,
                                                   baseURL: input.baseURL,
                                                   userID: input.userID)
    }

    func browseSessionKey(for kind: MediaBackendKind) -> String {
        let input = sessionIdentityInput(for: kind)
        return SessionIdentity.browseSessionKey(backend: kind,
                                                serverID: input.serverID,
                                                baseURL: input.baseURL,
                                                userID: input.userID,
                                                authRevision: input.authRevision)
    }

    /// Process-local credential generation for async work that must reject a result minted before
    /// a same-server sign-out/sign-in or token replacement. The credential itself stays in the
    /// accompanying `BackendSession`; this counter is safe to compare and log.
    func authSessionRevision(for kind: MediaBackendKind) -> Int {
        sessionIdentityInput(for: kind).authRevision
    }

    private func setMediaBrowserField<Value: Equatable>(
        _ kind: MediaBackendKind,
        storageKeyPath: WritableKeyPath<MediaBrowserLaneStorage, Value>,
        observationKeyPath: KeyPath<AppModel, Value>,
        to newValue: Value
    ) {
        let currentValue: Value = switch kind {
        case .jellyfin: jellyfinLaneStorage[keyPath: storageKeyPath]
        case .emby: embyLaneStorage[keyPath: storageKeyPath]
        case .plex: preconditionFailure("MediaBrowser lane mutation called for Plex")
        }
        guard currentValue != newValue else { return }
        withMutation(keyPath: observationKeyPath) {
            switch kind {
            case .jellyfin: jellyfinLaneStorage[keyPath: storageKeyPath] = newValue
            case .emby: embyLaneStorage[keyPath: storageKeyPath] = newValue
            case .plex: preconditionFailure("MediaBrowser lane mutation called for Plex")
            }
        }
        noteBrowseAuthorityChange(for: kind)
    }

    private func setMediaBrowserAccessToken(_ kind: MediaBackendKind, to newValue: String?) {
        let currentValue: String? = switch kind {
        case .jellyfin: jellyfinLaneStorage.accessToken
        case .emby: embyLaneStorage.accessToken
        case .plex: preconditionFailure("MediaBrowser lane mutation called for Plex")
        }
        guard currentValue != newValue else { return }
        switch kind {
        case .jellyfin:
            withMutation(keyPath: \.jellyfinAccessToken) {
                jellyfinLaneStorage.accessToken = newValue
            }
            jellyfinAuthSessionRevision += 1
        case .emby:
            withMutation(keyPath: \.embyAccessToken) {
                embyLaneStorage.accessToken = newValue
            }
            embyAuthSessionRevision += 1
        case .plex:
            preconditionFailure("MediaBrowser lane mutation called for Plex")
        }
        noteBrowseAuthorityChange(for: kind)
    }

    private func browseAuthority(for kind: MediaBackendKind) -> BrowseSessionAuthority {
        switch kind {
        case .plex: plexBrowseAuthority
        case .jellyfin: jellyfinBrowseAuthority
        case .emby: embyBrowseAuthority
        }
    }

    private func withCoherentBrowseAuthorityMutation(_ mutation: () -> Void) {
        browseAuthorityMutationDepth += 1
        mutation()
        browseAuthorityMutationDepth -= 1
        guard browseAuthorityMutationDepth == 0, !pendingBrowseAuthorityChanges.isEmpty else { return }
        let changed = pendingBrowseAuthorityChanges
        pendingBrowseAuthorityChanges.removeAll(keepingCapacity: true)
        invalidateBrowseAuthorities(for: changed)
    }

    private func noteBrowseAuthorityChange(for kind: MediaBackendKind) {
        guard browseAuthorityMutationDepth == 0 else {
            pendingBrowseAuthorityChanges.insert(kind)
            return
        }
        invalidateBrowseAuthorities(for: [kind])
    }

    private func invalidateBrowseAuthorities(for kinds: Set<MediaBackendKind>) {
        for kind in kinds {
            showEpisodes.removeAll(for: kind)
            switch kind {
            case .plex:
                plexBrowseAuthority = BrowseSessionAuthority()
            case .jellyfin:
                jellyfinBrowseAuthority = BrowseSessionAuthority()
            case .emby:
                embyBrowseAuthority = BrowseSessionAuthority()
            }
        }
    }

    private func sessionIdentityInput(for kind: MediaBackendKind) -> (serverID: String?,
                                                                      baseURL: URL?,
                                                                      userID: String?,
                                                                      authRevision: Int) {
        switch kind {
        case .plex:
            return (selectedServer?.clientIdentifier,
                    serverBaseURL,
                    plexAccountProfile?.stableUserID,
                    plexAuthSessionRevision)
        case .jellyfin:
            return (jellyfinServerID,
                    jellyfinServerBaseURL,
                    jellyfinUserID,
                    jellyfinAuthSessionRevision)
        case .emby:
            return (embyServerID,
                    embyServerBaseURL,
                    embyUserID,
                    embyAuthSessionRevision)
        }
    }
}
