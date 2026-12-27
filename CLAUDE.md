# Labstream — project guidance for agents

Labstream is a Plex, Jellyfin, and Emby client. App code lives in `Labstream/`, networking and
models in the local `PMSKit/` Swift package. See [release status](docs/RELEASES.md) for the
current distribution record and [playback architecture](docs/PLAYBACK-ARCHITECTURE.md) for
startup, stall, seek/restart, cleanup, HDR/DV, and Cinema invariants.

Use Xcode 27.1 or newer with the [required SDKs and runtimes](docs/DEVELOPMENT.md#requirements).
Xcode picks up new Swift files through file-system-synchronized groups. Never edit the pbxproj
to add one. Check apparent SourceKit module errors with `xcodebuild`.

## Build and verification

1. For app changes, including delegated edits, run `scripts/native-test-matrix.py affected --include-working-tree`.
   The default plan compares commits only. Run the applicable hosted and UI suites from
   [Testing strategy](docs/TESTING-STRATEGY.md#native-apple-matrix-driver).
2. Acquire the [simulator lease](#worktree-simulators) before setup or boot. Use the
   [sim-driving skill](.agents/skills/sim-driving/SKILL.md) for credential-free scenarios.
   For manual verification use the linked clean build and
   [install, launch, logs, screenshot and shutdown](docs/DEVELOPMENT.md#install-and-observe-a-simulator-smoke)
   procedure. Mac runs directly on the host.
3. Every agent or workflow that builds app code must run the affected product on this worktree's
   simulator or isolated Mac host. Use the appropriate named evidence runner or the manual smoke.
   Check the process stays alive, inspect the screenshot and bounded logs, and check for new
   crashes, fatal errors and assertions. Report skipped, blocked and hardware-only checks separately.
4. Before publishing app or docs changes, run the [core checks](docs/DEVELOPMENT.md#core-validation-commands)
   in order, including hermetic PMSKit tests, strict MkDocs, rendered links, Mermaid and hygiene.
   Live probes are opt-in. Keep [the manual checklist](TESTING-CHECKLIST.md) current as fixes ship.

| Product and build instructions | Scheme | Worktree platform |
| --- | --- | --- |
| [Apple Vision Pro](docs/DEVELOPMENT.md#build-for-the-visionos-simulator) | `Labstream` | `visionos` |
| [iPhone and iPad](docs/DEVELOPMENT.md#build-for-an-iphone-or-ipad-simulator) | `LabstreamMobile` | `iphone`, `ipad`, `duo`, or `iphone69` for Pro Max captures |
| [Apple TV](docs/DEVELOPMENT.md#build-for-an-apple-tv-simulator) | `LabstreamTV` | `tvos` (streaming only, no Downloads or Offline) |
| [Mac](#mac-host-and-cleanup) | `LabstreamMac` | isolated Apple-silicon host |

**LINK-SKIP TRAP.** An incremental build can compile changed objects and skip linking. For every
fix build, delete only this worktree's relevant DerivedData directory, use
`scripts/xcodebuild-versioned.sh`, require exit 0 and a fresh product mtime, then install that
exact product. Reuse a build only while its sources are unchanged. The Mach-O UUID can repeat
across different binaries. A mismatch flags a wrong install, but a match cannot prove freshness.

**STALE-PROCESS TRAP.** A running app can survive installation, even when `simctl terminate`
finds nothing. Relaunch and check the new process. Before attributing a crash to a fix, compare
the report's `procLaunch` time and image UUIDs to the build time and `dwarfdump --uuid` for the
fixed dylib. Preserve the app container and login. The configured golden visionOS simulator and
its clones normally reach Plex browse. Fresh simulators normally show sign-in. Never assume
Jellyfin or Emby is configured.

## Worktree simulators

**One booted simulator across all agents and worktrees, including the golden.** The lead
serializes simulator build, install, launch and visual checks. Obtain the current turn before
setup or boot. Source work and independent unit tests can continue in parallel. Check
`xcrun simctl list devices` between turns. Shut down the leased simulator immediately with
`xcrun simctl shutdown "$SIMID"`, including after a failed or interrupted run, before switching
platforms or releasing the turn. Shutdown preserves login. Never target `booted`.

- After creating a worktree, run `scripts/worktree-sim.sh --platform "$PLATFORM" setup`.
  Resolve its exact UDID with `SIMID=$(scripts/worktree-sim.sh --platform "$PLATFORM" id)`.
  Simulators start shut down. The script also accepts a `LABSTREAM_SIM_PLATFORM` or gitignored
  `.simplatform` default. The optional `install-hook` sets up new worktrees unless
  `core.hooksPath` overrides the hook.
- Never delete the main worktree's [golden visionOS simulator](docs/DEVELOPMENT.md#bootstrap-the-first-visionos-simulator)
  recorded in `.simid`. Linked worktrees get their own `.simid` clone. Cloning briefly shuts
  down a running golden. Other platforms get independent devices recorded in `.simid-<platform>`.
  Duo requires a runtime that supports the Duo device type. Never substitute a slab iPhone.
- The [Xcode host lease](docs/DEVELOPMENT.md#shared-xcode-host-lease) is an additional per-user
  lock at `~/.cache/labstream/xcode.lease`. The versioned build wrapper and `agent-*-run.sh`
  runners acquire it. Wrap other Xcode work in `scripts/xcodebuild-lease.py run --lane NAME -- ...`.
  Exit 75 means the wait timed out. Never delete the lock to break a live lease.
  See [workflow status and receipts](docs/DEVELOPMENT.md#workflow-status-and-review-evidence)
  for worktree, issue, CI and review evidence.

### Worktree closeout checklist

Check `git worktree list` at startup and close out clean, already merged linked worktrees.
Follow the [merge-worktree skill](.agents/skills/merge-worktree/SKILL.md) in the same session
once a PR is merged or the linked HEAD tree matches `origin/main` after fetching. Squash merges
can leave the branch looking unmerged.

1. Preserve needed gitignored artifacts in main and remove staged Mac apps from the linked worktree.
2. Run `scripts/worktree-sim.sh closeout PATH` from any checkout, or `scripts/worktree-sim.sh teardown --all`
   inside the linked worktree before `git worktree remove`. If already removed, run
   `scripts/worktree-sim.sh prune` immediately.
3. Verify the linked simulators are gone and the golden remains. Finish worktree removal and
   branch deletion per the skill. The simulator helper alone does not remove a Git worktree.

Reuse the canonical per-platform directories under `build/` from the build instructions and
device wrappers. Keep runner outputs in their own standard paths. Avoid DerivedData snapshots.
Remove any one-off directories and worktree-staged Mac apps before finishing.

## Physical devices and distribution

For a signed hardware build, use the corresponding skill and helper. Simulator builds cannot
install on hardware. Both helpers support `--launch` and `--no-build` for a verified existing build.

- [iPhone or iPad](docs/DEVELOPMENT.md#physical-iphone-or-ipad-install) — `deploy-mobile-to-device`
  and `scripts/deploy-mobile-to-device.sh`.
- [Apple Vision Pro](docs/DEVELOPMENT.md#physical-apple-vision-pro-install) — `deploy-to-device`
  and `scripts/deploy-to-device.sh`. Check pairing, Developer Mode, Wi-Fi and the six-day profile
  rule. Launch while the headset is awake and worn.

A missing team account or profile can require the user to sign the matching Apple ID into Xcode
Settings → Accounts even with a valid Keychain certificate. Agents own the authorized build and
install once signing works. The user owns physical interaction and hardware acceptance.

### Publishing to TestFlight

Follow the [testflight-deploy skill](.agents/skills/testflight-deploy/SKILL.md) and
`scripts/testflight-release.py` for preflight, archive, validation, upload, processing,
distribution, build selection and archive pruning. Check the latest uploaded build first.
A squash-merged branch's commit count can be below it.

Require explicit user authorization for uploads, `ship`, distribution, build selection and
changes to store metadata or screenshots (`scripts/asc-metadata.py`, `scripts/asc-screenshots.py`).
Keep product-page text and review notes in `appstore/metadata/`. Never automate App Review
submission. Access the App Store Connect key in 1Password through the read-only service account token in the
login Keychain and gitignored `scripts/asc.local.env`. Never print or commit the key, its
identifiers, the team ID or the token.

## Mac host and cleanup

Use [the native arm64 host helper](docs/MACOS.md#build-stage-and-launch)
`scripts/deploy-macos-to-host.sh --launch`. The isolated `Labstream Dev — <identity>` app lives
under `build/macos-host/<identity>/`. For a clean fix build, remove only this worktree's
`build/DerivedData-macos` first. Use `--no-build` only with a verified, unchanged product.

- After verification use `--delete` for that identity or `--delete-all-staged` for all apps
  staged by this worktree. Preserve `/Applications/Labstream.app`, sandbox containers and
  Keychain credentials. Check [cleanup rules](docs/MACOS.md#cleanup) before a deliberate
  `--reset-container`. Remove stale `~/Library/Containers/org.labstream.Labstream.dev.*`
  identities only after ruling out every active worktree.
- Reserve `--use-production-bundle-id` for intentional production identity testing. Keep the
  helper's Apple Development signing and provisioning. Ad-hoc builds fail synchronized Plex
  Keychain access with OSStatus `-34018`. A production reset requires an explicit request
  and both `--use-production-bundle-id` and `--allow-production-container-reset`.

## Live-testing workflow

Use [named evidence runners](docs/TESTING-STRATEGY.md#named-agent-evidence-runners) and collect
the screenshots and logs yourself. XCUITest supports semantic element taps on visionOS.
Never use free-form or coordinate clicking there. Xcode Device Interaction is for exploratory
iPhone/iPad use only. Keep authentication that needs a person, gaze, pinch-drag, immersive UI
and physical checks with the user. Fixture results cannot establish live-server or hardware
acceptance, including Siri Remote, HDR/audio/HDMI, lifecycle, accessibility and performance.

For post-reproduction logs or evidence bundles, use the **`diagnostic-triage` skill**. Do not
open or paste complete diagnostic JSONL directories or broad unified logs into conversation
context by default. Run deterministic summarization/deduplication first, read its bounded brief,
and escalate only to a named source window with a stated reason. Every subsequent evidence pull
must be diffed against the prior bundle before its raw contents are read.

When a fix is speculative, instrument it with the app's `os.Logger`/`AppDiagnostics` (or
existing `NSLog` path) and read the log after the user exercises it — one build cycle instead of
two. If `NSLog` is used, never pass a dynamic raw string as its format; use a format such as
`NSLog("%@", str)`.

**Report unrelated bugs, don't fix them here.** When you confirm a bug outside the current task,
follow the [triage playbook](.github/triage/PLAYBOOK.md): search for an existing issue, then draft
a new issue or a comment with new evidence. Say whether you reproduced it or only read it from code.
Ask before posting unless the maintainer has already authorized you to file. List what you filed
or drafted in the close-out.

**Keep growing the headless tooling.** Treat `scripts/` (and the in-app probes and hermetic
tests they drive) as a continuously improved asset. Whenever a task needed a manual, ad hoc, or
user-driven step that a script, probe, fixture, or hermetic test could have covered, or a bug
slipped past the existing headless coverage, say so in the close-out: name the gap and recommend
the concrete script/test extension. Build it in the same change when it is small and clearly in
scope; otherwise file or update an issue for it. Document new tooling in `scripts/README.md`
and the owning testing doc (server-free codec/playback regressions: `docs/HEADLESS-PLAYBACK-TESTING.md`).

## Corpus-backed playback and release evidence

Use `scripts/media-corpus.py` and `docs/MEDIA-CORPUS-TESTING.md` for private,
resumable source inventory and bounded release coverage. Keep inventory, backend IDs,
credentials, captured frames and raw logs gitignored. Never publish media identifiers.
Match each backend's exact unique title and verify source identity; Jellyfin/Emby probes
fail closed on missing/ambiguous matches. Search names differ across servers.

For playback changes, record direct/copy/encode provenance, initial and changed-quality
frames, and seek/reopen results separately. An advancing playhead or `probe.pass` is
transport evidence only: inspect decoded frames for missing video and corruption.
Missing frames, repeated black frames, or unreviewed frames cannot establish a visual
pass; a dark scene alone is not failure. Never select the same quality in a transition
scenario and call its no-op a playback defect. Keep headset/hardware acceptance open.

For potentially shared playback issues (DV/HDR, decoding, buffering, startup, seeking,
track changes, or shared player code), always verify **Plex, Jellyfin, and Emby** before
calling the fix validated. Use the same underlying source with exact backend-specific
item/version bindings, exercise the affected scenarios, and record each backend's actual
copy/remux/encode decision, delivered format, and inspected playback evidence. Distinguish
shared player failures from backend-specific packaging; never extrapolate one backend's
pass to the others. If auth, hardware, or source availability blocks a backend, record it
as blocked/untested with the remaining gate—not passed—and keep cross-backend acceptance open.

Prefer the Codex in-app browser for normal one-time-code approval; use opt-in semantic
iPhone auth tests when Device Hub is unavailable. Do not inject tokens or export browser
cookies. Keep credential-bearing test configurations/results private and remove temporary
credential copies after authentication. Existing app sessions should survive relaunch.

Before asking for merge review, update canonical docs when behavior/workflow changes,
record unresolved gates in the PR, run local checks, push, and inspect CI to completion.
Keep unrelated fixes on separate branches. Never merge without the user's approval. Before
proposing to merge a PR from anyone else, run `scripts/check-sensitive-paths.py --pr N`, report
every match to the user, and review those files line by line rather than trusting the PR text.

## Documentation information architecture

Follow the [documentation lifecycle](docs/CONTRIBUTING.md#documentation-information-architecture).
Keep current guidance under `docs/`, active work in `docs/plans/`, unresolved investigations in
`docs/research/` and point-in-time audits in `docs/evidence/`. Promote durable behavior, then
retire completed or superseded material to Git history per [the archive policy](docs/archive/README.md).
Avoid tool-branded directories and duplicate plans for the same program.

Keep published URLs stable. Repair live links, navigation, scripts and instructions during moves.
Maintain accessible Mermaid source beside complete explanatory prose whenever the depicted
ownership or behavior changes. For any docs edit run the [documentation checks in order](docs/DEVELOPMENT.md#core-validation-commands)
and search unpublished plans, research, evidence and archive links as well.

## Hard constraints (do not regress)

- `X-Plex-Client-Profile-Name=Generic` in TranscodeRequest is the proven-correct
  shipping value — keep it. Safari was tried and regressed high-bitrate 4K HEVC (it
  hard-limits 10-bit HEVC and forced ~20 Mbps video transcodes on 4K MKV even on
  Direct Play / Maximum), so we use `Generic` plus an explicit
  `X-Plex-Client-Profile-Extra`. An unknown or missing profile name makes PMS return a
  bare HTTP 400, so the name must always resolve to a real built-in profile.
- Never commit Plex tokens or client identifiers.
- Never reintroduce the scrubbed real PMS hostname or LAN IP; the repo uses
  `plex.example.internal` / `192.0.2.10` as placeholders.
- Treat the repository and GitHub issues as public. Before committing any externally-authored
  doc/report/log, scrub personal identifiers: real hostnames/domains, ssh usernames,
  media titles/library paths, home timezone, local home-directory paths. If something
  sensitive was already PUSHED, history must be rewritten with `git filter-repo`
  (amend/reset suffices only while unpushed). GH issues also become public — keep
  identifying details out of issue bodies/comments too.

## Conventions

- Do not add Anthropic/Claude co-author trailers to commits.
- Canonical skills live in `.agents/skills/` (including any Codex `agents/openai.yaml`
  metadata); `.claude/skills` and `.codex/skills` are relative symlinks to `../.agents/skills`.
- Verified platform findings (what works windowed vs expanded, proven-impossible
  approaches) belong in `docs/DEVELOPMENT.md`, not just commit messages.
