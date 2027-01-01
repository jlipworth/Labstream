# Playback architecture

Video playback is split by backend, then converges on one app-owned `PlaybackController`.
The controller owns its `AVPlayer`, progress reporting, diagnostics, seeking, recovery, and
teardown. Presenter views own the `AVPlayerLayer` instances that display that player:
`CustomPlayerView` hosts `PlayerLayerView` in a window, and the Cinema attachment hosts another
presenter for the same live controller. The retired `AVPlayerViewController` path is not part of
the current architecture.

Every controller is constructed from one typed `PlaybackSessionSource`: `.plex` carries Plex
server authority, `.mediaBrowser` carries the negotiated Jellyfin/Emby stream together with its
reopener, progress context, and cleanup callback, and `.offline` carries the local file and side
assets. The controller never infers its lane from independent optional URLs, tokens, or callbacks.

Each item replacement advances a playback generation. Observer callbacks, notifications,
timers, artwork/metadata loads, reconnect watchdogs, and other queued work capture that
generation and re-check it on the main actor through `PlaybackLifecycleCallbackSink` and
`VideoPlaybackLifecyclePolicy`. Removing an observer is cleanup, not proof that a callback
already queued for the old item was cancelled.

```mermaid
sequenceDiagram
  accTitle: Backend playback startup
  accDescr: Jellyfin and Emby negotiate a stream before constructing the playback controller. Plex and MediaBrowser lanes validate an available video-copy path for Original and ask before falling back to video encoding; explicit transcoded qualities authorize encoding. Each lane then loads one app-owned AVPlayer and retains lane-specific progress and cleanup.
  participant UI
  participant Backend
  participant PC as PlaybackController
  participant AV as AVPlayer
  participant Server

  alt Jellyfin or Emby
    UI->>Backend: initial PlaybackInfo negotiation
    Backend->>Server: authenticated PlaybackInfo request
    Server-->>Backend: stream URL + session metadata
    Backend-->>UI: negotiated remote stream + callbacks
    UI->>PC: construct with negotiated stream
    opt MediaBrowser Original HLS copy
      PC->>Server: validate explicit video-copy primary playlist
      opt copy unavailable or video transform required
        PC->>UI: ask before video encoding
        UI-->>PC: approve or decline
      end
    end
  else Plex Original (Direct Stream) copy
    UI->>PC: construct and start with item + session
    PC->>Server: directPlay=0, directStream=1 decision
    Server-->>PC: video-copy decision or encoding required
    opt encoding required or copy fails
      PC->>UI: ask for video-encoding consent
      UI-->>PC: approve or decline
    end
    PC->>AV: authorized start.m3u8 at copy or encode intent
  else Plex capped, HLS-max, burn, or DV-forced
    UI->>PC: construct and start with item + session
    PC->>Server: production decision and start.m3u8
    Server-->>PC: decision + stream URL
  end
  PC->>AV: create and replace player item
  PC->>Server: progress / heartbeat as needed
  PC->>Server: lane-specific cleanup on replacement or teardown
```

## Plex

Plex uses the universal HLS endpoint with distinct video-copy and video-encoding intent;
control-plane success is not a claim that live rendering or every platform has passed.

1. **Original (Direct Stream).** Negotiate with `directPlay=0` and
   `directStream=1`, and require an explicit video `copy`/`directplay` decision before
   fetching the media start. Container remux and audio conversion are allowed; this HLS
   route is not byte-for-byte original-file playback. The rejected literal `directPlay=1` HLS
   start is no longer the app's Original playback route.
   A resume tells Plex the position (`offset=`), prewarms the segment there and seeks the player
   item before attaching it, so the job never starts at the beginning (#678). If AVPlayer gives up
   on that start, the one automatic retry opens at 0 and seeks once the item is ready.
   An H.264 source asks for MPEG-TS segments first, because they start sooner on a slow
   connection; every other source, and every conversion, asks for fMP4 first
   ([why](DEVELOPMENT.md#playback)).
2. **Consent before video encoding.** An unknown/encoding decision, subtitle burn,
   Dolby Vision safety requirement, or failed copy rendition stops the previous job and
   offers a controller-owned choice. Decline starts no encoder. Approval is scoped to
   the current item and generation; stop and explicit quality changes clear it. Approved
   fallback disables Direct Stream and primes the saved resume offset. It is not a
   persistent preference or an automatic retry loop.
3. **Explicit capped / Maximum (Transcode).** These quality choices authorize encoding without
   a second prompt. Maximum (Transcode) disables Direct Stream rather than recreating the copy
   rendition. Capped/approved encoding retains `offset=` priming for deep resume.

For a single HDR variant on an SDR display, the bounded media-playlist selector can open
its same-origin child directly after master prewarming. It rejects alternate media tracks,
multiple variants, and cross-origin children, and never rewrites encoded color metadata.
At a limited quality or after approved conversion, an HDR source uses the same selector on every
display. Plex converts HDR without tone mapping when the server cannot tone-map: it sends 8-bit H.264
still marked PQ, and its master does not declare `VIDEO-RANGE`. AVPlayer rejects that master but plays
the media playlist, with color matching the copied HEVC in decoded SDR frames. This was measured with
HDR10 only. HLG, Dolby Vision and servers that tone-map use the same rule but are untested.
Actual HDR/SDR presentation and seek acceptance remain open; preparation alone is insufficient.

Automatic bitrate downshift still does not turn Original into an unapproved capped encode.
Transport activity can defer the stall watchdog for one additional normal interval, not
indefinitely. Genuine play/resume, pause, and teardown reset that waiting window.

The profile and quality parameters are load-bearing. `TranscodeRequest` uses the built-in
Plex profile name `Generic` plus explicit profile-extra directives. Unknown or missing
profile names can make PMS return HTTP 400, while the previously tried `Safari` profile
regressed high-bitrate 10-bit HEVC. Do not change these values casually.

Skip Intro and Skip Credits are Plex-only. `PlaybackController` derives skip ranges from the
item's Plex markers, re-deriving them after the full metadata fetch when the launching item was
a markerless listing copy. Only intro and credits markers with a valid start/end window become
ranges; commercial and other markers are excluded. The per-kind Disabled/Manual/Automatic
setting chooses between no button, a Skip button that seeks to the range end, and an automatic
seek to the range end. Jellyfin/Emby markers or media segments are not mapped, so titles from
those backends never show a Skip button. A Plex download keeps its markers and can play while
another backend is active; `SettingsOptionPolicy` therefore hides the skip settings only on
Apple TV, which has no downloads.

## Jellyfin

`DetailPlaybackLauncher` orchestrates Jellyfin's initial PlaybackInfo negotiation through
`MediaBrowserBrowseService` before `PlaybackController` is constructed. The controller receives the
resolved stream and callbacks as one typed MediaBrowser session for later reopens, progress, and
cleanup. The app adapts
the native open result to the neutral MediaBrowser carrier at the app boundary,
preserves required request headers, and reports `Sessions/Playing`,
`Sessions/Playing/Progress`, and `Sessions/Playing/Stopped` with the current play session,
media source, method, and absolute position ticks. A reopen that mints a new session must
replace that progress context. Each queued report captures the session, state, and position.
The serialized sender chooses the endpoint after the preceding response arrives. An accepted
start makes subsequent heartbeats progress reports for that session. A failed start leaves
the next heartbeat eligible to retry, and a stop always uses the stopped endpoint.

On all three backends, one viewing can hold several playback attempts. An attempt ends with one
final stop, sent when a failure is surfaced, when the item plays to its end, or on Close. Later
reports from that attempt are dropped. Reporting begins again when a stream loads after that
stop (Retry, or a quality change or server-side seek after the end), or when the viewer scrubs
back from the end and playback moves. The new attempt then sends its own progress and final stop.
Jellyfin and Emby add a play for every accepted start. Once an earlier attempt's start was
accepted, later attempts report progress, even in a new play session. So does a new session after a
quality change or server-side seek during the first attempt.

Jellyfin Original is now guarded before any media segment request: compatible H.264/HEVC
sources may use explicit `VideoCodec=copy` with fMP4 segments while audio is copied or
converted. The controller selects the validated same-origin primary copy child, not the
HDR master whose additional SDR variants can force a video encoder. Unknown decisions,
required video transforms, and unhandled alternate renditions stop and ask rather than
silently encoding or discarding a track. Maximum (Transcode) explicitly forces video encoding.
An approval travels only through the captured, current-session reopener; stale generations
cannot approve another playback request. These changes remain under live acceptance.

Jellyfin VOD playlists describe the full timeline, for both copy and encoded playback.
`StartTimeTicks` must not reach dynamic segment requests. Copy playback is not treated as
server-primed merely because it owns an FFmpeg audio/remux job.

Jellyfin converts from whichever segment is requested first, so a resumed or reopened stream
must ask for its target before anything else. The controller does two things (#380):

- It sets the start position on the `AVPlayerItem` before attaching it. Otherwise AVPlayer
  plays the opening first, and Jellyfin converts segment 0, discards that work and starts again.
  The client seek on readiness remains as the fallback.
- As the player attaches, it requests the target segment itself. AVPlayer asks for the
  `init` header and the target together, and when the header arrives first Jellyfin again starts
  from zero. To stay ahead of AVPlayer it reads the master and child playlists at once, deriving
  the child address and using it only when the master confirms it. Playback never waits for this
  request. It is skipped when the master has several variants, and cancelled whenever the player
  is detached.

  Jellyfin's child playlist has about 780 bytes for every segment, uncompressed, so a two-hour film
  needs 1.5 MB or more. AVPlayer reads it twice. The controller's own request stops early (#684).
  Jellyfin cuts a converted video into equal 3-second segments, so the first one is enough to work
  out the target's address. The time in that address decides where the conversion starts, so it must
  be exact. A copied video has segments of 6 seconds or more, cut at its keyframes, and for that
  the playlist is read as far as the target.

Jellyfin keeps a separate conversion for each user agent, so both requests must send the same
one. A different user agent converts the segment twice and is slower than not asking at all.

Jellyfin HLS reopens keep AVPlayer’s automatic waiting enabled with a 12-second forward
buffer target for both copied and encoded video. With waiting disabled, the player could
hold a single frame after a successful seek even with data buffered. This occurred on
[HDR10 and P7 copy seeks](https://github.com/jlipworth/Labstream/blob/main/docs/research/dv-p7-decoder-boundary.md)
and on a local H.264 transcode resumed at 2:05 and moved to 8:00. Check that the video
and clock advance after the seek. A successful completion alone cannot show recovery.
Explicit pause still takes precedence and a short-buffer reopen keeps paused loading off.

On Jellyfin and Emby the short buffer ends once the clock has moved for three seconds after the
reopen. The normal 300-second target, automatic waiting and loading while paused then come back
(#682). Until then `timeControlStatus` isn't enough, because it can say playing over a frozen frame.

## Emby

Emby playback uses its own MediaBrowser-family lane. Like Jellyfin, `DetailPlaybackLauncher`
orchestrates its initial PlaybackInfo request through `MediaBrowserBrowseService` before controller
construction; the resulting stream and reopen/cleanup callbacks are then supplied to the
controller. It reports progress through the same neutral app progress seam, but with Emby's
request dialect. `POST /Sessions/Playing/Stopped` reports
playback state only; it does **not** stop an encoder. A source whose open result says it used
server encoding must also call Emby's active-encoding delete endpoint. Keep those two teardown
operations separate.

When a client drops a request, Emby can answer another one that is running with HTTP 500 (#666).
Streaming `PlaybackInfo` is therefore sent once more after a 500, and only a 500. The repeat happens
inside one negotiation, below the controller's own recovery, so an open or reopen sends at most two.
It is skipped after a cancel, an account change, or when the detail page or request that asked for
it is gone. On Jellyfin and Emby, an answer that arrives after the detail page is gone is rejected and
its session cleaned up instead of starting playback. The failed answer has no play session and starts no encoder, so there is nothing to stop.
Jellyfin did not show this and is asked once. Diagnostics record `playback.playback_info_repeated`.

Emby Original uses a server-accepted static/direct-play result when available instead of
silently accepting video encoding. If that file stalls, one bounded retry requests video-copy HLS with AAC audio
conversion before asking to encode video. Ordinary copy HLS uses Emby's `m4s` dialect, validates
the same-origin primary child, and preserves session and track authority. H.264 static-file
recovery instead requests self-contained MPEG-TS segments with video copy and AAC; this
avoids the dynamic fragmented-MP4 delivery failure observed in the Mac acceptance control.
The recovery child uses the full VOD timeline, strips `StartTimeTicks` from master and child,
and performs its initial resume and subsequent seeks natively. It bypasses the legacy
master-playlist prewarmer/proxy and retains the server session for cleanup. Explicit
full-timeline resume must not depend on the clock still being near zero after track setup.

Known HEVC 10-bit SDR copy-compatible HLS also uses a full timeline and explicit native
resume/seek, but retains fragmented MP4 rather than switching to MPEG-TS. Capped sources
must have a known bitrate within the ceiling and explicit copy-compatible server reasons;
unknown facts, transforms, and HDR are excluded. This avoids the reproduced visual corruption
on the offset-primed quality-reopen path, without asserting a shared cause with the H.264
starvation issue ([evidence and limits](https://github.com/jlipworth/Labstream/blob/main/docs/evidence/audits/2026-09-13-emby-hevc-sdr-timeline.md)).

The fragmented-MP4 copy lane requests `SegmentLength=2` (#420). Emby muxes each fMP4 segment as one
fragment, with every video sample ahead of the segment's audio. At the 6-second default, a 4K
segment is about 30 MB. Labstream's HDR render path back-pressures the video, so AVPlayer reaches
that audio seconds after its presentation time, discards it, and resyncs. The result is audible
dropouts every few seconds, with copied AC-3 or converted DTS/TrueHD alike, worst after Emby's
`-ss` transcode restarts. Two-second segments bound how far audio trails its video. Mac acceptance
recorded zero audio-queue resyncs for converted audio (DTS→AAC; shipping AC-3 also converts via the
workaround above) across start, deep seek, resume and restarts. An intermediate AC-3-copy build was
also clean. With 6-second segments, the same scenario produced dozens of resyncs per few
minutes. The MPEG-TS static-recovery lane keeps its existing segmenting.

Verified Emby copy HLS reopens retain their 12-second buffer target but keep automatic
waiting enabled, so buffer exhaustion does not strand AVPlayer at rate zero. Emby encoded
reopens keep automatic waiting disabled until the short buffer ends. AC-3 copy transport also uses AAC as a narrow
delivery workaround. Unknown transforms and subtitle
burn require consent; Maximum explicitly authorizes video encoding. This fallback is
video-copy Original (Direct Stream), not byte-for-byte original-file Direct Play. Native-file starvation
itself remains unresolved; the scoped recovery passed Mac playback and deep-seek acceptance.

Emby can still race two transcodes on one copy session: an `init.mp4` request that lands
while a seek-gap restart has the job unregistered starts a second writer for the same init and
segments, and AVPlayer can then fail to build its render pipeline (`fmt?`). Emby 4.10 can also
lose a mid-file job's absolute position after a few segments and restart the encoder on every
following request; the client does not trigger that, and it is tracked as a server-side gate in
#421. A verified Emby copy failure that is not a server, authentication or connection error therefore reopens the
same copy lane once at the playhead before the encode-consent prompt (#421). The budget resets
only when a seek, quality change or other reopen starts a new target, so a persistent failure
still reaches consent.

A reopened result arriving after cancellation must still stop its exact server session.
`stopAndWaitIgnoringCancellation()` isolates that cleanup from the cancelled preparation
task; playback-stopped reporting alone does not establish encoder cleanup.

Jellyfin and Emby share DTOs, quality/progress policy, and app-facing carriers, not a single
wire implementation. See [Backends](BACKENDS.md) for the exact boundary.

## HLS startup and failure detection

AVFoundation applies hard per-media-file startup deadlines. A large first HLS segment can
miss those deadlines even when the server and link are otherwise healthy; a one-variant
playlist then has no alternate rendition left. The failure shape also differs: Plex can
remain `.unknown` while the decisive codes appear only in `AVPlayerItem.errorLog()`, whereas
a MediaBrowser item may become `.failed`.

Current invariants:

- `HLSSessionPrewarmer` is lane-specific rather than a universal HLS prerequisite. Plex uses
  its full 20-second budget only when the selected quality is Original (Direct Stream).
  It reuses the master the controller already fetched, and polls the header and the first segment
  AVPlayer will ask for together, because each request made one after another costs a full round
  trip (#380). On a resume that is the segment at the playhead: polling segment 0 would move
  Plex's job away from it (#678).
  Outside native full-timeline lanes, Emby gives nonzero transcode resume/reopen targets
  an 8-second head start with a target warm. It reads the full-timeline playlist, following a
  master to its child, then fully fetches the segment containing the target, so Emby's job already
  runs there when AVPlayer asks. It never requests segment 0. For an encoded stream that would
  convert the opening and throw it away (#380). For a verified fragmented-MP4 copy child it would
  start a transcode from zero that races the target (#421): an `init.mp4` and a target-segment
  request arriving together stalled the target for about 20 seconds, and restarted the encoder on
  every later segment, dropping audio each time (#420). The generic prewarm still polls segment 0,
  so it refuses any non-master start playlist. Absent/zero-resume AV1 transcodes use it to warm the
  same session for up to 20 seconds without the proxy ([evidence and limits](https://github.com/jlipworth/Labstream/blob/main/docs/research/emby-av1-startup.md)).
  Jellyfin attaches at once and [requests its target alongside](#jellyfin).
  All prewarm outcomes are soft and AVPlayer still gets a chance to load.
- After the nonzero-offset Emby prewarm, the controller stands up `MediaSessionProxy` to
  strip `starttimeticks` from the playlist and inject a playlist start-time offset, then
  attaches AVPlayer to the loopback URL. If proxy standup fails, it falls back to the original
  remote URL. Zero-offset starts skip the proxy; progressive/direct streams skip both.
- The proxy passes media on as it arrives, because AVPlayer gives up on a segment after 3 seconds
  without a byte (#822). Playlists are read whole first, since they are rewritten. A failed
  request is retried only until the first media bytes arrive. After that a failure cuts the
  player's connection, so a partial segment never looks complete, and a session that went silent
  is replaced for the next request. A response without a length goes out in chunks. There the
  proxy cannot notice a server that closes the connection early, because `URLSession` reports such
  an answer as complete. The Emby and Plex servers checked with the live probes send a length with
  their segments.
- When the player reads slowly the upstream request is suspended at about 1 MB unread.
  `URLSession` ignores that now and then, so at 8 MB the proxy blocks the session's callbacks and
  moves new requests to another session. Requests already running on the blocked session wait until
  the player reads on or leaves, or time out after 20 seconds. When the player leaves the request is cancelled. A server
  that stays silent for 20 seconds fails the request, but only while the proxy waits for it: a
  paused player costs nothing.
- Every open of `MediaSessionProxy` owns its own listener, connections, handler tasks and upstream
  `URLSession`. Once `stop(generation:)` returns, no connection is served, no request goes to the
  server, running handlers are cancelled, open connections are closed and the session is
  invalidated. It does not wait for the server. A failed start and a re-open end their session the
  same way, and a stop for an older generation does nothing. Because a stop cuts connections
  mid-response, the controller detaches the player item first. A session replaced after a wedged
  request still finishes the requests it has.
- `PlaybackController` holds at most one proxy in a slot. A restart checks that it is still the
  current attempt and swaps its new proxy in, with no `await` in between; otherwise it stops the
  proxy it created. Whoever takes a proxy out of the slot (a restart, Close or a failure) queues its
  stop in `pendingStopTasks`. So an older attempt cannot leave a proxy running after Close, or stop
  the proxy of the item that is playing (#524).
- Failure handling scans the complete error log for the startup-deadline/variant-removal
  codes; a notification can cover more than its last appended event.
- A startup-deadline abandonment gets at most one automatic warm retry. The allowance is
  re-armed by explicit user intent such as Retry, a quality/audio reload, or a new seek,
  not by a transient `.playing` callback. Exhaustion produces the visible Retry surface.
- Preparation and reconnect watchdogs are each 20 seconds. The preparation watchdog covers
  attach after a poisoned `start.m3u8` that produces neither an AVPlayer failure nor a useful
  `timeControlStatus` transition. The reconnect watchdog covers in-flight recovery that
  replaces the player item. It also starts when a stream that holds the playhead on a target hasn't
  played after 12 seconds: every reopen on Jellyfin and Emby, and a seek rebuild on Plex. The
  preparation watchdog starts again while data arrives, so a slow-but-working prime is not
  false-failed. On Jellyfin and Emby, and after a seek on Plex, the reconnect watchdog does the same
  until twice the active stall deadline has passed (#863). That is 90 seconds for a converted film on
  Jellyfin and Emby, 30 on Plex, and 180 for Original. It looks every 20 seconds, so
  the error then comes up to 20 seconds later. Without data it fails after 20 seconds, and another reopen
  starts it afresh. Other Plex reconnects get one period, and so does a frozen picture while the player reports
  playing. A failed Adaptive Bitrate step up goes back down after the first period. A pause
  stops the reconnect watchdog, whether the viewer, headphones, a call or the system paused. The player
  then shows its normal controls instead of "Reconnecting…", and Play gives a film that still isn't back
  the full time again.

## Buffering and stalls

Plex universal-transcode playlists are live-ish while their server session is open, even
for video-copy routes. In steady-state remote HLS playback, Labstream enables
`canUseNetworkResourcesForLiveStreamingWhilePaused`; otherwise pause-to-buffer can stop
network loading completely. An explicit out-of-buffer HLS seek temporarily uses the bounded
reopen/buffer path instead. Jellyfin/Emby progressive direct streams are ordinary VOD.

HLS buffer-ahead values advance by completed segment, so a high-bitrate stream can remain at
0 seconds for a while and then jump by the segment duration. That staircase is not itself a
stall. Diagnostics distinguish active transfer from a stale/idle observed-bitrate sample.

Network loss frequently leaves AVPlayer waiting with an empty buffer without changing the
item to `.failed`. Stall deadlines depend on the active route: Jellyfin/Emby remote transcodes
use 45 seconds; the no-cap Original (Direct Stream) watchdog uses 90 seconds except for Emby's
direct-file (`Direct Play`) route, which uses 15 seconds; all remaining paths also use 15 seconds.
For every network-backed stream—Plex, Jellyfin, or Emby—growth in
transferred bytes or loaded range at expiry rearms the watchdog instead of failing a
slow-but-working prime. Local-file playback does not use this deferral. Once progress stops, the
controller uses the startup error log when available and otherwise surfaces a recoverable
network/capacity message.

Client-driven adaptive bitrate is an optional Settings feature and is default-off. When enabled,
it can reopen supported capped Plex or MediaBrowser streams at bounded rungs after a sustained
stall and later upshift after healthy playback. It never silently converts an explicit Original
(Direct Stream) choice to a capped transcode. Maximum (Transcode) is an explicit upper cap; when
adaptive bitrate is enabled, it may move among bounded transcode rungs below that cap. The requested
forward-buffer duration remains a hint, not a guarantee; a full server throttle window, a
single-rendition copy stream, or AVPlayer's realized buffer is not itself an adaptive bitrate ladder.

`AdaptiveBitratePolicy` keeps it from moving back and forth between two rungs (#821):

- A rung it stepped down from has failed. That rung and higher ones need a known speed with 25% to
  spare. The speed is unknown while nothing loads and whenever the stream comes from the app's local
  proxy, so such a stream stays at the lower rung.
- When a raised stream stalls, or fails or is refused by the server within three minutes, it goes
  back down at once, without the 60-second pause between changes. That way back starts no pause
  either, so a further stall can step down again. A step up needs room for two changes in the
  ten-minute limit of four, so its way back always fits. A second outright failure shows its error,
  and so do sign-in problems and an unconfirmed Emby stop.
- Each step up that had to be undone doubles the wait before the next: 3 minutes, then 6, 12 and so on.

Failed rungs belong to one film on one network. A quality the viewer picks clears them and the longer
wait. Another network clears only the failed rungs, so a network that keeps changing can't cause
bouncing either. Retry, seeks and track changes clear neither, because the connection may be the same.

### Paused sessions and session expiry

AVPlayer's periodic timeline heartbeat does not fire while paused, and paused HLS stops
requesting segments. Before this keepalive existed nothing told PMS that a paused Plex session
was still wanted. PMS reaped the idle universal-transcode job, and the first segment request after
Play returned 404 (`LS-PB-002 · HTTP 404`). On Apple TV this happened after about 30–60 seconds
paused.

- **Paused keepalive.** While a server-backed item is paused (user intent or a system pause), a
  repeating 10-second task sends a forced `.paused` timeline. For Plex it also sends
  `GET /video/:/transcode/universal/ping?session=<id>` (`TranscodeRequest.ping`). On Jellyfin and
  Emby the same timeline call sends the existing paused `Sessions/Playing/Progress` report; no
  new MediaBrowser endpoint is used. The task is cancelled on Play, on a surfaced failure and on
  Close. Each tick re-checks that the item, lifecycle and pause still hold. Ping failures are
  logged (`playback.paused_keepalive_ping_failed`) and never fail playback.
- **Timeline session correlation.** Plex timelines and starts carry the viewing's `playbackSessionID` as
  `X-Plex-Session-Identifier`. Timelines send it in both a header and a query item, starts only in the
  query.
- **Session-expiry one-shot reopen.** This is the one exception to "no silent auto-retry" for Plex
  delivery failures. When a Plex stream that has already played gets HTTP 404/410 from the
  error-log delivery route or `handlePlaybackFailure`, `PlexSessionExpiryReopenPolicy` allows
  exactly one silent in-place reopen at the restart playhead (`playback.session_expired_reopen`).
  It uses the `.sessionExpiredReopen` restart intent, which follows a quality change's recipe:
  stop the dead job first, then start the replacement under a new session id. Pause intent is
  kept. The allowance re-arms only after three heartbeat ticks of genuine `.playing`, about
  30 seconds of real playback. A transient `.playing` never re-arms it, for the reason given for
  the startup-deadline one-shot. A second expiry before that, any other HTTP status, or a 404
  before the item ever played surfaces the normal Retry card
  (`playback.session_expired_reopen_skipped` records why).
  Because the intent shares the quality-change plan, the reopen also re-arms the
  startup-deadline one-shot and drops a waiting jump target; it does not reset the
  adaptive-bitrate policy. `specs/playback/restart` models it as `SessionExpiredReopen`: unattended
  restarts in a row stay bounded at `1 + 2 * (1 + re-arms)` with the startup-deadline retry, and a
  reopen never attaches over a newer intent.

### Transport-status presentation

`PlaybackController` resolves one `PlaybackTransportStatus` from AVPlayer state, user intent,
retry lifecycle, and surfaced failures, and feeds it to `PlaybackTransportStatusState`. That
object owns every presentation timer; the chrome renders only its published `status` and
`stage`, so no view owns a buffering timer. The contract:

- **Show delay (600 ms).** Buffering-class states (`.buffering`, `.pausedBuffering`,
  `.preparingLocal`) publish nothing until the wait has lasted 600 ms, so short waits never
  flash an overlay. This is the single delay mechanism; local preparation (including the
  initial Offline open) uses it too. The one exception: a remote wait before the current item
  has played any frame (black surface, nothing to cover) shows the spinner immediately.
- **Minimum visible (600 ms).** Once shown, a wait stays up for at least 600 ms. A clear inside
  that hold is deferred, and waiting that resumes within it continues the same presentation,
  so waiting ↔ playing chatter cannot flicker.
- **Staged escalation (3.5 s).** A continuous wait first shows stage 1, a spinner on a subtle
  dark disc with no platter. After 3.5 s from the start of the wait it escalates to stage 2,
  the full card with title, detail copy, and the Pause / "Resume when ready" action. First
  start and rebuffers share the same stages and timer. A paused wait (`.pausedBuffering`,
  paused local preparation) presents the card directly, because the viewer explicitly paused
  and needs "Resume when ready". A wait never demotes from card back to spinner.
- **Preemption.** `.reconnecting` and `.failed` publish immediately as cards, cancelling any
  pending show and the minimum-visible hold. Their clear is immediate. Retry from a failure
  replaces the card with the stage-1 spinner without a blank gap.

On iOS/iPadOS the card is sized by layout: regular width uses a 420 pt card with `.title3`
title and `.subheadline` detail; compact width scales with the viewport (up to 380 pt); compact
height (iPhone landscape) uses a tighter rhythm and smaller controls so it clears the scrubber.
tvOS, visionOS, and macOS keep their established card sizes. When chrome is visible, the
overlay centers in the free space between the measured top bar and bottom controls. When chrome
is hidden, it centers in the chrome's safe-area frame. On iOS the frame is
`MobilePlayerArrangement.statusFrame`: the video rectangle in a Fit portrait scene, the trailing
group after a book hinge, or the picture half in tabletop. Appear/disappear and the
spinner → card transition animate with an opacity and scale change. On iOS the center
play/pause stays hidden while any status is presented. The pre-controller startup spinner in
`CustomPlayerView` uses the same stage-1 view, so startup reads as one indicator. The
`--ui-testing-player-buffering` fixture (add `--ui-testing-player-paused` for the paused card)
pins the status through the real timing for deterministic review.

## Seeking and restart budgets

The window and Cinema poll the controller every 500 ms while active. A stationary clock
still needs to release expired seek holds and detect stalled playback. The poll does both
before updating `PlaybackScrubStore`. Only the visible timeline and time labels observe
the changing playhead. Other controls observe drag and duration availability separately.
An unchanged clock sample or subtitle cue causes no new publication.

The custom scrubber owns user seek intent. `RemoteSeekModePolicy` selects native in-buffer
or copy-lane seeking versus a backend/session reopen. An out-of-buffer server-encoded seek
restarts the stream once at its final target. A chapter, a skip marker or a released scrubber is
final, so its restart begins at once. Controls that people repeat (±10, ±30 and the system's own
transport) wait 500 ms for the last press. A final target also waits when no item is loaded, a
restart is running or the last one began under two seconds ago, on all three backends, so quick
jumps cannot stack restarts. A jump still waiting when the new item loads carries over to it.

- Plex streaming-copy HLS seeks natively within its full-timeline playlist; do not kill and
  re-mint that copy session merely to seek.
- Reopen/rebuild paths capture the live playhead, detach stale work, negotiate the final
  target, and hold the scrubber until the replacement item lands or fails.
- A successful client resume-seek completion explicitly resumes the player when its item
  and lifecycle are still current and the user has not requested pause. Applying the saved
  playback speed alone preserves a paused player and cannot restore playback after a seek.
- On Plex, `FinalTargetRebuildPolicy` spaces the restarts that jumps cause, because quick restarts
  once exhausted a server's memory (#27). They never overlap and start at least two seconds apart,
  or ten once five fell within the last minute, so no minute holds more than ten. A jump the viewer
  asked for waits and then goes to the latest target. It never fails because of this limit (#694).
  Meanwhile the old scene plays on, the scrubber stays at the target and the buffering spinner
  shows. Up Next, automatic skips and a failure of the old stream cannot take over from the jump.
  Skips in Picture in Picture count as the viewer's. Jumps the player or the app makes by itself,
  such as an automatic intro skip, stop after five in a minute with `LS-PB-009`. Retry and quality or track changes restore that allowance. No
  restart clears the spacing. The wait must stay below the 12-second seek hold.
- Playhead evidence is carried as typed `PlaybackPositionSample`s rather than parallel
  millisecond/timestamp/source/near-zero fields. `PlaybackPositionSnapshot` captures the chosen
  restart target and all evidence together; `PlaybackSeekHold` owns its target, latest generation,
  and 12-second deadline so a stale completion cannot release a newer seek.
- Explicit seek-to-zero samples remain authoritative. Unintended near-zero clocks observed while
  replacing an item are suppressed when newer meaningful evidence exists, and terminal reporting
  uses the same typed evidence without regressing to a detached item's transient zero.
- Track, quality, explicit-Retry, and adaptive-bitrate replacements enter the controller through
  a typed `PlaybackRestartIntent`. Its value-only `PlaybackRestartPlan` is reason-specific: every
  intent resets the final target, rearms the startup-deadline retry, and tears down observers;
  only `.explicitRetry` lifts the ABR change limits during preparation. Any restart from the error overlay
  clears its diagnosis after the failed attempt’s cleanup succeeds.
- Every intentional Plex in-place restart that supersedes a transcode (quality/audio
  reload, Retry, or final-target rebuild) stops the old job first. It waits up to two seconds for
  the answer, then requests the replacement under a new session id (#529). Only the
  startup-deadline retry keeps the id, because it asks for the job that is already running.
  Pings and later stops use the current id. Timelines keep one `playbackSessionID` for the whole
  viewing, and each decision and start carries it as `X-Plex-Session-Identifier`. Without that, Now
  Playing lists the film twice after a restart.
- Giving up on that wait does not cancel the stop, and neither does a newer restart. PMS applies a
  stop even after the client has hung up, so under a reused id it ended the replacement. Now it
  names only the old transcode. A restart's unanswered stop is dropped after 10 seconds to free its
  connection, and a quick second restart waits for the same stop instead of sending another. A lost stop is covered twice: PMS ends a client's previous
  transcode when that client asks for a new one, and every later stop, from
  a restart, a failure, Retry or Close, also names the sessions whose stop was never answered
  (`unconfirmedPlexStops`). This was measured on PMS 1.43.6
  (#536); `scripts/live-probe.sh --fixtures plex-restart` repeats all but the hung-up client.
- Jellyfin replacement is deliberately ordered differently: detach the old `AVPlayerItem`,
  negotiate the replacement, then stop the prior encoding as the new item attaches. A server that
  runs both conversions sends the first segment much later. A request for the old stream that is
  still on its way can make Jellyfin start the old conversion again, so the same stop is repeated
  two seconds later. If the backend reused the same play-session id, skip both stops so they
  cannot tear down the new stream.
- Emby detaches the old item, then awaits an acknowledged exact-session stop of the prior session
  before negotiating the replacement. An unacknowledged stop keeps cleanup authority and fails
  with `priorSessionStopUnconfirmed` (LS-PB-008) instead of starting a new encoder.
- A replacement that begins from a surfaced failure, whether explicit Retry or a quality, audio
  or subtitle change from the error overlay, first joins the failed attempt's exact-session stop.
  The joined stop owns its own deadline. After confirmation the controller clears the old
  diagnosis and starts the full 20-second reconnect watchdog for the new negotiation. A new
  failure runs normal teardown and reports its own code. Plex skips its usual pre-restart stop
  because the failed session has already been stopped. Plex requires HTTP success or a 404 for
  every unconfirmed session. A 404 means that nothing runs under that id at that moment. A definite
  connection failure allows an immediate re-send on recovery, while a lost reply consumes the
  remaining observation window. A Jellyfin re-send records its result even when a quality
  change cancels the Retry waiter. MediaBrowser accepts exact-session 404/410 as already gone.
  HTTP 400 and authentication or service rejections retain cleanup authority. Emby retains the
  exact stop if local validation rejects an encoder-backed PlaybackInfo result.
  On Plex that stop goes out on its own client bounded by `failedAttemptStopTimeout` (30 s,
  longer than the 5 s recovery control client); Jellyfin's acknowledged DELETE keeps its request
  timeout. On both, a timed-out or failed request is never counted as joined. If it is still
  unconfirmed, the replacement re-sends the stop once on a shorter bound
  (`failedAttemptRestopTimeout`, 10 s) and proceeds only when it is confirmed; otherwise it shows
  LS-PB-008 and the next attempt re-sends again. Both bounds are judgment calls: long enough for a
  slow but reachable server, short enough that a user tap is never held indefinitely, and never an
  unbounded retry. The outcome is keyed on a failure epoch, so a late result from an older failure
  cannot clear a newer one. A confirmed re-send does not fence a stop the client already gave up
  on. On Plex that is harmless, because the replacement has its own id (#529). On Jellyfin it
  matters only if the server hands out the same id again (#536).
- The Plex final-stop latch is re-armed for every new transcode, so Close after a restart from the
  error overlay stops the replacement; a failure followed by Close with no restart still sends
  exactly one stop, unless a start is unanswered or a stop is unconfirmed.
- Plex handles a `start.m3u8` even after the client cancelled it. A stop that arrives first gets a
  404 and ends nothing, and the transcode then runs on with nobody watching, for over 55 seconds in a test (#525).
  Only `start.m3u8` creates a session. A decision, or a late playlist or segment request, does not.
  Close and a failure therefore send their stop at once. If a start was unanswered, they send the stop
  again 1, 5, 15 and 30 seconds later, each with a ten-second limit (`PlexLateStartPolicy`). The
  repeats name every session whose start may still arrive. The app's own start counts as answered when
  its response arrives, and AVPlayer's when the item becomes ready. If the app's own start got no
  answer, a later answer for the same session does not cover it (#827). That start, and one that a
  restart replaced, count for 30 seconds. After that, Close still stops their sessions once. Retry does
  not wait for the repeats, and they cannot end its session, because it has its own id (#529). A start handled more than 30 seconds after the stop, or while the app is
  suspended, can still run until the server ends it. After a failure, the sessions are kept for Close,
  which sends its stops again if any was unanswered.
- One gap remains. Plex ends a client's running transcode when it handles another decision or start
  from that client, even one the app has cancelled. If a replaced request arrives after the newer
  start, from a quick second restart or from Retry, it ends the newer transcode. The one-shot
  session-expiry reopen recovers only if the newer stream had already played. Otherwise the viewer
  sees an error and can retry.
- On either MediaBrowser backend, a consent boundary awaits the old session stop before showing
  the choice, and cleans up any rejected newly negotiated session without attaching it.
  On Jellyfin the request records that stop against the old session as it hands it over, before
  the wait. A reopen during the wait therefore does not repeat the stop, and Close still stops the
  session the reopen attached (#531). The stop runs on its own task, which Close's and Retry's
  cleanup join, so cancelling or replacing the request does not abort it. A replacing request
  waits for the same stop before it shows its choice. A failure after it, including Not Now, tracks
  that stop's answer, so Retry re-sends it if it was not confirmed. Allow, or a reopen that
  replaces the request, negotiates without checking the answer.

## Audio and subtitle selection

Player pickers consume one validated `PlaybackTrackSnapshot`: its rows and selected typed ID are
captured together, so a stale or magic numeric selection cannot describe a different list. Every
row carries exactly one mechanism—AVFoundation, Plex stream, MediaBrowser stream, or offline
sidecar—and subtitle Off is a lane-specific typed choice. Plex's `0` and MediaBrowser's `-1` Off
values exist only in the controller's backend adapter immediately next to wire-facing requests.

Offline subtitle menus combine embedded AVFoundation tracks and downloaded sidecar metadata
with one Off choice. The controller opens and parses
the selected SRT/VTT sidecar off the main actor when the viewer chooses it; opening the menu no
longer parses every sidecar up front. Offline subtitle and metadata-audio selections are
generation-fenced: a later track or Off choice invalidates stale async parse/PUT completions before
they can change the active track, preference, overlay, or restart the stream. Plex's account-sticky
audio PUTs also run through a serialized latest-intent tail: an in-flight mutation finishes before
the newest choice is sent, while superseded queued choices are skipped, making the newest intent
the final server mutation as well as the final local selection.

Subtitle delivery risk and caption styling are separate typed policies. `SubtitleBurnRiskPolicy`
maps backend evidence (including Plex's decision response and MediaBrowser transcode reasons) to
none, uncertain, or confirmed burn/transcode risk; only confirmed new risk interrupts selection
with a consequence-and-alternatives confirmation. `SubtitleStyleCapabilityPolicy` independently
decides whether the selected route can use an Apple caption appearance profile, is an app-rendered
offline sidecar, or is server/image rendered and therefore cannot be restyled.

The playback-owned caption appearance controller observes system Media Accessibility changes,
applies profiles system-wide only after explicit selection, and uses `AVPlayerLayer`'s native
profile preview on OS 26.4 and later. Preview is stopped before layer replacement and on picker,
item, playback, and Cinema teardown. The app-owned offline subtitle overlay mirrors the active
system profile's supported font, size, colors, opacity, edge, window, and corner settings.

## Local/offline playback

Detail and the Offline library use one manager-owned `OfflinePlaybackLaunchFactory`. After
orientation, it admits the captured exact attempt, rejects deletion/nonterminal/missing files and
superseded presentation requests, and constructs an immutable local launch for the shared player.
Metadata chooses the backend/assets; only legacy metadata without backend identity uses a prefix fallback. Local
position takes precedence over the captured server position and resume rewind applies once.
Rejection never falls back to remote playback; orientation must be restored when launch is refused.

A bound event sink keeps the playing attempt and an independent playback-session generation.
Position alone (including initial seek/resume) cannot verify a download: only the current item's
actual playing observation can clear eligible probe-miss/background-deferred warnings. Known
repeated truncation stays unverified. Saves use one resolving async commit and one latest pending
sample, including a captured close sample; reopening supersedes old callbacks and terminal samples.
Timeout/failure is not an acknowledged save and close never blocks MainActor on a flush. Readable
blocked recovery allows playback with mutations disabled. Cold-launch availability is derived by
generation-tagged off-main scans, and Play rechecks the actual file after orientation.

Completed downloads play from local file URLs. Local playback has no remote progress stream,
server session, or transcode cleanup path. Its playhead is persisted on the offline record,
and its typed offline session still shares player UI, diagnostics, chapters/subtitles, Cinema,
and error surfaces with remote playback. Transport-status presentation is source-aware:
`PlaybackTransportPresentationPolicy` maps AVPlayer's shared waiting state to local-preparation
wording for `.localFile` sessions instead of remote buffering language, while stall-watchdog
mechanics and the [presentation timing](#transport-status-presentation) remain shared with
remote playback.

## iOS presentation geometry

On iPhone, iPad and iPhone Duo a rotation, an iPad window resize, or a Duo fold or unfold is a
layout event only. The same `PlaybackController` generation, `AVPlayer` and `AVPlayerLayer`
survive it: nothing stops, reloads, reopens, changes quality, renegotiates a transcode session,
resets a seek hold or spends restart budget. `videoGravity` is mutated in place on the one live
layer, only when it changes and without an implicit animation. The transport-status timers stay in
the controller, so a re-layout does not reset the staged show delay.

The presenter's `.fullScreenCover` (Detail, Offline library) stays mounted across these changes;
`player.view_disappear` is recorded if it is ever dropped. `MobilePlayerSceneGeometryReader`, an
invisible view inside the player, reports the player's own window scene to
`MobilePlayerOrientationCoordinator`, which re-decides the phone-class landscape lock from that
scene's measured geometry (`MobilePlayerOrientationLockPolicy`). Releasing the lock widens the mask
without forcing a rotation. The chrome re-derives its branch from the measured viewport
(`MobilePlayerChromeLayoutPolicy`) and its arrangement (`MobilePlayerArrangement`: overlay, video
rectangle, book or tabletop) from the measured geometry and the foldable pose, and cancels an
open scrub when either changes. In tabletop the one `AVPlayerLayer` only changes its frame to the
half above the hinge; it is never replaced.

Video pauses on `didEnterBackground`. On iOS a resign-active pauses only after 400 ms and is
cancelled by `didBecomeActive`, so a transient inactive phase (a fold, Control Center, the start
of automatic Picture in Picture) does not stall playback; PiP and external playback are honoured
before pausing. The background pause also holds when the stream is being replaced or hasn't played
yet: it then counts as the viewer's own, so the new stream doesn't start by itself. A resign-active is
ignored while no picture plays, on every platform, because an alert, Siri or Control Center would otherwise leave a
film that never starts. Apple TV and Vision Pro have no 400 ms grace for it. Returning to the app
doesn't resume. Only the end of a call does, when the system allows it. PiP rebinds its content source if a different layer attaches while PiP is
inactive, and restoring from PiP returns to the still-presented player.

Diagnostics for judging a fold run from bounded evidence (all `.playback`): `player.geometry_change`
(scene and screen size, size classes, orientation, display class, lock decision, scene activation,
safe-area insets, hinge status and vertical-bar edge on iOS 27.1), `player.orientation_lock`,
`player.orientation_request_failed`, `player.hinge_status`, `player.chrome_branch_change`,
`player.arrangement_change`,
`player.lifecycle_pause` (reason and outcome), `player.pip_state`, `player.pip_rebind`,
`player.view_disappear`, and the existing `playback.session_stop`.

## HDR and Dolby Vision

The **Stream signal** row distinguishes observed AVFoundation signaling from unverified
copy/encode intent. A source HDR label, compatible base layer, or server decision alone
cannot establish decoded HDR or display light output. See the
[native HDR investigation](https://github.com/jlipworth/Labstream/blob/main/docs/research/native-hdr-validation.md) for bounded platform evidence.

Display capability is live state, not a property of the media file. The controller observes
AVFoundation HDR-eligibility changes for the current item's lifetime (including while paused),
and re-reads eligibility after asynchronous inspection so an old sample cannot win a display
change. Only one format probe runs at a time for a given item. If HLS format descriptions
are still missing, retries back off from one to 30 seconds. Once descriptions arrive, probing
stops and display notifications continue to update eligibility.
On macOS the player-layer host samples its own window's screen, observes screen moves and
screen-parameter changes, and removes its subscriptions when detached. Stats shows a separate
**Display** row: AVPlayer eligibility, player-screen capability, and current EDR headroom.
Potential EDR above 1 indicates a capable screen; current headroom of 1 alone does not make
that screen SDR-only. Missing screen information is shown as unknown, not HDR output proof.
The Plex single-variant startup policy uses the known player-screen capability rather than
assuming a device-wide positive answer applies to every monitor. If the view has not attached,
it falls back to AVFoundation's device-wide eligibility. A later display change updates facts
only: it never silently requests video encoding, restarts playback, or promises a dynamic
Dolby Vision/HDR10+ output mode. Physical mixed-display/hot-plug acceptance remains required.

Source classification and runtime observation are deliberately separate. PMSKit maps each
backend's available stream metadata into `VideoHDRMetadata`; `PlaybackHDRProbe` later reads
AVFoundation tracks and format descriptions after segments load. Stats may describe the
source as HDR10+ only when backend metadata can distinguish it, and must not claim that
AVPlayer rendered HDR10+ dynamic metadata. Bit depth alone is not HDR evidence.

Dolby Vision Profile 5 has no compatible base layer. With experimental DV signalling off
(the default), `DolbyVisionPlaybackPolicy` forces a tone-map transcode where the backend is
known to handle untagged P5, and blocks Emby rather than accepting a successful-looking but
incorrectly colored encode. A guard-forced transcode has a transport-progress-aware
first-frame deadline and a DV-specific failure surface.

P7 HDR10 initialization normalization (`P7HDR10*` and its loopback proxy fallback) is compiled out
in Release (`#if DEBUG` in PMSKit; `#if DEBUG && os(macOS)` in the app), not merely runtime-disabled;
it remains a **default-off, DEBUG macOS-only** experiment with explicit source/copy authority and
strict playlist/initialization admission.
The older automatic Original-quality P7 rewrite is superseded, not an enabled Release path.
See the [P7 decoder investigation](https://github.com/jlipworth/Labstream/blob/main/docs/research/dv-p7-decoder-boundary.md) for evidence and
remaining hardware gates. AVPlayer's observed transfer bitrate on a loopback path measures
local delivery, not upstream network speed; Stats marks it unavailable.

Experimental DV signalling remains default-off and changes two separate decisions when enabled.
First, it defers the fallback-less Profile 5 safety gate so the experimental copy lane can be
attempted. Separately, server capability advertising and HLS master-playlist injection are enabled
only for the exact eligible item, and actual injection remains limited to Profile 8 streams with
a known compatible base layer. Profile 5 never receives `SUPPLEMENTAL-CODECS` injection. Do not
broaden either policy without device and bitstream verification.

## SharePlay on visionOS

The visionOS `App` owns one live app-lifetime `WatchTogetherCoordinator` and injects it into both
the main window and Custom Cinema. The local player is not coordinated merely because a
`GroupSession` exists: the participant must resolve and launch the exact local item first. A
surface-owned `PlaybackSessionAttachmentDriver` listens for session and readiness changes
and observes the player's current item. It attaches the playback coordinator once per
session generation and item. A pending attachment can retry a bounded number of times.
Inactive and attached sessions have no retry timer. Cancelling the driver removes both
observers.

The window-to-Cinema handoff preserves the same `PlaybackController` and SharePlay session. The
window presenter disappearing during that handoff does not leave the activity; the Cinema
scaffold takes over attachment maintenance. A genuine player close, Cinema exit, active
browse-session identity change (backend, server, user, or auth session), or invalidated group
session leaves or clears participation. Payload privacy and participant-local resolution are
documented in [System integration](SYSTEM-INTEGRATION.md#shareplay-watch-together).

## System media ownership

visionOS video uses a controller-owned `VideoNowPlayingCoordinator` backed by a scoped
`MPNowPlayingSession(players:)`. It is created as a player item loads and stays active through
in-controller item replacement. Controller stop, a surfaced playback failure, or EOF without
autoplay tears it down. Metadata is published on each `AVPlayerItem`, including best-effort
Plex-authenticated or cached offline artwork when those inputs are available, and the session's
commands route play, pause, skip, and absolute seeks back through `PlaybackController`.
The app-lifetime `ArtworkPipeline` supplies music/video system Now Playing, ordinary posters,
offline rows, offline player art, and `AVPlayerItem` external metadata on platforms where that API
is available, from the same exact authenticated/local flight and cost-cache boundary. macOS
publishes Now Playing artwork through `VideoNowPlayingCore` rather than `AVPlayerItem.externalMetadata`.
Completed image values cross the immutable
CGImage-backed `DecodedImage` boundary; original encoded bytes are returned only for
`AVMetadataItem` artwork, which asks for them, and AppKit/UIKit images are created only at native publication bridges.
Video and visionOS metadata completion additionally requires the exact descriptor, pipeline,
playback generation, and current `AVPlayerItem`; stale success/failure callbacks cannot overwrite a
replacement item.

The chapter info tab is the deliberate exception: AVKit hosts it in an independent
`UIHostingController` without the app's injected pipeline or a stable requested-pixel contract, so
`RequestBackedChapterImage` remains request-backed. BIF and sprite-sheet providers, Emby generated
per-position frames, Emby online/offline chapter fallback, and the player nearest-frame cache remain
provider-scoped time-indexed exceptions rather than `ArtworkPipeline` consumers. Authenticated
requests use the nonpersistent side-asset transport, and their leaf caches are memory-only and
bounded by both byte cost and entry count. Each `PlaybackController` owns one playback-session
`ChapterThumbnailImageCache` — a MainActor cost-bounded LRU (80 images / 40 MB, enough for a
64-chapter list at 480x270) keyed by opaque side-asset request digest — that keeps decoded
thumbnails warm across lazy card reuse *and* across closing and reopening the Chapters panel for the
same item. It is memory-only, purges under memory pressure, and is released in `stop()`; Up Next
builds a new controller, so an advanced item never inherits the previous item's images.

Online sessions also warm that cache in the background (`ChapterThumbnailPrefetcher`). The prefetch
is armed by the first `.playing` transition and waits a further five seconds, so it never competes
with stream startup. It requests the current chapter first, then alternates outward (next,
previous, …), one request at a time, bounded by the cache's entry limit. Every request goes through
`SideAssetFetchCoordinator` under a per-session *background* owner: the unchanged
`SideAssetRequestPolicy` (1 start/s, 2 concurrent per origin) still paces it, background owners are
admitted only when no foreground owner (the panel's on-demand loads, download hydration) has queued
work at that origin, and a panel load that matches a queued prefetch request joins and promotes
that one request rather than fetching twice. The prefetch yields while the stream is stalled or
seeking and re-arms on the next `.playing`; it stops on failure, after three consecutive failed
chapters, or on `stop()`, which also cancels the background owner. Offline sessions skip it because
their chapter images are local files. Pacing is never relaxed by network location: ingress
protection always fronts the server and the app cannot observe it. Trick-play tiles are not
prefetched. Jellyfin requests for the same sheet share a load until the last waiter cancels.
Each crop gets its own pixel buffer. A failed copy leaves the preview empty so a single
tile cannot retain the full sheet. Jellyfin, Emby and chapter providers pass decoded
frames directly to the player. Other providers decode off the main actor. Only results
matching the active request generation and target enter the preview cache, keyed by
capture time. The time label continues to show the requested seek position.

A parsed BIF retains
one backing payload, maps safe offline files, and normal seek lookup copies only the selected frame;
the source-compatible `frames` accessor materializes all payloads only when explicitly read.
Largest-real-BIF and tile-sheet peak-RSS measurement is not a current release gate; the caches
remain bounded by the policies described above.
Those paths use `DecodedImage` at their image boundary, but that conversion is not shared-pipeline
migration.

iOS/iPadOS and macOS use a separate process-wide lease model. The mobile platform coordinator wraps
`VideoNowPlayingCore` alongside PiP/AirPlay behavior, while the Mac player owns the core directly.
The core acquires an identity-guarded video lease on the app-lifetime
`SystemMediaSessionCoordinator` owned by `MusicPlayerController`. Video temporarily supersedes
music's Now Playing and remote commands; releasing video restores the most recent surviving music
owner, and stale artwork or teardown cannot clear a newer owner. visionOS video does not use this
lease path. tvOS compiles neither `VideoNowPlayingCore` nor the visionOS
`VideoNowPlayingCoordinator`; it does not publish video Now Playing through either path.

## Playback explanation

Opening Stats refreshes the current sample. The one-second diagnostics timer reads the
access log when Stats is visible, adaptive bitrate needs an upshift sample, or a diagnostic
snapshot is due. After a sampling gap, the next sample establishes a new rate baseline.
Stats and recovery calculate buffered time from the longest usable range covering the
playhead, allowing one second of slack at segment starts. A seek past a gap therefore
ignores the earlier range.

The player Stats panel (#331) opens on a compact summary: the path title and one reason line,
then a signal chain from the server file to this device (video, HDR, audio), then Buffer,
Bitrate, Connection, Audio, and Subtitles tiles. The path color is the same on every platform:
green means only "plays as-is" (direct), and copy and encode are neutral gray, told apart by the
path title and the link label, because cyan or orange would read as the amber "selected" accent.
A device-side value is drawn on a path-tinted chip only when the server converted it. Delivered values come from runtime facts
(`AVPlayerItem.presentationSize` and the asset probe's codec and HDR), never from a guess, so an
encode shows "—" until they arrive. Red is used only for real stalls. **See more** switches
the same panel to Video / Audio / Network sections. These keep every diagnostic row, and the
remembered compact/expanded choice persists. The Audio section's **Output** row is the system
audio route (`PlaybackAudioOutput`: channel layout and connection kind, such as "5.1 · HDMI"),
not the stream: a television that advertises 5.1 makes Apple TV send 5.1 even to stereo
speakers, which plays with very quiet dialogue until the Apple TV's audio format is set to
Stereo. Copy writes a plain-text summary with no track
titles. The player never shows the server host, only Local / VPN / Remote / Downloaded / Unknown.
The route first comes from the host alone (a private or `plex.direct` literal, an mDNS or `.lan`
name). Opening Stats then resolves the host on the device and compares the address with the
device's interfaces (`PlaybackConnectionRouteResolver`): the subnet of a physical interface is
Local; a tunnel subnet, the 100.64.0.0/10 overlay range, or Tailscale's IPv6 range is VPN; any
other private address is VPN while a tunnel interface carries an address (a subnet router) and
Local otherwise; a public address is Remote. A custom domain is therefore Unknown only when it
cannot be resolved. This row is only a label. The Home or Remote quality setting for Jellyfin and
Emby uses the stricter `HomeNetworkPolicy`, so a server on another subnet at home can show Local
here and still use the Internet / Remote setting.

Until a start path chooses a delivery method the panel is neutral (#654): "Waiting for permission
to transcode" while the "Allow video transcoding?" question is open, otherwise "Not playing yet".
The path is gray, the device side shows "—", and Mode, the copied text and VoiceOver say the same.
`PlaybackDiagnostics.clearDelivery()` returns to this state on a failure, when the question is
asked, on Retry or an automatic retry, and on a quality or track change. A seek restart keeps the method it had. The log
field `playback_explanation_lane` is `not_chosen` in this state, and `is_transcoding` is left out.

The reason line and the expanded Decision rows come from `PlaybackExplanation`: one lane
headline and at most two useful reasons, with provenance (backend-reported, app-requested, or
inferred).
A MediaBrowser server can name only a container reason while still converting audio (Emby
reports `ContainerNotSupported` for DTS converted to AAC). When the rendered audio codec family
differs from the source, the explanation is refined to "Video is copied; audio is converted"
(an inferred audio-transcode fact), so the device card no longer repeats the source codec.
The normal player must not show raw backend reason arrays, IDs, or URLs. Emby Profile 5 is
blocked rather than forced through a tone-map, so an Emby no-fallback DV open should refuse; it
is not a requested tone-map explanation.

## Cinema ownership

Cinema is an app-owned visionOS immersive presentation, not AVKit expanded playback. It
hosts the same `PlayerLayerView` and `CustomPlayerChrome` in one RealityView attachment. The
attachment is scaled from its measured `visualBounds`; hard-coding points-to-meters density
can make a present and hit-testable surface effectively invisible.

The visionOS `App` retains the active controller in `CustomCinemaSessionStore`. The immersive
space presents that controller; it does not own it. Dropping the controller when the window
dismisses is a regression. `CinemaTransitionCoordinator` is the sole
presentation-transition owner: its pure reducer generation-fences open, appear, window-detach,
dismiss, and disappear callbacks. Explicit Exit, Crown/system dismissal, EOF, and Up Next all
converge on one exact-once finalizer ordered as SharePlay leave, controller stop, return routing,
main-window open, and retained-session clear. `CinemaExitRouting` preserves the originating
tab/item, resolved next item, or offline destination without introducing a server fetch for an
offline return. The player window detaches only after both the platform open result and the exact
immersive generation's appearance have succeeded; a failed or missing appearance leaves it in
place. Window disappearance during the accepted handoff is not an exit and preserves the same
controller, `AVPlayer`, and audio path. Stale scaffold generations cannot bind player callbacks,
maintain SharePlay attachment, tick, or finalize. Cinema binds presentation callbacks once per
scaffold/controller pair using weak controller and session references. Queued delivery checks both
the binding owner and Cinema generation; disappearing scaffolds clear only their own binding.
Cinema measures and applies screen placement when the attachment or geometry changes.
Once calibrated, the same screen and geometry need no additional bounds measurement or
transform write. Disappearance clears the retained attachment.
Terminal controller stop releases all presentation callbacks. These lifetime guards preserve the
same controller during window-to-Cinema handoff. Do not restore a hidden second player or
reintroduce an AVKit-only control surface.

## Restart and cleanup principles

```mermaid
sequenceDiagram
  accTitle: Backend replacement and cleanup ordering
  accDescr: A Plex in-place restart first bounds and awaits the superseded transcode stop, detaches its now-dead item, starts the replacement session, and attaches the new item. Emby detaches the old item and awaits acknowledged prior-session cleanup before negotiating its replacement; unconfirmed cleanup blocks replacement. Jellyfin detaches, negotiates the replacement, stops the prior session as the new item attaches, then repeats that stop two seconds later.
  participant PC as PlaybackController
  participant AV as AVPlayer
  participant Backend
  participant Server

  alt Plex in-place restart
    PC->>Server: stop superseded transcode, bounded and awaited
    PC->>AV: detach old item
    PC->>Backend: decide and start replacement stream
    Backend->>Server: universal-transcode requests
    PC->>AV: attach replacement item
  else Emby reopen
    PC->>AV: pause and detach old item
    PC->>Backend: await exact prior-session stop
    Backend->>Server: bounded active-encoding cleanup
    Backend-->>PC: request acknowledgement
    alt acknowledged
      PC->>Backend: negotiate replacement after older transactions finish
      PC->>AV: attach replacement item
    else unconfirmed
      PC->>PC: retain cleanup authority and surface Retry failure
    end
  else Jellyfin reopen
    PC->>AV: pause and detach old item
    PC->>Backend: request replacement at target
    Backend->>Server: authenticated PlaybackInfo request
    Backend-->>PC: replacement stream and cleanup callback
    PC->>Backend: stop prior session without waiting
    Backend->>Server: active-encoding cleanup
    PC->>AV: attach replacement item
    PC->>Backend: repeat prior-session stop after two seconds
  end
```

- Restart player items rather than mutating a stale AVPlayer item in place when the server route changes.
- Relative jumps compose against the outstanding seek target before an accepted live clock.
  Once that hold clears, live time resumes precedence; an old pending-resume value must not
  override normal advancement. Generation fencing prevents an older completion clearing a newer hold.
- Preserve each backend lane's replacement order: Plex stops the superseded in-place transcode
  before replacement. Emby detaches the old item, awaits its exact-session stop acknowledgement,
  and serializes replacement negotiation through superseded-result cleanup. A failed stop retains
  retry authority and blocks a new encoder; terminal cleanup has only one bounded retry.
  Jellyfin negotiates the replacement first, then stops the prior encoding as the new item
  attaches and once more two seconds later.
  This Emby ordering addresses a reproduced [overlapping-session failure](https://github.com/jlipworth/Labstream/blob/main/docs/evidence/audits/2026-10-04-emby-reopen-session-overlap.md);
  acknowledgement is not proof of encoder-process exit.
- Surfaced failure also ends the current attempt: invalidate callbacks, cancel preparation,
  detach the player item, and stop its exact backend session without waiting for Close.
  The shared error surface uses the [stable playback codes](AGENT-PLAYBACK-TROUBLESHOOTING.md#playback-failure-codes),
  not raw server text. Explicit Retry joins pending cleanup before replacing the attempt and
  preserves trustworthy resume position, quality, approved consent, and user pause intent. The
  Retry task always releases its slot when it is not cancelled, including when a newer generation
  superseded it, so Retry cannot become unresponsive.
- Terminal stop detaches the player item before issuing server-stop requests so paused HLS
  resource loading cannot continue against a stopped session. UI teardown remains non-blocking;
  named probes join the controller-owned stop requests before publishing their final report.
  Completed requests alone do not prove server workers exited.
  MediaBrowser `playback.remote_stop_requested` / `playback.remote_stop_finished`
  diagnostics correlate a hashed play-session ID and report request acknowledgement only.
  Jellyfin can recreate a job from an already accepted HLS request while its stop endpoint
  drains the previously snapshotted job; see the
  [bounded cleanup investigation](https://github.com/jlipworth/Labstream/blob/main/docs/evidence/audits/2026-09-17-jellyfin-terminal-cleanup.md).
  Do not infer worker absence from acknowledgement or add unbounded cleanup retries.
- Keep Plex transcode stop, MediaBrowser progress-stop, and MediaBrowser active-encoding
  cleanup as distinct operations.
- Treat cleanup failures as non-fatal where the user-visible playback path can continue.
- Keep diagnostic fields shape-level and redacted: no full URLs, tokens, hosts, titles, or filenames.

## One play per viewing

Jellyfin and Emby add a play for every `Sessions/Playing` request they accept, so a viewing sends
one. `MediaBrowserPlaybackStartAuthority` records the accepted start for the life of the
`TimelineReporter`, which is the life of the `PlaybackController`:

- A quality change, a jump or track change that reopens the stream, and Retry each open a new play
  session. It reports `Sessions/Playing/Progress` with its own session ID and play method. That is
  enough for both servers to show it as playing, and the final stop names the newest session.
- If no start has been accepted yet, whichever session reports next sends it. If the server
  accepted one but its answer was lost, the app cannot know and sends another, which adds a play.
- Opening the film again or moving to another episode makes a new controller, and so a new play.

### Stopping the session that was replaced (Emby)

Emby times out a session it was never told to stop, about a minute after that session's last report,
and saves its position. That could undo the position the film was closed at (#810). So before an Emby
session's first report, `TimelineReporter` sends `Sessions/Playing/Stopped` for each earlier session
of the viewing that is still open, at that session's own last position. `MediaBrowserReplacedSessions`
keeps the list. This covers every reopen, because they all report through the same queue.

- The stop holds back reports only, never the stream. A report waits 3 seconds at most. Closing just
  after a reopen can wait twice, once for the report already under way and once for the final stop.
- At that limit, or if Emby refuses the stop, the report goes out anyway. The stop is tried again
  before the next report, three times in all, and once more before the final stop. If none is
  confirmed, Emby may still save the older position a minute later. It may also handle a stop it
  answered too late after the final one. The next report corrects either while the film plays, but
  nothing does after it is closed.
- A stop adds no play, and the new session's report shows the film as playing again.
- If the old session was in the last part of the film, the stop marks it watched. The timeout did the
  same a minute later.
- Jellyfin gets no such stop. It keeps the newer position without one, and there a stop that arrives
  late hides the new session. `scripts/live-probe.sh` checks both servers with
  `emby-replaced-session` and `jellyfin-replaced-session`.

## Watched state on exit

`TimelineReporter` owns the watched marker for one controller. The pure
`WatchedThreshold` policy in PMSKit counts an item as watched when the playhead is at or
past 90% of its duration, or at or past the start of an end-credits marker. A credits marker
counts only when it starts at or after 50% of the duration and before the end; with several
credits markers the earliest such start wins, so an opening-credits marker cannot mark an item
watched early.

- The 10 s heartbeat scrobbles Plex at 90% (`near_end`). Jellyfin/Emby heartbeats never
  mark played; those servers judge watched state from the stopped report at their own
  percentage.
- `stop()` is the single user-exit path: close, Back/Menu, Cinema exit, and item replacement
  (Play Now or an episode change rebuilds the controller). After the final `.stopped`
  report it calls `scrobbleOnExitIfWatched` with the terminal position (`exit`). This needs
  playback to have reached the readiness gate first, so backing out of a still-loading item
  whose saved resume point falls in the credits does not mark it watched.
- Play-to-end (`played_to_end`) and Up Next advance (`advance`) still mark watched
  unconditionally, also after their stopped report.
- Plex sends `/:/scrobble`. Jellyfin/Emby send `POST /Users/{id}/PlayedItems/{itemId}`,
  because a stop during credits often falls short of the server threshold. That request goes
  after the stopped report so it does not overwrite the played state and cleared resume
  position. On those backends an explicit mark after a stop the server already counted may
  increase the server-side play count by one more.
- `WatchedScrobbleLatch` latches only when a send succeeds. One send can be in flight at a
  time, a failed send is retried once straight away, ahead of anything queued since, and a second failure gives up for the
  session, so heartbeats and exit cannot loop. The latch survives Quality reloads.
- Diagnostics (`.timeline`): `timeline.exit_watched_threshold`,
  `timeline.scrobble_requested`, `timeline.scrobble_succeeded`, `timeline.scrobble_failed`,
  and `timeline.scrobble_gave_up`, each with its trigger and attempt where relevant.

## Formal model (TLA+)

`specs/playback/` holds TLA+ models of the restart, reopen, Retry and cleanup ordering described
above, checked with TLC. `specs/README.md` covers the layout, config kinds and how to run them.
`docs/plans/2026-11-25-playback-tla-model.md` records the findings, outstanding server checks
and remaining phases.

| Module | Models |
| --- | --- |
| `base/` | An abstract server holding encoding jobs per session id and incarnation, with nondeterministic acknowledgement, latency, failure, session-id reuse and server-recreated jobs; the controller's state and steps as shared operators. |
| `restart/` | The backend-agnostic controller core: generations, the current and cancelled-but-running tasks, seek hold, restart budgets, `PlaybackRestartIntent`, the Plex session-expiry one-shot reopen, the proxy slot, Close, failure and Retry. |
| `plex/` | The in-place order: stop the superseded transcode with a bounded wait, detach, start under a new session id, attach; the consent boundary. |
| `emby/` | Detach, the acknowledged exact-session stop barrier, then negotiate; `priorSessionStopUnconfirmed`; the consent boundary. |
| `jellyfin/` | Replace first, then the immediate and deferred prior stops and their reused-id skip; the documented overlap window. |
| `proxy/` | The PMSKit loopback proxy: listener stand-up and stop across actor hops, request handlers, upstream fetches and the upstream `URLSession`. |

What the models check, across the backends:

- at most one encoding session the client still owns per playback, outside Jellyfin's
  replace-then-clean-up window (`OneEncoder`);
- every session the client stops owning is sent a stop, and after Close, a surfaced failure or
  Retry every negotiated session is attached or stopped (`NoOrphans`);
- a stop for a superseded session never ends its successor, including with reused session ids
  and late acknowledgements (`StopNeverKillsSuccessor`);
- at most one live proxy listener, none after Close, and no upstream fetch after the proxy stops;
- stale seek completions and stale replacements never win over newer intent. Pause intent
  survives resume-seeks and Retry. Close detaches the item before server stops go out.
- The active scrubber releases an unlanded target at the first poll at or after 12 seconds.
  Dispatching a newer target starts its own timer. The model checks missed completions
  and the poll at exactly 12 seconds.
- The Plex checks follow manual quality changes and automatic bitrate decisions through
  the two-second stop wait. The overlap check observes the replacement request even
  when the server has yet to start the new job.
- Restarts without a user action are bounded. The Plex expiry cases distinguish a play request
  from a `.playing` observation on the current item. A silent reopen requires that observation
  and a fresh allowance. Three healthy heartbeat callbacks restore a spent allowance. A load
  resets the observation and retains the controller's heartbeat count.

Each model also has `Faithful-*-off` configs that reproduce historical bugs with their fix turned
off, among them the Emby reopen overlap of the 2026-10-04 audit (`emby/Faithful-EmbyOverlap-off`)
and the Jellyfin reused-id stop (`jellyfin/Faithful-JellyfinReusedIdStop-off`).

Some results depend on server behaviour the repository has no evidence for: whether PMS applies a
stop the client stopped waiting for, what one stop does to two jobs under one Plex session id, and
whether Jellyfin or Emby ever return a play-session id that was used before. Those results are
labelled conditional in each README, and #536 tracks the live checks that would settle them.
Server acknowledgement still proves only that a request was answered, not that an encoder exited.
