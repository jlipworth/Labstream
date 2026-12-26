import Foundation
import PMSKit
import SwiftUI

/// Shared app-lifetime runtime used by every shipping entrypoint.
///
/// Keep this intentionally narrow: tvOS receives only its streaming services, while the
/// platforms that ship Offline also receive a download manager. Platform-specific
/// capabilities, scenes, and lifecycle hooks remain in their app entrypoint files.
@MainActor
struct AppRuntime {
    let appModel: AppModel
    let authManager: AuthManager
    #if !os(tvOS)
    let downloadManager: DownloadManager
    let sceneActivity: AppSceneActivity
    #endif
    let musicPlayer: MusicPlayerController
    /// One exact-authority catalog repository shared across all windows and browse surfaces.
    let libraryCatalogRepository = LibraryCatalogRepository()
    /// One exact-authority item metadata repository shared by system entry and detail display.
    let metadataRepository = MetadataRepository()
    /// One credential-safe artwork execution facade shared by every artwork consumer: views,
    /// system Now Playing, player metadata, and local Offline thumbnails.
    let artworkPipeline: ArtworkPipeline
    /// One reference-counted shimmer ticker shared by all visible artwork placeholders.
    let artworkShimmerClock = ArtworkShimmerClock()
    /// One launch bootstrap shared by every window/scene that presents this runtime. In
    /// particular, dismissing and reopening the visionOS main window for Cinema must never
    /// re-run session restore or flash the sign-in UI over an already-restored session.
    let bootstrap: SessionBootstrap

    static func make(keychain providedKeychain: KeychainStore? = nil,
                     bootstrap: SessionBootstrap = SessionBootstrap()) -> AppRuntime {
        #if os(tvOS)
        let downloadsCapable = 0
        #else
        let downloadsCapable = 1
        #endif
        let compositionSpan = PerformanceInstrumentation.begin(.runtimeComposition,
                                                                backend: "App")
        defer {
            compositionSpan.end(fields: ["downloads_capable": downloadsCapable])
        }

        let keychain = providedKeychain ?? AppKeychainService.makeStore()
        // The client identifier is routing metadata, not a credential. If secure storage is
        // temporarily unavailable, use a process-local identity so the app can still finish
        // launching (most importantly on download-capable platforms, so background URLSession
        // events can be drained). A later launch retries the durable identifier; credentials
        // themselves remain fail-closed.
        let clientIdentifier = keychain.clientIdentifier() ?? UUID().uuidString
        let identity = PlatformClientIdentity.make(clientIdentifier: clientIdentifier)
        let model = AppModel(identity: identity, activeBackend: keychain.selectedBackend)
        #if DEBUG || PERFORMANCE_AUDIT
        let fixtureServer = DebugFixtureServerSession.current
        let authManager = AuthManager(
            appModel: model, keychain: keychain,
            plexSessionDiscoverer: fixtureServer.map { session in { _ in session.plexDiscovery } })
        #else
        let authManager = AuthManager(appModel: model, keychain: keychain)
        #endif
        let posterDiskCache = PosterStorage.makeCache()
        let artworkPipeline = ArtworkPipeline(diskCache: posterDiskCache)
        authManager.onSessionEnded = { [weak model] backend in
            guard let model else { return }
            posterDiskCache?.removeAfterSignOut(from: backend,
                                                sessionRevision: model.authSessionRevision(for: backend))
        }

        #if os(tvOS)
        // Downloads are not a TV product. Keep the capability absent from the tvOS service
        // graph: do not create a manager, store, migration/recovery coordinator, or background
        // URLSession merely to satisfy a shared initializer.
        return AppRuntime(
            appModel: model,
            authManager: authManager,
            musicPlayer: MusicPlayerController(appModel: model,
                                               artworkPipeline: artworkPipeline),
            artworkPipeline: artworkPipeline,
            bootstrap: bootstrap
        )
        #else
        #if PERFORMANCE_AUDIT
        let downloadManagerSpan = PerformanceInstrumentation.begin(.runtimeDownloadManager,
                                                                    backend: "App")
        #endif
        let downloadManager = DownloadManager(
            appModel: model,
            registerForBackgroundEvents: true)
        #if PERFORMANCE_AUDIT
        downloadManagerSpan.end(fields: ["background_events": 1])
        #endif
        // Sign-out is the one lifecycle edge where an already-open URLSession request can retain
        // a just-revoked authorization header. Pause that backend's work before AuthManager
        // clears its runtime session; weak capture keeps the service graph acyclic.
        authManager.onBackendWillSignOut = { [weak downloadManager] backend in
            downloadManager?.pauseDownloadsForBackendSignOut(backend)
        }
        // #494: Resume All restores the inactive sessions that completed rows' side assets need,
        // which launch skips while Pause All holds the queue.
        downloadManager.completedSideAssetSessionHydrator = { [weak authManager] backend in
            _ = await authManager?.hydrateSavedSessionForDownloads(backend: backend)
        }
        let lifecycleCoordinator = RuntimeLifecycleCoordinator(
            requestDownloadRecovery: { [weak downloadManager] reason in
                guard PlatformFeaturePolicy.supportsDownloads else { return }
                downloadManager?.noteAppSceneRecovery(reason)
            },
            flushBestEffortState: {
                AppDiagnostics.flush()
            }
        )
        // The activity reporter retains the coordinator through this closure for the runtime's
        // lifetime. The coordinator does not retain the reporter, so no cycle is formed.
        let sceneActivity = AppSceneActivity { isActive in
            lifecycleCoordinator.aggregateSceneActivityChanged(isActive: isActive)
        }
        return AppRuntime(
            appModel: model,
            authManager: authManager,
            downloadManager: downloadManager,
            sceneActivity: sceneActivity,
            musicPlayer: MusicPlayerController(appModel: model,
                                               artworkPipeline: artworkPipeline),
            artworkPipeline: artworkPipeline,
            bootstrap: bootstrap
        )
        #endif
    }
}

/// App-lifetime launch bootstrap state. It lives in `AppRuntime`, above any window, so
/// entering/leaving Cinema or opening Mac Settings never retriggers the one-time restore.
@MainActor
@Observable
final class SessionBootstrap {
    /// True until the launch-time `restoreSession()` finishes.
    var isRestoring = true
    /// Set once the restore has been kicked off, so a recreated window skips it.
    var didStartRestore = false
    /// True once browse UI has mounted in this process. This keeps an already-ready UI mounted
    /// through a backend switch instead of bouncing through the restore splash.
    var hasEverBeenBrowseReady = false
    /// B77: reruns the launch download recovery after a Reconnect from an offline launch.
    @ObservationIgnored var launchDownloadRecovery = LaunchDownloadRecoveryGate()
}

/// Where posters are kept between launches. See `PosterDiskCache`.
private enum PosterStorage {
    private static let unfinishedRemovalsKey = "posterCache.unfinishedRemovals"

    static func makeCache() -> PosterDiskCache? {
        // Hosted tests and stubbed UI fixtures must not share pictures between runs.
        if AppLaunchMode.isUnitTestHost { return nil }
        #if DEBUG
        if DebugUITestLaunchConfiguration.isEnabled { return nil }
        #endif
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        #if DEBUG || PERFORMANCE_AUDIT
        if let fixtureServer = DebugFixtureServerSession.current {
            return fixtureServer.makePosterCache(in: caches)
        }
        #endif
        return PosterDiskCache(
            directory: caches.appendingPathComponent("Posters", isDirectory: true),
            unfinishedRemovals: .init(
                load: { UserDefaults.standard.stringArray(forKey: unfinishedRemovalsKey) ?? [] },
                save: { names in
                    if names.isEmpty {
                        UserDefaults.standard.removeObject(forKey: unfinishedRemovalsKey)
                    } else {
                        UserDefaults.standard.set(names, forKey: unfinishedRemovalsKey)
                    }
                }))
    }
}

private enum AppKeychainService {
    static func makeStore() -> KeychainStore {
        #if DEBUG
        if DebugUITestLaunchConfiguration.isEnabled { return .inMemory() }
        #endif
        #if DEBUG || PERFORMANCE_AUDIT
        if let fixtureServer = DebugFixtureServerSession.current { return fixtureServer.makeKeychain() }
        #endif
        #if os(macOS)
        if let service = Bundle.main.object(forInfoDictionaryKey: "LabstreamKeychainService") as? String,
           !service.isEmpty,
           !service.contains("$(") {
            // Per-worktree macOS dev identities intentionally isolate credentials. Do not
            // attempt iCloud-synchronizable Plex-token writes for those ad-hoc/sandboxed
            // host apps; they can fail with missing app-identifier/keychain entitlements
            // and they would also defeat worktree isolation. The canonical service keeps
            // the existing cross-device sync policy for production/App Store-style builds.
            let isCanonicalService = service == "org.labstream.Labstream"
            return KeychainStore(service: service,
                                 synchronizesPlexToken: isCanonicalService,
                                 usesDevelopmentFileStorage: DevelopmentCredentialStoragePolicy
                                    .allowsFileStorage(isCanonicalService: isCanonicalService))
        }
        #endif
        return KeychainStore()
    }
}

enum DevelopmentCredentialStoragePolicy {
    static func allowsFileStorage(isCanonicalService: Bool) -> Bool {
        !isCanonicalService && KeychainStore.supportsDevelopmentFileStorage
    }
}

enum AppLaunchMode {
    static var isUnitTestHost: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["LABSTREAM_UNIT_TEST_HOST"] == "1"
        #else
        false
        #endif
    }
}

@MainActor
enum AppStartup {
    /// One process-start hook shared by the app entrypoints. Registration is safe to call
    /// exactly once per process and deliberately avoids logging credentials or server details.
    static func prepareForLaunch() {
        #if !os(tvOS)
        LabstreamShortcuts.updateAppShortcutParameters()
        MetricKitDiagnostics.shared.register()
        #endif
        AppDiagnostics.record(.downloads, "app.process_launch", fields: [
            "launch_source": .label("process_start"),
        ])
    }

}
