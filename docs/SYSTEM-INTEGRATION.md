# System integration

Labstream integrates with Apple system surfaces through one routing layer so external entry points
behave like normal in-app navigation. The implementation is shared by the visionOS and mobile
targets and reused by the Mac target where the platform surface is available;
end-to-end validation remains platform-specific. tvOS compiles the shared router and App Intents,
but Spotlight indexing and continuation are compiled out, SharePlay and Cinema are absent, and
video Now Playing is not published through the iOS/Mac lease or the visionOS
`MPNowPlayingSession` path.

```mermaid
flowchart TD
  accTitle: System entry routing
  accDescr: App Intents, Spotlight continuation, Cinema exits, and participant-locally resolved SharePlay items enter one router, which waits for app restore when necessary and then opens the normal browse, detail, or player route.
  Intent[App Intent] --> Router[SystemEntryRouter]
  Spotlight[Spotlight result] --> Router
  Cinema[Cinema exit] --> Router
  SharePlay[Locally resolved SharePlay item] --> Router
  Router --> Restore{App ready?}
  Restore -->|no| Queue[Queue route]
  Restore -->|yes| Navigate[Open browse/detail/player path]
  Queue --> Navigate
```

## Single-window routing

`SystemEntryRouter` is the app's central handoff point. It waits for restore/sign-in readiness when needed, then routes into the main browse window rather than opening separate navigation stacks. Its fallback restore calls `restoreSessionIfNoAuthorizationInProgress()` and keeps waiting if a user-facing login owns authorization, so a system entry cannot cancel or supersede that login. External media identifiers are resolved against the exact active authenticated authority only: suggestions share that authority's `LibraryCatalogRepository` enumeration and route-key Detail hydration uses an authoritative `MetadataRepository` read before navigation/autoplay. Plex, Jellyfin, and Emby entries never imply a cross-device or offline catalog.

## App Intents

App Intents expose selected Labstream actions and media entities to system surfaces. `LabstreamIntents.swift` ships `PlayMediaIntent` ("Play Media"), `OpenMediaIntent` ("Open Media"), and `ResumeContinueWatchingIntent` ("Continue Watching"). `LabstreamShortcuts` registers Siri phrases such as "Play <item> on Labstream", "Open <item> in Labstream", and "Resume Labstream"; parameterized phrases draw their vocabulary from the entity query's suggestions, refreshed through `updateAppShortcutParameters()` at launch (non-tvOS), when Home hubs load, and when the Settings media-suggestions toggle changes.

The system asks for suggestions several times during one launch. `SystemSuggestionRepository` lets calls that overlap, or follow within 10 seconds, share one server request on all three backends. The result belongs to the authenticated session that asked for it, so signing out or changing account or server drops it, and a request still running for the old session reports cancellation instead of its items. Stopping video playback also drops it. A failed or cancelled request throws, so it is never kept or shown as an empty list. "Continue Watching" does not use the shared result: someone asking to resume always gets the server's current answer.

Intent handlers should:

- avoid leaking server URLs, tokens, or private identifiers in logs, docs, and shared diagnostics;
- fail clearly when signed out or when the active backend cannot satisfy the request;
- keep suggestions/search scoped to the active backend and non-music video items;
- route through `SystemEntryRouter` instead of duplicating navigation logic.

## Spotlight

Spotlight indexing is user-controllable from Settings. Indexed content uses non-token, backend/server-scoped identifiers and is cleared when the user disables media suggestions, signs out, or switches backend. Treat searchable identifiers as private because they may include a server namespace and media item id.

Non-Plex Spotlight entries and backend-scoped App Intent IDs use the neutral
`ls1|backend|server|item` shape. Plex Spotlight deliberately retains its legacy
server-scoped `server|item` identifier for index compatibility. The router also accepts the
legacy `vp1` prefix from early mobile-preview builds so saved Shortcuts and other persisted
rows keep routing after upgrade; do not remove that alias without a separate migration plan.

## User activities

No separate `NSUserActivity` surface is currently registered. Spotlight continuation arrives
through `CSSearchableItemActionType` and uses the same router. If a future user-activity surface
is added, connect it to `SystemEntryRouter` rather than duplicating navigation logic.

## System media publishing

Video Now Playing content is built once as a platform-neutral `VideoNowPlayingSnapshot`: title,
episode/movie context, release year, duration, playhead, and rates. Native publication remains
deliberately split. iOS/iPadOS and macOS publish through the process-wide
`SystemMediaSessionCoordinator`, whose identity-guarded leases let video temporarily supersede
music and restore it safely. visionOS publishes through a playback-scoped `MPNowPlayingSession`
and attaches metadata to the active `AVPlayerItem`; it must not be routed through the global lease.

Both publishers use the same validated `VideoNowPlayingCommandPolicy` intents and shared artwork
boundary, but retain their existing platform command intervals and MediaPlayer key mappings. This
separation is an ownership requirement, not duplicated product policy: stale artwork and teardown
must remain generation/lease fenced, and native system-surface behavior still requires validation
on each physical platform.

Publication is event-driven rather than tied to the player chrome's 500 ms scrubber clock.
Controller events publish at session start, item replacement/readiness, play/pause and rate changes,
seek intent, restart, failure, end/advance, and stop. MediaPlayer extrapolates the playhead between
those authoritative elapsed-time/rate snapshots. The process-wide observer is token-fenced so a
late coordinator teardown cannot unregister a newer video owner; artwork completion retains its
independent lease/generation fence.

## SharePlay / Watch Together {#shareplay-watch-together}

Watch Together is currently a visionOS GroupActivity surface. Its app-generated cross-device
payload is intentionally not a backend playback descriptor: it contains a random activity id
plus a sanitized, allowlisted public-catalog identity and display label. The payload schema has
no dedicated fields for backend item/library ids, server URLs, credentials, filenames,
media-source ids, or play-session ids. Media-item payload construction rejects an unsafe display
title; unsafe optional display/comparable text and non-allowlisted or unsafe provider values are
omitted rather than transmitted. Readiness messages carry only the activity id and participant
state.

Each participant resolves the activity locally. `WatchTogetherMediaLookup` searches only that
participant's currently authenticated active online backend, reuses the exact-authority catalog
enumeration, attempts to hydrate candidate
metadata using their own credentials, and excludes offline downloads. Automatic PMSKit resolution
requires compatible logical identity and an exact rounded-timeline match. When automatic
resolution is absent or ambiguous, the UI offers only same-kind, timeline-compatible local
candidates for explicit selection instead of sending a server identifier between participants. A
payload that cannot produce a supported safe coordinator identity fails closed.

`WatchTogetherCoordinator` joins the GroupSession early enough to receive readiness messages and
present the join prompt. That message-level join is not consent to synchronize private local
playback: the coordinator does not bind a local `AVPlayer` until the participant has resolved and
launched the exact local item. The launch goes through `SystemEntryRouter.open`, so it uses the
normal authenticated navigation/player route rather than a parallel playback stack. The
coordinator is app-lifetime on visionOS; player attachment and Cinema continuity are described in
[Playback architecture](PLAYBACK-ARCHITECTURE.md#shareplay-on-visionos).

```mermaid
sequenceDiagram
  accTitle: SharePlay privacy and participant-local resolution
  accDescr: The initiator sends only an allowlisted public-catalog identity. Each participant searches the currently authenticated local backend with local credentials, resolves or explicitly selects a matching local item, reports readiness without identifiers, and opens that item through the normal router before attaching AVPlayer to the group session.
  participant I as Initiator
  participant G as GroupSession
  participant P as Participant coordinator
  participant B as Participant local backend
  participant R as SystemEntryRouter
  participant V as Local AVPlayer

  I->>G: sanitized public-catalog payload
  G-->>P: activity and readiness messages
  P->>B: authenticated local candidate lookup
  B-->>P: local MediaItem candidates
  P->>P: resolve exact timeline match or ask for local selection
  P->>G: ready, unable, or started status only
  G-->>P: start with ready participants
  P->>R: open exact locally resolved item
  R->>V: normal authenticated playback route
  P->>V: coordinate only after local launch consent
```

## Mac target

The Mac target routes external entries through the same `SystemEntryRouter` and adds native Mac
window/menu navigation and separate video/music system-media coordination. Those hooks are present
in source, but Shortcuts, Spotlight, media-key ownership, and real backend restore remain
platform-specific release-acceptance items rather than released guarantees. See the
[macOS target guide](MACOS.md).
