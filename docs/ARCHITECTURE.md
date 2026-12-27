# Architecture overview

Labstream is a SwiftUI media client for Plex, Jellyfin, and Emby. The app code in
`Labstream/` owns UI and most live orchestration; the local Swift package in `PMSKit/`
owns reusable request builders, wire models, and policies. Most PMSKit behavior is pure
and can be tested without an app process, simulator, Keychain, filesystem, or media
server; a small set of reusable infrastructure is intentionally effectful.

```mermaid
flowchart TD
  accTitle: App and package composition
  accDescr: Platform entry points create long-lived app services used by SwiftUI. App-owned playback, downloads, music, and SharePlay use PMSKit policies and requests while retaining their own framework and persistence effects.
  Entry[Platform App entry point] --> Runtime[AppRuntime]
  Runtime --> Model[AppModel]
  Runtime --> Auth[AuthManager]
  Runtime --> Downloads[DownloadManager except tvOS]
  Runtime --> Music[MusicPlayerController]
  Runtime --> Bootstrap[SessionBootstrap]
  Runtime --> Catalog[LibraryCatalogRepository]
  Runtime --> Metadata[MetadataRepository]
  Runtime --> Artwork[ArtworkPipeline]
  Entry --> SharePlay[visionOS live WatchTogetherCoordinator]

  UI[SwiftUI UI] --> Model
  UI --> Auth
  UI -->|download-capable products| Downloads
  UI --> Music
  UI --> Player[PlaybackController]
  UI --> SharePlay
  SharePlay --> Player

  Auth --> PMSKit[PMSKit requests, models, policies]
  Player --> PMSKit
  Downloads -->|download-capable products| PMSKit
  Music --> PMSKit
  SharePlay --> PMSKit

  Player --> AV[AVFoundation]
  Downloads --> Store[DownloadStore]
  Downloads --> Admission[Admission coordinator]
  Admission --> BG[BackgroundDownloadSession]
  Store --> Files[Application Support and cleanup authority]
```

## Native targets and release trains

The repository contains four native application targets in one coordinated universal-purchase set:
visionOS, universal iOS/iPadOS, streaming-only tvOS, and native macOS. All four
attach the file-system-synchronized `Labstream/Shared/` root plus exactly one root under
`Labstream/Platforms/`. Vision Pro, mobile, and Mac additionally attach the non-overlapping
`Labstream/Capabilities/Downloads/` root; tvOS cannot compile or construct that capability.

| Target / scheme | Entry point | Platform |
| --- | --- | --- |
| `Labstream` | `Labstream/Platforms/visionOS/App/Labstream.swift` | visionOS |
| `LabstreamMobile` | `Labstream/Platforms/Mobile/App/LabstreamMobile.swift` | iOS and iPadOS |
| `LabstreamMac` | `Labstream/Platforms/macOS/App/LabstreamMac.swift` | native macOS, not Catalyst |
| `LabstreamTV` | `Labstream/Platforms/tvOS/App/LabstreamTV.swift` | tvOS |

Marketing versions remain independently configurable even when a coordinated release aligns them.
The Xcode project is the source of truth for current version and deployment settings; synchronized
numbers do not prove that any platform has passed its hardware, TestFlight, or review gates.

Shared files still use conditional compilation for genuinely inline framework and presentation
differences. Capability and build variants also use `#if canImport(...)`,
`#if targetEnvironment(simulator)`, and `#if DEBUG`; these are compile-time conditions, not
runtime feature flags. Whole-platform entrypoints/adapters instead rely on exclusive target
membership and contain no redundant whole-file platform guard. Authenticated navigation no longer
embeds four shells in one conditional view: `RootView` owns common composition,
`RootNavigationCoordinator` owns shared transitions, and each exclusive
`Labstream/Platforms/*/UI/*RootShell.swift` file owns native presentation. The densest remaining
shared-platform branches are in the shared player and login/detail UI.

## App-lifetime composition

`AppRuntime.make()` is non-optional. Mobile, Mac, and tvOS entry points skip constructing
`AppRuntime` and render `EmptyView()` only when `AppLaunchMode.isUnitTestHost` is true. When the
durable client identifier cannot be read, `AppRuntime.make()` still succeeds by using a
process-local identifier for that launch, while credentials themselves remain fail-closed.
`AppRuntime` constructs the common long-lived services and the one launch bootstrap:

- `AppModel`: active backend and the three live server/session lanes.
- `AuthManager`: authentication, restore, backend switching, and Keychain writes. It privately
  owns `EmbyConnectAuthFlow` (secret-bearing pending Connect state and Emby server
  exchange/commit) and `AuthorizationPollingCoordinator` (exact-attempt ownership of the one
  live Plex PIN, Jellyfin Quick Connect, or Emby Connect polling task). Global attempt
  admission remains on `AuthAttemptAuthority`.
- `DownloadManager`: the cross-backend offline queue and transfer orchestration, absent on tvOS.
- `MusicPlayerController`: the app-lifetime audio queue and player.
- `SessionBootstrap`: one-time restore and browse-gate state shared across scene recreation.
- `LibraryCatalogRepository`: exact-authority section/view enumeration shared across browse,
  search, music, system-entry, and SharePlay consumers.
- `MetadataRepository`: exact-authority item hydration with separate display and action-authority
  policies.
- `ArtworkPipeline`: actor-owned authenticated/local artwork scheduling, joining, and bounded
  memory caches shared by presentation and system-media consumers.
- `ArtworkShimmerClock`: one app-lifetime, reference-counted placeholder ticker.

Only the visionOS entry point additionally owns the real `CustomCinemaSessionStore` and
`WatchTogetherCoordinator`; it injects the same live instances into the main window and Custom
Cinema. Non-vision products construct neither capability. Keeping the live visionOS objects above the main window matters
because entering Cinema can dismiss the window while the authenticated session, active player,
and SharePlay coordination must survive until it reopens.

`ContentView` receives the exact `AppRuntime` and is the launch gate. It registers system-entry
routing, restores saved sessions once, and presents restoring, login, authenticated browse, or the
restricted Offline launch surface on download-capable products; tvOS has no Offline state. It also
starts download reconciliation where that capability exists.
`RootView` receives the same runtime as the authenticated navigation shell and injects the app
model, supported download manager, and music player into the view environment. Its visionOS-only SharePlay consumers read
the coordinator inherited from the visionOS scene environment.

## Session and backend model

`AppModel` keeps separate Plex, Jellyfin, and Emby session state. Switching the active
backend does not overwrite another backend's credentials.

`AppModel` also picks the streaming quality setting. The Home setting applies when the server is on
the home network and the Internet / Remote setting applies otherwise. Plex reports whether its
connection is local. For Jellyfin and Emby, `HomeNetworkPolicy` compares every address of the
server with the route this device would use. It answers Home only for the same Wi-Fi or Ethernet
subnet or this device itself, and Remote when it can't be sure. `refreshHomeNetwork(for:)` repeats
the check on sign-in, session restore and backend switch. It starts from Remote and does not react
to network changes yet ([#687](https://github.com/jlipworth/Labstream/issues/687)). Each playback
waits up to two seconds for a check that is still running, then reads the quality once, so the stream request and the player that guards Original always agree.
Chapter image and seek preview pacing never depends on this answer.

At launch,
`AuthManager.restoreSession()` runs under one global generation-scoped authorization authority and
restores only the selected user-facing lane. After that completes, launch derives the distinct
inactive backends that own durable active download rows and demand-hydrates only those lanes before
download reconcile. Paused, failed, and completed rows stay cold until their explicit action edge;
tvOS has neither downloads nor inactive-download hydration.
Login, Quick Connect/Connect, restore, and server selection cannot publish stale results
from an older authorization attempt. System-entry fallback restore uses
`restoreSessionIfNoAuthorizationInProgress()` rather than taking authority from a login the
user is completing. `AuthorizationPollingCoordinator` separately owns polling-task lifetime and
rejects stale exact-owner finish/cancel requests, while `AuthAttemptAuthority` remains the only
authority that admits state or credential publication.

Plex discovery keeps the saved server first and probes at most four candidate servers at a time;
the most-preferred reachable server wins and servers past the window are never contacted once it
is decided. Within one server, connections rank local, then remote, then relay, with `https` before
`http` within each kind, and are probed concurrently through PMSKit `PreferredProbe`. A better-ranked connection gets a 500 ms grace after
a direct (non-relay) connection answers, so an advertised LAN address that is not routable from the
current network costs that grace rather than the 3 s probe timeout; a relay only wins once every
better-ranked connection has failed. Losing probes are cancelled and never awaited. A probe asks
`/identity`, which needs no sign-in, so it sends no token. The answer must carry the server ID that
plex.tv listed, or the address is not used.

A Plex server's address can change while the app runs, for example when a phone leaves home.
`NetworkPathWatcher` reports network changes and failed browse requests report an unreachable server.
PMSKit `ServerAddressCheckCoordinator` decides when `AuthManager` tests the selected server's known
addresses again:

- A network change is checked after one quiet second, at most once every five seconds.
- A failed browse request or music track is checked at once, then at most every 15 seconds. While no address answers
  the gap doubles, up to five minutes. A network change resets it.
- Nothing is checked while offline. A newer check cancels an older one, and a sign-out, server change
  or rediscovery during a check discards its answer.

The app moves only when the current address fails its probe or a better kind of address (LAN, then
remote, then relay) answers. A worse address waits for the current one to fail, up to the 3 s probe
timeout. A move changes only `serverBaseURL` and the Home or Remote quality choice. It keeps the server,
account, tokens, browse authority and session key, so navigation, caches and music queues stay valid.
Playback that already started keeps its address. The next video, or the next track, uses the new one.
Jellyfin and Emby store one address, so there is no other one to move to.

A local `http` address leads to the user's server only on the home network. PMSKit `ServerAddressGate`
finds that out by asking the address for its server ID before other requests use it. It asks
once per network, and again after a network change, a return to the foreground or a Mac waking up.
Requests share that question. An answer takes five seconds at most, and a change during the question
asks again, up to three questions in all. Restoring a session tries twice, for a sleeping server. If another server answers, or none does, they fail as they do for an
unreachable server, and the saved sign-in stays. `https` addresses are not asked. A server stays known
while the app runs, because a download can belong to a Plex server that is no longer selected. When two of
the user's servers were added at one address, either may answer.

- `URLSession.serverData(for:)` and `serverBytes(for:)` ask the gate, and follow a redirect on the
  same host, keeping `https`. Use them for every signed-in request. The playback proxy has the same redirect rule.
- Restoring a session, telling a server about a sign-out, starting a song, and starting, resuming or
  retrying a download ask the gate themselves. Video asks its server for a decision first, which covers it.
- Music waits the way a failed track waits for another address, so a pause or skip counts meanwhile. A
  download with resume data is paused with that data intact, and other downloads follow their usual retry rules.
- A transfer that iOS continues while the app is suspended, and a stream AVPlayer already opened, keep
  going without a new question.

Before a Jellyfin or Emby sign-in, PMSKit `MediaBrowserServerAddress` asks the entered address for the
server's public details. If the answer comes from another address, the app signs in there and saves it,
including a base path. It doesn't follow a redirect from `https` to `http`. If the address leads to
another host that doesn't answer as a media server, sign-in stops and names that host. A saved sign-in is never moved.
When its address leads to the same server on another host, the sign-in screen names the new address.

The app uses the token plex.tv issues for each server, or the account token on a server the account owns.

Plex browse requests go through `AppModel.sendPlexBrowse`. It fails after 20 seconds without any data
instead of 60, and repeats a request once if the server moved. Download planning and lists the server
must assemble first (a whole show, a discography, random tracks) keep 60 seconds. Playback, downloads and server jobs call
`PlexClient` directly and keep their own limits.

Token-free identities serve two different purposes:

- a stable server/user key scopes persisted preferences such as library visibility;
- a revisioned browse-session key invalidates navigation, search, paging, and music
  queues after a backend, server, user, or authentication-session change.

Online navigation is session-scoped. The Offline library is deliberately
cross-backend: its records carry their backend identity and remain available when the
active browse backend changes.

## App/PMSKit boundary

The dominant boundary keeps app-lifecycle effects in the app target:

- SwiftUI observation, navigation, presentation, and target lifecycle;
- Keychain and UserDefaults access;
- live `URLSession` execution and background-session delegates;
- app-owned file mutation, offline-index persistence, and filesystem orchestration;
- `AVPlayer`, audio sessions, Picture in Picture, Now Playing, RealityKit, and live
  GroupActivities/AVPlayerPlaybackCoordinator attachment;
- MetricKit, Spotlight, App Intents, and share/export UI.

PMSKit primarily owns behavior that can be expressed as input-to-output decisions:

- Plex, Jellyfin, and Emby request construction and response decoding;
- shared media and offline models;
- playback, download, retry, paging, routing, redaction, and SharePlay identity/readiness
  policies;
- state-machine decisions that can be exercised by `swift test`.

There are deliberate package-side exceptions. They include the MediaBrowser
`URLSession` request executor, the reusable loopback HLS proxy and upstream connection
machinery in `PMSKit/Sources/PMSKit/MediaSession/`, the locked diagnostic ring buffer, and
the shared protected-file writes in
`PMSKit/Sources/PMSKit/Security/CredentialArtifactStorage.swift`.
These types keep framework effects behind narrow, injectable/testable APIs; they do not
move SwiftUI, AVPlayer ownership, background-session delegation, or app persistence into
the package. The app still owns background-session delegates and most live URLSession
work; “all live URLSession execution lives in the app” is not true.

The boundary is not a mandate to erase backend differences. Plex has native hub,
optimizer, and music behavior; Jellyfin and Emby share MediaBrowser-shaped providers
where their APIs genuinely align, while their authentication, playback, and download
details remain explicit.

## Browse, search, and music

- Pure Plex hubs, search, and metadata requests are built by `PlexBrowseRequest` in PMSKit.
  Video-library section pages, filters, and sorts use `PlexLibraryBrowseRequest`.
  `PlexBrowseService` calls both request builders directly, pins one
  immutable backend session and client identity, retains transport isolation through the shared
  `PlexClient`, and moves response decoding and normalization off the main actor before returning
  completed values to its MainActor callers.
- Unified `Labstream/Shared/Backend/MediaBrowserBrowseService.swift` is the MainActor Jellyfin/Emby
  browse and playback facade, with `JellyfinBrowseService` and `EmbyBrowseService` under
  `Labstream/Shared/Backend/Jellyfin/` and `Labstream/Shared/Backend/Emby/` as thin typed
  compatibility facades over it. It snapshots an immutable authenticated context and transport into
  the Sendable browse-only `MediaBrowserBrowseCore`, which executes browse requests, decodes JSON,
  and maps DTOs off the main actor, returning only completed values to UI owners.
- Backend-neutral paging models live in `Labstream/Shared/Backend/Paging/`. The grouped,
  deduplicated search-result model lives in
  `PMSKit/Sources/PMSKit/Search/SearchResults.swift`, while `Labstream/Shared/UI/SearchView.swift`
  executes the active backend search, renders the sections, and routes music versus standard
  results. MediaBrowser search and video/music A-Z probes reuse one ordered bounded fan-out
  primitive with a four-request ceiling; search remains fail-fast while letter-probe failures
  continue to degrade individually.
- Sparse library pages use one model-owned flight per page: exact-page callers join, each waiter
  can cancel independently, last-waiter/reset cancellation retires the work, and stale completions
  cannot publish. Movie-version collapse keeps stable first-seen groups and updates only the dense
  projection positions touched by each arriving page. Long playlists use a separate positional
  paging model so duplicate tracks and native server order survive page boundaries; page zero can
  render early, but Play and queue actions wait for the complete list.
- `LibraryCatalogLoader` is the behavior-neutral native section/view enumeration seam.
  `LibraryCatalogRepository`, owned once by `AppRuntime`, caches and joins reads only for an exact
  backend plus opaque authenticated authority. It evicts failed loads, serializes force refresh,
  and rejects stale queued/completed work. Libraries, Home, Search, Music, the Mac sidebar,
  visibility editing, system entries, and Watch Together consume this shared enumeration; their
  visibility, ordering, destination, query, and presentation policies remain outside it.
- Plex Home remains its native server-composed `/hubs` response. Jellyfin/Emby Home executes one
  duplicate-safe canonical rail plan under a four-request ceiling, publishes successful rails as
  each request completes, preserves empty/successful results across partial failure, and performs
  one failed-key-only retry. Exact authority, generation, and attempt fences reject late results;
  only a complete non-degraded snapshot becomes the pinned loaded identity.
- `MusicProvider` is the backend-neutral music boundary. Plex supplies richer native
  artist metadata; Jellyfin and Emby share `MediaBrowserMusicProvider`.
- `MusicPlayerController` survives navigation. Its queue is tied to the browse-session
  identity so stale media IDs are never resolved against a different server.

`AppModel` also vends an exact `AuthenticatedBrowseSessionContext` for catalog and metadata
repositories. It carries an opaque process-local authority generation alongside the immutable
backend session and client identity; server, user, credential, or client-identity replacement
mints a new authority without placing credentials or raw server identity in cache keys.

`AppModel` owns one `ShowEpisodeRepository`, which keeps the full episode lists behind the show
page's Resume and Apple TV's Previous/Next (#690). It keeps at most 8 shows and 5,000 episodes, for
at most five minutes, and shares a request between callers. A new authority (sign-out, or a server or
account change) removes that backend's lists. A Plex server that only moves to another address keeps them. Every watched change, video progress report and Jellyfin
download keepalive from this app goes through `WatchStateRevision`, which makes all kept lists
unusable. So lists are not reused while a video plays in another window. A page waits up to two seconds
for such requests to finish before it asks, and asks once more if one was sent meanwhile. The app keeps the full list because the servers' own answers differ
from its choices: Jellyfin's neighbors include Specials, Emby ignores `AdjacentTo` and suggests nothing
for an unwatched show, and Plex has no request for neighbors.

`MetadataRepository` keys item reads by backend, opaque authority, and item identifier. Display
reads reuse a value for ten seconds, then may paint it stale for up to sixty seconds while one
repository-owned refresh runs. Authoritative reads ignore completed cache values, although they
may join the exact current native read. Provenance and repository admission prevent reused, stale,
expired, locally watched-patched, or superseded values from authorizing Play, Download, or watched
mutation; an exact fresh native Detail value can therefore support immediate Play without a second
read. A successful watched mutation patches only the exact presentation entry and never upgrades
its authority. At most 64 values are kept, and expired ones are dropped when another arrives. A
watched change is kept only while a read that began before it is still being delivered, so neither
limit can lose one.

Browse calls, playback decisions, HLS prewarming, progress reports and download control calls use
`ServerSession.shared`, so they also share connections. It keeps no responses, and keeps cookies and
credentials only in memory, while `URLSession.shared` saves requests, tokens included, in the app's
web cache on disk (#609). The first launch of a version with this session clears that cache. Sign-in,
recovery, artwork, side assets, the media proxy and download transfers have their own sessions.

`AppRuntime` also owns one `ArtworkPipeline`. `MediaArtwork` keeps authenticated requests private
behind token-free descriptors keyed by backend, opaque authority, purpose, source digest, and
requested pixels; local descriptors replace auth authority with an opaque persisted owner plus
monotonic poster generation. The actor core joins exact requests, gives each waiter independent
cancellation, schedules at most four active loads per canonical origin with priority, downsamples
and eagerly decodes through ImageIO off the main actor, and bounds compressed, decoded, and
definitive-4xx negative caches by cost. The decoded cache keeps only pixels. The player's
`AVPlayerItem` artwork asks for the original bytes, which come from the compressed cache or a new
load. An image whose bytes are already in memory decodes in its own four slots, so it never waits for
downloads. The ephemeral remote transport disables URL cache, cookies, and credential storage.
`PosterImage`, music/video system Now Playing (including visionOS scoped
metadata), `AVPlayerItem` external metadata, offline rows, and offline player artwork all use this
pipeline; native framework bridges receive only completed `DecodedImage` or original encoded bytes.
Asynchronous success and terminal-failure publication is fenced by the exact descriptor, pipeline
instance, and owning playback/view generation rather than cancellation alone. Settings clears
positive and negative memory state on that same app-lifetime pipeline and advances its epoch so
pre-clear work cannot repopulate those caches. Process memory pressure drops only the decoded
bitmaps; compressed bytes stay, so returning artwork whose bytes are still cached re-decodes
locally without a refetch.
Persisted offline
`posterGeneration` changes on publish, replacement, and clear so a same-path, same-byte-count
replacement cannot reuse stale pixels. One reference-counted app-lifetime shimmer clock serves all
visible placeholders in the main UI and visionOS Custom Cinema ImmersiveSpace, while Reduce Motion
starts no animation work. A skeleton leases the clock only after a short delay, so cache hits and
fast loads never animate, and decorative blurred backdrop washes never shimmer.

AVKit-hosted chapter stills remain request-backed because their independent hosting environment
does not inject the pipeline or an exact pixel contract. BIF and sprite-sheet providers, Emby
generated per-position frames, Emby online/offline chapter fallback, and the player nearest-frame
cache remain provider-scoped time-indexed exceptions rather than `ArtworkPipeline` consumers.
Authenticated requests use the nonpersistent side-asset transport, and their leaf caches are
memory-only and bounded by both byte cost and entry count. Sprite sheets and final scrub previews
cross a detached, eager ImageIO decode boundary before provider or MainActor cache publication; one
BIF backing payload is retained, safe offline files are mapped, and normal seek lookup copies only
the selected frame; the source-compatible `frames` accessor materializes all payloads only when
explicitly read. Largest-real-BIF and tile-sheet peak-RSS measurement is not a current release
gate; the caches remain bounded by the policies described above.
Their `DecodedImage` conversion is not shared-pipeline migration. Downloaded poster/chapter/BIF/subtitle
payloads are validated before promotion: `DownloadSideAssetService.validate` decodes and structurally
checks each payload kind ahead of the atomic staging write.

## Video playback and theater surfaces

Three input lanes converge on one `PlaybackController` and its shared item observation,
transport state, diagnostics, seek UI, and chrome, while source negotiation, reopen,
progress, and server cleanup remain lane-specific:

1. Plex streaming resolved by the controller's Plex path;
2. an already-negotiated Jellyfin or Emby remote stream with reopen/progress/cleanup
   callbacks;
3. a local downloaded file.

`PlaybackController` owns the `AVPlayer`; `CustomPlayerView` and the Cinema attachment own
their `AVPlayerLayer` presenters, with `CustomPlayerChrome` as the only shipping video chrome.
There is no selectable native `AVPlayerViewController` path. iOS/iPadOS and macOS platform
coordinators use the process-wide music/video system-media lease, while visionOS video uses a
controller-scoped `MPNowPlayingSession` and routes its commands directly back to the controller.
See [Playback architecture](PLAYBACK-ARCHITECTURE.md) for lifecycle and cleanup invariants.

The visionOS **Custom Cinema** immersive space is the user-visible app-owned Cinema
path and reuses the same controller and chrome.

## Downloads and offline ownership

Downloads have separate policy, orchestration, transport, persistence and presentation owners:

- **Lifecycle and admission:** PMSKit's lifecycle/history model and pure reducer are the authority
  for transitions. Admission policy plus the manager-owned coordinator supervise starts across
  every entry point, counting static, server-prep and live-forward lanes and waiting with backoff.
- **Backend preparation:** backend manager adapters retain Plex optimize and Emby Convert runners.
  Jellyfin/Emby share PlaybackInfo negotiation and first-container-token policy; source/audio
  authority and backend wire profiles remain explicit. Keepalive owns exact-attempt transfers,
  with independent credential-generation fencing.
- **Transport and wakes:** the session owns range trains, forward streams and finalization. The
  registry records OS handler receipt before MainActor registration. Wake budgets and identified
  operations bound the entire completion interval, including persistence; timeout retains recovery
  authority and physical-worker leases.
- **Store and cleanup:** the store owns the v5 index and attempt admission. Typed async submission
  and resolution distinguish accepted work from committed work. Off-lock filesystem observations
  revalidate ownership/generation; path leases exclude actual writers and removers. Artifact queues
  and the independent durable cleanup journal preserve local and server obligations through crash,
  deletion and upgrade. Only the cleanup runner executes journaled server work.
- **Offline launch and UI:** one factory supplies both Detail and Offline with an immutable local
  launch after orientation. Exact-attempt/session sinks separate actual-playing verification from
  coalesced position saves. Derived availability scans run off-main at lifecycle boundaries.
  Shared row presentation/content gives mobile, visionOS and Mac the same lifecycle semantics.

```mermaid
flowchart TD
  accTitle: Download authority and execution
  accDescr: User and recovery requests enter one admission coordinator. Backend preparation hands off to transport. The reducer and async store preserve exact-attempt state; independent cleanup intents go to a runner. Terminal publication refreshes availability and both local player launch surfaces use one factory and event sink.
  Requests[Tap, season, resume, retry and recovery] --> Admission[Admission policy and coordinator]
  Admission --> Backend[Backend preparation and shared MediaBrowser negotiation]
  Backend --> Transport[Range train or forward stream]
  Transport --> Finalize[Capture, fixup, validate and publish]
  Admission --> State[Lifecycle reducer and attempt history]
  Transport --> State
  Finalize --> State
  State --> Store[Async store and artifact queue]
  Store --> Files[Leased physical file work]
  Store --> Cleanup[Independent durable cleanup journal]
  Cleanup --> Runner[Claim-checked cleanup runner]
  Finalize --> Availability[Off-main playable availability]
  Availability --> Surfaces[Detail and Offline library]
  Surfaces --> Factory[Exact-attempt local launch factory]
  Factory --> Player[Local player and bound event sink]
  Player --> Store
  Transport --> Wake[Receipt-based wake budget and exact handler release]
  Store --> Wake
```

The reducer decides transitions; it does not perform filesystem or network I/O. Submission alone
never authorizes dependent work: callers await bounded commit proof and recheck exact attempt,
source and action generation. Cleanup authority survives row removal independently. Local playback
uses metadata-owned assets without server requests and verifies eligible warnings only after actual
playing; known truncation stays visible. File-by-file ownership is in the
[download code map](CODE-MAP.md#download-subsystem-file-guide).

Device builds use a background URLSession that can relaunch the app. Simulator builds
normally substitute a foreground session because the visionOS simulator background
daemon is unreliable. Every downloads-capable platform uses the same static-range planner: known totals use
the bounded closed-segment train, while unknown totals retain one open-ended request from
the attempt-owned durable checkpoint.

Download startup installs every session callback and registers the dormant session with the
background-completion registry before transport activation can submit work. For a healthy current
store only, initial transport submission crosses one bounded MainActor turn; that task retains the
manager until submission, and an explicit retry before the turn cancels the deferred edge and owns
the sole immediate submission rather than overtaking it. Unsupported, unreadable, or malformed
recovery does not enter that deferred edge: unsupported schemas retain their explicit reset path,
while unreadable indexes and malformed current ownership remain fail-closed. This is critical-path
scheduling of the existing app-owned transport, not removal of transport work or any persistence,
recovery, or background-completion durability.

## System integration and diagnostics

`SystemEntryRouter` bridges App Intents, Spotlight, Cinema exit, and SharePlay launches that
have already been resolved on the participant's device back into SwiftUI navigation.
Identifier-based system entries are backend/server scoped and refetch authoritative metadata
before navigation; SharePlay routing carries the participant-locally resolved item. Music
is intentionally excluded from the current system-video surface. Spotlight indexing is
best-effort and index-as-you-browse rather than a full-library crawl. The cross-device SharePlay
privacy and authenticated local-resolution boundary is canonical in
[System integration](SYSTEM-INTEGRATION.md#shareplay-watch-together).

Structured app diagnostic event logging is local, bounded, redacted, and opt-in. On non-tvOS
products, MetricKit is a separate passive crash/hang channel: it keeps at most five redacted
summaries, uploads nothing automatically, and includes them only in a user-generated feedback
report. Performance signposts are live in Debug and PerformanceAudit builds and compile to no-op
implementations in Release. `RuntimeLifecycleCoordinator` consumes the existing aggregate-scene
500 ms handoff grace and emits typed active/inactive recovery reasons; best-effort diagnostic
flushing happens only on genuine aggregate inactivity.

## Documentation rule

Published docs describe current behavior; internal lanes stay out of public navigation. See
[Documentation information architecture](CONTRIBUTING.md#documentation-information-architecture).
