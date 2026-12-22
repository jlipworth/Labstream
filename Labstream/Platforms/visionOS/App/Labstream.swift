import Foundation
import SwiftUI

@main
struct Labstream: App {
    /// Bridges background `URLSession` relaunch events into the download pipeline so
    /// offline transfers can finish even when the app was suspended/terminated.
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    // App-lifetime session + services. These used to be created inside `ContentView`, which meant
    // dismissing the main window (entering Cinema) destroyed the whole session and reopening it
    // (leaving Cinema) re-ran Plex server discovery/probing — the slow "Connecting…" splash. Owning
    // them on the `App` keeps the session alive across window teardown. Browse content stays fresh
    // because the browse views are still recreated with the window and re-fetch on appear.
    @State private var runtime: AppRuntime
    @State private var watchTogetherCoordinator = WatchTogetherCoordinator()
    @State private var customCinemaSession = CustomCinemaSessionStore()

    init() {
        AppStartup.prepareForLaunch()

        let runtime = AppRuntime.make()
        _runtime = State(initialValue: runtime)
        #if DEBUG
        DebugUITestLaunchConfiguration.configure(appModel: runtime.appModel,
                                                 bootstrap: runtime.bootstrap)
        #endif
    }

    var body: some Scene {
        WindowGroup(id: CustomCinemaMode.mainWindowID) {
            ContentView(runtime: runtime)
                .environment(customCinemaSession)
                .environment(watchTogetherCoordinator)
                .task {
                    #if DEBUG
                    // A real incoming SharePlay invitation must not interrupt a synthetic
                    // UI run or trigger a lookup against its placeholder session.
                    if DebugUITestLaunchConfiguration.isEnabled { return }
                    #endif
                    watchTogetherCoordinator.configure(
                        appModel: runtime.appModel,
                        catalogRepository: runtime.libraryCatalogRepository)
                    watchTogetherCoordinator.startObservingSessionsIfNeeded()
                }
                .reportsAppSceneActivity(runtime.sceneActivity, role: .mainWindow)
        }
        .windowStyle(.plain)

        ImmersiveSpace(id: CustomCinemaMode.immersiveSpaceID) {
            if let generation = customCinemaSession.transitionCoordinator.activeGeneration {
                // Bind this scene instance to the generation that requested it. A late disappear
                // from an older instance can then be rejected after a replacement session starts.
                CustomCinemaScaffoldView(generation: generation)
                    .environment(customCinemaSession)
                    .environment(watchTogetherCoordinator)
                    .environment(\.artworkShimmerClock, runtime.artworkShimmerClock)
                    .reportsAppSceneActivity(runtime.sceneActivity, role: .cinemaImmersive)
            }
        }
        .immersionStyle(selection: .constant(.full), in: .full)
        .immersiveEnvironmentBehavior(.replace)
        .immersiveContentBrightness(.dark)
        .upperLimbVisibility(.hidden)
    }

}
