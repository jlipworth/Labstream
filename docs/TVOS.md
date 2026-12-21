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
regular episodes and Specials, and skipping duplicate rows of the same episode. Stepping replaces
the top of the browse stack (`replaceTopMediaItem`, injected by `BrowseNavigationStack`), so Back
returns to the page the episode was opened from.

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

Execution is lane-at-a-time and requires the repository's one-simulator lease. The driver reports
the focused hosted and UI lanes.

For complete agent-readable evidence, use the named wrapper after acquiring that lease:

```sh
scripts/agent-tvos-run.sh fixture-home-semantic --allow-simulator
scripts/agent-tvos-run.sh fixture-player-basic --allow-simulator
```

The first scenario uses semantic XCTest targets and `XCUIRemote` for Home-to-detail navigation.
The second uses the deterministic local-file player fixture, so it reveals playback chrome and then
closes the media session within one test without backend credentials. Both preserve video,
screenshots, bounded logs, an
`.xcresult`, exported XCTest attachments, `test-summary.json`, and `run.json`, then shut down their
worktree simulator by default.

On Xcode 27, the local-player XCTest assertions can complete successfully while
`xcodebuild` remains stuck finalizing the test log. The wrapper caps the `xcodebuild` action at
90 seconds and reports `blocked` with `xcodebuild-test-log-finalization-timeout` rather than
misclassifying the completed assertions as a product failure or claiming an incomplete result
bundle as a pass.

## Deterministic fixtures

Debug-only launch arguments provide production-isolated signed-out and synthetic browse fixtures.
They do not read or persist production credentials; the shared `--ui-testing` launch command is in
[Development setup](DEVELOPMENT.md#build-for-an-apple-tv-simulator).

`LabstreamTVUITests.xctestplan` isolates the UI target from hosted test sources that may not belong
to tvOS's streaming-only compile boundary. The small UI smoke tier covers launch and the
fixture-backed remote Home-to-detail journey.
Exhaustive focus, keyboard, player auto-hide/scrubbing, and menu traversal belong to the full TV
lane. Raw input evidence swizzling remains explicit opt-in and is never part of an ordinary launch
or Release build.

## Player focus for on-screen actions

The player chrome keeps one `TVPlayerFocus` state. Besides the menu strip, timeline, and the
hidden-chrome input owner, it names three priority actions: Skip Intro/Skip Credits
(`.skipMarker`), Up Next's Play Now (`.upNextPrimary`), and a center dialog's primary button
(`.statusPrimary`: failure Retry, reconnecting Close, or "Allow Video Transcoding"). Their screen
positions—trailing-pinned buttons above the chrome and a centered card—are not geometrically
adjacent to most strip buttons, so the remote must not depend on an exact dpad path:

- When one appears (and no submenu is open), focus moves onto it. Priority order is dialog, then
  Skip, then Up Next. An open timeline scrub draft is not abandoned for Skip or Up Next. The
  reconnecting card is the exception: its only action, Close, ends playback, so it is reachable
  but never focused automatically.
- Each sits in a full-width `focusSection()`, so Up from any strip button enters it. A dead Up off
  the strip falls back to Skip, then Up Next, then the dialog (`tvHandleUnresolvedMove`).
- Skip and Up Next stay on screen while the chrome is hidden. While one is shown, the full-screen
  hidden-surface owner is not rendered, and auto-hide keeps focus on the action rather than parking
  it on that owner. Revealing the chrome does not move focus off a focused action.
- The transcode-consent prompt holds the chrome visible on tvOS, like failure and reconnecting.

The `--ui-testing-player-skip-marker` and `--ui-testing-player-failed` player-fixture flags put
a Skip Intro button or a pinned failure card on screen. `LabstreamTVPlayerTests` uses them in
`testSkipIntroTakesFocusAndIsReachableFromAnyStripButton` and
`testFailureCardTakesFocusAndIsReachableFromAnyStripButton`.

## What simulator evidence cannot prove

SwiftUI's `onMoveCommand` fires once per press on tvOS: holding a direction on the remote does not
repeat it. The player timeline therefore pairs it with `TVDirectionHoldMonitor`, which attaches
arrow-only long-press recognizers to the window and repeats the scrub step until release;
`LabstreamTVPlayerTests/testHoldingRightOnTheTimelineKeepsScrubbing` covers it in the simulator.

A green simulator build or UI suite does not establish physical Siri Remote behavior, native
keyboard/dictation, HDR or Dolby Vision rendering, HDMI/audio routing, interruptions, lifecycle,
long-play memory/energy/thermal behavior, accessibility, signing, TestFlight, or App Store readiness.
Run and record those cells on physical Apple TV hardware before making a product or release claim.

Use the repository [manual validation checklist](https://github.com/jlipworth/Labstream/blob/main/TESTING-CHECKLIST.md)
for current platform gates and [Testing strategy](TESTING-STRATEGY.md) for evidence tiers.
