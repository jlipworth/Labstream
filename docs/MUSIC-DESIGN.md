# Music architecture

Labstream implements a music surface for browsing and playing tracks from the active backend across
the visionOS, iOS/iPadOS, macOS, and tvOS targets. Shared source coverage is not proof that every
backend and platform has passed its hardware, TestFlight, or release-acceptance gates. Platform-wide
system-entry and media-publishing ownership remains in [System integration](SYSTEM-INTEGRATION.md);
this page records the music-specific behavior.

```mermaid
flowchart TD
  accTitle: Music browse, playback, and system-media boundaries
  accDescr: The music UI selects a provider for the current browse session. Plex has its own provider, while Jellyfin and Emby share one music provider and browse service. The selected tracks enter an app-lifetime queue and player, which resolves backend-authenticated streams and temporarily owns system Now Playing through a revocable lease.
  UI[Music UI for current browse session] --> Provider{MusicProvider selection}
  Provider --> Plex[PlexMusicProvider]
  Provider --> MediaBrowser[MediaBrowserMusicProvider]
  MediaBrowser --> Browse[MediaBrowserBrowseService]
  Plex --> Items[Canonical music MediaItems]
  Browse --> Items
  Items --> Queue[Browse-session-bound queue]
  Queue --> Player[App-lifetime MusicPlayerController]
  Player --> Resolver[MusicStreamResolver]
  Resolver --> AV[Authenticated AVPlayer item]
  Player --> Lease[SystemMediaSessionCoordinator music lease]
  Lease --> System[Now Playing and remote commands]
```

## Surface

The music UI is organized around familiar library pivots:

- home/discovery rails;
- artists;
- albums;
- playlists;
- artist, album, and playlist detail views, with per-track queue menus;
- queue and playback controls.

## Provider boundary

`MusicProvider` returns `MediaItem` values for every backend. Plex uses its native library and
hub APIs. `MediaBrowserMusicProvider` uses `MediaBrowserBrowseService` for Jellyfin and Emby.
It maps `MusicArtist` and `AlbumArtist` to `artist`, `MusicAlbum` to `album`, `Audio` to `track`
and `Playlist` to `playlist`.

The shared screen does not imply feature parity. Plex supplies richer artist shelves such
as popular tracks, categorized releases, appears-on, and similar artists. MediaBrowser
providers leave unsupported sections empty and use their `/Items`, album-artist, latest,
and playlist endpoints for the common artist/album/track/playlist surface.

Music library and playlist-section discovery consumes the app-lifetime
`LibraryCatalogRepository` rather than enumerating backend sections/views independently. The
repository shares only the exact authenticated catalog; each provider still owns which descriptors
are music-capable and how its artist, album, playlist, sort, and presentation policies work.

Playlist contents use `PlaylistPagingModel`, not the deduplicating rail model. Plex container
ranges and Jellyfin/Emby `StartIndex`/`Limit` ranges append positional rows in native server order,
including duplicate tracks across page boundaries. The first page renders progressively; Play,
Shuffle, per-row playback, and queue menus remain disabled until all reported positions have loaded,
and a failed next page can be retried without discarding the prefix.

## Playback and queue

`MusicPlayerController` owns one long-lived `AVQueuePlayer`, audio-session state, queue mutation,
shuffle/repeat traversal, failure auto-advance, and per-track observer cleanup. It receives
backend-resolved track URLs from `MusicStreamResolver`, then drives playback independently
from the video `PlaybackController`.

Up Next shows the remaining entries in the controller's playback order. Each entry
retains its queue index, including duplicate tracks in a playlist. Move Up and Move
Down only exchange upcoming songs. During shuffle they change the shuffled sequence
and leave the original list intact. Clear Queue keeps the current song, removes both
earlier and upcoming songs and discards pending Play Next and Add to Queue results.
Removing the last playing song can leave earlier tracks in the queue. On Apple TV
the Queue shortcut remains available to play or clear those tracks.

Shuffle Library reserves its place before the Plex request starts. A later explicit
track selection, Stop, video playback or a backend change supersedes that request.
Restarting the current song leaves the request intact.

On iPhone and iPad, each Now Playing transport button has its own tap area of at least
44 × 44 pt. Active Shuffle and Repeat use a dark symbol on an amber circle. The current
track uses a darker amber on light backgrounds so the title and waveform stay legible.

A scrub captures the playback generation when the drag begins. If the track changes
before release, the new track keeps its own playhead. On Apple TV, separate ten-second
buttons beside the progress bar seek within a song. Moving between buttons leaves
the position alone. See [TV remote controls](TVOS.md#deterministic-fixtures).

Just after `play()` on a new song, `AVPlayer.timeControlStatus` can say paused for up to about
75 ms while `rate` stays 1 and the song starts anyway (#782, measured on macOS). The controller
therefore treats music as paused only when the status is paused and `rate` is 0, and reads both
when it applies a change. A call uses the same rule to decide whether music resumes afterwards.
A pause by the listener, before or during the call, keeps music paused.

A song that can't play is skipped and the next one starts. If music is paused by the listener, a
call or disconnected headphones, the failed song stays current instead and nothing starts. Play, or
the end of the call, tries it again and skips it if it still fails.

### Preparing the next song

`MusicItemQueue` gives the player the current item and, for its last ten seconds, the next
one. The player then starts that song by itself. The controller catches up from the
`currentItem` change: it sends the final reports for the finished song with its own length
as the position, then moves the queue position, observers and reporter to the new one.
Every transport and queue action catches up first. `NextTrackPreparation` in PMSKit decides:

- Prepare only while audio is advancing and the current song has fully downloaded, so the
  current song keeps the connection to itself. Slow connections and songs still downloading
  keep the old behavior, a gap.
- Throw the item away on pause, video, stop, a session change, a seek back beyond the last
  15 seconds or when queue, shuffle or repeat changes name another song. A changed quality
  limit also counts as another song.
- A prepared song that fails is dropped. It loads again on its turn, where the error is shown
  and the song is skipped. Repeat one prepares nothing.

Throwing an item away cancels its requests and stops its conversion. The
`music.track_started` diagnostic says whether a song was prepared and whether the player
moved on by itself.

The system Now Playing image stays when the next song uses the same image or belongs to the
same album.

### Conversions on Jellyfin and Emby

With a streaming quality limit below the song's bit rate, the server converts the song.
`MusicStreamResolver` puts a new `PlaySessionId` in the address for each song start. Emby
rejects every segment without one, and Jellyfin could otherwise tell conversions apart only
by device. `MusicPlaySession` keeps the ID together with the server and account it started on.

`MusicItemQueue` holds the session of the current and the prepared item. Whenever one of them
leaves, it cancels the item's requests and then sends `DELETE Videos/ActiveEncodings` for that
session alone. This runs in its own task and never delays the player. It goes to the original
server and account, but fails if a sign-out has already revoked the token. The server then
ends the idle conversion itself. The app cannot see whether a song was converted, so it sends
the stop for every Jellyfin and Emby song. Both servers accept it when there is nothing to stop.

Pausing keeps the conversion, also when video takes over. Repeat one loads the song again on
Jellyfin and Emby, because a replay is a new start with a new session. On Plex it seeks back
in the same item. `music.conversion_stop_finished` records whether the server accepted a stop.

Track replacement advances `MusicPlaybackLifecycle` and rebinds player, item, and audio
session observers to that generation. Queued callbacks and artwork completions must still
match the current generation/request before they mutate state; observer removal alone does
not grant that authority.

Plex streams a direct part URL with its token in the URL. Jellyfin and Emby resolve their
audio endpoints and attach the required authorization headers to `AVURLAsset`; credentials
must not be copied into logs. The queue records the browse-session identity that created it
and refuses or clears stale actions after a backend/auth session change.

Video and music progress support are not currently symmetric. Video has a shared
MediaBrowser progress context that sends Jellyfin/Emby Playing/Progress/Stopped requests.
Music's per-track `TimelineReporter` is currently created only for Plex, using Plex timeline
and scrobble endpoints. Jellyfin/Emby music plays normally but does not yet report server
progress or scrobble; do not claim otherwise in backend or playback documentation.

## System integration

The controller acquires a music lease from the shared `SystemMediaSessionCoordinator`,
which publishes track metadata, artwork, duration, playhead, and rate to
`MPNowPlayingInfoCenter` and installs play/pause/next/previous/scrub handlers on
`MPRemoteCommandCenter`. On iOS/iPadOS and macOS, video temporarily takes that process-wide
lease; when video releases it, the coordinator restores the surviving music owner and
republishes its current state. visionOS video must not take this lease: it uses a
playback-scoped `MPNowPlayingSession` instead. Music still holds the process-wide lease on
visionOS; `pauseForVideo()` only parks music commands. tvOS does not publish video Now
Playing through either path. Artwork decode values cross the same immutable CGImage-backed
`DecodedImage` boundary as video; AppKit/UIKit conversion is confined to `MPMediaItemArtwork`
and other native framework bridges. In-app Now Playing artist/album navigation returns to
the Music tab. The current Spotlight and App Intent index deliberately excludes music items;
those surfaces remain video-only. On visionOS, Now Playing uses an app-owned player panel
and inert dimmed backdrop: its top-leading close control and a tap in the surround both
dismiss without stopping playback or activating the obscured browse UI; Stop remains a
distinct trailing playback action. For the complete platform ownership split, see [System
integration](SYSTEM-INTEGRATION.md#system-media-publishing).
