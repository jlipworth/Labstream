# Development setup

For a clean checkout, choose a platform build below and finish with the
[install and smoke check](#install-and-observe-a-simulator-smoke). For UI work, start with
[credential-free fixtures](#credential-free-ui-fixtures) and choose a quick capture or a full
suite for the device you want to test.

## Requirements

- macOS with Xcode 27.1 or newer. The baseline Xcode 27.1 (27A9275) ships the iOS 27.1 SDK
  and the visionOS, tvOS, and macOS 27.0 SDKs. See the [toolchain note](#build-for-an-iphone-or-ipad-simulator).
- Deployment targets (from `Labstream.xcodeproj`, not changed by the toolchain): visionOS 26.0,
  iOS/iPadOS 26.1, tvOS 26.0, and macOS 26.0. `PMSKit` declares the same iOS, tvOS, and visionOS
  floors; its own macOS floor is 15, below the Mac app target.
- An iOS Simulator runtime compatible with the selected `LabstreamMobile` device type.
  iPhone Duo requires iOS 27.1 or newer with explicit Duo support.
- An installed tvOS simulator runtime (27.0 with Xcode 27.1) for the `LabstreamTV` target.
- macOS 26 or later on an Apple-silicon host when testing the `LabstreamMac` target.
- A visionOS 26 or newer Apple Vision Pro simulator runtime compatible with the active Xcode
  (visionOS 27.0 with Xcode 27.1).
- Swift Package Manager for `PMSKit` tests (included with Xcode).
- Python 3.11+ and [`uv`](https://docs.astral.sh/uv/getting-started/installation/) for the repository's
  documentation and Python tooling checks.

## Bootstrap the first visionOS simulator

Simulator IDs are machine-local and gitignored. A brand-new main checkout therefore has no `.simid`,
and `scripts/worktree-sim.sh setup` cannot create the main worktree's initial visionOS simulator by
itself. From the repository root, run this bootstrap once. It selects a usable existing simulator,
preferring the newest compatible installed visionOS runtime, or creates a dedicated
`Labstream Golden` simulator on the newest compatible runtime when none is available. It then
validates the selected UDID and records it as the main worktree's golden simulator:

```sh
if [ ! -s .simid ]; then
  SIMID=$(xcrun simctl list devices available -j | python3 -c '
import json, re, sys
data = json.load(sys.stdin).get("devices", {})
def version(runtime):
    return tuple(int(n) for n in re.findall(r"\d+", runtime))
for runtime in sorted(data, key=version, reverse=True):
    if ".SimRuntime.xrOS-" not in runtime or version(runtime) < (26, 0):
        continue
    devices = data[runtime]
    preferred = [d for d in devices if d.get("name") == "Labstream Golden"]
    standard = [d for d in devices if d.get("name", "").startswith("Apple Vision Pro")]
    other = [d for d in devices if not d.get("name", "").startswith("vpwt-")]
    for device in preferred + standard + other:
        if device.get("isAvailable", True):
            print(device["udid"])
            raise SystemExit(0)
')

  if [ -z "$SIMID" ]; then
    RUNTIME=$(xcrun simctl list runtimes -j | python3 -c '
import json, re, sys
def version(runtime):
    return tuple(int(n) for n in re.findall(r"\d+", runtime.get("version", runtime.get("name", ""))))
runtimes = [r for r in json.load(sys.stdin).get("runtimes", [])
            if r.get("isAvailable", True)
            and ".SimRuntime.xrOS-" in r.get("identifier", "")
            and version(r) >= (26, 0)]
runtimes.sort(key=version, reverse=True)
if runtimes:
    print(runtimes[0]["identifier"])
')
    [ -n "$RUNTIME" ] || { printf '%s\n' "No compatible visionOS 26+ simulator runtime is installed." >&2; exit 1; }
    DEVICE_TYPES_FILE=$(mktemp "${TMPDIR:-/tmp}/labstream-device-types.XXXXXX") || exit 1
    xcrun simctl list devicetypes -j | python3 -c '
import json, sys
for device in json.load(sys.stdin).get("devicetypes", []):
    if device.get("isAvailable", True) and device.get("name", "").startswith("Apple Vision Pro"):
        print(device["identifier"])
' > "$DEVICE_TYPES_FILE"
    [ -s "$DEVICE_TYPES_FILE" ] || {
      rm -f "$DEVICE_TYPES_FILE"
      printf '%s\n' "No Apple Vision Pro simulator device type is installed." >&2
      exit 1
    }
    SIMID=""
    while IFS= read -r DEVICE_TYPE; do
      if SIMID=$(xcrun simctl create "Labstream Golden" "$DEVICE_TYPE" "$RUNTIME" 2>/dev/null); then
        break
      fi
      SIMID=""
    done < "$DEVICE_TYPES_FILE"
    rm -f "$DEVICE_TYPES_FILE"
    [ -n "$SIMID" ] || { printf '%s\n' "No Apple Vision Pro device type supports $RUNTIME." >&2; exit 1; }
  fi

  printf '%s\n' "$SIMID" > .simid
fi

SIMID=$(tr -d '[:space:]' < .simid)
xcrun simctl list devices -j | python3 -c '
import json, re, sys
udid = sys.argv[1]
def version(runtime):
    return tuple(int(n) for n in re.findall(r"\d+", runtime))
for runtime, devices in json.load(sys.stdin).get("devices", {}).items():
    if ".SimRuntime.xrOS-" in runtime and version(runtime) >= (26, 0):
        for device in devices:
            if device.get("udid") == udid and device.get("isAvailable", True):
                raise SystemExit(0)
raise SystemExit(f".simid does not name an available visionOS 26+ simulator: {udid}")
' "$SIMID"

scripts/worktree-sim.sh --platform visionos setup
```

If the bootstrap reports that no compatible runtime or device type is installed, add a visionOS 26+
Simulator runtime in Xcode Settings, then rerun it. If validation rejects a stale `.simid`, remove
that file and rerun the bootstrap. A newly created simulator has no Labstream credentials; sign in
through the app after the first launch when your test requires backend data. Do not commit `.simid`.

After the main checkout is initialized, `scripts/worktree-sim.sh` owns the lifecycle. Under the
[single simulator lease](#simulator-verification-rules), create a shutdown clone of the main
simulator from a linked worktree with the following command.

```sh
scripts/worktree-sim.sh --platform visionos setup
```

## Simulator verification rules

Before setup or boot, coordinate the single simulator lease across worktrees and check
`xcrun simctl list devices`. Use only one simulator at a time, including the golden. Always
resolve a concrete UDID with the script. Never target `booted`. Shut the leased simulator down
when finished, even after a failed check, before switching platforms or releasing the lease.
The [Xcode host lock](#shared-xcode-host-lease) also serializes builds.

Run the selected build block and the [smoke check](#install-and-observe-a-simulator-smoke)
in the same shell. Stop on any failed command. For every fix build, remove only the relevant
worktree-local DerivedData directory first. An incremental build can recompile an object and
skip the link step. Require a successful build and a fresh executable before installing.

## Build for the visionOS simulator

Follow the [simulator verification rules](#simulator-verification-rules) with the `Labstream` scheme.

```sh
PLATFORM=visionos
scripts/worktree-sim.sh --platform "$PLATFORM" setup
SIMID=$(scripts/worktree-sim.sh --platform "$PLATFORM" id)
xcrun simctl bootstatus "$SIMID" -b
DD="$PWD/build/DerivedData-visionos"
rm -rf "$DD"
mkdir -p "$DD"
touch "$DD/.build-start"

scripts/xcodebuild-versioned.sh \
  -project Labstream.xcodeproj \
  -scheme Labstream \
  -destination "platform=visionOS Simulator,id=$SIMID" \
  -configuration Debug \
  -derivedDataPath "$DD" \
  build CODE_SIGNING_ALLOWED=NO

APP="$DD/Build/Products/Debug-xrsimulator/Labstream.app"
test -x "$APP/Labstream" && test "$APP/Labstream" -nt "$DD/.build-start"
```

Continue with [Install and observe a simulator smoke](#install-and-observe-a-simulator-smoke).

## Build for an iPhone or iPad simulator

Follow the [simulator verification rules](#simulator-verification-rules). The `LabstreamMobile`
scheme builds one universal `Labstream` app. Mobile simulators are independent of the visionOS
golden. Choose `iphone` for compact width, `ipad` for regular width, `duo` for a foldable or
`iphone69` for the 6.9-inch Pro Max.

```sh
PLATFORM=iphone
scripts/worktree-sim.sh --platform "$PLATFORM" setup
SIMID=$(scripts/worktree-sim.sh --platform "$PLATFORM" id)
xcrun simctl bootstatus "$SIMID" -b
DD="$PWD/build/DerivedData-ios-$PLATFORM"
rm -rf "$DD"
mkdir -p "$DD"
touch "$DD/.build-start"

scripts/xcodebuild-versioned.sh \
  -project Labstream.xcodeproj \
  -scheme LabstreamMobile \
  -destination "platform=iOS Simulator,id=$SIMID" \
  -configuration Debug \
  -derivedDataPath "$DD" \
  build CODE_SIGNING_ALLOWED=NO

APP="$DD/Build/Products/Debug-iphonesimulator/Labstream.app"
test -x "$APP/Labstream" && test "$APP/Labstream" -nt "$DD/.build-start"
```

If Xcode says the iOS platform/runtime is missing or warns that the deployment target is newer than
the installed SDK, install the matching iOS Simulator runtime/platform in Xcode Settings. A newer
simulator runtime may not be usable with an older installed iOS SDK.

`PLATFORM=duo` creates a `duowt-*` simulator with the `iPhone Duo` device type. The helper looks
for the newest compatible installed runtime. Check `supportedDeviceTypes` in
`xcrun simctl list runtimes -j` for `com.apple.CoreSimulator.SimDeviceType.iPhone-Duo`.
A newer iOS version alone does not guarantee support. If no available runtime supports Duo,
report that lane as blocked. The helper never substitutes a slab iPhone. Physical fold and
unfold behavior still needs hardware.

The December 2026 sweep on Xcode 27.3 used iOS 27.1 for Duo and iOS 27.2 for the other
mobile simulators. The installed 27.2 runtime did not list Duo as a supported device.
When driving Duo, keep these findings from Xcode 27.1 and 27.3 in mind.

- `XCUIDevice.shared.orientation` changes the reported device orientation but never rotates the
  folded Duo app. Folded-landscape evidence uses the DEBUG `--ui-testing-orientation
  landscape-left|landscape-right` capture route (a scene geometry request).
- Select the display explicitly. A plain screenshot can capture a black inner screen or fail
  with “Cannot choose between 2 displays.” Use `--display=primary` for the folded outer display
  (1398×2034) and `--display=resizable` during an `appResize` session. Start video capture
  after that session opens or it can record the outer wallpaper. The mobile passive runner
  handles both with `--duo-display outer` and `--duo-display inner`, respectively.
- While `devicectl device appResize` has moved the app to the Resizable display, XCUITest still
  reports the outer-display window (466x678), so inner-size and resize-during-playback runs are
  judged from screenshots and `AppDiagnostics`, not XCUITest. The `appResize` session also uses
  horizontal bars, so the inner display's vertical bar is not reproduced.
- Setting `UISegmentedControl.appearance().selectedSegmentTintColor` turns the iOS 27.1 tab
  bar's selected item system blue (the accent is lost), so do not tint segmented pickers through
  the appearance proxy.

The iOS 27.1 SDK opts `LabstreamMobile` into the full iPhone Duo inner display and vertical tab
bar/toolbars on the trailing edge. Every target uses an unversioned `SDKROOT`. Deployment
targets are unchanged. Duo-specific SwiftUI API (for example `toolbarVerticalEdge`) is `anyAppleOS 27.1`, so
shared code must guard it with `#if os(iOS)` and `if #available(iOS 27.1, *)` or the 27.0-SDK
targets stop compiling. The [native matrix](TESTING-STRATEGY.md#native-apple-matrix-driver)
offers `duo-ui-smoke` and `duo-ui-full` using `--duo-sim-id`.

All four production targets use `org.labstream.Labstream` on their respective platforms; ordinary
Mac host development is the documented exception and uses an isolated worktree identity. A
development install can replace another Labstream build
with the same bundle identifier on the same compatible device, but separate simulator devices and
operating-system platforms do not share or replace one another's app container or login state.

Continue with [Install and observe a simulator smoke](#install-and-observe-a-simulator-smoke).

## Build for an Apple TV simulator

Follow the [simulator verification rules](#simulator-verification-rules) with the `LabstreamTV`
scheme. The helper creates an independent simulator and requires an Apple TV 4K third-generation
device type. It never falls back to older hardware.

```sh
PLATFORM=tvos
scripts/worktree-sim.sh --platform "$PLATFORM" setup
SIMID=$(scripts/worktree-sim.sh --platform "$PLATFORM" id)
xcrun simctl bootstatus "$SIMID" -b
DD="$PWD/build/DerivedData-tvos"
rm -rf "$DD"
mkdir -p "$DD"
touch "$DD/.build-start"

scripts/xcodebuild-versioned.sh \
  -project Labstream.xcodeproj \
  -scheme LabstreamTV \
  -destination "platform=tvOS Simulator,id=$SIMID" \
  -configuration Debug \
  -derivedDataPath "$DD" \
  build CODE_SIGNING_ALLOWED=NO

APP="$DD/Build/Products/Debug-appletvsimulator/Labstream.app"
test -x "$APP/Labstream" && test "$APP/Labstream" -nt "$DD/.build-start"
```

If `worktree-sim.sh` reports `no available tvOS simulator runtime found`, install the matching tvOS
runtime in Xcode Settings. The SDK alone can still prove the compile foundation with a generic
destination, but it cannot satisfy the launch/smoke gate:

```sh
scripts/native-test-matrix.py smoke --run --lane tvos-build
```

Continue with [Install and observe a simulator smoke](#install-and-observe-a-simulator-smoke) only
when a concrete tvOS simulator runtime and `$SIMID` are available. The tvOS product deliberately has
no downloads, Offline destination, or download-storage settings.

## Credential-free UI fixtures

Set `PLATFORM` to `iphone`, `iphone69`, `ipad`, `duo`, `tvos` or `visionos`. Under the
[single simulator lease](#simulator-verification-rules), provision the device with
`scripts/worktree-sim.sh --platform "$PLATFORM" setup`.

- To browse, search, play from a detail page or play music, use the
  [local fixture servers](TESTING-STRATEGY.md#local-fixture-servers). The app has no built-in
  library. For a quick capture use a
  [named runner](TESTING-STRATEGY.md#named-agent-evidence-runners).
  Simulator runners require `--allow-simulator`, boot the owned device and shut it down by
  default. Inspect screenshots, logs and `run.json` in `artifacts/agent-sim-runs/` for visionOS or
  `artifacts/agent-platform-runs/` for mobile and tvOS.
- To exercise all fixture test classes for one device, start with all simulators shut down
  and run `scripts/run-ui-fixtures.sh "$PLATFORM" --allow-simulator`. The
  [fixture runner](TESTING-STRATEGY.md#run-one-simulator-lane) handles boot and shutdown.
  Inspect skips for width and posture requirements.
  XCUITest uses element queries on visionOS. Use [host screenshots](TESTING-STRATEGY.md#visionos-xcuitest)
  there. Xcode Device Interaction is an exploratory iOS tool only.

For a manual Debug launch, substitute this command for the launch line in the
[smoke check](#install-and-observe-a-simulator-smoke). The app uses an isolated test session.
Without a fixture it starts signed out. Use `--ui-testing-backend` to select
the Plex, Jellyfin or Emby authentication surface. With `--ui-testing`, the sign-in screen
uses a per-launch credential store. The picker and form validation work, while authentication
requests and Spotlight indexing or deletion are disabled. Live auth tests omit this flag.

```sh
xcrun simctl launch "$SIMID" org.labstream.Labstream \
  --ui-testing --ui-testing-backend plex --ui-testing-fixture player
```

| Debug fixture | Platforms | What it exercises |
| --- | --- | --- |
| `player` | All simulators and Mac development identities | Player controls over a generated local clip, with optional paused launch on the simulators. |
| `offline` | All except tvOS | Restricted cold launch without a server, showing completed downloads or the empty state and the Reconnect, Sign In and Settings controls. |

The `player` fixture also supports `--ui-testing-player-paused` on the simulators and Mac host.
Use the [test matrix](TESTING-STRATEGY.md#server-free-ui-suites) for sign-in, layout, interaction
and recovery coverage by platform. These options add more player states:

| Fixture | Option | Check |
| --- | --- | --- |
| tvOS `player` | `--ui-testing-player-all-menus` | Open all six playback menus with the remote. Back returns to the invoking button after each one. |
| tvOS `player` | `--ui-testing-player-up-next` | Exercise [Play Now and Cancel](TVOS.md#player-focus-for-on-screen-actions) near the end of the clip. |
| tvOS or isolated Mac `player` | `--ui-testing-player-consent` | Approve or decline a synthetic request for video transcoding. Playback after approval uses the local clip. |

Add `--ui-testing-download-rows` to `offline` to fill Downloads with ready, downloading, queued and
failed rows. They support checking presentation and menus without transferring files.

A launch that uses the arguments from `scripts/fixture-servers.py launch-args BACKEND` can also open
a specific screen:

| Option | Opens |
| --- | --- |
| `--ui-testing-initial-tab TAB` | `home`, `libraries`, `search`, `music`, `offline`, or `settings` on iPhone and iPad |
| `--ui-testing-open-library TITLE` | The library with that exact title |
| `--ui-testing-open-item TITLE` | The film or show with that exact title |
| `--ui-testing-search-query TEXT` | Search with that text already entered |
| `--ui-testing-capture` | The app without the first-run library picker |

`--ui-testing-keep-player-controls` keeps the player's controls on screen in any Debug launch. Use it in a
test that taps them: XCTest can wait a minute around a tap, and the controls normally hide after five seconds.

To check what the app does when a request fails or takes too long, see
[failed and slow requests](TESTING-STRATEGY.md#failed-and-slow-requests).
For real-server checks follow the
[opt-in live workflow](TESTING-STRATEGY.md#live-catalog-sign-in-tests).

## Install and observe a simulator smoke

After the selected clean build, `$SIMID` and `$APP` identify the exact simulator and product.
A Mach-O UUID mismatch catches a wrong install, but different builds can have identical UUIDs.
Compare the unsigned simulator executable and any Debug dylib byte for byte. Terminate any old
process before launching. For a synthetic session, use the [fixture launch](#credential-free-ui-fixtures).

```sh
xcrun simctl install "$SIMID" "$APP"
INSTALLED_APP=$(xcrun simctl get_app_container "$SIMID" org.labstream.Labstream app)
BUILT_UUID=$(xcrun dwarfdump --uuid "$APP/Labstream" | awk '{print $2}')
INSTALLED_UUID=$(xcrun dwarfdump --uuid "$INSTALLED_APP/Labstream" | awk '{print $2}')
[ -n "$BUILT_UUID" ] && [ "$BUILT_UUID" = "$INSTALLED_UUID" ] || {
  printf '%s\n' "Installed executable does not match $APP" >&2
  exit 1
}
cmp "$APP/Labstream" "$INSTALLED_APP/Labstream" || exit 1
if [ -f "$APP/Labstream.debug.dylib" ] || [ -f "$INSTALLED_APP/Labstream.debug.dylib" ]; then
  cmp "$APP/Labstream.debug.dylib" "$INSTALLED_APP/Labstream.debug.dylib" || exit 1
fi

xcrun simctl terminate "$SIMID" org.labstream.Labstream 2>/dev/null || true
xcrun simctl launch "$SIMID" org.labstream.Labstream
sleep 3
xcrun simctl spawn "$SIMID" log show --last 2m \
  --predicate 'process == "Labstream"' | tail -120
mkdir -p build
if [ "$PLATFORM" = duo ]; then
  xcrun simctl io "$SIMID" screenshot --display=primary build/labstream-smoke.png
else
  xcrun simctl io "$SIMID" screenshot build/labstream-smoke.png
fi
```

Confirm that `simctl launch` prints a new process ID, the app stays alive, the bounded log
has no crash, `fatalError` or assertion for the changed area, and `build/labstream-smoke.png`
shows the expected surface. An ordinary fresh install normally shows sign-in. A configured
simulator should reach browse. For UI tests, check the requested fixture. Inspect the PNG
locally and keep screenshots with server or media details private.

Shut the simulator down as soon as the check finishes:

```sh
xcrun simctl shutdown "$SIMID"
```

Shutting down preserves the simulator and its app state. Do not use `teardown` for the main
worktree's golden visionOS simulator.

## Search matching and result identity

Search uses the server's retrieval capabilities: Plex `/hubs/search`, and Jellyfin/Emby
recursive `SearchTerm` requests scoped to each allowed user-view library (50 initial hits
per library, at most four library requests concurrently). The 300 ms debounce suppresses
requests while typing. No library download or alternate-query fanout is performed.

Each accepted response publishes its trimmed query, authenticated session identity, and
presentation groups together. During the next debounce, visible rows and MediaBrowser
**View All** continue to use the query that produced them. Clearing hides results immediately;
backend/session changes hide old results, and cancelled or superseded responses cannot publish.
Library discovery order, type sections, music navigation, and native search/keyboard controls
remain intact, including the existing command-F stack-reset policy.

Within each returned library/type section, shared title ranking folds case, diacritics and
width, treats punctuation as word separators, and ranks exact title, title prefix, all-word
prefix matches (any order), substring, then one-edit word matches. For example, `cafe moon`
ranks `Café—Moon` as exact; `pap moo` matches `Paper Moon`; `horizno`, `horizn`, and `horixon`
can rank `Horizon` through a transposition, deletion, or substitution. Typo matching requires
at least four query characters per fuzzy word and is bounded to 16 query words, 64 title
words, and 64 characters per fuzzy word. Equal title matches sort by normalized title then
item ID; non-title matches retain server relevance order. No returned hit is removed, since
servers may match people or other metadata. Rankings never move items across libraries/types.

These examples describe **ranking of returned hits**, not corpus-wide fuzzy recall. A server
may omit a typo, accent, punctuation, or prefix match before the app can rank it, and the
initial MediaBrowser page is limited and server-sorted. View All retains server pagination
and ordering. Reliable corpus-wide typo recall would need a backend-supported fuzzy query
or a separately designed, incremental, permission-scoped index; it must not be simulated by
fetching entire libraries or sending multiple queries on every keystroke. Live backend recall
and physical keyboard/headset behavior remain separate acceptance checks from fixture tests.

## Linked-worktree simulator cleanup

Linked worktrees own their `vpwt-*`, `iphonewt-*`, `iphone69wt-*`, `duowt-*`, `ipadwt-*`, and `tvwt-*` simulators. Before removing a
linked worktree, delete all of its simulators and then remove the worktree:

```sh
scripts/worktree-sim.sh closeout /path/to/linked-worktree
git worktree remove /path/to/linked-worktree
```

`closeout` can be run from any remaining checkout of the repository. It tears down simulator state
for an existing linked worktree and prunes orphaned Labstream worktree simulators. If a worktree was
already removed, run `scripts/worktree-sim.sh prune` as the cleanup backstop. Neither command deletes
the main worktree's golden simulator.

The full merge-and-closeout procedure (pull request, validation, doc and plan lifecycle, issue status,
simulator and macOS host-app teardown, worktree removal, and branch deletion) is the
[`merge-worktree` skill](https://github.com/jlipworth/Labstream/blob/main/.agents/skills/merge-worktree/SKILL.md).

## Build and run the macOS target

The `LabstreamMac` target runs directly on the Apple-silicon host; there is no Mac simulator lane.
Use the host helper so builds are staged under a per-worktree development identity:

```sh
scripts/deploy-macos-to-host.sh --launch
```

The [macOS target guide](MACOS.md) owns identity isolation, the Debug-launcher local-network
workaround, the credential-free `agent-macos-run.sh` runner, display capability, cleanup,
validation, and release gates.

## Core validation commands

```sh
# Hermetic Swift package correctness; live probes remain separate and opt-in
swift test --package-path PMSKit --no-parallel --skip 'Live.*ProbeTests'

# Documentation build
uv run --with-requirements requirements.txt mkdocs build --strict

# Validate repository links and anchors, including links in the rendered site.
# Run after the strict build so `site/` exists.
uv run python scripts/check-doc-links.py --site-dir site

# Validate that every published Mermaid fence rendered.
uv run python scripts/check-docs-mermaid.py

# Repository hygiene, redaction and tooling tests. Also repeats the documentation checks.
scripts/ci-hygiene.sh
```

CI also runs a [secret scan](#secret-scan) over the new commits.

After committing, run `python3 scripts/check-tla-drift.py origin/main...HEAD` against
the PR target (replace `origin/main` for another base). This separate CI check reads
commits only. See [Keeping specs and code together](https://github.com/jlipworth/Labstream/blob/main/specs/README.md#keeping-specs-and-code-together)
for model updates and the `Spec-Unaffected` trailer.

### Secret scan

The `gitleaks` step in `.woodpecker/hygiene.yml` runs `scripts/ci-gitleaks.sh`. A pull request scans
the commits that are not on its target branch, and a push to another branch scans those not on
`main`. Pushes to `main` and manual runs scan all history. The rules are the Gitleaks defaults plus
the Plex, Jellyfin, Emby, private-key and 1Password rules in `.gitleaks.toml`. The redaction scan in
`ci-hygiene.sh` is separate: it looks for known private strings.

With [Gitleaks](https://github.com/gitleaks/gitleaks) 8.30.1 on `PATH`:

```sh
# All history of HEAD, in a few seconds. Commit first: it does not read uncommitted changes.
scripts/ci-gitleaks.sh

# Staged changes only. Call this from your own pre-commit hook if you want one.
gitleaks git --staged --redact --ignore-gitleaks-allow

# The rules and the commit-range logic, using fake secrets built at run time
python3 scripts/tests/test_gitleaks.py
```

If it reports a real secret, follow
[Leaked secrets](https://github.com/jlipworth/Labstream/blob/main/SECURITY.md#leaked-secrets): rotate
first, then clean the history. For a false positive, first try a shorter or plainly fake value such
as `<token>`. If the value has to stay, add that exact value to the allowlist in `.gitleaks.toml`. If
it is only in old commits, add the printed fingerprint and a reason to `.gitleaksignore`. Inline
`gitleaks:allow` comments have no effect.

A pass has limits, so still review a diff for secrets:

- It reads UTF-8 and ASCII file contents. It does not read commit messages,
  UTF-16 or file names, and it prints the name of a file with a finding.
- It skips the paths in Gitleaks' default allowlist: images, fonts, documents, some binaries, lock
  files, vendored dependencies, and any path containing `gitleaks.toml`.
- Woodpecker runs nothing for tags or for `[skip ci]` in a commit message or pull request title. A
  pull request without the required check cannot merge, but its commits are already public.

PMSKit geometry helpers and their tests conditionally import `CoreGraphics` where available;
Linux uses Foundation geometry types. Keep these helpers in the portable test lane rather than
excluding pose or player-arrangement coverage from Linux CI.

The portable package tests live in `PMSKit/Tests/PMSKitTests`. The iOS, macOS and tvOS app hosts
share applicable test sources from `LabstreamTests/`. UI test bundles exercise the app separately.

| Scheme | Hosted test plan | UI test plan |
| --- | --- | --- |
| `LabstreamMobile` | `LabstreamTests` | `LabstreamTests` also includes `LabstreamMobileUITests` |
| `LabstreamTV` | `LabstreamTVTests` excludes download-only tests | `LabstreamTVUITests` |
| `Labstream` | [Planned](TESTING-STRATEGY.md#visionos-hosted-test-migration) | `LabstreamVisionUITests` |
| `LabstreamMac` | `LabstreamMacTests` | [Host Accessibility runner](MACOS.md) |

On Xcode 27, a printed test-pass summary is not a completed hosted run: require the
terminal `xcodebuild` result and a readable `.xcresult`. If the runner stops making
progress, take a bounded process sample before termination.

The simulator lanes pass `-collect-test-diagnostics never`. Without it, `xcodebuild` can wait
10 minutes after the last test for simulator diagnostics that time out, and it holds the shared
Xcode lease meanwhile. Pass the flag in direct simulator test commands too. A failed run then has
no automatic simulator diagnostic bundle. Test results, logs and the `.xcresult` remain, and
failures still fail the run. If a failure needs the bundle, repeat that test once without the
flag. The flag does not rule out other causes of a runner hang.

Use the [native matrix](TESTING-STRATEGY.md#native-apple-matrix-driver) for test selection.
Run `scripts/native-test-matrix.py affected --include-working-tree` to include local edits.
For shared app infrastructure, run all three applicable hosted suites. For simulator UI checks
use the [fixture procedure](#credential-free-ui-fixtures) separately.

For an individually leased simulator, run the block once for `iphone` and once for `tvos` when
both are affected. The matrix selects just the hosted test bundle and skips the live browse probe.

```sh
scripts/xcodebuild-lease.py run --lane hosted -- sh -eu <<'SH'
PLATFORM=iphone
case "$PLATFORM" in
  iphone) LANE=mobile-hosted ;;
  tvos) LANE=tvos-hosted ;;
  *) exit 2 ;;
esac
scripts/worktree-sim.sh --platform "$PLATFORM" setup
SIMID=$(scripts/worktree-sim.sh --platform "$PLATFORM" id)
trap 'xcrun simctl shutdown "$SIMID"' EXIT
xcrun simctl bootstatus "$SIMID" -b
rm -rf "build/native-test-matrix/$LANE"
scripts/native-test-matrix.py full "--${PLATFORM}-sim-id" "$SIMID" \
  --allow-simulator --run --lane "$LANE"
SH
```

For a direct unsigned Mac test, use the isolated development entitlements. The canonical Mac
entitlements contain a keychain access group and require a development-signed build.

```sh
scripts/xcodebuild-versioned.sh -project Labstream.xcodeproj \
  -scheme LabstreamMac -testPlan LabstreamMacTests \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$PWD/build/native-test-matrix/macos-hosted" \
  -skip-testing:LabstreamMacTests/DebugPlexBrowseProbeTests \
  test CODE_SIGNING_ALLOWED=NO -enableCodeCoverage NO \
  CODE_SIGN_ENTITLEMENTS=Config/LabstreamMacDevelopment.entitlements
```

The shared app suites are host-app unit tests, not live-server acceptance tests. Keep policy and
wire-format logic in PMSKit tests; use the app suites for app-owned persistence/filesystem,
credential adapters, lifecycle coordination, playback ownership, and other platform integration
seams. Running the tvOS tests and UI launch harness requires a concrete tvOS simulator runtime.

## Physical Apple Vision Pro install

Simulator builds are unsigned and cannot install on hardware. Complete Apple's one-time device and
signing setup before using the repository wrapper:

1. Update the headset and Xcode to mutually compatible visionOS versions.
2. On Apple Vision Pro, enable Developer Mode in **Settings > Privacy & Security > Developer Mode**
   and restart the headset if prompted.
3. Keep the Mac and headset on the same Wi-Fi, then open **Xcode > Window > Devices and
   Simulators**. Select the discovered Apple Vision Pro, choose **Pair**, and enter or confirm the
   pairing code on the headset. Accept any trust prompt. The headset must be awake and worn for
   discovery, install, and launch.
4. In **Xcode > Settings > Accounts**, sign in with the Apple ID that belongs to the development
   team. Allow Xcode to create an Apple Development certificate if the account has none.
5. Confirm that CoreDevice can see an available headset:

   ```sh
   xcrun devicectl list devices
   ```

Use the wrapper rather than re-deriving device destinations, signing-team IDs, provisioning, build
locations, or install commands:

```sh
scripts/deploy-to-device.sh            # signed Debug-xros build + install
scripts/deploy-to-device.sh --launch   # also launch while the headset is awake/worn
scripts/deploy-to-device.sh --no-build # reinstall this worktree's last Debug-xros build
scripts/deploy-to-device.sh --verbose  # show full device/team IDs for troubleshooting
```

The wrapper builds into the worktree-local `build/DerivedData-device-visionos`, wiping it before
every build, and installs only that exact `Debug-xros/Labstream.app`. It never deletes or installs
another worktree's product or anything in Xcode's global DerivedData; `--no-build` fails if this
worktree has no device build yet. Each build stamps the internal Build ID through
`scripts/build-version-args.sh`.

If several visionOS devices are paired, select one with
`VP_DEVICE_ID=<device-uuid> scripts/deploy-to-device.sh --launch`. The script normally derives the
development team from the Apple Development certificate; `VP_DEVELOPMENT_TEAM=<team-id>` is the
explicit override.

A certificate visible to `security find-identity -p codesigning -v` is not sufficient by itself for
command-line automatic provisioning. If the build reports `No Account for Team` or that no profile
for `org.labstream.Labstream` was found, sign the matching Apple ID into Xcode Settings and rerun the
script. For the first install, opening the project in Xcode, choosing the paired headset, and running
the `Labstream` scheme once is also a valid way to let Xcode finish interactive registration and
provisioning.

An `unavailable` headset usually needs to be woken, worn, and returned to the same Wi-Fi as the Mac.
Developer Mode and trust prompts must be completed on the headset; the deploy script cannot perform
those steps.

The development build uses the same bundle identifier as the intended App Store identity, so a local
install can replace another installed build and its app state. Development provisioning profiles can
also expire. By default the wrapper deletes matching short-lived (14 days or less) development
profiles before building so Xcode fetches a fresh one, prints the embedded profile's lifetime, and
refuses to install a short-lived profile with fewer than six days remaining. Set
`VP_REFRESH_SHORT_DEV_PROFILES=0` to skip the pruning. If the refusal persists, confirm the Apple ID
is signed into Xcode, or use the Ad Hoc wrapper below.

For an install that must outlive a development provisioning profile (for example, offline use away
from the development Mac), use TestFlight (see the
[`testflight-deploy` skill](https://github.com/jlipworth/Labstream/blob/main/.agents/skills/testflight-deploy/SKILL.md))
or the distribution-signed Ad Hoc wrapper instead. It requires an Apple
Distribution certificate and a non-expired Ad Hoc provisioning profile that includes the headset's UDID:

```sh
scripts/deploy-ad-hoc-to-device.sh                 # distribution-signed build + install
scripts/deploy-ad-hoc-to-device.sh --launch        # also launch
scripts/deploy-ad-hoc-to-device.sh --list-profiles # inspect installed Ad Hoc profiles
scripts/deploy-ad-hoc-to-device.sh --profile "<name-or-uuid>"
```

Select a device or team explicitly with VP_DEVICE_ID, VP_DISTRIBUTION_TEAM, or
VP_AD_HOC_PROFILE_SPECIFIER when the defaults are ambiguous.

## Physical iPhone or iPad install

Use the mobile wrapper for a signed `iphoneos` build:

```sh
scripts/deploy-mobile-to-device.sh
scripts/deploy-mobile-to-device.sh --launch
scripts/deploy-mobile-to-device.sh --no-build # reinstall this worktree's last Debug-iphoneos build
scripts/deploy-mobile-to-device.sh --verbose  # show full device/team IDs for troubleshooting
```

If more than one phone or tablet is paired, set `IOS_DEVICE_ID=<device-uuid>` (alias
`MOBILE_DEVICE_ID`) explicitly. The signing team is derived from the Apple Development certificate;
`IOS_DEVELOPMENT_TEAM=<team-id>` (alias `MOBILE_DEVELOPMENT_TEAM`) is the explicit override. Like
the visionOS wrapper, it builds into a worktree-local path (`build/DerivedData-device-ios`), wiping
it first so no stale `Debug-iphoneos/Labstream.app` survives, stamps the internal Build ID through
`scripts/build-version-args.sh`, installs only that worktree's exact product, prunes matching short-lived development profiles before building
(`IOS_REFRESH_SHORT_DEV_PROFILES=0` opts out) and refuses to install a short-lived profile with
fewer than six days remaining; use TestFlight for longer-lived installs. First use still requires
pairing/trust, Developer Mode, and the matching Apple ID in Xcode Settings. As with the headset, a
`No Account for Team` or missing-profile error means that Apple ID is not signed into Xcode
Settings > Accounts; installing once from Xcode is also a valid first-install path.

## Credentials and iCloud Keychain sync

Which credentials sync through iCloud Keychain, and why the rest stay device-local, is documented
in [Persistence](PERSISTENCE.md#icloud-keychain-sync).

## Logs

```sh
SIMID=$(scripts/worktree-sim.sh --platform visionos id)
xcrun simctl spawn "$SIMID" log show --last 10m --info --debug \
  --predicate 'subsystem == "org.labstream.Labstream"'
```

## Verified platform findings

These are live-verified platform and backend behaviors that are easy to re-learn the hard way.
Where a current topic page owns the invariant, the bullet points there instead of repeating it.

### visionOS UI hit-testing

- **Never put a custom `ButtonStyle` on a poster/card link or picker row; use `.cardLink()`.**
  On visionOS any custom `ButtonStyle` registers the link's gaze/hover hit region displaced
  (measured at about 1.35× scaled about the window center), so pinches on edge cards and rows
  route to a neighbor (card N opens card N+1; center cards hide the pattern). Live bisection
  proved the style is the cause: lazy-to-plain stacks, padding-to-`contentMargins`, and dropping
  `scrollClipDisabled` or the hover lift changed nothing, and it is not fixable inside the style
  (`contentShape(.hoverEffect, …)`, `hoverEffect(.highlight)`, or removing the press scale still
  misroute). Built-in styles register correctly; `.cardLink()` in `DesignSystem.swift` wraps
  `.plain` plus a `contentShape(.hoverEffect, …)` that shapes the automatic highlight.
- **Inset lazy rails and pickers with `.contentMargins(…, for: .scrollContent)`, not `.padding`.**
  Padding the lazy content puts the inset into the cards' own geometry and shifts their
  gaze/hit shapes; content margins keep it outside. `mediaRailScrollStyle(horizontalMargin:)`
  applies this for browse rails.
- **Gaze hover is rendered out of process.** `.onHover` never fires for gaze, so the app cannot
  observe hover. Diagnose pinch routing by logging a
  `.simultaneousGesture(SpatialTapGesture(coordinateSpace: .global))` instead. In the simulator,
  sweeping in from the left can expand the leading tab ornament, whose region may eat the first
  click (`MRUIFeedbackTypeCircularButtonTouchDown` in the log); that effect is simulator-only.
- **One main window plus Cinema.** visionOS browsing uses one `WindowGroup`, with video presented
  over it; Cinema is the only other scene (an `ImmersiveSpace`) and may reopen the main window on
  exit. Do not add unrelated secondary windows. Cinema ownership, its measured-`visualBounds`
  attachment scaling, and exit routing are in
  [Playback architecture](PLAYBACK-ARCHITECTURE.md#cinema-ownership).
- **The music mini player has no volume control and a passive progress line.** The Digital Crown
  and system volume own loudness, so an `AVPlayer` slider would diverge from it; a 3-pt drag target
  violates the 60-pt gaze minimum, so scrubbing lives in Now Playing.

### Simulator testing and app state

- **Test AVFoundation playback inside the app process.** A standalone binary run with
  `xcrun simctl spawn` can load an asset, but its `AVPlayerItem` never reaches `.readyToPlay`
  because it lacks the playback environment, so every file falsely times out. Use a `#if DEBUG`,
  launch-argument-gated in-app probe (see `Labstream/Shared/Debug/`), place test files in the app's
  data container (`xcrun simctl get_app_container "$SIMID" org.labstream.Labstream data`), and read
  results from the log.
- **Install source decides whether app state survives.** Installing over the same bundle ID
  preserves the app container and sign-in. Deleting the app, erasing the simulator, or replacing
  an App Store build with a development build starts fresh and requires signing in again. Unsigned
  simulator builds persist credentials through the DEBUG file fallback described in
  [Persistence](PERSISTENCE.md#keychain).

### Playback

- **The system ⓘ Info card ignores string dates.** Without an override it shows the stream's
  creation year after the runtime, which for a live transcode is the current year. Only
  `.commonIdentifierCreationDate` with an **`NSDate`-typed** value (January 1 of the release year)
  works; string values under it and the QuickTime, ID3, and iTunes date identifiers were proven
  ignored live. Title and description work as strings; cap the description near 150 characters or
  it pushes the title off the card.
- **Play can beat the metadata backfill.** Listing payloads omit chapters and markers, and the
  detail screen backfills them asynchronously, so the player must not depend on the caller's copy:
  `PlaybackController.loadChaptersIfNeeded()` fetches full metadata (chapters, markers, and
  audio streams), re-derives Skip Intro/Credits ranges, and the chrome re-installs its info tabs
  when they arrive.
- **The Plex profile name, transcode stop-before-restart, restart budgets, MediaBrowser progress,
  and Emby encoder cleanup** are load-bearing invariants owned by
  [Playback architecture](PLAYBACK-ARCHITECTURE.md); network loss as a stall rather than a
  `.failed` item is covered under
  [Buffering and stalls](PLAYBACK-ARCHITECTURE.md#buffering-and-stalls).
- **PMS transcodes race ahead, then throttle.** The universal transcoder encodes faster than real
  time until it is `TranscoderThrottleBuffer` seconds ahead of the playhead (default 60 s;
  "throttled" is the healthy state) and prunes spent segments behind `TranscoderPruneBuffer`
  (default 300 s). The realized forward buffer is limited by AVPlayer, not PMS: raising
  `preferredForwardBufferDuration` beyond the server's lead buys nothing on a live transcode.
- **A segment request outside the produced window respawns PMS's encoder.** PMS starts a new
  FFmpeg job at that offset (`-ss <offset>`) instead of fast-forwarding, and AVPlayer fetches
  segments autonomously while scrubbing, so client restraint alone cannot prevent stacked
  encoders. One starved-scrub session stacked 21 jobs in about a minute and exhausted server
  memory. This is why out-of-buffer seeks are debounced and budgeted.
- **PMS copies video in 10-second segments, and AVPlayer needs one more of them for fMP4 than for
  MPEG-TS.** On a 20 Mbps connection, a 12 Mbps H.264 film started in about 7 seconds as TS and 13 as
  fMP4 (#675). `Generic` plus a first transcode target of `container=mpegts` gives TS. `container=ts`
  also does, but lists an fMP4 `header` in the playlist. PMS uses the first target it can produce, so
  a TS target ahead of fMP4 converts HEVC to H.264: ask for it only when the source is H.264.
  Asking for shorter segments (`secondsPerSegment=2`) is honored but unsafe: PMS can cut copied
  video only at keyframes, while the playlist still lists exact 2-second segments. With uneven
  keyframes, the segment listed at 24 seconds held the picture from about 53 seconds.
- **Moving a running PMS copy job costs 2 to 3 seconds; opening it at the position does not.** On a
  local server, a segment in the middle of a film took 2.1 to 3.1 seconds to begin when the session
  had opened at 0, and 0.1 to 0.8 with `offset=` (#678). Earlier segments still work afterwards and
  cost one such move. `offset=` adds `#EXT-X-START` to the playlist. AVPlayer once abandoned a 4K
  HEVC stream there after one frame (`-12880`, #196). That did not happen again with 1080p H.264,
  1080p HDR HEVC or a 60 Mbps 4K HDR HEVC film when the item was also sought before it was attached.
- **PMS HLS media playlists cover the full timeline with absolute-time segment names and PTS.**
  Segment `0NNNNN.ts` is absolute second NNNNN in every session. A session primed at an offset
  serves real MPEG-TS only from that offset forward; earlier segments are 188-byte PAT-only stubs,
  which is why a deep seek on a primed session stalls. Splicing segments from a second session
  without reloading the item was tried and removed after it drove retry storms.
- **A master playlist must declare PQ video, but a media playlist need not.** On OS 27 (Mac, and iPhone,
  Apple TV and visionOS simulators), a master without `VIDEO-RANGE` fails with `CoreMediaErrorDomain -12927`
  when its H.264 or HEVC video is marked PQ. Declaring `VIDEO-RANGE=PQ` helps only where
  `AVPlayer.eligibleForHDRPlayback` is true, else it fails with `AVFoundationErrorDomain -11868`. Adding an
  H.264 `CODECS` value to it fails everywhere (`-11848`). The same segments play with matching color when the
  media playlist is opened directly (#680).
- **macOS display scaling can gate HDR eligibility.** A bounded macOS 27 beta display check found
  that default scaling exposed a stable HDR switch where a higher scaled mode did not. Enabling HDR
  made AVPlayer eligible and raised potential EDR above 1; lowering refresh alone did not. This is
  host-specific capability evidence, not proof of rendered HDR, a universal scaling restriction, or
  a cable diagnosis. Restore temporary display modes and HDR settings after tests; keep
  per-player-screen and physical mixed-display acceptance separate (see
  [macOS display capability](MACOS.md#live-display-capability)).

### Backends and downloads

Download correctness uses the [P-phase pin suites](TESTING-STRATEGY.md#downloads-overhaul-pin-suites).
The `macos-hosted` matrix lane runs deterministic app-level downloads without a simulator. Keep
one Xcode lane active and use the normal manifest/parallelism for the full combined gate; focused
serial diagnosis does not close that gate. Product smokes and live/device acceptance remain
separate. tvOS builds shared policies/player code but no Downloads capability.

- **Emby stream URLs carry the access token as an `api_key` query value.** Besides the
  `Authorization: Emby …` and `X-Emby-Token` headers, server-generated HLS and direct-stream URLs
  embed the token, so any logged Emby URL must have `api_key` (and `X-Emby-Token`) redacted. Emby
  PlaybackInfo also needs `UserId` in both the query and the body, with `AutoOpenLiveStream:false`.
  The authorization-scheme and base-path rules are in [Backends](BACKENDS.md).
- **Plex ignores `If-Range`.** A ranged GET with a non-matching `If-Range` (ETag or date form)
  still returns 206 from the requested offset, even though Plex emits a strong ETag and
  `Last-Modified`. Emby honors a strong-ETag `If-Range` and Jellyfin honors the date form. Range
  resume therefore relies on a bounded per-body validator-equality check, not on `If-Range`; see
  [Downloads and offline playback](DOWNLOADS-OFFLINE.md#background-downloads-and-sleeping-devices).
- **Emby Convert (persistent server conversion) wire facts, verified against Emby 4.9.3:**
  - a converted copy appears as an extra `File` media source on the same item, and PlaybackInfo
    returns only the requested source when `MediaSourceId` is supplied, so enumerating existing
    versions needs a PlaybackInfo call without it;
  - convert to `originalmediafolder`; `originalmediafolderreplace` replaces the original and must
    never be used;
  - `POST /Sync/Jobs` returns the job nested under `"Job"`, while `GET /Sync/Jobs/{id}` returns it
    at the top level (`EmbyConvertRequest.decodeCreatedJob` versus `decodeJob`);
  - Emby ignores the submitted job name, so a job is identified and cancelled only by its
    persisted ID;
  - job `Progress` stays at 0 until completion, so a preparing row shows indeterminate
    "Preparing on server…" rather than a percentage;
  - the `tv` profile scales to the requested bitrate and caps at 1080p; true 4K needs
    `profile:"custom"`, which requires container, video-codec, and audio-codec criteria (HTTP 400
    without them) and has no resolution field;
  - `POST /Sync/Jobs` can answer HTTP 500 after creating the job (6 of 15 such answers on 4.10.3), so
    never repeat it; the saved job baseline lets Retry find the job instead;
  - a Sync job cannot select a media source, so a repeat convert can transcode an earlier derived
    copy; the download path reuses a matching converted source instead of creating a new job.
- **visionOS wake silently restarts custom-`Range` request bodies, and resume data cannot
  see it.** When a headset is re-worn, the network path re-evaluates and `nsurlsessiond`
  transparently retries the in-flight background task; because Labstream's static-range
  downloads carry a custom `Range` header, the retried body restarts from the range start
  with no error and no resume-data callback — the failure is invisible to the resume-data
  recovery path entirely. Observed signature: an app-diagnostics `reset_body_bytes` on the
  order of ~1 KB (i.e. the retried body barely got going again) even though gigabytes had
  already been buffered un-appended for that task. Contrast with an app-alive network switch
  on iPad, which surfaces as a normal task error WITH resume data and is recoverable through
  the existing resume-data path. Consequence: off-head durability for static-range downloads
  cannot rely on resume data alone, and per-chunk background wakes to checkpoint more often
  are not viable either — the OS background-relaunch rate limiter (exponential backoff, #212)
  stops granting wakes once a design needs one wake per bounded transfer, stalling overnight.
  The fix is a pre-queued train of closed-range segment tasks that `nsurlsessiond` executes
  without app involvement, bounding what a silent wake-time retry can destroy to one segment;
  see `docs/DOWNLOADS-OFFLINE.md` for the design.

## Brand and app icons

The mark is a white capital **L** on a black tile. The L is Inter Black's own outline, which
is rectilinear, so no font file is needed to draw it. It is optically centered and its cap
height is 52% of the tile. The brand itself is pure black and white. `DS.Brand` holds `ink`,
`paper`, the graphite `backdropGradient` and a neutral `wash`. Amber stays in `DS.Brand`
only as a UI accent: it means "selected" on iPhone/iPad and is the link/accent color elsewhere.
It is never used in the logo or the one-color "Labstream" wordmark.

Every icon asset is generated. Do not edit the PNGs or SVGs by hand. Change the
geometry in `scripts/generate-brand-assets.py` and re-run it. `--check` fails if the committed
assets are stale.

| Platform | Asset | Notes |
| --- | --- | --- |
| iPhone/iPad | `Labstream/Platforms/Mobile/Resources/MobileAppIcon.icon` | Icon Composer document; the system derives the dark, clear and tinted appearances |
| Mac | `Labstream/Platforms/macOS/Resources/MacAppIcon.icon` | Same document; follows the macOS 26 icon grid |
| visionOS | `AppIcon.solidimagestack` | Black Back layer; front L at 46% so it clears the circular mask |
| tvOS | `TVAppIcon.brandassets` | Layered 400×240 (@1x/@2x) and 1280×768 icons; Top Shelf and Top Shelf Wide (wordmark set in Inter Bold, SIL OFL) |
| In-app | `LabstreamGlyph.imageset` | Vector L on the icon's own 1024-pt canvas; `BrandMarkTile` draws the miniature icon |

Verified findings:

- An `.icon` document must live in a **platform-only** synchronized folder. The asset
  catalog is shared by every target, and visionOS and tvOS still need their layered stacks.
  It must also be named exactly like the target's `ASSETCATALOG_COMPILER_APPICON_NAME`, and no
  `.appiconset` with that name may remain in the catalog.
- To keep the icon flat, the layer needs `"glass": false`, with shadow and translucency off.
  Otherwise Liquid Glass gives the white L a vertical white-to-gray gradient.
- Xcode's `ictool`
  (`Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables/ictool`) renders any
  appearance headlessly, e.g. `ictool MobileAppIcon.icon --export-image --output-file out.png
  --platform iOS --rendition TintedDark --width 1024 --height 1024 --scale 1 --tint-color 0.08
  --tint-strength 0.8`. Renditions: `Default`, `Dark`, `ClearLight`, `ClearDark`, `TintedLight`,
  `TintedDark`.

## Documentation workflow

Preview the published site locally with:

```sh
uv run --with-requirements requirements.txt mkdocs serve
```

Use the strict documentation build in [Core validation commands](#core-validation-commands) before
publishing changes. Where each document belongs (published topic pages versus the unpublished
plan, research, evidence, and archive lanes) is defined in
[Documentation information architecture](CONTRIBUTING.md#documentation-information-architecture).
The current manual validation matrix deliberately remains at the repository root in
[`TESTING-CHECKLIST.md`](https://github.com/jlipworth/Labstream/blob/main/TESTING-CHECKLIST.md).

## Required-reason privacy manifest packaging

Two source manifests define the contract: the shared
`Labstream/Shared/Resources/PrivacyInfo.xcprivacy` (visionOS, iOS/iPadOS, and macOS) and the tvOS
copy `Labstream/Platforms/tvOS/Resources/PrivacyInfo.xcprivacy`. The tvOS copy must stay identical
except that it omits the `CrashData` collected-data entry; edit both together. Both declare the
required-reason APIs `SystemBootTime` (`35F9.1`), `UserDefaults` (`CA92.1`), `FileTimestamp`
(`DDA9.1`), and `DiskSpace` (`85F4.1`), with no tracking.

`SystemBootTime` reason `35F9.1` covers in-app elapsed-time and timer calculations, including
PMSKit's statically linked media-session retry budget. Raw uptime and boot-relative sample
timestamps must stay on device. Apple's exception permits information about elapsed time between
in-app events to leave the device; it does not permit arbitrary uptime-derived identifiers or boot
epochs. Re-audit new diagnostic/export/network fields before changing this contract. The source audit is retained at
`docs/evidence/audits/2026-09-15-privacy-uptime-audit.md` (unpublished evidence).

`uv run python scripts/check-privacy-manifest.py` checks both declarations, the approved
collected-data mapping, every target's synchronized-resource membership, and the tvOS target's
membership exception that excludes the shared manifest in favor of its own copy; repository
hygiene runs its regression tests.

`scripts/testflight-release.py validate` already runs this check against the archived apps when
all four platform archives are present. For an ad hoc check of built products, build each scheme
in Release into a one-off path with `scripts/xcodebuild-versioned.sh ... -configuration Release
-derivedDataPath build/DerivedData-privacy-<platform> build CODE_SIGNING_ALLOWED=NO`, run the
command below, then delete those `build/DerivedData-privacy-*` directories:

```sh
uv run python scripts/check-privacy-manifest.py \
  --app Labstream=build/DerivedData-privacy-visionos/Build/Products/Release-xrsimulator/Labstream.app \
  --app LabstreamMobile=build/DerivedData-privacy-ios/Build/Products/Release-iphonesimulator/Labstream.app \
  --app LabstreamTV=build/DerivedData-privacy-tvos/Build/Products/Release-appletvsimulator/Labstream.app \
  --app LabstreamMac=build/DerivedData-privacy-macos/Build/Products/Release/Labstream.app
```

The checker requires all four products, compares their app-level manifests with
source, and parses every nested manifest. This is **not** Apple's aggregate privacy
report or signed archive validation. For each exact signed Release archive, inspect
the archived app and dependency manifests and generate/review Xcode's privacy report
before release. Keep that gate open when only unsigned builds were inspected.
Required-reason API declarations do not settle App Store collection disclosures.

## Workflow status and review evidence

Use `python3 scripts/workspace-status.py` to recover local worktree/branch state and
GitHub PR references and explicit issue-number candidates from recent commit subjects.
These references are candidates, not proof of remaining work. `--offline` skips GitHub; `--issue N` includes the complete issue
and its comments in JSON output, with outstanding body checklist items labelled as
reported rather than authoritative. Release excerpts are repository records, not live
App Store Connect state. The command never fetches, checks out, pulls, merges or writes
remote state. Failed or incomplete API inventories are errors, not proof of no work.

For duplicate discovery, use `python3 scripts/issues.py find home navigation` or
`python3 scripts/issues.py show 417`. The finder combines all open issues with issues
closed in the last 90 days (`--closed-days`), ranks title/body matches, and searches
comments for additional candidates. It retrieves full comments for the selected results.
Use `--json` before the subcommand for structured output. These tools use the current
`gh` login and issue only GET requests; they never file, comment on, or close an issue.

Wait on the exact commit after an authorized push:

```sh
python3 scripts/ci-wait.py --commit HEAD --branch my-branch
python3 scripts/ci-wait.py --commit HEAD --branch my-branch --require ci/woodpecker/push/hygiene --require ci/woodpecker/push/pmskit --require ci/woodpecker/push/docs
```

The default required contexts are the Woodpecker push hygiene and PMSKit checks. Explicit
`--require` options replace that set. Add docs or other contexts when required by the change.
The waiter reads GitHub's mirrored statuses/checks rather than a Woodpecker token. It does
not independently verify the upstream event type. It refuses branch-head drift rather than
substituting a newer commit. Missing checks remain pending; skipped, neutral and cancelled
checks are unverified. Exit codes: 0 passed, 1 failed, 2 API/usage error, 3 unverified or
branch drift, 4 pending at timeout (or `--once`). No remote pipeline is restarted.

### Shared Xcode host lease

`scripts/xcodebuild-versioned.sh` acquires an OS-backed lock for the Xcode command.
The four `agent-*-run.sh` platform runners hold the same lease across build, install,
UI work and teardown. Nested calls reuse an inherited descriptor; the bounded runner
and native matrix preserve it. Python's `subprocess` closes it by default, so a Python job must
start nested calls with `close_fds=False`. Without it, a nested call exits 2 at once, because it
would otherwise wait for its own job. This supplements, rather than replaces, simulator
identity and sole-booted checks. Manually booted simulators still need the usual lease
coordination; commands bypassing these wrappers do not participate.

```sh
python3 scripts/xcodebuild-lease.py status
python3 scripts/xcodebuild-lease.py run --lane manual-verification --wait-timeout 300 -- scripts/agent-macos-run.sh fixture-home-passive
```

The default lock is per-user at `~/.cache/labstream/xcode.lease`, shared by all worktrees.
Use the same path in every cooperating process. Use `--lock PATH` or
`LABSTREAM_XCODE_LEASE_PATH` to isolate tests. Requests at one path run in registration
order. Each new request joins the back of the queue, even from the previous holder.
Older wrappers still share the exclusive kernel lock but do not observe queue order.

Any Python from 3.9 keeps its place in the queue. Queue times use a clock that all processes
share, not `time.monotonic()`, which Apple's Python 3.9 starts near zero in each process.
On macOS that clock stops while the Mac sleeps, so sleep doesn't use up a waiter's timeout.
Copies of the script from before this change can share the queue, and current copies keep their
tickets. An older copy that runs on Python 3.9 can still lose its place to another older copy, or
if the Mac sleeps or its clock jumps forward past the timeout while it waits. The kernel lock
still allows only one job at a time.

`run` waits up to 3,600 seconds by default, including registration. Override this with
`--wait-timeout S`. A value of `0` tries once and yields to any queued work. A timeout
exits 75 without starting the command. `status` shows the owner, seconds held and each
waiting lane's position and seconds waited. Use short, non-sensitive lane names.
Command arguments and lease tokens stay out of status. The kernel lock decides ownership.
Waiters discard abandoned or expired queue entries automatically. On interruption the
runner stops the command's process group before releasing the lease. Never delete the
lock or its sibling `.queue` directory to break a lease.

When a request ends, the script adds one line of JSON to `xcode-lease-log.jsonl` beside the
lock: `lane`, `asked`, `started`, `ended` and `exit_code`. Times are Unix seconds.
`started` is null if the wait timed out (75) or was cancelled (130). `exit_code` is null if
a script that takes the lease from Python doesn't report one. Nested calls, a `--wait-timeout 0`
try that finds the lease busy, killed wrappers and older copies of the script add no line.
The log has no commands, environment variables or paths, and stays on the machine. It rotates
at about 1 MB and keeps one older file, `xcode-lease-log.jsonl.1`. A log that can't be written
or read never affects a job. Another `--lock` path gets its own log, named after that lock without `.lease`.

```sh
python3 scripts/xcodebuild-lease.py status --today
```

This prints the total time held since local midnight, the median and longest wait, and the
longest holds, including a job that is still running. It warns when a hold passes 15 minutes
(25 for UI lanes such as `iphone-ui-full` and `fixture-simulator-iphone`) or the day's median wait
passes 5 minutes. Change these limits at the top of `scripts/xcode_lease.py`. Plain `status`
still prints JSON.

Keep a toolchain preflight and its hosted check in **one request**. A separate lease for
`xcodebuild -version` would send the test back to the end of the queue.

```sh
scripts/xcodebuild-lease.py run --lane macos-hosted -- sh -eu <<'SH'
xcodebuild -version
scripts/native-test-matrix.py full --run --lane macos-hosted
SH
```

For multiple platforms, run one platform at a time and leave the loop outside the lease.
Keep [each simulator run](#core-validation-commands) exclusive through shutdown, including
on failure or interruption. `scripts/run-ui-fixtures.sh all --allow-simulator` already
requests a fresh turn per platform. Invoke the
[server-backed fixture runner](TESTING-STRATEGY.md#server-backed-ui-journeys) directly
so it can release the build lease and queue again for the simulator.

### Receipts, checkpoints and review findings

`scripts/workflow-state.py` records local evidence references in ignored
`build/workflow/state.json`; `--file PATH` selects an explicit alternative store outside the repository or under a
gitignored path, so the receipt never hashes its own changes.
Keep the store private and preserve it with required artifacts before worktree removal.
A source fingerprint includes HEAD plus tracked/untracked edits, so a receipt becomes stale
when the source changes. `show` also flags stale checkpoints and stale verified findings;
the latter reappear in `pending_review` without changing their historical disposition.
Finding history retains each resolution commit and evidence path when reopened. A receipt is a human/agent claim with evidence, not proof a command
ran successfully. Inspect the named log/result and distinguish simulation from hardware.

```sh
python3 scripts/workflow-state.py receipt validation --name hygiene --status passed --evidence build/hygiene.log
python3 scripts/workflow-state.py receipt docs --name development-guide --status passed --evidence docs/DEVELOPMENT.md
python3 scripts/workflow-state.py receipt docs --name no-user-visible-change --status not-needed --note 'Internal refactor only; existing behavior remains accurate'
python3 scripts/workflow-state.py checkpoint --goal 'Finish review' --base main --issue 123 --next-action 'Review F2 and inspect Mac smoke' --authorized 'Local edits and tests' --gate 'Physical headset check'
python3 scripts/workflow-state.py finding add F2 --summary 'Stale callback replaces newer state' --severity high
python3 scripts/workflow-state.py finding set F2 --status fixed --commit HEAD --note 'Generation guard added'
python3 scripts/workflow-state.py show
```

Stable finding IDs survive review rounds. `fixed` means awaiting review; `verified`
requires an existing evidence file and a resolution commit reachable from current HEAD.
Reopened, rejected or deferred findings retain their history. Authorization fields record
existing user decisions, never grant permission. The mirrored `merge-worktree` and
`review-ledger` skills use these records without changing push, merge or issue-close gates.

## Experimental headless signal measurement

For the bounded routine command, optional codec/channel sweeps, inventory coverage,
and result interpretation, use [Headless playback testing](HEADLESS-PLAYBACK-TESTING.md).
`uv run scripts/playback-regression.py run` packages the generated-fixture and
standalone-host checks without starting a simulator.

The headless audio/video signal experiment (repository notes:
`docs/research/2026-10-26-headless-av-signal-lab.md`) generates local H.264/AAC HLS fixtures and captures decoded audio/video from a
Debug-only visionOS 27 AVPlayer probe or standalone macOS 27 run-loop host. It needs
no server authentication. `uv run scripts/playback-signal-lab.py run-host` compiles a
small host around the shared capture method; with an `NSApplication` event loop,
AVPlayer advanced and delivered audio/video without a window or simulator. Six
controlled clean/defect cases passed the detector suite on that host. This is not a
LabstreamMac application acceptance run. Use it to
investigate capture methods and deliberately injected signal defects; it does not
establish backend playback acceptance, physical audio output, or HDR accuracy.
Direct pixel-buffer copying avoids the first-use Core Image stall observed in the
initial experiment. Keep simulator runs serialized and all generated evidence private.

The experimental codec sweep is `uv run scripts/playback-signal-matrix.py generate`
followed by `uv run scripts/playback-signal-matrix.py run`. It requires the six-case
detector suite to pass before testing fourteen generated SDR/stereo HLS combinations.
Its private manifest fingerprints the media; results distinguish generation/capture
failures from signal mismatches and preserve explicit untested codec families.


Set `SIGNAL_LAB_AUDIO_TAP=1` for the host suite to require a second audio check through
an OS-27 mixed-track audio tap. It captures player-mix samples, not speakers; API timing
offsets remain unresolved, so these results do not establish absolute A/V synchronization.
The research notes retain observed limitations.


For 5.1 tone fixtures and separately measured stereo downmixes, use
`uv run scripts/playback-multichannel-lab.py generate` then `run`. The runner verifies
encoded fixtures with FFmpeg and retains unverified channel layouts as explicit
non-passing outcomes. See the research notes for current codec/packaging limits.

On visionOS 27 or macOS 27, admitted backend playback scenarios may add
`--vp-probe-observe-signals <UUID>` to capture their existing controller player at
initial and post-scenario points. The observer never starts, pauses, seeks or replaces
the player item and does not install an audio-mix tap. Private output goes to
`Documents/ProbeSignalCaptures/<UUID>/`; coverage and audio levels are evidence, not a
quality verdict for unknown content.
