# macOS target

Labstream includes a native macOS target on `main` for local source builds. The target and
scheme are named `LabstreamMac` and require macOS 26.0 or later (built with Xcode 27.1 against its
bundled macOS 27.0 SDK). It compiles `Labstream/Shared/`,
`Labstream/Capabilities/Downloads/`, and its exclusive `Labstream/Platforms/macOS/` owner
root, plus the shared `PMSKit` package.

The Mac target is a **pre-release App Store candidate**, not yet a compatibility promise.
Distribution signing, universal-purchase configuration, sandbox behavior, and live-host acceptance
remain release gates. The repository's GPL section-7 exception covers the macOS application path.

## Current implementation

The target provides a native Mac app shell and adapts the shared browse, search, detail,
playback, music, downloads/offline, settings, diagnostics, and backend flows for the host Mac.
Mac-specific code supplies window commands, keyboard navigation, fullscreen/player presentation,
and system media integration while backend wire behavior and pure policies remain shared.

The app owns exactly one reusable browse/player window plus the singleton system Settings window.
Closing the main window dismisses ordinary video through the normal player cleanup path, then
hides the retained window. Dock reopen, system entries, and menu commands reactivate that same
window in browsing state. Music and background downloads continue. Active Picture-in-Picture
sessions are exempt; the current native Mac player does not expose Picture-in-Picture.
Command-Q behavior is unchanged. Live-backend progress and session-cleanup acceptance for
window close remains tracked in [#357](https://github.com/jlipworth/Labstream/issues/357).
The scene remains a command-suppressed `WindowGroup` so Finder, Dock, and direct executable launches
all create the initial window reliably; the retained-window controller, hidden-close behavior, and
removed New Window command prevent a second browse/navigation stack.

The Mac root uses a native source-list split view. Home is followed by the active server's visible
non-music libraries, an optional Music section whose child routes share an explicit selected-library
context, and a standalone Offline destination. Search lives in the native toolbar: Command-F
focuses it. Explicit Home activation returns to the Home root, and explicit music-category
activation opens that category’s root while preserving selected-library context and music playback.
Sidebar and menu destination activation dismisses Search, including reselection. Command-[ pops
one detail level while preserving the Search query and results; at the Search root it dismisses
Search. Escape dismisses Search directly. Back is disabled when no back action exists, and Back,
Search, and Offline commands are disabled during video playback.
The source list collapses to detail-only below 900 points while retaining the native toggle; the
window minimum is 760 by 640 points. Account-menu sign-out always requires confirmation.

The Mac music mini-player is a bounded native control card rather than a window-wide media strip.
It keeps title/artist/album context, a real scrubber, previous/play/next controls, queue and expand
actions, and an explicit stop-and-dismiss action available while the user browses. Pointer help,
keyboard shortcuts, accessibility labels, and truncation preserve the primary controls at narrow
window sizes; opening Now Playing is separate from stopping playback.

The Offline source-list row shows a single transfer's byte progress directly. With multiple active
transfers it labels the count explicitly and uses a byte-weighted aggregate only when every active
transfer has an exact expected byte total. Unknown or estimated totals suppress the percentage.
The queue toolbar's `Pause All` / `Resume All` action is intentionally distinct from per-item pause
and retry controls.

The native Mac download sheet shares lifecycle presentation with Offline and the iOS/visionOS
sheets, and its full row layout with visionOS; iPhone/iPad use a compact row with a neutral
caution. Waiting and paused are neutral, verified completion green, cautions orange and
failures/destructive actions red. Context, status and quality stay on one line with complete
accessibility values and expandable errors. Zero-progress preparation is indeterminate; indexing
and verification are distinct. Exact-attempt confirmations explain cancellation of supported
unfinished server jobs and retention of finished server versions. Mac resizing, keyboard and
VoiceOver parity still need host acceptance; shared rows do not prove it.

Treat this as pre-release source coverage rather than a released compatibility promise. Real Plex,
Jellyfin, and Emby authentication, media-key behavior, playback, sandboxing, and background-download
recovery still need platform-specific TestFlight and release acceptance.

## Build, stage, and launch

There is no macOS simulator lane. Use the host helper, which builds an arm64 Debug app into
worktree-local DerivedData and stages it under the repository rather than installing into
`/Applications`:

```sh
scripts/deploy-macos-to-host.sh          # build + stage
scripts/deploy-macos-to-host.sh --launch # build + stage + launch
scripts/deploy-macos-to-host.sh --no-build --launch
```

By default, the helper derives a development bundle identifier from the worktree, such as
`org.labstream.Labstream.dev.issue-228-macos`. The staged app lives at
`build/macos-host/<identity>/Labstream.app`. This keeps parallel worktrees from sharing a sandbox,
offline library, LaunchServices identity, or background-download session.

Noncanonical Mac development identities also use isolated, backup-excluded credential files in
their sandbox instead of the production Keychain path. This avoids repeated Keychain prompts as
an ad-hoc development app is rebuilt. The canonical production-style identity continues to use
the normal Keychain policy, but it should be exercised only for intentional identity testing.

`--use-production-bundle-id` switches to `org.labstream.Labstream`. Do not use it for routine
development: multiple production-identity builds share the same LaunchServices identity,
sandbox, Keychain behavior, and logs.

The sandboxed production and development builds enable both outgoing network access and the
network-server entitlement required by the media compatibility proxy. The listener remains
restricted to the loopback interface; it is not a LAN media server. Without the listener
entitlement, proxy startup fails even when direct server browsing and playback work.
App Review asked about this entitlement under guideline 2.4.5(i) on the 1.8.0 submission. A reply
in the message thread alone was rejected again by an automated check; the explanation must also be
in the App Review Information notes, which `appstore/metadata/macos/review_notes.txt` now carries.
Keep that paragraph in every macOS submission. No new binary is needed.
## Local network permission and Debug launcher identity

The host helper sets `ENABLE_DEBUG_DYLIB=NO`. Xcode's small Debug launcher was observed
to have the same executable UUID in isolated-development and production-identity builds.
macOS uses that UUID when enforcing local network privacy; the collision caused local
connections to fail with `Local network prohibited` even while Settings showed access enabled.
Rebuilding without the Debug launcher produced distinct main-executable UUIDs. The isolated
helper app regained live server access after normal permission approval. This affects local
helper builds, not archive settings. Production app replacement is not part of this workflow.

If this recurs, compare the main executables with `xcrun dwarfdump --uuid`, verify signing,
and check System Settings → Privacy & Security → Local Network. Relaunch and retry after
permission changes. Do not disable network security or relax server policy to mask a local
permission failure. Distinct app identities must not share a main executable UUID; see
[Apple TN3178](https://developer.apple.com/documentation/technotes/tn3178-checking-for-and-resolving-build-uuid-problems)
and [TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy).

## Live display capability

Player Stats separates stream metadata from the **Display** capability row. The native video
view tracks its window's screen (not `NSScreen.main`), display moves, and screen-parameter
changes. HDR-capable hardware and current EDR headroom are separate facts: headroom may be
1 while the display still supports HDR. AVPlayer eligibility changes are observed even when
playback is paused or the initial stream probe has finished. Disconnecting the view clears its
screen facts and observers. These are capability diagnostics, not proof of HDR light output.

Hardware acceptance: move a playing and then paused window between HDR and SDR displays,
toggle the system HDR setting, and disconnect/reconnect the display. Confirm the Display row
updates without a playback restart or encoding-consent bypass. This requires physical display
testing; unit tests and a launch smoke do not close that gate.

Current bounded results and open platform gates are in the
[native HDR investigation](https://github.com/jlipworth/Labstream/blob/main/docs/research/native-hdr-validation.md).

## Cleanup

Clean up host-development state after a one-off test or before removing its worktree:

```sh
scripts/deploy-macos-to-host.sh --delete
scripts/deploy-macos-to-host.sh --delete-all-staged
scripts/deploy-macos-to-host.sh --reset-container
```

Development identities use the visible display name `Labstream Dev — <identity>`, while an
intentional production-identity build remains `Labstream`. `--delete-all-staged` terminates and
removes every Mac app staged by the current worktree but preserves containers and Keychain data.

The production-identity host path is Apple-Development-signed and provisions the Mac because its
canonical service reads the synchronized Plex-token Keychain item. An ad-hoc canonical build lacks
an application identifier/keychain group and fails that access with OSStatus `-34018`; use the
helper rather than launching a generic ad-hoc product for signed-in testing.

`--delete` removes only the staged app for the effective identity. `--reset-container` removes
only that identity's sandbox container. The helper never deletes `/Applications/Labstream.app`,
and resetting the canonical container requires both `--use-production-bundle-id` and
`--allow-production-container-reset`.

## Validation

The Mac scheme owns the `LabstreamMacTests` target and `LabstreamMacTests.xctestplan`. The plan
hosts the shared `LabstreamTests/` sources in `LabstreamMac`; run it directly when changing
app-owned persistence, lifecycle, auth-storage, or playback/system-media seams:

```sh
# Keep the unsigned host lane on the isolated development entitlements; the canonical Mac
# entitlements contain a keychain access group and require a development-signed build.
scripts/xcodebuild-versioned.sh -project Labstream.xcodeproj \
  -scheme LabstreamMac -testPlan LabstreamMacTests \
  -destination 'platform=macOS,arch=arm64' test CODE_SIGNING_ALLOWED=NO \
  CODE_SIGN_ENTITLEMENTS=Config/LabstreamMacDevelopment.entitlements
```

The current repeatable Mac sweep is:

```sh
scripts/validate-macos-228.sh
```

For the credential-free semantic app loop itself, run:

```sh
scripts/agent-macos-run.sh fixture-detail
```

That runner stages an isolated development identity, launches the shared synthetic browse fixture,
uses Accessibility to activate the stable Home item, asserts the detail text, and records
window-scoped before/after screenshots, bounded logs, `driver.json`, and `run.json`. It terminates
the exact staged process it launched and does not read or mutate the production Labstream
container.
Evidence is written beneath ignored `artifacts/agent-platform-runs/`. Exit code `2` means a host
precondition such as Accessibility or Screen Recording permission is unavailable; the runner does
not fall back to coordinates or full-desktop capture.

Credential-free App Store capture composes this runner with the other platform runners into a
serial, exact-worktree-ID workflow; see [App Store screenshot automation](APP-STORE-SCREENSHOTS.md).

The same driver has a `live` mode for the live-catalog screenshot lane
(`scripts/app-store-screenshots.py live … --target macos`). It attaches to the exact PID of the
staged development-identity app and offers one-shot operations: host-permission preflight, window
frame and display scale, activation, resizing, element queries by role, identifier or label,
`AXPress`, source-list row selection, keyboard focus, named accessibility actions, setting a text
field from a named environment variable, window-only capture, a structure-only tree dump for
maintenance, and an ordinary quit. Queries walk the app's windows only, never its menu bar.

Findings from driving the real Mac shell this way (verified on macOS 27 with Xcode 27.1):

- The sidebar is an `AXOutline` labelled `Sidebar`. Setting `AXSelected` on a row navigates, but
  the selected row is drawn grey until the outline has keyboard focus in the frontmost app.
  Setting `AXFocused` on the outline gives the amber selection without a real mouse click, so the
  driver posts no synthetic events at all.
- The player hides its controls while playing, and hidden controls are absent from the
  Accessibility tree. The `playback.surface` group exposes a named action, "Show playback
  controls", that brings them back and keeps them visible.
- A tiling window manager re-tiles a new window a moment after an `AXSize` request, so a resize
  must be checked after a settle period. AeroSpace addresses windows by their CoreGraphics window
  number, the same number `screencapture -l` takes.
- `screencapture -o -l <window>` yields exactly the window's pixel size but leaves the rounded
  corners transparent; flatten the image before converting it to a format without alpha.
- SwiftUI text fields on the sign-in form have no identifiers; their `AXPlaceholderValue` is the
  stable handle, and setting `AXValue` updates the bound value.

The script retains its issue-era filename for now. It covers static identity checks, the Mac
build, extra visionOS and iPhone `xcodebuild` compile steps against this worktree's concrete
simulator IDs (those lookups may provision sims; this is not a leased simulator test run),
focused PMSKit `DiagnosticLoggingTests`, and a bounded host launch smoke through
`scripts/smoke-macos-host.sh`. Shut down any simulator it left booted before another leased
turn. It does not prove real sign-in, subjective UI
quality, live media playback, system media keys, background-download durability, or the full
app-hosted test plan.

See [Testing strategy](TESTING-STRATEGY.md) for the repository-wide validation layers.

## Release status

The Mac target participates in the coordinated universal-purchase release and uses the
production identifier `org.labstream.Labstream`. Licensing, universal-purchase topology, identity,
and version policy are decided; they are not remaining design questions. The open gates are a clean
Apple Distribution archive and validation, App Store sandbox/entitlement review, processed
TestFlight build, fresh-install sign-in, real-backend playback, keyboard/media-key and window
lifecycle behavior, download recovery, accessibility, screenshots, metadata, and App Review.
Direct-download (Developer ID-signed, notarized) distribution outside the App Store is deferred;
the Mac app ships only through the App Store universal purchase.

Downloads remain inside the app container. External download folders and
security-scoped bookmark migration are deferred product work, not prerequisites for this release.
