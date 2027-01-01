# Scripts

Repository utilities for validation, simulator/worktree hygiene, local host runs, device deploys,
privacy-safe evidence collection, and opt-in live-server probes. Scripts that need real servers read
gitignored environment files; keep tokens, server URLs, item IDs, device IDs, generated logs, and
media details out of commits and public issues.

## Workflow inspection and continuity

- `workspace-status.py [--offline] [--issue N] [--json]` — read-only worktrees, dirt,
  upstream divergence, PRs and explicit issue references, local checkpoints/receipts, and
  repository-recorded release evidence. Does not fetch or query App Store Connect. API
  failures are reported as unavailable, not as an empty backlog.
- `issues.py [--repo OWNER/REPO] [--json] find WORDS...` and `show N` — read-only
  GitHub issue search over open and recently closed issues, including comment-only matches
  and full comments for the selected results. Pagination/search limits fail explicitly.
- `ci-wait.py --commit SHA --branch BRANCH [--require CONTEXT]` — exact-commit CI
  statuses/checks through the existing `gh` login. Defaults to Woodpecker push hygiene and
  PMSKit contexts; include the docs context when applicable. No restarts or writes.
- `xcodebuild-lease.py [--lock PATH] run --lane NAME [--wait-timeout S] -- COMMAND...`,
  `status` and `held` — shared host lock across worktrees (backed by the internal `xcode_lease.py`
  library module). Requests queue in registration order per lock path. The default wait
  is 3,600 seconds. `--wait-timeout 0` tries once without passing queued work. Timeout exits 75.
  `status` includes hold time, queue positions and wait times. `status --today` summarizes the
  day's waits and holds from a small local log beside the lock, and warns about long ones.
  `held` exits 0 when the calling process inherited the lease, so nested wrappers reuse the
  same turn. A nested `run` that can't see its own job's lease exits 2 instead of waiting for it. See
  [hosted checks and per-platform runs](../docs/DEVELOPMENT.md#shared-xcode-host-lease).
- `workflow-state.py` — worktree-local validation/docs receipts, resume checkpoints and
  stable review finding IDs. `show` is read-only. Other subcommands explicitly write only
  the local store, defaulting to ignored `build/workflow/state.json`.
- `workflow_common.py` — internal read-only Git/GitHub helper library shared by the workflow
  inspection scripts; not a standalone CLI.

Commands and limitations: [workflow status and review evidence](../docs/DEVELOPMENT.md#workflow-status-and-review-evidence).

## Build and validation

- `xcodebuild-versioned.sh` — wraps `xcodebuild` and stamps a source-derived internal Build ID.
- `build-version-args.sh` — prints the version/build arguments used by the wrapper and deploy scripts.
- `ci-hygiene.sh` — repository privacy, signing, placeholder, and tooling guardrails. It also runs
  the `scripts/tests` suite and, when `mkdocs.yml` is present, the published-docs gate (`mkdocs build
  --strict`, `check-doc-links.py --site-dir site`, and `check-docs-mermaid.py`). Private forbidden
  strings (real hostnames, IPs, and similar) are never hardcoded; the redaction scan adds them from
  the gitignored `ci-hygiene.local` (one string per line; `#` comments and blank lines ignored; the
  scan fails if this file is ever tracked), from a file named by `CI_EXTRA_FORBIDDEN_FILE`, and from
  newline-separated `CI_EXTRA_FORBIDDEN`. `publication-audit.py` also reads `ci-hygiene.local`.
  A source guard also fails any download status or lifecycle write that bypasses the lifecycle
  reducer (submit a `DownloadLifecycleEvent` instead).
- `ci-gitleaks.sh` — secret scan of the new commits, or of all history on `main` and in local runs.
  Needs `gitleaks` on `PATH`. See [Secret scan](../docs/DEVELOPMENT.md#secret-scan).
- `check-tla-specs.sh` — parse the TLA+ modules with SANY and run the default TLC configs.
  See [running the checks](https://github.com/jlipworth/Labstream/blob/main/specs/README.md#running) for setup, generated tables and logs.
  Run one instance per worktree when sharing `build/tla/`. Use `--list` to preview a selection,
  `--deep` to include deep configs or `--deep-only` to run just those (`TLC_TIER=deep|deep-only`).
  Naming a logical `.cfg` selects it regardless of tier. The runner verifies the SHA-256
  of `tla2tools.jar` v1.7.4. A parse failure or unexpected [result](https://github.com/jlipworth/Labstream/blob/main/specs/README.md#what-counts-as-a-result)
  exits 1. A missing JDK or invalid request exits 2. Reserved property names are `pass`, `PASS`,
  `broken`, `BROKEN` and `violation`. See [liveness expectations](https://github.com/jlipworth/Labstream/blob/main/specs/README.md#liveness-expectations)
  for configs checking multiple temporal properties. `TLC_PASSED_DIR` is off by default. It lets a
  run [reuse checks that already passed](https://github.com/jlipworth/Labstream/blob/main/specs/README.md#reusing-passed-checks)
  with exactly the same inputs.
- `tla_configs.py` — resolve [manifest and standalone configs](https://github.com/jlipworth/Labstream/blob/main/specs/README.md#configs)
  and materialize them under `build/tla/generated-cfgs/` for the runner. Standalone files use
  `\* SPEC:`, `\* EXPECT:` and `\* TIER:` headers. Its `lookup` and `save` commands compute the
  fingerprints for `TLC_PASSED_DIR`.
- `check-tla-drift.py` — check [model ownership](https://github.com/jlipworth/Labstream/blob/main/specs/README.md#keeping-specs-and-code-together)
  against committed changes. Use `--list` for the map and `origin/main...HEAD` (default),
  `BASE..HEAD` or a bare base for a range. An unreadable range exits 2. CI runs this separately
  from checkout hygiene in `.woodpecker/tla-drift.yml` against the PR target and in
  `.woodpecker/tla.yml`.
- `testflight-release.py` — preflight, archive, validate, upload, status, `select-build`,
  `distribute` (to an internal TestFlight group via `--group`), `ship` (on-demand archive, validate,
  upload, wait, distribute, then prune), and `prune-archives` for the coordinated App Store targets.
  `--build-number <n|auto>` overrides CFBundleVersion; `auto` stamps the HEAD commit count.
  `--version` overrides the marketing version for every step. `--internal-only` on `upload` and
  `ship` makes TestFlight Internal Only builds, and `distribute` accepts it to check the audience. Reads
  the App Store Connect API key from 1Password at run time (configured in the gitignored
  `asc.local.env`) and masks account identifiers. `--yes` is required for upload, build selection,
  distribution, `ship`, and archive deletion; without it those commands are dry runs or refusals.
  It never submits for review. See
  [Releases](../docs/RELEASES.md#coordinated-publication-sequence).
- `asc-digest.py` — read-only, private daily App Store Connect digest: new customer reviews,
  diagnostic signatures for the newest builds of the current version per platform, and TestFlight
  crash/screenshot feedback. Reuses the `testflight-release.py` credentials, issues only `GET`
  requests, and writes `digest.md`/`digest.json` under the gitignored `artifacts/asc-digest/<date>/`
  while printing counts only. `--since Nd|Nh|<ISO date>` (default `1d`), `--all` ignores the
  seen-state file, `--version`, `--logs`, and `--attachments`. See
  [After launch: monitoring](../docs/RELEASES.md#after-launch-monitoring).
- `feedback-triage.py` — maintainer helpers for incoming feedback, dry-run unless `--yes`:
  `label` adds `platform:*` and `backend:*` labels to open issues filed through the app's
  **Report a problem** form (label `via-app`) from the form's "App and device" line; `draft` turns
  the newest `asc-digest.py` digest into one private issue draft per TestFlight feedback item and
  App Store review under `artifacts/asc-digest/<date>/drafts/`; `file <draft>` creates the issue
  once the maintainer has written a title and a summary in their own words. Tester and reviewer
  text stays below the draft's private marker and is never sent.
- `symbolicate-report.py` — resolves the `Binary +0x<offset>` crash frames of a pasted diagnostic
  report against a build's dSYM (`--archive <.xcarchive>` or `--dsym`) with `atos`, and warns when
  the report's app binary UUID is not in that dSYM.
- `asc-metadata.py` — `check`, `pull`, `diff`, and `push` for the App Store product-page text and
  review notes kept in `appstore/metadata/`. Uses the same credentials as `testflight-release.py`;
  `push` is a dry run unless `--yes`. Never reads or stores review contact details, demo
  credentials, or the review server address.
- `asc-screenshots.py` — `status` lists the screenshot sets of each platform's editable App Store
  version; `upload EXPORT_DIR…` replaces the sets named by the exports' file-name prefixes
  (iPhone 6.3-inch and 6.9-inch, iPad 13-inch, Apple TV, Vision Pro, Mac) with their JPEGs. It
  prints the plan unless `--yes`, refuses iPhone Duo exports and wrong-sized or alpha images, and
  uses the same credentials as `testflight-release.py`.
- `check-privacy-manifest.py` — source check of the shared and tvOS `PrivacyInfo.xcprivacy`
  contracts and target membership; with `--app TARGET=PATH` for all four products it also checks
  the built app manifests. `testflight-release.py validate` runs it on archives. It is not Apple's
  signed-archive privacy report. See
  [privacy manifest packaging](../docs/DEVELOPMENT.md#required-reason-privacy-manifest-packaging).
- `check-sensitive-paths.py` — lists the changed files in a PR (`--pr N`), a branch (`--base REF`),
  or given paths that match `.github/triage/sensitive-paths.txt`, with their category. Read-only;
  `--exit-code` exits 1 on any match.
- `check-docs-mermaid.py` — verifies that published Mermaid source fences become
  generated Mermaid containers without external script dependencies.
- `mkdocs_canonical_hook.py` — MkDocs hook that applies a page's `canonical_url:` front matter.
  `docs/privacy.md`, `docs/support.md`, and `docs/credits.md` use it to name the
  https://labstream.app/ copies of `PRIVACY.md`, `SUPPORT.md`, and `CREDITS.md` canonical (no
  redirects); `ci-hygiene.sh` checks the built tags.
- `check-doc-links.py` — validates repository-local links and Markdown heading anchors across all
  tracked Markdown, including unpublished research, evidence, and archive lanes.
- Documentation gate: after `uv run --with-requirements requirements.txt mkdocs build --strict`,
  run `uv run python scripts/check-doc-links.py --site-dir site` to validate the rendered Pages
  links too, then `uv run python scripts/check-docs-mermaid.py` to verify every published Mermaid
  fence rendered. The `--site-dir` check requires the preceding build.
- `ci-macos-apple-platforms.sh [--platform NAME]` — builds all four apps, runs the PMSKit and
  app-hosted tests one platform at a time, and ends with one table of results. For CI and for
  checking `main` on a shared Mac. See
  [`docs/MACOS-CI.md`](../docs/MACOS-CI.md).
- `native-test-matrix.py` + `native-test-matrix.json` — plan smoke, affected and full
  validation without running tests. Use `--include-working-tree` for uncommitted changes.
  The affected plan also prints an
  [early check](../docs/TESTING-STRATEGY.md#early-check-of-the-app-tests): a command that runs only
  the app-hosted suites that use the changed code (`--suite`, found by `affected_suites.py`).
  [Run one lane](../docs/TESTING-STRATEGY.md#run-one-simulator-lane) at a time. Each full
  fixture lane (`iphone-ui-full`, `iphone69-ui-full`, `ipad-ui-full`, `duo-ui-full`,
  `tvos-ui-full` and `visionos-ui-full`) requires its worktree simulator, its
  `--<platform>-sim-id` flag and `--allow-simulator`. The Mac hosted lane runs natively
  under development entitlements and fails if `DownloadTestFiles` fixtures are left behind.
  Keep normal hosted test parallelism for the final gate.
- `run-ui-fixtures.sh PLATFORM --allow-simulator` — run one full fixture lane or specify
  `all` for six sequential simulator runs. The runner holds the host lease through shutdown,
  uses fresh DerivedData and saves test results and screenshots to `build/ui-fixtures/`.
  The `ui_fixture_results.py` helper checks each export against the selected Swift
  test classes and their extensions. A full sweep also writes
  `all-<id>/coverage.json` with each test's outcome by device. Check
  `animationTimeouts` for delays that XCTest reported even when assertions passed.
  See [simulator setup and results](../docs/TESTING-STRATEGY.md#run-one-simulator-lane).
- `ui-test-checkpoints.py` + `ui_checkpoint_driver.py` — capture the simulator display
  from the host at each named checkpoint. The driver forwards a held Xcode lease to nested
  commands. Keep the log private. Only values explicitly supplied for redaction by a calling
  script are scrubbed. See [visionOS XCUITest](../docs/TESTING-STRATEGY.md#visionos-xcuitest).
- `live-download-queue-check.py` — runs the opt-in `LabstreamMobileLiveDownloadQueueUITests`
  against the review catalog on this worktree's booted iPhone simulator (`--allow-simulator`),
  saving a screenshot per checkpoint under the gitignored `artifacts/live-download-queue/`. It
  checks Pause All / Resume All, a download added behind a paused queue, a mixed queue, queued-row
  posters and the simultaneous-downloads setting with real transfers. Private values come from
  the gitignored `app-review-live.env` (template: `app-review-live.env.example`) and are redacted
  from its log.
- `app-review-live.env.example` — template for the gitignored `app-review-live.env` file supplying
  private review-server credentials to `live-download-queue-check.py` and
  `app-store-screenshots.py live`.
- `app-store-screenshots.py` + `app-store-screenshot-specs.json` — App Store screenshot exporter.
  `capture` runs serial credential-free fixture captures of named scenes (home, library, detail,
  playback, downloads; no downloads on tvOS) for visionOS, iPhone 6.3- and 6.9-inch, iPad, iPhone
  Duo outer and inner (appResize proxy), tvOS, and the isolated Mac target; those images are layout
  evidence only. `live start|shot|finish` captures an ordinary session launched without arguments
  for the review catalog; `live drive` runs the opt-in live-catalog UI test against that process
  (sign-in from the gitignored `app-review-live.env`, then Home → Movies → Spring → play) and
  shoots each scene; for `--target macos` the same commands drive this worktree's isolated host
  app through `agent-macos-ax-driver.swift live …` (Accessibility only, window-only capture sized
  to 2560 × 1600, no `--xctestrun`, `blocked` on a missing host permission or a window that will
  not keep its size); `live start` first clears the review account's watch progress so captures are
  reproducible (`--skip-reset` keeps it) and `--dry-run` labels an export as automation evidence only.
  `live start` and `live drive` stop as `blocked` when an iPhone, iPad or iPhone Duo simulator was
  left rotated; the opt-in `live start --reset-simulator` erases it (removing the app and its
  sign-in). `validate` checks sizes, alpha, checksums and mode wording; `coverage`
  checks every Apple-required display class. It uses exact worktree simulator IDs and exports only
  JPEGs plus a sanitized manifest. See
  [App Store screenshot automation](../docs/APP-STORE-SCREENSHOTS.md).
- `app-review-media-provenance.json` — checked-in public source, license, and catalog-hash
  provenance for the licensed App Review/storefront demo media; it is data, not a script, and
  `tests/test_app_store_screenshots.py` guards its open capture gate. See
  [App Store screenshot automation](../docs/APP-STORE-SCREENSHOTS.md).
- `publication-audit.py` — audits tracked text, Git history, and optionally GitHub issue text for
  sensitive publication regressions without echoing matched secrets.
- `publication-audit-allowlist.json` — checked-in, reasoned exceptions for synthetic fixtures and
  protocol terminology recognized by `publication-audit.py`; it never contains credentials.
- `media-corpus.py` — read-only, resumable metadata inventory for an authorized Kubernetes media
  container; it writes only gitignored listing, cache, inventory, representative, and summary
  artifacts. See the
  [private media corpus workflow](../docs/MEDIA-CORPUS-TESTING.md).
- `playback-regression.py` — bounded, simulator-free synthetic audio/video regression package
  for a compatible Mac. `plan` previews commands; `run` executes known controls and optional
  codec/multichannel suites; `report` validates a saved package. See
  [Headless playback testing](../docs/HEADLESS-PLAYBACK-TESTING.md).
- `playback-coverage.py` — maps a private inventory to synthetic fixture families and prioritizes
  technical combinations using file counts. Family matches never establish library-file playback.
- `playback-native-control.py` — explicit generated-fixture native Mac controls for retained
  observation, seek/item/cancellation lifecycle, and mixed or asset-track audio taps. Uses only
  the worktree-staged dev app, exact process identity, bounded logs and a loopback range server;
  normal app launch is restored afterward. This is not a backend credential runner.
- `emby-reopen-soak.py` — repeats the in-app Emby deep-seek reopen probe on the Mac host dev app
  (already signed in to Emby) and correlates each run with the lines Emby appended to its server
  log over `kubectl`. Counts prewarm, copy-lane retry, render-pipeline failure, audio-queue resync
  and server transcode-start signals (#420/#421). Raw logs stay under `build/emby-reopen-soak/`.
  `--query` (exact private title) is required; `--runs`, repeatable `--seek-ms`, `--timeout`,
  `--settle` and `--output` tune the run; `--kube-context`, `--namespace`, `--deployment` and
  `--container` locate the server. `--identity` and `--app` default to the identity
  `deploy-macos-to-host.sh` derives for this worktree (`LABSTREAM_MAC_BUNDLE_ID_SUFFIX`, else the
  current branch).
- `playback-signal-lab.py`, `playback-signal-matrix.py`, and `playback-multichannel-lab.py` —
  lower-level fixture generation, detector, and codec/channel experiments. The signal lab,
  regression and native-control runners compile `playback-signal-host.swift`, the shared
  AVFoundation host they drive.
- `scrub-server-logs.py` — offline, stdlib-only scrubber for Plex, Jellyfin, and Emby server and
  transcoder (ffmpeg) logs before they go into an upstream report. It first discovers the concrete
  hosts, IPs, tokens, client/device/user/session IDs, user and device names, media paths, titles,
  release names, and search terms (including inside base64/gzip payloads), then replaces them with
  the repository placeholders and re-encodes payloads, and finally re-scans the output. Any residual
  hit exits 1 and writes `SCRUB-VERIFY-FAILED` into the output. `--since`/`--until` and
  `--play-session` cut the main log down to one playback and pull in the matching transcoder logs.
  `--output` must be a fresh directory outside the inputs; `--report` writes per-file category
  counts. Neither the summary nor the report ever contains a value. Posting stays manual. See
  [Sharing server logs upstream](../docs/AGENT-PLAYBACK-TROUBLESHOOTING.md#sharing-server-logs-upstream).
- `compile-audit.py` — opt-in, isolated, paired arm64 compile-cost comparison for explicit control
  and candidate commits across PMSKit and all app schemes; it attempts at least five alternating
  same-index repetitions and records integrity/covariate metadata. Failed runs retain partial rows
  and are not valid comparisons. See
  [`docs/COMPILE-PERFORMANCE.md`](../docs/COMPILE-PERFORMANCE.md).
- `tests/test_*.py` — the complete, discoverable script/tooling test inventory, including native
  matrix, publication/docs, diagnostics, compile-audit, macOS-CI, source-topology, and hardening
  coverage. `scripts/ci-hygiene.sh` runs the inventory with
  `uv run python -m unittest discover -s scripts/tests -v` when `pyproject.toml` is present, so
  newly added matching test modules do not require this catalog to be hand-enumerated.

## Simulator and worktree helpers

- `worktree-sim.sh` — provisions one simulator per worktree. The default is visionOS
  (`vpwt-*`, `.simid`); opt into iPhone, the 6.9-inch App Store iPhone lane, iPhone Duo, iPad, or
  tvOS with `--platform`, `LABSTREAM_SIM_PLATFORM`, or a gitignored `.simplatform` file
  (`iphonewt-*`/`.simid-iphone`, `iphone69wt-*`/`.simid-iphone69` for a Pro Max-only lane,
  `duowt-*`/`.simid-duo` for the iPhone Duo foldable, `ipadwt-*`/`.simid-ipad`, `tvwt-*`/`.simid-tvos`). Resolve a concrete ID and never
  target `booted`.
- `duo-appresize.sh launch [--pose book|tabletop|flat] [-- ARGS]`, `start [--size WxH]`,
  `set WxH`, `stop`, `shot PATH` — headless iPhone Duo inner-display proxy for this worktree's Duo
  simulator. It combines a `devicectl device appResize` session with the app's DEBUG-only
  `LABSTREAM_DEBUG_DUO_POSE` override. Screenshots default to the resizable window. Append
  `--display primary` for the folded display or `--display primary-1` for the unfolded display.
  Real Device Hub and hardware folds remain open gates. See
  [iOS/iPadOS](../docs/MOBILE-IOS.md).
- `run-bounded-command.py` and `bounded_process.py` — bound the lifetime of a command
  and its process group, including nested builds using an inherited Xcode lease.
- `limit-test-run.py [--stall SECONDS] [--run SECONDS] -- COMMAND` — stops a test command when no
  test starts or ends for too long, or when the whole run takes too long. It names the tests that
  were running, cleans up and exits with 124. `xcodebuild-versioned.sh` uses it for every test
  action. See [time limits](../docs/TESTING-STRATEGY.md#time-limits-for-test-runs).
- `check-test-limits.py LANE` — proves those limits on a hosted lane with one XCTest and one Swift
  Testing test that hang on purpose. Simulator lanes also need the lane's `--iphone-sim-id` or
  `--tvos-sim-id`, and `--allow-simulator`.
- `agent-simulator-common.sh` — helpers shared by the three simulator runners. The runners
  check simulator ownership and availability, collect screenshots, video and bounded logs,
  and write `run.json`. Passive launches compare the installed executable and Debug dylib
  byte for byte and check that the same process survived the capture. Supply
  `--allow-simulator` after coordinating the simulator turn. The default is to shut down.
- `agent-fixture-args.sh` — launch arguments shared by the four `agent-*-run.sh` runners. It checks
  extra arguments, rewinds the fixture servers for browse and keeps their token out of `run.json`.
- `agent-sim-run.sh` — visionOS passive launch. Use `launch-fixture-home-passive` with
  `--fixture browse|player|offline`. The default, browse, opens the local fixture servers' library.
- `agent-playback-run.py` — bounded synthetic hosted-controller consent/stop lifecycle check. It
  runs exactly the four named `PlaybackAgentEvidenceTests` fixture tests and passes only when all
  selected cases pass with none failed or skipped. It has no credentials or live admission and
  does not prove visible playback or server cleanup.
- `playback-evidence.py` — offline, allowlisted progress-evidence validator. A passing result
  proves only sustained sampled playhead progress; it does not prove visible frames, hardware
  decode, server cleanup, or video-copy negotiation.
- `agent-mobile-run.sh` — iPhone (`iphone`, `iphone69`), iPad and Duo.
  `fixture-home-passive` captures the app with `--fixture browse|player|offline`.
  `--backend plex|jellyfin|emby` picks the fixture server for browse. Supports
  Duo `--duo-display outer|inner`. Inner screenshots and video use the appResize display.
  The runner retries once if appResize reports no foreground app and the launched PID is still active.
- `agent-tvos-run.sh` — `fixture-player-basic`, or
  `fixture-home-passive` with `--fixture browse|player`. The simulator runners accept
  repeatable `--launch-arg` fixture switches and plain values in passive fixture mode.
  For `fixture-player-basic`, `artifacts.screenCheckpoint` in `run.json` links to
  the required in-app screenshot. Use `--skip-build` only while reusing an unchanged product.
  See [named scenarios](../docs/TESTING-STRATEGY.md#named-agent-evidence-runners).
- `agent-macos-run.sh` / `agent-macos-ax-driver.swift` — isolated macOS fixture
  capture with Labstream-window-only screenshots. The driver's
  `live <operation> --pid N` mode gives `app-store-screenshots.py` one-shot primitives for the Mac
  live lane (`preflight`, `window`, `activate`, `resize`, `count`, `wait`, `press`, `select-row`,
  `focus`, `action`, `set-value --env NAME`, `capture`, `dump`, `quit`); each prints one JSON
  object and exits 0 passed, 1 failed, 2 blocked. It posts no mouse or keyboard events.

## Local Mac development

- `deploy-macos-to-host.sh` — builds/stages/optionally launches `LabstreamMac` on the arm64 host
  under an isolated per-worktree development identity; also owns safe staged-app/container cleanup.
- `smoke-macos-host.sh` — bounded signed-out host launch smoke under an isolated identity.
- `generate-brand-assets.py` — regenerates every app icon and brand asset (the iPhone/iPad and Mac
  Icon Composer documents, the visionOS and tvOS layers, Top Shelf, and the in-app
  `LabstreamGlyph`) from one L geometry. `--check` fails on stale committed assets. See
  [Brand and app icons](../docs/DEVELOPMENT.md#brand-and-app-icons).
- `validate-macos-pipeline.py` — enforces the trust-boundary/label rules (`platform: darwin/arm64`,
  `backend: local`, `purpose: mac-ci`) for the native Woodpecker CI workflow file.

There is no macOS simulator lane. See [`docs/MACOS.md`](../docs/MACOS.md).

## Physical-device deployment and evidence

- `deploy-device.sh` — shared development-signed physical device deploy helper (`--platform visionos|ios`)
  backing both `deploy-to-device.sh` and `deploy-mobile-to-device.sh`.
- `deploy-to-device.sh` — thin wrapper invoking `deploy-device.sh --platform visionos` for a paired
  Apple Vision Pro; builds into and installs only from worktree-local `build/DerivedData-device-visionos`.
- `deploy-mobile-to-device.sh` — thin wrapper invoking `deploy-device.sh --platform ios` for a
  paired iPhone or iPad; builds into and installs only from worktree-local
  `build/DerivedData-device-ios`. Set `IOS_DEVICE_ID` when more than one is paired.
- `deploy-ad-hoc-to-device.sh` — distribution-signed Ad Hoc Vision Pro build/export/install path;
  requires an appropriate distribution certificate and provisioning profile.
- `provisioning-profile-info.py` — provisioning-profile parsing/filtering shared by deploy scripts.
- `headset-evidence.sh` — read-only `devicectl` evidence bundle after a headset repro. Output under
  `build/headset-evidence/` can contain private artifacts and must be reviewed before sharing.
- `diagnostics-summarize.py` — deterministic, privacy-conscious first pass over an evidence bundle.
  It writes bounded triage/delta artifacts under the bundle's `analysis/` directory so agents do
  not repeatedly ingest raw rotated JSONL logs. Raw evidence is retained unchanged.

Device deploy scripts mutate the installed app and may replace another build with the same bundle
identifier. Read their `--help` output and the platform documentation before use.

## Simulator download probes

These launch the Debug app on this worktree's visionOS simulator
(`scripts/worktree-sim.sh --platform visionos id`, regardless of `.simplatform` or
`LABSTREAM_SIM_PLATFORM`; override with `SIMID=<udid>`) and use its already signed-in state. They do
not read a token environment file:

- `probe-plex-range-drop.sh` — Plex static-range recoverability under one `--fault` mode:
  `connection-drop` (default), `double-connection-drop`, `validator-flip`, `401-mid-train`,
  `write-failure`, `416-restart`, `200-replace`, `held-body-pause` (with `--pause-resume`),
  `held-body-delete` (with `--delete-during-transfer`), `held-body-relaunch` (with
  `--relaunch-held`), `drain-pause` (with `--pause-only`), or `drain-delete` (with
  `--delete-during-transfer`). See `--help` for the remaining options.

Outputs live under `build/probes/<probe>/<timestamp>/` unless `LABSTREAM_PROBE_OUTPUT_DIR` is set,
and are local evidence, not publication-ready artifacts.

## Local fixture servers

See [Local fixture servers](../docs/TESTING-STRATEGY.md#local-fixture-servers) for setup and limits.

- `fixture-servers.py` — `up`, `reset`, `rewind`, `status`, `verify`, `down` and `launch-args` for real Plex,
  Jellyfin and Emby servers in Docker. Media comes from `fixture_media.py` and is never committed.
  `fixture-servers-manifest.json` records the library each server must report. Commands that change
  the servers or the cache wait for each other.
- `fixture-app-check.py` — plays every film from every server in an isolated Mac build. Limit it with
  `--backend` and `--film`. Use `--check-seeks` for the Amber Coast chapter and buffer checks.
  `--vm` runs it in a throwaway macOS VM, so the screen can stay locked. See
  [Local fixture servers](../docs/TESTING-STRATEGY.md#local-fixture-servers).
- `codec-check.py` — plays a clip of each film, TV and music codec in the real Mac app from its own
  servers, and compares picture, sound, seek and delivery with `codec-check-expected.json`. The clips
  come from `codec_media.py`. Runs wait for each other. See [Codec check](../docs/TESTING-STRATEGY.md#codec-check).
- `cache_lock.py` — the lock that `fixture-servers.py`, `codec-check.py` and `codec_media.py` use, one per cache directory.
- `fixture-benchmark.py` — counts requests and times each step in the optimized Mac app. Use
  `--compare` with an earlier result to see what a change did.
- `fixture-simulator-check.py` — runs the server-backed UI journeys on one worktree simulator. Needs
  `--allow-simulator`, boots the simulator after its build and always shuts it down. The `*-ui-smoke` lanes run a few of them.
- `playback-freezes.py` — lists the freezes, automatic quality changes and failures in an app diagnostic log.
  See [Slow connections](../docs/TESTING-STRATEGY.md#slow-connections).
- `fault_proxy.py` — a loopback proxy that fails, delays, slows or redirects chosen requests to a fixture server. The
  simulator check starts it. See [Failed and slow requests](../docs/TESTING-STRATEGY.md#failed-and-slow-requests).

## Opt-in live-server probes

Start from `plex-live.env.example`, `emby-live.env.example`, or `jellyfin-live.env.example` where
applicable and keep the resulting `*-live.env` files gitignored. Run every live probe through the
unified entrypoint:

```sh
scripts/live-probe.sh --list
scripts/live-probe.sh <probe-name>
scripts/live-probe.sh --fixtures [probe-name]   # local fixture servers; every probe by default
```

### Plex decisions, browsing, state, and downloads

- `decision` — universal-transcode decision wire shape.
- `plex-browse` — sections, library browsing, and TV hierarchy decoding.
- `plex-identity` — the server address test works without a token.
- `plex-late-start` — a start Plex handles after Close's stop, and the repeated stops that end it (#525).
- `plex-restart` — which transcode survives when a restart's stop arrives after its replacement (#529).
- `plex-timeline` — progress round trip and transcode-session stop cleanup.
- `playqueue-mutation` — ephemeral queue creation, play-next, and shuffle mutations.
- `download` — direct-original versus optimizer route decision.
- `download-status` — read-only optimizer queue/progress status.
- `phase6-download-candidate` — finds a large original/static Plex item suitable for the
  static-range transport-fault harness.
- `optimize` — optimizer discovery, creation grammar, and rendered static part.
- `offline-playback-decision` — local completed-row playback routing fixture.

### Playback and subtitle media-plane probes

- `segment` — deep-offset HLS playlist/segment behavior outside AVFoundation.
- `subtitle-burn` — image-subtitle burn request and server re-encode verdict.
- `subtitle-off` — selected-stream state and `subtitles=auto`/Off behavior; its opt-in mutation
  mode restores the original server selection.
- `sidecar-subtitle` — real SRT/VTT fetch and offline parser coverage.
- `proxy-emby`, `proxy-plex` — the real `MediaSessionProxy` with a plain HTTP client: segments are
  identical through the proxy, and a stop while a segment is being sent or waited for leaves the
  server with no request. A segment that needs over 4 seconds on a slowed connection must start to
  arrive within 3 (#822). They count requests with their own relay, so the server address must be
  plain `http`. They end their own conversions and change no watch state. `proxy-plex` also opens
  `PLEX_LIVE_HDR_METADATA_KEY` with a supplied Dolby Vision label. That covers the playlist, not
  Dolby Vision media.

### Emby

- `emby` — Emby auth/browse/playback request builders, shared progress-plan 2xx proof, and live
  response decoding. Copy `emby-live.env.example`. Timeline acceptance always mutates a TEST
  ACCOUNT resume point and requires both the explicit write opt-in and a distinct offset; the probe
  verifies the write and verifies restoration before reporting PASS.
- `emby-replaced-session` — reopens a film under a new play session, closes it further on and reads
  the saved position again 70 seconds later, first without and then with a stop for the replaced
  session (#810). It also checks that the film shows as playing and counts one play. It needs the write
  opt-in and a film with no watch state, which it clears again. `jellyfin-replaced-session` checks that
  Jellyfin keeps the newer position without that stop. Each takes about 75 seconds per case.
- `emby-trickplay` — GET-only Emby ThumbnailSet/Thumbnail/index.bif trick-play preview probe; copy
  `emby-live.env.example` and follows the same ignored-env-file/VERDICT-SKIP convention.

### Jellyfin

- `jellyfin-browse-timeline` — authoritative shared browse wrappers plus all four shared progress
  events. Copy `jellyfin-live.env.example`. Timeline acceptance always mutates a TEST ACCOUNT
  resume point and requires both the explicit write opt-in and a distinct offset; the probe verifies
  the write and verifies restoration before reporting PASS.

The browse/timeline wrappers print an explicit `VERDICT: SKIP` and exit successfully when their
ignored credential file or required values are absent. A hermetic test pass containing that
verdict is readiness evidence only, never live acceptance; acceptance requires a recorded
`VERDICT: PASS` from a credentialed run.

Before adding a live probe, document every required environment key, fail or skip safely when
configuration is absent, clean up any server-side mutation, and ensure output redacts tokens,
hosts, titles, identifiers, and paths.

### Live suites without a wrapper

These opt-in PMSKit suites have no wrapper script; the wrappers' `--filter` values do not select
them. Each no-ops when its environment is absent. Export the relevant ignored env file(s) first
(`set -a; source scripts/plex-live.env; set +a`, and likewise for `jellyfin-live.env` or
`emby-live.env`), then run from the repository root:

- `swift test --package-path PMSKit --filter LiveClientFirstPlaybackProbe` — Plex video-copy HLS
  negotiation and start with the app's request builders, then a transcode-session stop; needs
  `PLEX_LIVE_METADATA_KEY` (optional `PLEX_LIVE_MEDIA_INDEX`). It does not prove rendering, HDR
  presentation, seeking, or hardware decode.
- `swift test --package-path PMSKit --filter LiveWatchedFilterProbe` — Plex watched-only browse
  filter on the live wire; needs only the Plex server and token.
- `swift test --package-path PMSKit --filter LiveHDRMetadataProbe` — HDR/color/Dolby Vision
  stream-metadata decoding against Plex, Jellyfin, and Emby; each backend runs only when its env
  file is exported. Item IDs/titles appear in local output, so never commit it.
- `swift test --package-path PMSKit --filter LiveMusicConversionProbe` — two converted songs on
  Jellyfin and Emby, each under its own play session and stopped by it. Each backend runs only when
  its env file is exported. `scripts/live-probe.sh --fixtures` includes it.
- `swift test --package-path PMSKit --filter LiveJellyfinDownloadKeepaliveProbe` — Jellyfin
  forward-only transcode stall A/B probe comparing no keepalive against Ping-only keepalive
  without mutating watch state; needs `JELLYFIN_KEEPALIVE_AB=1`, `JELLYFIN_SERVER_URL`, and either
  `JELLYFIN_ACCESS_TOKEN` + `JELLYFIN_USER_ID` or Quick Connect approval (optional
  `JELLYFIN_LIVE_ITEM_ID`, `JELLYFIN_KEEPALIVE_STALL_SECONDS`, and `JELLYFIN_KEEPALIVE_PRESET`).
- `swift test --package-path PMSKit --filter LiveEmbyDownloadProbe` — Emby offline-download
  negotiation, static-original range support, and the read-only F3 conversion-job list; needs
  `EMBY_LIVE_SERVER`, `EMBY_LIVE_TOKEN`, `EMBY_LIVE_USER_ID`, and `EMBY_LIVE_ITEM_ID`. The F9 idle
  arm runs only with `EMBY_LIVE_F9_IDLE_SECONDS` (at least 120) and optionally
  `EMBY_LIVE_F9_KEEPALIVE=ping`; it consumes server encoder time and bandwidth.

  **Warning:** `EMBY_LIVE_F3_CREATE=1` enables a server-mutating conversion test. If the
  configured item's conversion completes before the probe deletes the job, Emby leaves a rendered
  file beside the source media. Set it only with explicit approval from the server owner, and only
  for a long-running test item.
- `EMBY_LIVE_DROP_SECONDS=30 swift test --package-path PMSKit --filter LiveEmbyDroppedRequestProbe` —
  drops Emby reads and counts how often the next download `PlaybackInfo` (#737), search or item
  details request (#709) fails because of it, with and without the second request. It stresses the
  server, so prefer one nobody else is testing against.
