# Backends

Labstream supports Plex, Jellyfin, and Emby. Each backend has its own auth, browse,
playback, progress, and download details. The app shares canonical presentation models and
small policy seams where behavior is genuinely identical, while keeping wire behavior explicit.

```mermaid
flowchart TD
  accTitle: Plex and MediaBrowser backend boundaries
  accDescr: Shared app screens select the Plex request family or the unified MediaBrowser browse and playback service. MediaBrowser DTOs, browse core, library and playback helpers, and download negotiation are shared, while authentication, device profiles, stream URL rules, download routes, and cleanup wire behavior remain backend-specific.
  UI[Shared browse, detail, search, and music UI] --> Select{Active backend session}
  Select --> Plex[Plex services and request family]
  Select --> MBS[MediaBrowserBrowseService]
  MBS --> Shared[MediaBrowser DTOs, browse core, library/playback helpers, and policies]
  Shared --> Negotiate[Shared download negotiation boundary]
  Negotiate --> JFWire[Jellyfin-specific auth, playback profiles, and downloads]
  Shared --> EmbyWire[Emby-specific auth, playback profiles, and downloads]
  Negotiate --> EmbyWire
  Plex --> Canonical[Canonical presentation models]
  JFWire --> Canonical
  EmbyWire --> Canonical
  Canonical --> UI
```

The diagram separates shared decisions from backend-native requests. The browse core remains
browse-only; download negotiation is its own boundary. Shared UI never grants an active backend
permission to reinterpret a persisted download owned by another server session.

## Backend comparison

| Area | Plex | Jellyfin | Emby |
| --- | --- | --- | --- |
| Sign-in | Plex PIN/OAuth and server discovery. | Server URL plus username/password or Quick Connect. | Emby Connect PIN or manual server URL plus username/password. |
| Auth material | Plex account token and selected-server token/resource. | Server URL, access token, user ID, server ID. | Server URL, access token, user ID, server ID. |
| Credential sync | Account token may sync across canonical Keychain-backed installs via iCloud Keychain (shared sign-in). | Device-local; per-device sign-in. | Device-local; per-device sign-in. |
| Browse | Plex library APIs. | MediaBrowser item APIs. | MediaBrowser-family item APIs with Emby-specific differences. |
| Playback | Universal-transcode HLS decisions and direct/copy/transcode routes. | PlaybackInfo, resolved stream URLs, session progress, and active-encoding cleanup. | PlaybackInfo, resolved stream URLs, session progress, and separate active-encoding cleanup. |
| Downloads | Direct originals, existing server versions, and server-rendered compatible copies. | Static original/range transfers or server-selected stream outputs. | Direct static, prepared static, compatible remux, or convert-then-static lanes. |
| Music | Plex music provider. | MediaBrowser music provider. | MediaBrowser music provider. |
| Skip Intro/Credits | Intro and credits ranges from Plex markers. | Not supported; markers/media segments are not mapped. | Not supported; markers are not mapped. |
| Up Next autoplay | Next episode from the Plex play queue, when streaming. | Not supported; the settings are hidden. | Not supported; the settings are hidden. |
| Burn Subtitles setting | Applied when a stream starts. | Not used; the setting is hidden. | Not used; the setting is hidden. |
| Scrub previews | BIF index (online and offline). | Trickplay tile sheets (online and offline). | `ThumbnailSet` BIF, then per-position images, then chapter images. |

Only the Plex account token may sync across canonical Keychain-backed installs; Jellyfin/Emby tokens are deliberately device-local
because those servers bind the token to the device id used at sign-in. See
[Persistence](PERSISTENCE.md#icloud-keychain-sync) for the full rationale. Per-worktree Mac development
identities use isolated credential storage instead of this canonical sync path.

Jellyfin and Emby username/password sign-in report HTTP 401 as an invalid username or password,
and HTTP 403 as an account the server refuses (for example disabled or locked out, or not allowed
remote access). Saved-session restore keeps the same split: only a 401 retires a saved credential,
and neither status opens the Offline launch surface. The full restore outcome table is in
[Downloads and offline playback](DOWNLOADS-OFFLINE.md).

## Download negotiation and lifecycle

The app's shared MediaBrowser download negotiator handles PlaybackInfo transport, HTTP validation,
decode and typed verdicts. Jellyfin and Emby keep their own request profiles and route decisions.
Captured owning sessions, exact media-source IDs and selected audio are rechecked after awaits;
a disappeared requested source fails closed instead of selecting another edition. PlaybackInfo
source size feeds the shared storage policy. One container policy uses the first comma-separated
token, trimmed and lowercased, consistently for Original eligibility, static requests and destination
extensions; a persisted static retry extension remains stable across seed replacement.

Emby can answer one request with HTTP 500 because the app dropped another (#709). An Emby download
therefore sends `PlaybackInfo` once more after a 500, and only a 500, if the attempt still owns its
row and the account hasn't changed. Convert does the same for the item's versions before a job
exists, and for the two job lists it checks before creating or recovering a job. Convert's create,
delete and item refresh requests are sent once: Emby can answer 500 to a create and still have made
the job. The job status and finished-copy checks already ask again on their next round. Jellyfin did
not show this and is asked once. The download sheet's own `PlaybackInfo` reads are repeated the
same way, but not the item refresh between them. Diagnostics record `downloads.emby_read_repeated`
for the download and Convert.

Emby Convert keeps original text-subtitle source identity independently of its output media source.
Fresh conversion, existing-version reuse, relaunch and retry preserve that optional v5 metadata.
Media/BIF use the output; text repair resolves the proven original by ID, never a synthetic media
index or reordered array position. Ambiguous historical rows retain playable media and cached
sidecars with repair skipped.

One keepalive lifecycle owns each backend/exact-attempt transfer and its credential generation.
It starts only for a tracked transfer, skips the first untracked tick and stops after a second;
Pause, Delete, completion and sign-out revoke that ownership. Stale suspended work cannot publish
under a replacement session. Emby remains Ping-only. Jellyfin retains fixed-zero Playing/Progress
as interim containment: Ping-only D3 A/B is blocked, so watch-state neutrality is **not** established.
Server teardown is durable cleanup work and is distinct from keeping an active transfer alive.

Plex remains a separate optimizer/static path. Keep `X-Plex-Client-Profile-Name=Generic` exactly;
the explicit extra profile augments it and does not replace the built-in profile name. Downloads
neither changes that streaming invariant nor makes a cross-backend live-acceptance claim.

## Canonical models and MediaBrowser sharing

The app-facing library model is historically Plex-shaped. `MediaItem`, `Media`, `Part`,
`Stream`, `Chapter`, and related types live in
`PMSKit/Sources/PMSKit/Models/Library.swift`; this does not
mean Jellyfin and Emby use Plex on the wire. Their shared `MediaBrowserBaseItemDto` graph
decodes the forked MediaBrowser API and maps into those canonical types with
`toMediaItem()`. A phantom backend flavor changes only the synthetic reference scheme
(`jellyfin://` or `emby://`), and public backend DTO names are type aliases over the shared
generic implementation.

The MediaBrowser layer currently shares:

- the common Jellyfin/Emby item, media-source, stream, chapter, person, and user-data DTOs;
- URL normalization, base-path preservation, and same-origin checks before credentials are
  attached to a backend-provided absolute URL;
- authorization-header quoting, browse field lists, and the small path/query-name dialect;
- request execution, shared library and playback helpers (`MediaBrowserLibrary`,
  `MediaBrowserPlayback`), poster/chapter reference handling, library visibility/grid policy,
  playback quality math, progress-event mapping, and neutral playback-result carriers.

`MediaBrowserBrowseService` handles Jellyfin and Emby browse and playback requests.
On the main actor it copies credentials, client identity and transport configuration
into the Sendable browse-only `MediaBrowserBrowseCore`, which performs browse request execution,
JSON decoding, and DTO mapping off the main actor. The browse core does not own PlaybackInfo,
device profiles, active-encoding cleanup, authentication, or downloads.
Per-library MediaBrowser search and video/music alphabet probes use the app's shared ordered
bounded fan-out with at most four active requests. Search remains all-or-error; individual failed
alphabet probes remain omitted/zero-degraded rather than sinking the listing.

Emby browse reads are sent once more after an HTTP 500, and only a 500, because Emby can fail one
request when the app drops another (#709). This happens in one place, below every screen, so a
screen must not add its own repeat. Home already asks again for a failed rail and turns the shared
repeat off. `MediaBrowserRequestExecutor.isRead` decides what may be repeated: any GET, and the
`PlaybackInfo` POST. Watched state, playback reports, encoder stops and conversions are sent once.
Jellyfin did not show this and is asked once. Diagnostics record `browse.emby_read_repeated`.
On the fixture server about 1 in 50 repeats failed the same way, also after a 100 ms pause, so a
stray error can still reach the screen, but rarely.

`LibraryCatalogLoader` maps one native Plex section or Jellyfin/Emby view enumeration into ordered
descriptors. The app-lifetime `LibraryCatalogRepository` caches and coalesces only within the exact
backend plus opaque authenticated authority; failures are retryable, force refresh is serialized,
and stale authority work cannot publish or start after replacement. Libraries, Home, Search, Music,
the Mac sidebar, visibility editing, system-entry matching, and Watch Together share that native
enumeration, but their query, visibility, ordering, Home-rail, and destination policies remain
outside the repository.

Jellyfin/Emby Home is not a single combined backend endpoint. One canonical plan schedules resume,
next-up, and per-library latest requests under a four-request ceiling, publishes available rails
progressively in stable plan order, and performs one failed-key-only retry without refetching
successful or empty-success rails. Plex Home remains the native server-composed `/hubs` path.

All three backends page playlist entries through their native range parameters. The app's
positional playlist model appends rows without sorting or identifier de-duplication, so a repeated
track and server order survive page boundaries. Reported totals, clamped server pages, retry,
cancellation, and authority replacement decide when the list is complete; queue actions remain
disabled until then.

Jellyfin/Emby field selection uses intent-bearing metadata profiles for grid, search, Home,
playlist, generic item hydration, related media, and Music. They are currently byte-identical
aliases of the established grid/full field contracts; separate routing exists so later measured
trimming cannot silently change an unrelated surface.

It is not a complete backend service. `JellyfinLibrary` and `EmbyLibrary` are thin typed
forwarding facades over `MediaBrowserLibrary`, while `JellyfinPlayback` and `EmbyPlayback` retain
backend-native PlaybackInfo bodies, device profiles, stream URL rules, server capabilities, and
download specifics atop `MediaBrowserPlayback` before publishing the shared
`MediaBrowserPlaybackOpenResult` carrier. Their path spelling, query casing, auth headers,
PlaybackInfo bodies, stream URL rules, server capabilities, and download guarantees remain
distinct. In particular:

- Jellyfin uses the `MediaBrowser` authorization scheme and offers Quick Connect and
  trick-play tile playlists.
- Emby uses the `Emby` authorization scheme, also sends `X-Emby-Token`, requires its own
  user-id/PlaybackInfo conventions, supports Emby Connect, and has persistent Convert jobs.
- A user-entered MediaBrowser base path such as `/emby` is part of server identity and must
  survive normalization and relative-stream URL resolution.

Plex remains a separate request family. Hubs, search, and metadata builders live in
`PlexBrowseRequest`; video-library section pages, filters, and sorts live in
`PlexLibraryBrowseRequest`. The app's `PlexBrowseService` pins an immutable Plex session and owns
browse execution. Its transport callback retains the existing MainActor isolation, while a
Sendable executor performs JSON decoding and response normalization off the main actor with
cancellation fences. Other Plex request descriptors, canonical response DTOs,
timeline, optimizer, and universal-transcode APIs remain spread across the root PMSKit
folders rather than a `Plex/` directory.

Home video shelves all use 2:3 portrait cards — movie, show, episode-only (On Deck), and mixed
(Continue Watching) shelves alike — independently of individual source-image aspects and of
which item sorts first. Episodes show season, then show, Primary posters and fall back to a
cropped episode still only when no poster exists; stills remain on season detail and search. Images
are requested at their source aspect when known and cropped with aspect-preserving fill into
the shelf frame; they are not stretched. Each shelf reserves its artwork and scaled caption
height before lazy horizontal realization, so mixed artwork and missing years cannot overlap
its own or the following header. Music/photo shelves retain their existing presentation.

The expanded View All artwork policy remains separate: synthetic season/series Primary sources
can use portrait presentation, while Thumb/Backdrop fallbacks retain landscape presentation.
Search, library/detail cards, and playback keep their existing artwork and video aspect rules.

## Package boundary

PMSKit is primarily the testable model/request/policy layer. The app owns SwiftUI,
AVFoundation, Keychain calls, background `URLSession` delegates, durable download-store
mutation, and file orchestration. Do not describe PMSKit as completely side-effect free,
however: it also contains the MediaBrowser request executor, the Apple-only loopback
`MediaSessionProxy` actor, the locked diagnostic ring buffer, and hardened credential-artifact
file writes. These are narrow infrastructure exceptions, not backend coordinators.

## Abstraction rule

Do not introduce a broad “one backend protocol” unless the behavior is truly identical. Plex, Jellyfin, and Emby differ in auth, request shape, stream resolution, progress reporting, cleanup, and download preparation.

What should be shared:

- canonical presentation models and pure policy helpers;
- small MediaBrowser-family helpers where Jellyfin and Emby genuinely overlap;
- UI concepts such as grids, detail screens, settings, and queues.

What should stay backend-specific:

- auth flows and token handling;
- stream URL construction and headers;
- server cleanup;
- download routing and server-prep behavior.
