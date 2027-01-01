# Manual validation checklist

Use this matrix for current hands-on validation of Labstream. It records behavior that
requires a simulator, live server, host UI session, or physical Apple device; it is not a
release history or a substitute for automated checks.

Run the [automated gates](docs/TESTING-STRATEGY.md) before beginning this pass.
For UI changes, run the affected [server-free suites](docs/TESTING-STRATEGY.md#server-free-ui-suites)
one simulator at a time. Record any width or posture skips. Keep real authentication, server
streaming, transfer and physical-device checks open until independently verified.
Do not copy server URLs, tokens, usernames, media titles, device identifiers, or private
library screenshots into committed evidence.

## 1. Prepare the matrix

### Platform prerequisites

| Lane | Minimum setup | What this lane can prove |
| --- | --- | --- |
| visionOS simulator | Worktree simulator with the fixture servers or the player fixture, or an authorized live session | Shared compile/UI flow, routing, settings, browse, deterministic simulator checks; not headset rendering or durable off-head background behavior |
| Apple Vision Pro | Signed device build, awake/paired headset, same network as the server | Real video/audio rendering, Custom Cinema, immersive transitions, off-head lifecycle, background download continuation |
| iPhone simulator | `LabstreamMobile` on a compact-width simulator | Phone tab shell, login/browse/detail layout, player controls, orientation code paths; not PiP/AirPlay/cellular/background-device guarantees |
| iPad simulator | `LabstreamMobile` on an iPad simulator | Adaptive sidebar, regular-width grids/sheets, shared player UI; not physical background transfer or external-route behavior |
| iPhone Duo simulator | `LabstreamMobile` built with Xcode 27.1 or newer on the worktree `duowt-*` simulator with a Duo-compatible runtime; `scripts/duo-appresize.sh` for inner-size and DEBUG book/tabletop captures | Folded outer-display layout, vertical-bar safe-area clearance, inner-size layout against the `appResize` proxy, and book/tabletop layout against the DEBUG pose seam; not a real Device Hub or hardware fold |
| Physical iPhone Duo | Signed mobile build on the foldable | Real fold/unfold during browse and playback, both folded-landscape camera rotations, book and tabletop poses, PiP across displays |
| Physical iPhone/iPad | Signed mobile build with required trust/Developer Mode | PiP, AirPlay, Control Center/lock screen, audio routes, cellular policy, background transfers, Spotlight and App Intents |
| Apple TV simulator | Exact worktree `LabstreamTV` simulator; signed-in test session or production-isolated fixture | Ten-foot shell, deterministic focus/navigation, custom-player remote paths, and absence of downloads; not physical Siri Remote, HDR/audio/HDMI, lifecycle, or performance |
| Physical Apple TV | Install `LabstreamTV` through TestFlight or use a signed development build. Record the build, Siri Remote model and display/audio chain. | [Remote-only operation and focus](docs/TVOS.md#what-simulator-evidence-cannot-prove), system keyboard/dictation, HDR/DV, HDMI/audio, interruptions, lifecycle, accessibility and long-play performance |
| macOS | `LabstreamMac` under the worktree development identity, TestFlight or the App Store. Record the channel and build. | Native split view, menus, Settings window, keyboard/full-screen/media-key behavior, live playback and download reconciliation |

- [ ] Record the exact target/scheme, configuration, OS/runtime, app marketing/build ID,
      and whether this is an upgrade install or a fresh container.
- [ ] Ensure only the intended simulator/device is in use and that the backend server is
      reachable over the network path being tested.
- [ ] Prepare non-sensitive samples that cover a movie, a multi-season show, an episode
      with resume progress, music, multiple audio/subtitle tracks, and each required
      download/playback route.
- [ ] For background and failure tests, prepare controlled network interruption, device
      lock/background, and process-termination steps before starting.

### Backend prerequisites

| Backend | Required account/server state | Backend-specific coverage |
| --- | --- | --- |
| Plex | Account sign-in plus at least one reachable discovered server | PIN/link and on-device web auth, server selection, native hubs/search/music, direct/transcode playback, original/optimizer downloads |
| Jellyfin | Reachable server and user; Quick Connect enabled if that method is under test | Credentials/Quick Connect, MediaBrowser Home/search/music, PlaybackInfo/reopen/progress, original and transcode/remux downloads |
| Emby | Reachable server and user; linked Connect account if that method is under test | Credentials/Connect PIN and multi-server choice, MediaBrowser Home/search/music, PlaybackInfo/reopen/progress, original/remux/Convert downloads |

Run shared rows once per affected backend, not only against Plex. When a behavior is
backend-specific, mark the other backend cells not applicable rather than silently
skipping them.

## 2. Authentication, restore, and backend switching

| Check | Plex | Jellyfin | Emby |
| --- | :---: | :---: | :---: |
| Fresh sign-in reaches a browse-ready server without exposing credentials | [ ] | [ ] | [ ] |
| Saved session restores through the neutral Connecting screen without flashing login | [ ] | [ ] | [ ] |
| Invalid/revoked credentials return to a clear sign-in state | [ ] | [ ] | [ ] |
| Disconnected cold launch with a completed local file opens restricted Offline mode and plays without a server request | [ ] | [ ] | [ ] |
| Restricted Offline shows "Server unreachable" as a subtitle (visionOS: toolbar) with Reconnect, Sign In and Settings all reachable; nothing overlaps the title (#415) | [ ] | [ ] | [ ] |
| A revoked (401) or refused (403) saved session at cold launch shows sign-in, not Offline, even with a completed local file | [ ] | [ ] | [ ] |
| Explicit sign-out clears the active runtime lane and stops stale music | [ ] | [ ] | [ ] |
| Reauthentication to the same server refreshes browse state and navigation identity | [ ] | [ ] | [ ] |

- [ ] Plex linking shows a usable code and on-device sign-in fallback; discovered server
      selection and reachability reporting agree with the server actually used.
- [ ] On two physical devices using the same iCloud account, verify the intended Plex-token
      synchronization policy while device/client identifiers remain distinct. Confirm
      Jellyfin and Emby sessions remain per-device.
- [ ] Jellyfin credentials and Quick Connect both handle success, cancellation, timeout,
      disabled Quick Connect, and bad credentials without leaving a polling task active.
- [ ] Emby credentials and Connect PIN both handle success, cancellation, timeout, and bad
      credentials. If Connect returns multiple servers, only the chosen server is exchanged
      and applied.
- [ ] Jellyfin and Emby username/password sign-in with a wrong password says "Invalid … username
      or password"; with a disabled account or one not allowed remote access (HTTP 403) it says
      the account isn't allowed to sign in instead.
- [ ] Switching to a backend with saved credentials restores it without bouncing an already
      mounted browse UI to Home/login; switching to an unconfigured backend presents login.
- [ ] Switch repeatedly among all configured backends. Online navigation/search/music state
      must reset to the new browse session, while cross-backend Offline rows remain present.
- [ ] Leave queued work for an inactive backend, relaunch, and confirm restore hydrates that
      saved lane sufficiently for its own download recovery without changing the visible
      active backend.
- [ ] With 2+ backends signed in, use Sign Out of All Backends (Settings, or the macOS
      Account menu). Confirm the confirmation dialog names exactly the affected backends,
      Jellyfin/Emby remote sessions are revoked, all three backends' credentials are
      cleared, the active backend resets to Plex, Spotlight index is cleared, and in-flight
      downloads for every backend pause without losing records or files. Also confirm the
      action is hidden/disabled when only one backend has a saved session.
- [ ] **Privacy and support links (App Store 5.1.1(i)):**
      - Sign-in screen: on iPhone, iPad, Vision Pro and Mac, Privacy Policy and Support open in the browser. On Apple TV, the privacy address is shown under the logo.
      - Settings ▸ About: Privacy Policy, Support and Email support@labstream.app open the right page or a new mail message. On Apple TV, Privacy Policy and Support each open a QR code that scans to the right page.
      - Mac: Help ▸ Labstream Support, Email Support… and Privacy Policy work.
- [ ] #687 (untested, needs a physical iPhone and a Plex server with remote access): open the app on
      home Wi-Fi, open a movie's page, then turn Wi-Fi off and return to the app on mobile data. Within
      about 10 seconds Settings → Server shows a different Connection, the movie's page is still open,
      browsing works, and the quality footer names Internet/Remote. Turn Wi-Fi on again: it returns to
      the home connection and Home/Local.
- [ ] #687 (untested, same setup): repeat with music playing and with a film playing. Changing the
      connection does not restart either one. The next track and the next video use the new
      connection. Repeat with a VPN turned on and off, and with Airplane Mode for a minute.

- [ ] Server address check (untested, needs a physical iPhone and a Jellyfin or Emby server on a local
      `http` address): start a film, a song and a download at home, then join another Wi-Fi network and
      return to the app. It reports that the server can't be reached and stays signed in. Back home,
      browsing, music and the download continue without signing in again.
- [ ] Sign-in through a redirect (simulator test for Jellyfin; untested on a device): sign in to Jellyfin or Emby
      with an address that redirects to another host name. Settings → Connection shows the final address.

## 3. Browse, search, and detail

- [ ] In light and dark appearances, detail metadata remains readable over the artwork.
      A library named for its type and a matching single Search rail each show one heading.
      Check that a typical five-badge version leaves the chapter count visible at the default
      phone text size. Longer technical summaries should scroll horizontally.
      View All retains its search term and source library. Check that clearing filters restores
      A–Z on the default sort, then jump to the last letter on each backend.

Run these rows for every configured backend and in both compact and regular-width UI when
layout code changed.

- [ ] Home loads the correct shape: Plex native hubs, or Jellyfin/Emby Continue Watching,
      Next Up, and per-library latest rails. One failed MediaBrowser rail degrades the page
      without blanking successful rails.
- [ ] Hidden-library preferences affect Libraries and MediaBrowser Home consistently and
      remain scoped to the stable backend/server/user identity after reauthentication.
- [ ] Library roots open the correct backend, paging fills sparse grids without duplicate or
      missing cells, prefetch does not reorder content, and pull-to-refresh retains a valid
      state.
- [ ] On Plex, Jellyfin and Emby, a library opens without an error, also when you change its sort
      while it loads or leave it and open another at once. Its saved sort and filter apply (#652).
- [ ] With alphabetical sorting on iPhone/iPad (and Mac when that surface is in play), the
      trailing A–Z rail lands near the requested section and does not cover or steal taps
      from the last poster column. Nonalphabetical sorts hide it. visionOS and tvOS use the
      Jump control instead of that trailing rail.
- [ ] Shows open seasons and seasons open numerically ordered episodes. Multiple physical
      versions of the same visible episode produce one understandable row rather than
      indistinguishable duplicates. On a wide iPad, switch seasons in landscape and check
      that the episode list updates alongside the posters. Rotate back to portrait and
      open an episode from the selected season.
- [ ] Search cancellation and rapid query changes do not show stale results from an earlier
      query or backend. Results are grouped sensibly by library/media type and deduplicated.
- [ ] Music search results route to music detail/playback; video results route to video detail.
- [ ] With a search result's detail open, ⌘F (iPad keyboard, visionOS, Mac) returns to the
      Search root with the field focused; plain Search-tab reselection keeps the detail. On
      Mac, editing the toolbar query to a new non-empty value shows its results, not the
      detail ([#334](https://github.com/jlipworth/Labstream/issues/334),
      [#335](https://github.com/jlipworth/Labstream/issues/335)).
- [ ] Apple TV: Search uses the system keyboard row with results updating below it. Hold the
      microphone button and dictate: results appear without a Done step. With a result's
      detail open, move up to the tab bar and press Select on Search: the detail closes and
      the query and results are still there (Select on any other current tab returns to that
      tab's root). Moving back Down instead keeps the detail.
- [ ] On Apple TV, use only the remote to retry a failed Home or Search load. Keep the
      current query and open the recovered item. In Libraries, jump to a letter and press
      Select to open the first matching item. Back restores that item's focus. If you move
      to Filter before the page arrives, focus stays on Filter. Clear an active filter and
      confirm focus returns to its menu. Sort by Title Z–A and open the new first movie.
- [ ] On Apple TV, enter Music, follow Recently Added through View All, and return to the
      same card. Play a recent song, move down to the mini-player, open Now Playing and
      press Down to reach Close Now Playing. Closing leaves music playing. Stop Music
      clears the player and returns focus to the song you started. Start another song
      without reopening Now Playing. Hold Select on an upcoming song and move it up.
      Check focus follows that song and Select plays it. Move an upcoming song down,
      remove it and check focus stays on the next song in the list. Choose a track past
      the first screen, clear upcoming songs, and check focus stays with the playing song.
      Back returns to Queue.
      Pause, skip and stop with visible focus throughout. Back during video preparation
      leaves the song playing. A movie that opens takes control of Play/Pause.
- [ ] In Now Playing on Apple TV, pause a song and use the ten-second buttons on
      either side of the progress bar. Two skips forward and one back should leave
      the same track paused ten seconds later. Toggle Shuffle, cross the playback
      buttons with Right and cycle Repeat through all tracks, one track and off.
- [ ] In Apple TV Settings check that local and remote quality are both labeled. Enter
      local quality and press Back. The value and focus stay on the same setting.
- [ ] Apple TV browse layout: a library section, a collection, a Home rail's View All, and a
      show's season grid fill the screen width (five library columns, four larger season
      posters at 1920 × 1080) with no wide empty border. Show, season, collection, album,
      artist, and playlist pages have no dimmed system title over the content; a season page
      names itself with a one-line "Show · Season N" header that sits just below the tab bar.
      Search results start right under the keyboard row, and a hub titled like its library is
      not headed twice.
- [ ] Apple TV episode detail: the show line links to the show and to "Season N". Previous and
      Next (with their S/E codes) step through the show across season boundaries, never into
      Specials from a regular episode, and are absent at the first/last episode. Stepping
      replaces the detail: Back returns to the page the episode was opened from, not to each
      episode visited.
- [ ] iPhone and iPad show page: seasons and Resume appear independently. After watching part of an
      episode, or Mark Watched on an episode or season, going back to the show gives the new Resume
      episode and time left (#690). On Apple TV, the next episode's watched mark is also current.
- [ ] Home refreshes Continue Watching / On Deck in place (no skeleton flash) about two seconds
      after the player closes and after the app returns from the background; a failed refresh
      keeps the existing rails. Applies on every platform.
- [ ] Detail refreshes authoritative metadata, keeps the selected media version valid, and
      applies watched/unwatched changes to subsequent browse state.
- [ ] Play and Download operate on the leaf/version shown in detail, not its show/season
      container or a stale item from a previous backend session.
- [ ] Poster/artwork requests authenticate correctly for the active backend and fail to a
      privacy-safe placeholder without logging a token-bearing URL.
- [ ] On a physical iPhone against Emby, Recently Added TV Shows prefers a season/series Primary
      poster when available; a Thumb-only episode keeps a 16:9 request and is cropped, not warped,
      into the poster card. Also regression-check one movie rail and one missing-parent episode
      fallback (regression coverage for the fixed #245 warped-artwork defect).
- [ ] **iPhone Duo browse (#419):** Folded portrait and both folded-landscape rotations keep
      shelves, View All, detail titles and actions clear of the vertical bar's column (rails clip
      at the content region and a tap on the column over a clipped card does nothing); grids are
      3 folded portrait / 4 folded landscape / 3 upright / 4 sideways; unfolded sideways shows the
      show | season split and Downloads stays one list; book keeps the grid's outer margins with a wide hinge
      gutter. Simulator evidence (2026-10-26): `LabstreamMobileLiveDuoUITests` folded runs and the
      gallery in `artifacts/duo-final/gallery/` (gitignored) cover every surface; inner sizes
      come from the appResize proxy, which has horizontal bars. Open: the inner display with its
      own vertical bar, real Device Hub folds (Resolved decision 9) and the physical iPhone Duo.
- [ ] **Settings two columns (#419):** On an unfolded iPhone Duo and on iPad in regular width,
      Settings shows the category list beside the selected category (only that row is amber);
      in book pose the split sits on the hinge. Scroll the folded Settings sheet to a section,
      unfold: that category is selected; select another, fold: the sheet opens at it. Compact
      iPad (Slide Over) keeps the single form in the sheet. Simulator evidence (2026-10-26):
      `testRegularWidthSettingsShowsCategoriesBesideTheDetail` on iPad, appResize captures of
      both hand-off directions and book on the Duo. Open: the physical Duo and real folds.
- [ ] Home Continue Watching and On Deck render poster cards (episodes show season/show posters)
      whether a movie or an episode was watched most recently, on Plex, Jellyfin, and Emby.

## 4. Shared video playback

### Playback integration follow-up

- [ ] Keep the P7 HDR10 experiment default-off and DEBUG macOS-only. Any opt-in
      hardware trial must use the explicit source/copy gates from the P7 investigation;
      no automatic Release fallback or native P7 Dolby Vision support is claimed.
- [ ] Seek forward and backward beyond the buffer, pause/resume, switch audio and restore it,
      and close/reopen. Confirm picture, sound, HDR output, and server-session cleanup.
- [ ] Through a local compatibility proxy, Stats shows Observed as
      “Unavailable (local proxy)”, not localhost transfer speed.
- [ ] Local proxy stop (#524, #533, #534): on Emby, resume a transcoded HLS title partway through, seek,
      change quality, then Close while it is buffering. Resume it again and Close straight after a seek. Each restart plays from the right place, and
      the server sees no segment request after Close. Repeat on Plex with the experimental Dolby
      Vision signalling setting on and a Profile 8 title.
- [ ] Resume on a slow connection (#822): on Emby, resume a converted film partway through while the
      connection is slightly slower than the stream. It starts, with pauses to buffer, instead of failing with
      `LS-PB-003` after about 25 seconds. `testEmbyResumesOnASlowConnection` sets this up on the simulator.
- [ ] With manual/Off subtitle preferences, stale account-selected source metadata does not
      check a subtitle row. An explicit player selection still wins. If the chosen subtitle
      needs video encoding, consent remains required; switching Off can return to video copy.
- [ ] Jellyfin encoding choice during a slow stop (#531): with Original quality and a video that
      needs encoding, delay the server's answer to `DELETE /Videos/ActiveEncodings`, then pick a
      lower quality before "Allow video transcoding?" appears. After the new stream plays and the
      delayed answer arrives, playback continues. Close ends its encoder on the server.
- [ ] Error-overlay recovery (#526, #527, #530, #539), on Plex, Jellyfin and Emby: force a
      playback failure (drop the server or network mid-play), then change quality from the
      overlay and Close. Confirm on the server that the replacement session ends at once, that
      the failed session's encoder is gone before the replacement starts (no two encoders), and
      that Retry still responds afterwards.
- [ ] Delay failure cleanup to just before and just after 20 seconds. On Retry and on an overlay
      quality change, verify the replacement gets its own full reconnect deadline. Reject the
      new negotiation and verify its code appears. Count Plex stops across both clients and
      confirm only one acknowledged stop precedes replacement. On Jellyfin change quality
      during Retry's re-send and confirm that its success permits replacement without a third DELETE.
- [ ] With the server unreachable during the failure, tap Retry: expect LS-PB-008 while the old
      stop cannot be confirmed; restore the network and tap Retry again: the stop is re-sent and
      playback resumes, with one encoder on the server.

### Common player matrix

Run the applicable rows for Plex, Jellyfin, Emby, and a local offline file. The app-owned
`CustomPlayerView`/`CustomPlayerChrome` is the only expected shipping player surface.

| Behavior | Plex | Jellyfin | Emby | Offline |
| --- | :---: | :---: | :---: | :---: |
| Starts with visible preparation/buffering status, then renders video and audio | [ ] | [ ] | [ ] | [ ] |
| Resume begins at the expected offset and respects resume-rewind preference | [ ] | [ ] | [ ] | [ ] |
| Play/pause, relative seek, scrub-to-final-target, and Close are deterministic | [ ] | [ ] | [ ] | [ ] |
| Rapid opposite relative jumps compose against the newest held target, not stale player time | [ ] | [ ] | [ ] | [ ] |
| Eight chapter jumps a few seconds apart in a converted film all play the right scene. On Plex the later ones may wait up to ten seconds with a spinner (#694) | [ ] | [ ] | [ ] | [ ] |
| Jellyfin HLS copy and transcode both resume after a deep seek. Check moving video, advancing time, positive buffer and preservation of explicit pause | [ ] | [ ] | [ ] | [ ] |
| Emby audio/quality/deep-seek reopen awaits old-session acknowledgement; failed stop blocks replacement and Retry preserves position | [ ] | [ ] | [ ] | [ ] |
| Audio/subtitle selection matches the running stream and survives applicable reopen | [ ] | [ ] | [ ] | [ ] |
| Chapters and trick-play thumbnails use the correct remote/local provider | [ ] | [ ] | [ ] | [ ] |
| Chapter thumbnails: open Chapters ~1 min into an online title with many chapters — cards near the current chapter are already warm; close and reopen the panel — every loaded card renders immediately with no shimmer; Up Next advance shows the new item's thumbnails, not the previous item's | [ ] | [ ] | [ ] | [ ] |
| Playback failure becomes a stable error with an explicit working Retry | [ ] | [ ] | [ ] | [ ] |
| End of playback advances Up Next or closes cleanly when no next item exists | [ ] | [ ] | [ ] | [ ] |

- [ ] Open a film or episode, then make requests for that one item's details fail. The fault proxy
      that `scripts/fixture-simulator-check.py` starts can do this. Wait ten seconds, then press
      Play. A red message under the actions says the details couldn't be loaded. Mark Watched,
      Download (not on Apple TV) and Watch Together (Apple Vision Pro only) show the same message.
      Restore the server and press Play again: the message clears and the video starts. If you
      leave the page or pick another version before the request fails, no message appears. On Apple
      TV, focus stays on the pressed button as the message appears and clears. Repeat on Plex,
      Jellyfin and Emby. The live fixture tests cover Play on iPhone and Apple TV. Watch Together,
      picking another version, iPad and Mac are open (#736).
- [ ] Jellyfin and Emby quality setting (#691): on home Wi-Fi with a private address, a `.local`
      name and a home domain that resolves to a private address, the Settings footer says
      **Current Home/Local cap** and playback starts at that quality. With the server's public
      address, from another network, and through a VPN, it says **Internet/Remote**. An idle VPN
      at home still gives Home/Local. A file this device can't play at Original asks before it
      converts.
- [ ] Changing quality rebuilds at the current final playhead, stops superseded server
      sessions/encoders, and does not create a hidden retry or transcode loop.
- [ ] Jellyfin/Emby reopen sends the selected quality, audio, subtitle, play-session, and
      media-source state; progress start/update/stop reaches the correct backend.
- [ ] Emby Original 4K video-copy title with DTS/TrueHD (converted) and with AC-3 audio: audio plays
      continuously from start, after a deep seek, and after resume (#420). The Stats panel says
      "audio is converted" and shows the delivered codec under "This device" when Emby converts.
- [ ] Plex timeline updates on play/pause/stop and near-end watched state. Jellyfin/Emby
      video progress likewise updates Continue Watching after reopen.
- [ ] On Jellyfin and Emby, play a film briefly without completing it. Verify one play-count
      increment per viewing, including when pausing during startup and after a quality change, an
      audio change and a far jump (#712). Opening the film again adds another.
- [ ] On Emby, play a film for half a minute, jump far ahead, let it play for 15 seconds and close
      it. Two minutes later the resume position is still where it was closed (#810).
- [ ] On Plex, Jellyfin and Emby, Retry after a playback failure, play on, then close. Separately,
      let a film end, scrub back, play on, then close. Each time the server shows the film playing
      again, keeps the new position and ends the session on close. Jellyfin and Emby add one play.
- [ ] On Plex, press Play and close the player before the picture appears, once at Original and once
      at a lower quality (#525). It closes at once, and the server dashboard shows no conversion a
      minute later. Then play another film at once: it plays normally.
- [ ] Long pause: pause a Plex transcode or Direct Stream session for 2+ minutes (Apple TV
      first, where 30–60 s used to fail), then press Play. Playback resumes at the paused position
      with no `LS-PB-002 · HTTP 404` card. Diagnostics show `playback.paused_keepalive_started`,
      ticks without `paused_keepalive_ping_failed`, and `paused_keepalive_stopped reason=play`.
      Repeat on Jellyfin and Emby: resume works and the server dashboard shows the session paused,
      not dropped. If PMS still reaped the job (for example after backgrounding), resume shows at
      most one `playback.session_expired_reopen` and a brief reconnect, never a loop; a second
      404 within ~30 s of playback surfaces Retry.
- [ ] Exit during end credits (an episode with a credits marker, before 90%) and exit past 90%
      before the next heartbeat each mark the episode watched and advance On Deck / Next Up on
      Plex, Jellyfin, and Emby. Exiting before the credits marker leaves it in progress, and
      backing out of an episode that is still loading never marks it watched.
- [ ] With Jellyfin or Emby active, Settings hides Up Next and Burn Subtitles (and the skip
      options on Apple TV); switching back to Plex restores them with their saved values. All
      rows and footers wrap without clipping at the largest accessibility text size.
- [ ] Skip Intro/Credits appears only inside valid marker ranges and automatic/manual
      preferences behave as configured.
- [ ] Network loss or a starved stream shows buffering/reconnecting/failure status instead
      of a black surface with no explanation. Recovery never revives a superseded player.
- [ ] Buffering overlay timing: waits under ~0.6 s show nothing; a sustained wait shows a
      spinner only (no card), escalating to the card with Pause after ~3.5 s; brief
      waiting/playing chatter never flickers; pausing during a wait shows the "Resume when
      ready" card at once; reconnect/failure appear immediately. With chrome visible, the
      spinner/card sits between the top bar and the scrubber (iPhone landscape, iPad both
      orientations). Let the playing controls hide, check that the buffering action remains
      reachable, then reveal the controls again. The status transitions should animate.
- [ ] Stats reports source, decision/play method, rendered stream, bitrate, audio,
      and HDR facts without private server or media identifiers.
- [ ] At Original quality, play a film that needs its video converted and open Stats behind the
      "Allow video transcoding?" question: it says "Waiting for permission to transcode" in gray,
      not "Direct play". Not Now changes it to "Not playing yet"; allowing it ends at
      "Transcoding" (#654).
- [ ] On Plex, Jellyfin and Emby, seek forward across a buffer gap, then backward. Reopen
      Stats and confirm Buffer follows the current position. Pause during a seek and verify
      the target releases on landing or after 12 seconds of active UI time. During rapid
      scrubbing, the label follows the target and a late thumbnail never replaces a newer one.
- [ ] **Stats redesign (#331):** Stats opens on the compact summary, and See more / Show less
      switch in place and are remembered across launches. The device node colors only the
      streams the server converted; Buffer shows red only after a stall. At accessibility text
      sizes, tiles stack instead of wrapping. VoiceOver reads the chain as one sentence and each
      tile as label plus value. Copy diagnostics pastes without track titles. On tvOS, focus
      reaches See more, the section picker, and Show less with the Siri Remote. See more moves
      focus to the section picker and Show less returns it to See more; Back from either view
      closes only Stats and focuses the Stats button (#668).
- [ ] **Stats palette and route (1.8.0 build 1653):** on every platform only the direct-play path
      is green; copy and encode paths are neutral gray. Over Tailscale or another VPN (including a
      100.64.0.0/10 address), Connection reads VPN, and a resolvable custom domain is never
      Unknown.
- [ ] **visionOS playback explanation (#203):** open Stats during each representative
      lane below. Confirm the reason line and the Video section's Decision rows (headline and at
      most two useful reasons) agree with the active result. The normal player must not show raw reason arrays, backend prose, URLs,
      tokens, host/server names, titles, paths, item/media-source/play-session IDs, or client IDs.

| Active lane (manual live-server validation) | Plex | Jellyfin | Emby |
| --- | :---: | :---: | :---: |
| Original-file Direct Play says no server transcode is active | [ ] | [ ] | [ ] |
| Direct Stream/remux says video is copied/repackaged without claiming a video re-encode | [ ] | [ ] | [ ] |
| Audio-only transcode says video is copied and identifies audio conversion when supported by backend evidence | [ ] | [ ] | [ ] |
| Video transcode identifies a normalized codec/profile/resolution/range cause when the server reports one | [ ] | [ ] | [ ] |
| A numeric quality choice reports a **Labstream-requested** quality cap without claiming unrelated runtime proof | [ ] | [ ] | [ ] |
| Selected subtitle burn/compatibility explains the active result after selection; it does not duplicate #248's pre-selection warning | [ ] | [ ] | [ ] |
| No-fallback Dolby Vision: Plex/Jellyfin report the **Labstream-requested** server tone-map; Emby **blocks** Profile 5 instead of requesting a tone-map (a refused/failed open is the correct result). Visual correctness remains a physical Vision Pro gate | [ ] | [ ] | [ ] |
| Missing/unknown backend reasons degrade to a short unknown explanation without crashing | [ ] | [ ] | [ ] |

- [ ] Export privacy-safe diagnostics for at least one lane per backend. Confirm only the
      normalized lane, reason buckets, provenance, codec/container/HDR classes, and app-requested
      policy facts appear; raw `TranscodeReasons` and session/backend payload values do not.
- [ ] Validate SDR, HDR10/HLG, supported Dolby Vision with fallback, and no-fallback Dolby
      Vision policy using appropriate samples. Treat visual HDR/DV correctness as a physical
      display gate, especially on Apple Vision Pro.

- [ ] **Plex, HDR film at a limited quality (#680):** choose 4 Mbps for an HDR10 film that Plex has to
      convert. It must play, resume and seek with colors close to Original on an SDR and an HDR display.
      Repeat with a Plex server that has HDR tone mapping turned on, and with a Dolby Vision film.

### Platform-specific video behavior

- [ ] **visionOS:** Windowed playback remains interactive; entering user-visible Custom
      Cinema keeps the same controller/playhead/chrome, dismisses/reopens the main window
      cleanly, and returns to the originating detail or Offline row. No retired theater-prototype
      route, scene, or settings surface exists; Custom Cinema is the sole immersive player.
- [ ] **visionOS Now Playing:** Video publishes title/context, duration, elapsed time, playback
      rate, and authenticated artwork. System play, pause, toggle, 10-second back, 30-second
      forward, and absolute-position seek control the current video. Closing clears item metadata
      and the scoped session's command targets; repeated video sessions do not accumulate targets,
      and resuming music republishes its own Now Playing information and commands.
- [ ] **iPhone:** Full-screen video requests the intended landscape orientation and restores
      the prior orientation policy on close. Ordinary backgrounding pauses, while active PiP
      or AirPlay is allowed to continue.
- [ ] **iPhone player layout (#258):** In landscape, with the same chrome state, the top row,
      transport, scrubber and menu row sit in the same place and size for a pillarboxed
      (16:9 or 4:3) and a letterboxed (2.39:1) title, for streamed and downloaded playback, and
      with Quality available or dimmed. The menus are labeled whenever they fit, with Quality first. No control is clipped by the rounded display corners.
      Simulator fixture evidence exists; physical-device confirmation is open.
- [ ] **iPhone Duo player poses:** Folded landscape keeps the chrome below the top status strip
      and the bottom row clear of the camera island (both rotations). Unfolded upright overlays
      the video rectangle; sideways shows the hover preview with a trackpad. Book moves the
      transport, title, scrubber and menus into the trailing half; tabletop shows the picture
      above the hinge and a deck below that does not auto-hide. Folding or unfolding mid-playback
      never stops, reloads or seeks. Simulator evidence (2026-10-26): the folded Duo UI smoke
      (`LabstreamMobileLiveDuoUITests`, both folded-landscape rotations through the DEBUG orientation
      route) and the book-override test pass; the appResize proxy flipped 669x951 / 466x678 /
      951x669 during playback with one `playback.session_start`, no stop, no view disappear and
      an advancing playhead; DEBUG book and tabletop captures match the design. Open: the
      camera-island trim and which rotation is camera-leading (no occlusion region in the
      simulator), the inner display's own vertical bar, a real Device Hub unfold, and the
      physical iPhone Duo.
- [ ] **iPadOS:** Player layout and menus work in regular and compact multitasking widths;
      PiP, AirPlay, keyboard controls, and the adaptive sidebar do not strand presentation.
- [ ] **iPad pointer preview:** Continuous pointer movement over the timeline advances the
      preview without waiting for the pointer to become still. Repeated events for the same target
      share one in-flight thumbnail request, rapid target changes reject stale completions, and
      hover never steals touch/drag slider interaction.
- [ ] **iOS/iPadOS hardware:** Control Center, lock screen, headphones, route changes, and
      interruptions control the active video rather than resuming suspended music underneath.
- [ ] **tvOS:** Using only Siri Remote input, hidden chrome reveals predictably; the focusable
      timeline scrubs and commits without double seeks; holding Left or Right keeps scrubbing
      and speeds up, and stops on release (#458). Reversing direction or starting a new
      scrub draft begins with a ten-second step. Menu/Back dismisses a submenu before
      exiting playback; every quality/audio/subtitle/chapter/speed/Stats action is reachable; and
      focus returns coherently after auto-hide, errors, item completion, and player close.
- [ ] **tvOS:** Skip Intro/Skip Credits, Up Next's Play Now, and the primary action of a center
      dialog (playback failure Retry, "Allow video transcoding?") take focus when they appear,
      so one Select acts on them (the reconnecting card's Close is reachable, never auto-focused); Skip Intro keeps focus while the chrome
      auto-hides; and a single Up from any menu-strip button (leading or trailing) reaches them.
      Cancel Up Next returns to the timeline and Play Now opens the next episode.
      The transcode-consent prompt keeps focus on its two choices. Play/Pause leaves it open.
      Allow starts playback. Not Now focuses Retry. Select to try again and check that
      the same unsupported source still requires approval. Decline again and press Down to reach Close.
      Only the focused button lights up as you move between Retry, Close and Report a problem. See the
      [simulator scenarios](docs/TVOS.md#player-focus-for-on-screen-actions).
- [ ] **tvOS:** After Next or Previous on an episode page, Play or Resume has focus while the page
      loads and after it loads. Moving away during a slow load keeps the new focus (#659).
- [ ] **tvOS hardware:** system Play/Pause (no video Now Playing is published, by design),
      interruptions, routes, HDR/DV, HDMI audio, background behavior, and long-play
      thermal/memory behavior are proven on a physical Apple TV.
      Simulator focus and remote automation cannot satisfy these cells.
- [ ] **macOS** — Verify that overlay/full-screen presentation, Escape/Close, toolbar visibility,
      menu commands, media keys, Now Playing ownership, and restoration to the prior split-view
      state all behave natively.

### Watch Together / SharePlay (physical Vision Pro only)

This feature is visionOS-only. A simulator build can prove compile, launch, routing, and sheet
lifecycle, but synchronized transport and participant semantics require two physical Apple Vision
Pro devices in the same FaceTime SharePlay session. Use non-sensitive media descriptions in notes;
never capture account names, server addresses, provider IDs, item IDs, or activity payloads.

- [ ] Install the same signed build on two headsets. Sign each participant into their own account
      and server session; include one same-backend run and, where equivalent catalog media exists,
      one cross-backend Plex/Jellyfin/Emby resolution run.
- [ ] While the system activation flow from A is still pending, invoke Watch Together again.
      Activation remains single-flight: there is one prepared/activated activity, and ready or active
      state cannot replace the live session with a second request.
- [ ] From headset A, start Watch Together for one movie or episode. Headset B sees the disclosed
      title/catalog-matching explanation, resolves only through B's current authenticated backend,
      and either auto-matches deterministically or requires explicit local selection.
- [ ] While B is resolving, A reports it as resolving and requires an explicit “start with ready
      participants” acknowledgement. Cancel once from the activation UI and once from A's ready
      state; neither device should launch playback or retain an active/ghost participant.
- [ ] With both ready, start from A. Each headset negotiates and reports playback through its own
      credentials/server session, then play, pause, absolute seek/scrub, relative skip, and playback
      rate remain coordinated without duplicate transport actions or a private server identifier.
- [ ] Join B after A has already started. Exactly one already-started participant re-broadcasts
      the current started state, even if the initiator has left; B resolves locally, launches exactly
      once, and attaches to the current group timeline instead of waiting for an old one-shot message.
- [ ] Enter and exit Custom Cinema on each headset independently. The window-to-Cinema handoff keeps
      the same controller and SharePlay coordination; quality/track changes or a retry that replaces
      `AVPlayerItem` reattach and remain synchronized.
- [ ] While the same item is already playing privately, join its Watch Together session so routing
      opens the coordinated replacement player. Dismissal of the superseded private player does not
      leave the new session; a later genuine Close does leave instead of keeping a ghost session.
- [ ] Have B leave, lose media availability, and disconnect from FaceTime in separate runs. A prunes
      B from readiness/participant state and continues or leaves clearly; B shows a non-sensitive
      unavailable/ended state and can later start a fresh session.
- [ ] Switch backend/server/account on one participant while ready or active. That device leaves the
      old activity before any same-shaped local item can be treated as active. Ordinary non-SharePlay
      playback, progress reporting, transcode cleanup, and music Now Playing remain unchanged after
      the session ends.
- [ ] Review the GroupActivity invitation, in-app disclosure, diagnostics, unified log, and any
      exported evidence for tokens, URLs/hosts, account/library/item IDs, filenames, media-source or
      play-session IDs, device identifiers, and private paths. Record only a privacy-reviewed result.

## 5. Downloads and Offline

The downloads overhaul's deterministic pin suites and Mac hosted command are documented in
[Testing strategy](docs/TESTING-STRATEGY.md#downloads-overhaul-pin-suites). Their results do not
check off the live-server or physical-device items below.

- [ ] On iPhone, iPad and visionOS, choose Delete on an unfinished download. Confirm the
      dialog names the selected title and offers both Delete Download and Cancel. Cancel
      should leave the row and its actions available.
- [ ] Reject or supersede an offline launch while orientation is suspended: no stale player
      appears and orientation returns to the surface.
- [ ] Sign out with an encoder-release journal write held or failed: UI remains responsive,
      records stay parked, and recovery retains exact cleanup authority without clearing a newer handle.

This section applies only to visionOS, iOS/iPadOS, and macOS. The tvOS app must compile
without the Downloads capability and expose no Offline tab, download action, storage control,
background-session registration, or migration/recovery work.

### Library schema reset (schema v5-only)

- [ ] Launch a v5 build over a pre-v5 download library (schemas 1–4, including v4): startup fails
      closed on the old schema, drains old OS tasks, quarantines the old root, and installs a fresh
      empty v5 store with no pre-v5 rows kept and no upgrade notice.
- [ ] Any embedded v4 `deletionPendingCleanupIntents` are extracted, ownership-validated, and
      durably persisted into `download-cleanup-intents.json` before quarantine so pending server
      cleanup jobs still cancel (Plex: a completed render stays).
- [ ] A corrupt, unreadable, or newer-schema (downgrade) index fails closed without wiping disk
      state.
- [ ] Deleting a download during Plex optimize preparation never leaves a new optimize job on
      the server.
- [ ] Deleting an active download stops its transfer promptly. Check the network activity or
      that no further bytes arrive.

### Route and presentation matrix

| Route class | Expected behavior |
| --- | --- |
| Original/existing/prepared static file | Exact source size when known; durable byte progress; validator-protected Range continuation; eligible for checkpoint resume |
| Plex optimizer output | Server preparation is polled until a real compatible part exists, then handed to the static transfer engine |
| Emby Convert output/reused converted source | Convert or reuse completes first, then the resulting stable file uses the static transfer engine |
| Jellyfin/Emby live remux or transcode | Forward-only encoder stream; size/progress may be estimated; no promise of durable range resume after process death |

- [ ] The download sheet shows only routes valid for the selected backend, item, version,
      media source, and storage policy; a probe failure offers a safe fallback rather than a
      dead end.
- [ ] For an Emby film without a converted copy, the download sheet shows its choices at once instead
      of staying on "Checking compatibility…" for five seconds. Pick another quality right away: the
      pick stays and the rows above do not move when a converted copy appears later (#688).
- [ ] On Emby, the compatible-remux row discloses its possible 1080p Convert fallback. For a
      source above 1920×1080, Download requires confirmation and identifies the 4K preset as the
      resolution-preserving converted alternative; 1080p-or-lower and non-Emby choices do not
      show that confirmation.
- [ ] An Emby compatible-remux download runs for at least two minutes without truncating near the
      server's one-minute idle boundary. Diagnostics show `downloads.emby_keepalive_start`; token
      rotation/rejection produces bounded degraded/auth-dead evidence, and no download keepalive
      changes watch progress because the lane sends Ping only—not Playing/Progress.
- [ ] Kill the app immediately after a new Emby Convert POST is accepted but before the returned job
      id is persisted. Relaunch recovers exactly one job from the durable full-list baseline and
      continues it without a duplicate POST; zero/multiple differences fail closed and Retry does
      not create another job while ownership remains ambiguous.
- [ ] A job records and continues against its own backend session through active-backend
      switches. Simultaneous jobs from different backends progress independently and display
      unambiguous backend badges.
- [ ] Pause/Resume, Pause All/Resume All, Retry, Delete, completed-only deletion, queue pause,
      cellular permission, and storage-limit rejection leave coherent durable rows.
- [ ] With an index write held or failing, verify that Resume All waits for the request to
      commit and recovers without a second tap. Pause or delete a waiting row before releasing
      the write and check that it stays stopped. Repeat during launch repair with several
      foreground events. Surviving work counts against the limit and each eligible row starts
      once. Use the hosted `P6ManagerPersistenceTests` for deterministic write failures.
- [ ] Return to the foreground while a static episode is still fetching metadata. Its original
      start should issue one transfer, without an intervening failure or automatic retry.
      Repeat with a partial file and with Pause during the task listing.
- [ ] Bulk toolbar: mix transferring, server-prep, waiting, paused, failed and completed rows.
      Any running/requested work shows **Pause All** with the pause icon. Tap it: admission stops,
      waiting retries are withdrawn, server preparation (including Emby Convert) parks, and the
      icon changes to **Resume All** once work is paused. Resume All changes it back even with
      more rows than available slots. A per-row Resume during queue pause exposes Pause All again.
      Add a download while the queue is paused: the toolbar still offers **Resume All**, the new
      row reads Paused with a Resume action, both rows show their posters, and Resume All starts it.
      During “Restoring downloads…” the bulk control is disabled.
- [ ] Storage (P5): with a storage limit set, retrying a large partial download is not refused
      for counting its partial twice. A Jellyfin or Emby Original shows its real size in the
      download sheet. An item whose size is unknown says so. A Plex Original that falls back to
      an optimized render is refused before the server starts rendering when it would exceed the
      limit.
- [ ] Plan a season on Emby (and separately on Plex) that mixes one new Convert/optimize episode
      with an episode that already has a converted/optimized version and a directly playable
      original. While the conversion is still preparing, the static episodes are admitted and
      transfer (at the default setting: at most two static and three total transfers; server
      preparation does not use a transfer slot). A waiting row reads **Waiting for a download
      slot…** in Offline and the current-download sheets (**Queued** on iPhone/iPad), never "Downloading optimized…" with a
      spinner.
- [ ] Plex Resume during an outage (#741): pause a large original or existing-version download partway,
      make the server unreachable, and tap Resume. The row says the server can’t be reached and offers
      Pause. Bring the server back within about two minutes: the download continues by itself from
      where it stopped. Repeat, and pause while it waits: it stays stopped until you resume it.
- [ ] Plex server switch (#829, needs two Plex servers): pause a large original download partway,
      select the other server in Settings and tap Resume. The row waits for its own Plex server and
      keeps its progress. Select the first server again: the download continues by itself from where
      it stopped.
- [ ] Plex Retry (#478): start an optimize download, sign out of Plex on the server side while it is
      preparing so the row fails, sign in again and tap Retry. Plex's own list still shows one
      conversion for the item, and the row goes on preparing and then downloads it.
- [ ] Server jobs (#414): on Plex (and separately Emby), queue three optimize/Convert downloads,
      then lock or background the device for a few hours. The server shows all three jobs
      submitted straight away, and all three finish rendering while the app is suspended. On
      reopening, finished renders beyond the free transfer slots read **Ready — waiting for a
      download slot…** (**Queued** on iPhone/iPad) and start in queue order as slots free; the transfer count never exceeds
      the simultaneous-downloads setting. Deleting a waiting row cleans up like any server-prep row.
- [ ] Admission (P4): with five paused rows, Resume All starts at most the caps and the rest read
      **Waiting for a download slot…** until a lane frees. A tap while every lane is busy waits and
      survives relaunch. During Pause All, one row's Resume starts only that row; the next Pause
      All parks it again. Start a season while the server is unreachable: rows wait and start once
      it is back, instead of failing.
- [ ] Server-prep queue (1.8.0 build 1667 field report): queue 8–10 transcoded Plex episodes
      and take the headset off for a few hours; on return every episode is already queued or
      rendered on the server (none still **Waiting for a download slot…** unsubmitted). Then start
      several Emby Convert downloads and queue more Plex episodes: Plex rows are submitted at once,
      not held behind the Emby jobs. Relaunch with rows waiting: last night's rows keep their place
      ahead of new taps. With diagnostics on, no `downloads.server_prep_refresh_kick` loop repeats
      for the same `first_download_id` without an `optimize_resume`/`convert_resume` following it.
      A finished download shows no transient `validation_failed` -11828 before complete.
- [ ] In Settings ▸ Downloads on visionOS, iOS/iPadOS and macOS, **Simultaneous downloads**
      offers 1–5 and defaults to 3; tvOS has no Downloads section. At 1, 3 and 5, total admission
      respects the selection, static transfers are capped at `max(1, total - 1)`, live-forward
      streams stay capped at 1, and server preparation does not use a transfer slot (up to 25
      server jobs per backend server are submitted, two every couple of seconds). Lower the setting during active
      transfers: nothing is cancelled and waiting rows stay waiting until occupancy drops below
      the caps. Raise it: waiting rows start without another Resume action. Relaunch with waiting
      rows and verify the stored value still bounds admission after existing work is reattached.
- [ ] #409 device reproduction (shared pre-overhaul transport behaviour): enable diagnostics,
      run two finished static-source downloads actively for 60 seconds, leave the headset off-head
      for ten minutes, then keep Labstream continuously active for at least two minutes. Export
      after `downloads.range_health_result`. Confirm `background_wake` provenance, the 10 s settle
      plus 60 s counter window, selected old/new task IDs, discarded bytes (at most 256 MiB), and
      paired pre/post rates on the same session. With two rows and two crawling tasks each, confirm
      one reissue per row around seconds 70–80; result observation must not delay the second row.
      Pause, cancel, error or completion before 30 seconds must report its actual elapsed rate and
      outcome. Repeat with one row and no fast peer. A failed
      improvement must not trigger another recovery of that attempt in the same process.
- [ ] #409 negative controls: uniformly slow networking, network loss, near-complete tasks,
      bodies over 256 MiB, unknown relaunch provenance, queue pause, inactivity during persistence,
      and admission settings 1/3/5. Hold a competing path lease or fail persistence beyond three
      seconds, then restore it without a scene change: the missing interval must refill in the same
      attempt beside its live sibling, with no extra one-shot budget spent. Restore connectivity before baseline and confirm a subsequent
      uninterrupted window is eligible; interrupt inside that window and confirm deferral. Reactivate
      after inactivity during replacement persistence: the missing head must resume beside its live
      sibling without another recovery budget. Race a sibling finish after claim and before refill:
      no duplicate range or depth above two including held bodies. Pause, delete and backend sign-out
      during recovery must prevent replacement. Healthy siblings and held tails survive; recovery
      holds its admission slot. Relaunch may adopt old tasks with unknown provenance and loses the process
      budget; it must not infer background creation. If still crawling, export before/after manual
      pause/resume. Complete each download and verify offline playback and storage cleanup across
      available static backend routes. OS scheduling remains a hypothesis and hardware acceptance
      stays open until paired results show repeatable improvement.
- [ ] Server-side encoders/optimizer/Convert jobs are stopped or reconciled when their row
      completes, fails, is canceled, or is recovered after relaunch.
- [ ] Fail an Emby Convert row while its server job is still converting (for example, stay
      offline past the poll-health budget), relaunch or switch backends, then tap Retry. The job is
      not deleted by the launch sweep: Retry resumes polling the same job instead of starting a new
      conversion.
- [ ] Resume a large static download from a mostly complete partial with free space for the
      remaining bytes but not the whole file. It resumes instead of reporting storage full.
- [ ] Retry a failed Plex optimize row. It re-renders at the profile originally requested, not
      the default preset.
- [ ] With **Use cellular data for downloads** (**Allow downloads on hotspots and in Low Data Mode** on
      Vision Pro and Mac) off, a new download on a Low Data Mode or personal
      hotspot network waits; it starts once an unconstrained, inexpensive network is available.
- [ ] Planning an Emby season shows "Planning episode N of M…" and finishes without a per-episode
      server refresh delay.
- [ ] Delete a **paused** Plex optimize row while its server job is still queued or rendering.
      The confirmation says in-progress preparation is cancelled where possible. Within a few
      minutes the item leaves the server's conversion queue. A completed optimized version is
      never removed by deleting its row.
- [ ] Delete a preparing Emby Convert row while offline, then reconnect. The server's Sync job
      is cancelled after the reconnect without any further user action.
- [ ] Delete a Jellyfin transcode download while signed in to a different backend. Its server
      encoder is stopped once that backend's session is available, including after a relaunch.

### Static segment train

- [ ] Clock and sleep (#510): with a converted Jellyfin or Emby download running, set the device
      clock two minutes forward, then back. The download keeps going and its speed stays plausible.
      Lock the device for several minutes and wake it: the stream is not restarted as stalled.

- [ ] Aggregate speed (#379): run multiple downloads, lock/remove the headset for a sustained
      interval, then wake it. The header shows **Updating speed…** until every transferring row
      has fresh observations in the same post-wake window; staggered callbacks never show a
      partial batch total or an inflated catch-up burst (#224). Compare the settled total with
      a synchronized server-side sample over the same interval. Repeat with one transfer and
      with one transfer stalled: quiet observations contribute zero, and missing observations
      hide the total rather than silently omitting that transfer. A background-session wake
      and a long callback gap must receive the same protection.
- [ ] Segment boundaries (#416): keep a large (multi-GB) static download running with the app
      in the foreground for a minute or more. After the first settle, the header speed stays
      visible across every 512 MiB segment boundary; **Updating speed…** does not reappear
      every 10–20 seconds.

Both visionOS and non-visionOS currently use the closed-segment train. Each segment is
512 MiB, with at most two live or newly planned segments per download (the durable head plus
one look-ahead), for roughly 1 GiB of queued runway per row. Validate on physical devices when
claiming background durability.

- [ ] Background/lock/off-head continuation appends completed segments in order and advances
      only the durable partial checkpoint; optimistic URLSession temp bytes are not persisted
      as completed data.
- [ ] Force-quit/relaunch adopts matching live or already-finished marker-bearing tasks and
      resumes from the durable checkpoint without duplicating, gapping, or restarting all
      accumulated bytes.
- [ ] Pause/Resume mid-train cancels or adopts every task safely and replans from the durable
      checkpoint without a progress jump.
- [ ] Resume-data recovery adopts only a valid open-ended Range blob whose offset matches the
      durable partial; closed-segment blobs are neither persisted on pause nor adopted. A missing,
      malformed, stale-offset, or deleted-temp-file blob is cleared with its display watermark and
      falls back to the durable partial without losing already assembled bytes.
- [ ] Cancel, immediately re-download the same item, and relaunch: stale tasks from the prior
      attempt are rejected rather than appended to the new file.
- [ ] Hold a static Range 401/403 response, start a newer Retry attempt for the same row, then
      release the delayed old response. The stale auth handoff is a complete no-op: it cannot park,
      fail, quiesce, or take ownership from the newer attempt.
- [ ] A changed validator, malformed/misaligned Range response, 416, network loss, and low
      storage fail or retry without marking an incomplete file complete.
- [ ] Start two ranges before either returns. Finish the first with one strong ETag and the
      second with a different one. Confirm Downloads returns to zero before new bytes arrive,
      ignores late progress and finishes with only the replacement file. A normal segment
      handoff or sleep within that file keeps the displayed progress.
- [ ] Repeat that disagreement on each request pair. The fourth change stops the transfer.
      Stabilize the source and confirm Retry downloads it successfully.
- [ ] Redeliver a short first range during foreground recovery, once with an ETag and once
      without. It adds no bytes or validator. An active download requests byte zero again
      and offers Resume after three unsuccessful rebuilds. Repeat with admission delayed
      during a season download. Pause, Delete and a newer transfer prevent the old response
      from starting more work.
- [ ] Long locked/off-head soak loses at most current non-durable work after interruption;
      previously assembled checkpoints remain monotonic.

### Forward-only and offline behavior

- [ ] Live-forward remux/transcode rows clearly communicate estimated or indeterminate
      progress. On interruption without a stable validator, they restart/retry cleanly rather
      than claiming resumability from unsafe resume data.
- [ ] Simulator evidence is labeled correctly: its normal foreground URLSession substitute
      does not prove device background relaunch/continuation.
- [ ] On iPhone/iPad, Vision Pro and Mac, fill the download slots and queue individual titles
      and a season on Plex, Jellyfin and Emby. Waiting and server-preparing rows show posters
      promptly; relaunch retains them and repairs missing posters after the matching session
      returns. Check that poster bytes count in storage, delete during a poster fetch leaves no
      artwork behind, and titles without artwork retain the placeholder.
- [ ] Completed rows retain backend, resolution/route, poster, subtitles, chapters, and
      trick-play side assets when available; missing optional side assets do not fail the media.
- [ ] Complete a row while its poster or one or more chapter images are missing. With its matching
      backend available and retry budget remaining, foreground or relaunch the app. The completed
      row repairs only missing assets without re-downloading media or replacing files already cached
      successfully.
- [ ] Keep one completed row's poster permanently unavailable through repeated ready/foreground
      scans. That `(row, poster)` pair is dispatched for rehydrate at most five times in one
      process. The budget is charged only immediately before transport; scans and a missing
      backend session do not consume it. Chapter-image kind and posters on other rows retain
      independent budgets, and a new process receives fresh counts.
- [ ] Offline playback works with the server unreachable, persists a local playhead, uses local
      side assets only, and never attempts online timeline reporting.
- [ ] On Plex, Jellyfin and Emby downloads, play from Detail, close, and reopen from Offline
      (then reverse). Both use the same local position and one configured rewind; near-end reset
      agrees. Retry/replacement cannot inherit delayed saves from the old player. Local progress
      does not sync watched state back to the server.
- [ ] With embedded text subtitles and a downloaded sidecar, one menu shows both and one Off.
      Switch sidecar → embedded → Off, including a slow sidecar load; only the selected source
      renders and a late parse cannot restore an overlay. Repeat from Detail and Offline.
- [ ] On iPhone and iPad (narrow, regular and unfolded Duo), Offline is one list with no detail
      page. Each row is a one-line title, one context line (finished rows end with the size) and a
      1–2 word status (Ready, Unverified, Downloading 42%, Queued, Paused, Preparing, Verifying)
      that never wraps. Caution is the gray secondary color plus a triangle, never orange or
      amber; VoiceOver reads the full caption as the status value. A tap plays a finished row or
      opens an unfinished row's actions; long-press and swipe offer the same.
- [ ] On Vision Pro and resizable Mac, compare Offline rows with
      current-download sheets: waiting/paused and route context are neutral, verified completion
      green, caution orange, failure/destructive actions red. All text lines align without icons;
      poster badges remain. Zero server progress is indeterminate; server indexing and verification
      have distinct captions.
      Finished rows have one summary in status/resolution/average bitrate/size order, no separate
      quality line, and append `+ <size> extras` only when present. Unknown facts are omitted.
      Other states retain requested quality, progress and captions. Long context/status/quality
      stay single-line with tail truncation; VoiceOver reads the full summary plus verified or
      playback-not-verified phrasing, and error details expand. Media/extras and exact/estimated
      sizes remain distinct; preterminal progress stays below 100%.
- [ ] Delete paused and in-prep rows: confirmation explains supported unfinished server-job
      cancellation and retention of finished server versions. Replace the attempt while the
      confirmation is open; accepting the old confirmation leaves the replacement intact.
- [ ] Fill the device's storage completely, then delete a finished download. The row goes away and
      its space is free without removing anything else first, and it stays gone after a relaunch.
- [ ] Cold-launch restricted Offline, enter Cinema from a local row, exit, then Reconnect.
      The row receives focus once; the return is acknowledged by identity and does not replay
      on normal Root. Repeat with a newer pending return and with blocked readable recovery;
      playable rows remain available while mutations stay disabled.
- [ ] Relaunch reconciliation demotes missing, truncated, or unplayable files and preserves
      genuinely complete files. Storage totals distinguish indexed content, temporary data,
      and conservative orphan candidates.

### Physical-device background and failure cells

These cells are **physical-device only**. A simulator foreground session cannot establish an
OS background relaunch, off-head/locked continuation, network-path handoff, or real disk-pressure
result. Run the static-transfer cells with a file large enough to keep the 512 MiB segment train
active; run the Emby cell with a Convert route rather than an already reusable file.

Before each cell, enable App Diagnostics, clear old diagnostics, start exactly one new download,
and retain the resulting `app-diagnostics.jsonl` plus its rotations. Find that row's
`fields.download_id` in `downloads.enqueue` and use the complete value (for example,
`id=0123456789abcdef`) to correlate every later event. This is a deterministic FNV-1a hash of the
backend-scoped download key, not the raw key; do not put the raw media/server identifier in test
notes. A missing named event is evidence only when diagnostics stayed enabled and all rotated files
were collected. Every event also carries a hashed `process_run_id` plus the OS `process_id`; use
those with `app.process_launch` and `app.scene_phase` to distinguish a relaunched process from an
ordinary foreground transition. Background-session lifecycle events have no `download_id`, so join
them by `process_run_id` and the bounded test interval, then require row-specific events alongside
them.

| Device-only cell | Procedure and pass condition | Currently instrumented evidence in `app-diagnostics.jsonl` | Known evidence gap |
| --- | --- | --- | --- |
| Process kill mid-train + background completion delivery | While a static train is active, let the OS terminate/suspend the app (do not swipe-force-quit), leave the device locked/off-head until at least one segment finishes, then relaunch if the OS has not already done so. Pass only if the same row continues from a monotonic durable checkpoint, reaches Complete/Unverified, and no duplicate/gap appears. | For the same hashed ID: `downloads.range_segment_train_adopted` or `downloads.range_dead_finish_adopted`, then `downloads.range_segment_assembled`/`downloads.range_request_rebuild_needed`, and eventually `downloads.complete` plus `downloads.finalize_finished`. OS callback delivery is separately bracketed by `downloads.background_completion_stored`, `downloads.background_session_registered`, `downloads.background_events_finished`, and `downloads.background_completion_fired`; `process_run_id` joins those events to the relaunch. | The OS does not tell the app whether a prior process ended from pressure, a test kill, or a user force-quit. Record the termination method externally; diagnostics now prove the process boundary and lifecycle ordering. |
| Resume-blob availability: force-quit versus OS kill | Use two otherwise identical static downloads. In one run swipe-force-quit; in the other induce an OS termination without user force-quit. Relaunch and Resume if offered. Record whether a blob is accepted, rejected as stale, or absent and the durable checkpoint is used. Pass means neither path resets already durable bytes or corrupts the file; do **not** require the two termination modes to preserve equal OS background privileges. | On every launch, `downloads.range_launch_checkpoint` explicitly records `resume_manifest_recorded`, `resume_blob_present`, blob bytes, durable bytes, and held-body count for each nonterminal static row. A user Pause also records `downloads.range_pause_resume_data`; actual adoption/rejection records `downloads.range_blob_resume` / `downloads.range_blob_resume_stale`, while checkpoint recovery records `downloads.range_auto_resume`, `downloads.range_resume_ready`, or `downloads.range_resume_deferred`. | Termination mode remains external, but blob presence/absence at launch is now directly evidenced rather than inferred. |
| Wake-time silent retry with an active train | With a train active, lock/remove the device and interrupt reachability long enough for a task to wait or fail; restore reachability while it remains locked/off-head. Pass if retry/continuation advances the same durable checkpoint without user interaction and the train ultimately validates. | `app.scene_phase` brackets active/inactive/background state in the same `process_run_id`. `downloads.task_waiting_for_connectivity`, `downloads.range_retry`, `downloads.range_http_retry`, or `downloads.range_blob_resume` identifies the retry path; follow with `downloads.range_segment_assembled`/`downloads.range_progress` and terminal `downloads.finalize_finished`, all on the same hash. | SwiftUI scene phase cannot distinguish locked from off-head or prove the precise hardware wake instant. Preserve lock/off-head and network-change timestamps externally. |
| Token revoked while asleep | Start a static authenticated download, lock/remove the device, revoke its backend token, and allow the next segment/continuation to run before waking. Pass if stale authorization never produces a Complete row, the durable checkpoint is retained, and the UI ultimately asks for sign-in/retry rather than looping forever. | `app.scene_phase` brackets UI lifecycle state. A rejected Range records `downloads.range_http_rehydrate` with `status_code` 401/403; exhausted handling records `downloads.range_failed` with that status and then `downloads.transfer_auth_dead` for the same hash. If rejection lands in the opaque lane, `downloads.transfer_finished` exposes the HTTP status and the following `downloads.validation_failed` identifies the same row. Emby polling rejection instead uses `downloads.convert_failed` with `status_code` and `phase`. | Token revocation is an external server/account action and scene phase cannot distinguish locked from off-head. Preserve the revocation timestamp externally. |
| LAN to WAN switch mid-download | Start on local Wi-Fi, move the physical device onto a genuinely remote path (cellular on iPhone/iPad, or another routed Wi-Fi for Vision Pro), and keep the same train active. Pass if policy permits the new path and bytes remain monotonic, or if policy forbids it the row waits clearly and continues after an allowed path returns. | `downloads.task_network_metrics` records whether the task's actual transactions observed cellular, expensive, or constrained networking (plus protocol and transaction count), keyed to the download hash. Combine it with `downloads.task_waiting_for_connectivity`, retry events, subsequent progress/assembly, and finalization. | Metrics distinguish cellular/expensive/constrained service but not local-versus-remote routed Wi-Fi. Record the Wi-Fi route change externally for Vision Pro. |
| Device disk pressure | Fill the device enough to exhaust space during an active static train, without deleting the app/container. Pass if the row fails with the storage-full affordance, keeps only its durable checkpoint, does not finalize a truncated file, and can continue after space is freed and Retry is tapped. | `downloads.transfer_start_failed`, `downloads.range_start_failed`, and `downloads.range_storage_full` now include exact and bucketed free bytes; preflight/start events also include exact required bytes. A task-completion ENOSPC carries the hash/context and durable checkpoint. A move-stage failure instead records `downloads.move_failed`; final success must still end in `downloads.finalize_finished`. | URLSession may wrap an ENOSPC as a generic move error before the app can classify it; retain device storage screenshots when only `downloads.move_failed` appears. |
| Play while downloading | While the row is active, confirm the Offline row has no partial-file Play action. From the online detail, Play must start the normal remote stream while the download continues; after validated completion, Play Offline becomes available and uses the local file. | The active download is evidenced by `downloads.range_progress`/`downloads.progress_milestone` on its hash. Local launch after completion records `playback.start_path` with `path_mode=local_file`; it must not occur for the partial row. Remote playback emits `playback.start_path`/`playback.session_start`, which do not carry the download hash either. | `playback.start_path` (including `path_mode=local_file`) does not carry `download_id`, and there is no shared correlation field between a remote playback session and the simultaneous download. The “remote play continued while this row downloaded” portion still needs screen recording/timestamps; diagnostics can prove only the two independent activities and that local-file playback did not start while partial. |
| Emby Convert finishes while asleep | Start a new Emby Convert job, lock/background the device before server completion, and leave it asleep until the server reports completion. On wake/relaunch, pass if the persisted job is resumed, the newly converted file is selected, the row hands off to the static transfer lane, and it eventually validates without creating a duplicate Convert job. | For the same hash: initial `downloads.convert_start`; after recovery `downloads.convert_resume`; then `downloads.convert_finalizing`, `downloads.convert_completed`, and a new `downloads.transfer_start`/`downloads.range_start`, ending in `downloads.finalize_finished`. `downloads.convert_poll_error` or `downloads.convert_failed` documents a real failure branch. | Convert polling is app-driven and there is no server-completion timestamp or sleep/wake event. Diagnostics establish discovery/handoff after recovery, not that the server finished specifically while the device slept; retain server-side job timestamps for that claim. |
| Off-head user-visible/durable progress (retest) | Under the current static-range regime (512 MiB segments at depth two), start static downloads, leave the headset off-head/locked for a sustained interval, then wake it. Pass if the visible per-row and aggregate progress never moves backward, held bodies stay counted, a paused row with no opaque resume blob stays paused rather than failing, and the durable checkpoint advances off-head. | For the same hash: `downloads.range_progress`/`downloads.progress_milestone` and `downloads.range_segment_assembled` across the background interval, `app.scene_phase` bracketing it, and `downloads.range_launch_checkpoint` for durable/held bytes after any relaunch. | The 2026-07-11 run proved transport-layer off-head transfer only; presentation and durable-checkpoint behavior after the follow-up fixes still needs another physical off-head interval. |

The 2026-07-11 off-head physical run and its follow-up defects are preserved in Git history.

## 6. Music

Run the common music rows against Plex and at least one Jellyfin and Emby library.

- [ ] Libraries, artists, albums, tracks, playlists, sorting, paging, and A–Z behavior use the
      active provider without cross-backend IDs leaking into navigation.
- [ ] Plex richer artist shelves render when returned; their absence on Jellyfin/Emby is a
      supported capability difference, not a loading failure.
- [ ] Play album/artist/playlist, shuffle, repeat, Play Next, Add to Queue, reorder, remove,
      clear, next/previous, and seek preserve the intended display and traversal order.
- [ ] Start the final song in a two-song album and enable Shuffle. Up Next shows the
      other song below the current one. Next plays it. With a longer queue, move the
      third song up and check that it becomes next while the current song stays pinned.
- [ ] Select Clear Queue while an addition is loading. Only the current song remains,
      even after the late result arrives. Release a seek after the song changes and
      check that the new song starts at its own position.
- [ ] Play an album whose songs run together. The next song follows without a loading gap,
      and the lock screen artwork stays. Near the end of a song, change the queue, shuffle or
      repeat. The song shown as next is the one that plays. Each song counts as one play.
- [ ] Set a streaming quality limit below the songs' bit rate. On Jellyfin and Emby, two songs
      play in a row, then stop. The server dashboard or log shows that each conversion ended
      and that a video converting on another device kept running.
- [ ] In expanded song results, tap tracks at positions 20 and 21. Both start the selected
      song. A missing Plex metadata row must not substitute a different track.
- [ ] On iPhone, Duo and iPad, open Now Playing in both appearances. The five transport
      controls have separate tap targets at least 44 pt wide and tall. Shuffle and Repeat
      show a filled circle when active. Repeat cycles through All, One and Off. Check
      the playing title and waveform against both the album list and Up Next.
- [ ] Mini Player and Now Playing survive normal navigation and route artist/album taps back
      into the Music stack.
- [ ] Background audio, interruptions, route changes, Control Center/media keys, and artwork
      work on the physical platform. Starting video pauses music. On iOS/iPadOS and macOS,
      video takes the process-wide system-media lease and returning to music restores it. On
      visionOS, video uses a scoped `MPNowPlayingSession` and music keeps the process-wide
      lease; `pauseForVideo()` only parks music commands. tvOS does not publish video Now
      Playing.
- [ ] #789 (untested on a device): with a Jellyfin or Emby server that answers only on home Wi-Fi,
      start a song. While it still loads, take a call and turn Wi-Fi off. No other song starts
      during the call. After it, the same song is tried again. Repeat with disconnected headphones
      and with Pause instead of the call. Music stays paused until Play.
- [ ] Untested on a device: take a call in the first moment of a new song. Music resumes after the
      call. Pause a song by hand, then take a call. Music stays paused. Pausing during the call
      also keeps it paused.
- [ ] Changing backend/server/user/auth session clears the old queue before any stale track ID
      can resolve against the new session.
- [ ] Plex music timeline/scrobble updates server progress. Record the current limitation for
      Jellyfin/Emby: audio plays, but MediaBrowser music progress/scrobble is not implemented
      and must not be reported as passing.

## 7. System integration

Use physical iPhone/iPad, Apple Vision Pro, Apple TV, or a signed-in Mac host as applicable;
simulator navigation alone does not prove the external system invocation.

- [ ] Browsed video items become discoverable in Spotlight without thumbnails or tokens;
      music and never-browsed full-library content are not expected to be indexed.
- [ ] A Spotlight result cold-launches or foregrounds the app, waits for restore, validates the
      backend/server-scoped identifier, refetches metadata, and opens the correct detail.
- [ ] Play and Open App Intents resolve typed/spoken search and saved entities against the active
      backend. Continue Watching selects the expected Plex On Deck or Jellyfin/Emby resume/next
      item.
- [ ] Container autoplay resolves a show/season to an episode leaf; video playback begins once,
      and a stale/wrong-backend identifier is rejected rather than misrouted.
- [ ] Backend switch, sign-out, disabled system suggestions, and manual index cleanup remove or
      suppress stale results. System errors are complete user-facing messages without private data.

## 8. Diagnostics and privacy

- [ ] With app diagnostics disabled, new structured events are not retained or written to the
      rotating diagnostic file. Enabling/disabling updates the persisted preference predictably.
- [ ] Generated reports are bounded and useful, include aggregate download/storage and recent
      redacted MetricKit summaries when present, and contain no secrets or private library/server
      values.
- [ ] Clear Diagnostics removes both in-memory and file-backed app events. MetricKit remains a
      separate passive bounded channel and nothing is uploaded automatically.
- [ ] Feedback preview/export/share works on each affected platform and uses the expected
      filename/content type.
- [ ] **Report a problem** opens from Settings ▸ About, Settings ▸ Diagnostics, the playback
      failure card, and Help ▸ Report a Problem… on Mac. The Cinema failure card has no report
      button.
- [ ] **Open a GitHub issue** opens the short "Report from the app" form with the description,
      the "App and device" line and the report filled in, on a signed-in browser; only the privacy
      box and Submit remain. The clipboard holds the full report. With logging off the report
      still names build, install source, device model, server product and version.
- [ ] On Apple TV the QR code opens the same form on a phone with the note and the "App and
      device" line filled in.
- [ ] On Apple TV hardware, Settings ▸ Diagnostics ▸ Send log to iPhone: scanning the QR code on
      a phone on the same network opens the download page with no local-network prompt on the
      Apple TV; both files download; the Apple TV shows "Downloaded"; the link fails after Done.
      With logging on, the event log still holds earlier events after quitting and relaunching.
- [ ] Jellyfin and Emby reports show the server version (for example `Emby 4.8.11.0`, not `[ip]`).
- [ ] After a real crash, the next report's MetricKit section lists `Labstream +0x…` frames and
      an app binary UUID, and `scripts/symbolicate-report.py` names the functions (device only;
      MetricKit does not deliver in the simulator).
- [ ] Debug performance signposts appear for instrumented flows; Release behavior remains a
      no-op and does not emit profiling detail.
- [ ] Intentionally trigger representative auth, browse, playback, download, and timeline errors
      and inspect unified logs plus exported diagnostics for raw URL, query token, host, username,
      client/device ID, path, filename, and media-title leakage.

## 9. Lifecycle and background matrix

- [ ] Cold launch with saved sessions, cold launch signed out, ordinary foreground/background,
      memory pressure, and force-quit/relaunch all land in a coherent UI without duplicate restore,
      polling, observers, or playback controllers.
- [ ] Enter/exit Custom Cinema repeatedly: app-lifetime services survive window teardown, server
      discovery does not rerun unnecessarily, and downloads/music retain correct ownership.
- [ ] Device background URLSession completion invokes the system completion handler only after
      matching session events and required finalization operations drain.
- [ ] Foreground recovery coalesces reattach/revalidation work; repeated scene-phase changes do
      not start duplicate static ranges or server-prep pollers.
- [ ] Sign-out or backend-session change during playback/music/download work stops only stale or
      unauthorized work and never uses credentials from a newly active backend for an old row.
- [ ] Upgrade-install preserves intended Keychain/container/download state. Fresh install or app
      deletion is recorded separately and is not treated as an upgrade regression.

## 10. Pass criteria and evidence record

A row passes only when its expected user-visible result and relevant lifecycle/server side
effects were observed on a lane capable of proving them. “Build succeeded,” an old screenshot,
or simulator-only evidence for a hardware behavior is not a manual pass.

For each pass or failure, record:

| Field | Required content |
| --- | --- |
| Date/build | Date, commit, marketing version, internal build ID, Debug/Release |
| Lane | Target/scheme, device or simulator model, OS/runtime, upgrade or fresh install |
| Backend | Plex/Jellyfin/Emby, server version if relevant, local/remote network class; no URL or account name |
| Sample class | Non-identifying codec/container/HDR, duration/size class, route, subtitle/audio traits |
| Steps | Minimal reproducible actions and timing, including background/lock/network transitions |
| Expected/actual | Precise behavior and any server-side consequence |
| Result | Pass, fail, blocked, or not applicable, with the limitation stated |
| Evidence | Privacy-reviewed screenshot, screen recording, diagnostic event names, or artifact path |

- [ ] Review captured material before sharing or committing it.
- [ ] File failures with the smallest reproduction, affected platform/backend matrix, and
      redacted evidence; do not turn this checklist into an issue chronology.
- [ ] Mark blocked rows with the missing device, server capability, sample, or external state.
- [ ] Before declaring the manual pass complete, verify every required platform/backend cell has
      an explicit Pass, Not applicable, or Blocked result and that automated gates from the testing
      strategy are also green.
