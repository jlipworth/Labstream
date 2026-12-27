# tvOS target

`LabstreamTV` is Labstream's native streaming-only Apple TV target (see
[Release and App Store status](RELEASES.md) for current build and App Store state). Simulator
builds and deterministic TV tests are available; physical-device, complete backend parity,
accessibility, system-integration, performance, physical-device TestFlight smoke, and release
acceptance remain open.

## Current product boundary

The target provides a five-tab ten-foot shell for Home, Libraries, Search, Music, and Settings.
It reuses the app-owned `PlaybackController` and custom AVFoundation player rather than introducing
an `AVPlayerViewController` playback stack. TV-specific focus and Siri Remote behavior adapts that
player for couch-distance use while preserving the shared playback, progress, retry, and server
cleanup authorities.

Downloads and offline playback are an explicit platform exception. The tvOS product contains no
Offline tab, download actions, download-storage settings, background download session, migration,
or recovery startup. This is enforced structurally rather than by constructing disabled download
objects.

## Browse layout

TV browse pages hide the system navigation bar. tvOS draws a navigation title as a large,
dimmed label pinned over the top of the content, where it stayed over the episode list while
scrolling. Pages name themselves in their own content instead: library sections keep their
compact header with browse controls, show and season pages use a one-line `TVPageHeader` ("Show"
plus the season count, or "Show · Season N"), and collection, album, artist, and playlist pages
already carry a title in their hero. `View.navigationTitleHiddenOnTV(_:)` keeps the ordinary
navigation title on every other platform.

Poster grids use an explicit column count from the measured width rather than adaptive tracks:
`MobileLibraryGridLayout.Style.television` (280 pt minimum posters, 32 pt gutters, 56 pt page
inset; five columns inside the 1760 pt safe area) for library sections, their loading skeleton,
collections, and Home View All pages, and `.televisionSeasons` (340 pt minimum; four columns)
for a show's seasons. Lists and grids use the 56 pt page inset with a short vertical pad, because
the system overscan already insets the content.

Search starts its results just below the keyboard row, uses the iPhone/iPad section-title step,
and drops a hub's own header when it repeats its library's title.

An episode detail links the show and its season and offers Previous/Next actions. The neighbors
come from the show's full episode list (`DetailRelatedContentLoader.episodes(ofShow:)`), resolved
by `episodeNeighbors(of:)`: broadcast order, crossing season boundaries, never stepping between
regular episodes and Specials, and skipping duplicate rows of the same episode. The list is
[kept for a while](ARCHITECTURE.md), so stepping on doesn't download it again. Stepping replaces
the top of the browse stack (`replaceTopMediaItem`, injected by `BrowseNavigationStack`), so Back
returns to the page the episode was opened from.

Show and season pages refresh each time they reappear. On Apple TV the loaded list stays on screen
while that happens, and stays if the refresh fails, so Back can return focus to the row it left.

Play or Resume takes focus when a detail page opens. While its metadata loads, the button is dimmed
and ignores Select, but stays enabled so that focus does not fall to the show link above it. Nothing
moves focus when loading ends, so a viewer who has already moved keeps their place. If the chosen edition
of a film fails to load, Play turns off and focus moves to a control that still works.

Home refreshes in place, without its skeleton, about two seconds after a video playback session
stops (`labstreamVideoPlaybackDidStop`, posted by `PlaybackController.stop()`) and when the app
returns from the background. tvOS has no pull-to-refresh, so this is how Continue Watching and On
Deck pick up what was just watched. The same refresh runs on every platform.

## Source and capability ownership

The tvOS app compiles:

- `Labstream/Shared/` for the universal app core, backend facades, player, music, and shared UI;
- `Labstream/Platforms/tvOS/` for the app entry point and production-isolated Debug fixtures; and
- `PMSKit` for reusable Plex, Jellyfin, and Emby requests, models, and policies.

It does **not** compile `Labstream/Capabilities/Downloads/` or another platform's owner root.
visionOS Cinema and SharePlay are likewise absent from the TV product. Shared files may still use
small inline platform branches for genuine presentation or framework differences; whole-platform
ownership belongs in the matching platform root.

## Build and test

The deployment target is tvOS 26.0; Xcode 27.1 builds it against its bundled tvOS 27.0 SDK. Install
a compatible tvOS simulator runtime (tvOS 27.0 with Xcode 27.1), then use the worktree-owned Apple TV simulator; never
target an arbitrary `booted` simulator. The direct setup, build, install, launch, fixture, test, and
shutdown commands live in
[Development setup: Build for an Apple TV simulator](DEVELOPMENT.md#build-for-an-apple-tv-simulator).

The native matrix driver is the source of truth for the affected and full test lanes:

```sh
scripts/native-test-matrix.py affected --base main --include-working-tree
scripts/native-test-matrix.py full
```

For all server-free tvOS UI tests, coordinate the simulator turn and start with all simulators
shut down. Run `scripts/run-ui-fixtures.sh tvos --allow-simulator`. The
[fixture runner](TESTING-STRATEGY.md#run-one-simulator-lane) runs `tvos-ui-full` and saves
the test results and screenshots.

For the browse, music and Settings journeys with the remote, start the
[local fixture servers](TESTING-STRATEGY.md#local-fixture-servers) and run
`scripts/fixture-simulator-check.py tvos --allow-simulator`.

For a focused recording of the player, use the named wrapper during your turn:

```sh
scripts/agent-tvos-run.sh fixture-player-basic --allow-simulator
```

It uses the deterministic local-file player fixture, so it reveals playback chrome and then
closes the media session within one test without backend credentials. It preserves video,
screenshots, bounded logs, an
`.xcresult`, exported XCTest attachments, `test-summary.json`, and `run.json`, then shuts down the
worktree simulator by default.

The named wrapper reports `blocked` with `xcodebuild-test-log-finalization-timeout` if
`xcodebuild` exceeds 300 seconds. Check `xcodebuild.log` for the last completed step.
On Xcode 27, the local-player assertions can pass while the test log is still finalizing.

## Deterministic fixtures

See [credential-free UI fixtures](DEVELOPMENT.md#credential-free-ui-fixtures) for Debug
launch arguments, and [failed and slow requests](TESTING-STRATEGY.md#failed-and-slow-requests) for
how the tests trigger Home and Search retries.

`LabstreamTVUITests.xctestplan` isolates the UI target from hosted test sources that may not belong
to tvOS's streaming-only compile boundary. The small UI smoke tier covers launch and resuming a film
from Home. The [server-backed journeys](TESTING-STRATEGY.md#server-backed-ui-journeys) check remote
focus after changing files, toggling watched status, sorting and filtering movies, switching episodes
and dismissing the quality picker in Settings. They also walk the Settings form to Report a problem
and Send log to iPhone, and leave diagnostic logging unchanged.

In the music bar, Select on the title opens Now Playing with Play or Pause focused.
Press Down to reach Close Now Playing and Right from there to reach Stop Music.
The two buttons beside the progress bar move ten seconds within the song.
Select changes the position and leaves a paused song paused. The row below has
Shuffle, Previous, Play or Pause, Next and Repeat. Arrows only move focus.
Select on Queue starts at the current track. Hold Select on an upcoming song for Move Up,
Move Down and Remove. Focus follows a moved song. Clear Queue removes all other songs
and keeps the current song playing and focused. Removing the last playing song leaves
earlier songs in Up Next. Select a song to resume, or press Back and use the Queue
shortcut to return. Clear Queue empties this stopped queue. If you started playback
from Recently Played, Stop Music returns to the original song in that row.
Back returns to the button you used. While the system song banner is visible, it
can consume Back. Close Now Playing also works during the banner. A movie takes over
Play/Pause when it opens. After dismissal the song stays paused until you press Play.

The player tests also cover menus, auto-hide and scrubbing. Raw input recording requires
[`--tv-input-evidence`](TESTING-STRATEGY.md#tvos-ui-and-evidence-tiers) in Debug.

## Player focus for on-screen actions

The player uses one `TVPlayerFocus` state for the timeline, menu strip, hidden controls
and on-screen actions. It tracks Allow and Not Now separately from Retry and Close.
It also distinguishes Play Now from Cancel. This lets remote navigation keep a secondary
choice focused while SwiftUI finishes presenting a card.

- On entry or when a card appears, the focus order is Allow or Retry, then Skip Intro or
  Skip Credits, then Play Now. Open submenus retain focus. Skip and Up Next leave an active
  scrub alone. The reconnecting card's only action is Close, which ends playback, so it
  remains reachable without taking focus automatically.
- Each sits in a full-width `focusSection()`, so Up from any strip button enters it. A dead Up off
  the strip falls back to Skip, then Up Next, then the dialog (`tvHandleUnresolvedMove`).
- Back closes an open submenu and returns focus to its strip button. `onExitCommand` handles this
  while something in the player has focus. If a submenu replaces its focused control and nothing
  has focus, `TVUnfocusedBackMonitor` catches the press at the window so it cannot close the player.
  It ignores the press while a dialog is presented over the menu.
  Stats also moves focus itself: See more goes to the section picker and Show less to See more.
- Skip and Up Next stay on screen while the chrome is hidden. While one is shown, the full-screen
  hidden-surface owner is not rendered, and auto-hide keeps focus on the action rather than parking
  it on that owner. Revealing the chrome does not move focus off a focused action.
- While the server needs permission to transcode, the controls stay visible. Focus stays
  on Allow Video Transcoding or Not Now. Play/Pause leaves the decision open. Decline and
  choose Retry to try the original source again. An unsupported source still needs approval.

The standalone Debug player has these remote focus scenarios. `LabstreamTVStatsTests` covers
`--ui-testing-player-menu-unfocused`, and `LabstreamTVPlayerTests` covers the others.

| Additional launch argument | What to check |
| --- | --- |
| `--ui-testing-player-skip-marker` | Skip Intro takes focus even with the controls hidden. Up from the menu strip returns to Skip. |
| `--ui-testing-player-failed` | Retry takes focus. Press Down twice to reach Close and Report a problem, then Up twice to return. Only the focused button should look selected. Back from Stats restores the Stats button. |
| `--ui-testing-player-up-next` | The clip starts with 25 seconds left. Choose Play Now or move left to Cancel and return to the timeline. The tests enable autoplay and set a 20-second countdown for that launch. |
| `--ui-testing-player-menu-unfocused` | Open Stats. Nothing is highlighted, because the menu's controls are disabled. Back closes only Stats and highlights the Stats button. |
| `--ui-testing-player-consent` | Allow starts a generated local clip. Down to Not Now leads to Retry and Close. Retry brings up the same prompt. |

## What simulator evidence cannot prove

SwiftUI's `onMoveCommand` fires once per press on tvOS: holding a direction on the remote does not
repeat it. The player timeline therefore pairs it with `TVDirectionHoldMonitor`, which attaches
arrow-only long-press recognizers to the window and repeats the scrub step until release;
`LabstreamTVPlayerTests/testHoldingRightOnTheTimelineKeepsScrubbing` covers it in the simulator.

For a physical check, install the [internal TestFlight build](RELEASES.md#current-status) on Apple TV
and sign in to a library with at least two Continue Watching items. Use only the Siri Remote.

1. From the Home tab, press Down once. The first card should have focus.
2. Press Select to open its details. Check that one action has visible focus. Press Back and
   verify that focus returns to the same card.
3. Press Right to focus the next card, Up to return to the Home tab, then Down. The second card
   should regain focus.
4. Start playback, bring up the timeline and hold Right. Check that scrubbing continues during
   the hold and stops on release.

Record the build and remote model alongside the result. Keyboard and dictation, HDR or Dolby
Vision rendering, HDMI/audio routing, interruptions, lifecycle, accessibility and long-play
memory, energy and thermal behavior also require hardware checks.

Use the repository [manual validation checklist](https://github.com/jlipworth/Labstream/blob/main/TESTING-CHECKLIST.md)
for current platform gates and [Testing strategy](TESTING-STRATEGY.md) for evidence tiers.
