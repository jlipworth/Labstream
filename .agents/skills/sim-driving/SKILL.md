---
name: sim-driving
description: Run Labstream fixture flows, semantic UI tests and screenshot checks on worktree-owned iPhone, iPad, iPhone Duo, Apple TV and visionOS simulators.
---

# Simulator UI verification

Coordinate a single simulator turn across all worktrees before setup or boot. Check
`xcrun simctl list devices` first. Never target `booted`, start a second simulator or delete
the golden. See [project rules](../../../CLAUDE.md#worktree-simulators) and
[first visionOS setup](../../../docs/DEVELOPMENT.md#bootstrap-the-first-visionos-simulator).

## Choose the evidence

- For a quick check use the [named runners](../../../docs/TESTING-STRATEGY.md#named-agent-evidence-runners).
  Run `scripts/worktree-sim.sh --platform "$PLATFORM" setup` first. The runners resolve the
  worktree ID, boot, collect evidence and shut down by default. Pass `--allow-simulator` only
  when you hold the turn. Inspect passive captures for layout. Use semantic tests for interaction.
- To browse, search or play as a user would, start the
  [local fixture servers](../../../docs/TESTING-STRATEGY.md#local-fixture-servers) and run
  `scripts/fixture-simulator-check.py PLATFORM --allow-simulator`. The app has no built-in library.
- For a fixture sweep use the [native matrix](../../../docs/TESTING-STRATEGY.md#native-apple-matrix-driver).
  Run one platform at a time. Read the selected tests and account for skips. A successful
  smoke lane covers only its own journeys.
- After code changes follow the [clean-build and runtime checks](../../../CLAUDE.md#build-and-verification).
  Inspect the actual screenshot, relevant bounded logs and test results. Keep recordings,
  logs and result bundles private. Report hardware, live-server and unavailable runtime checks separately.

## Run full UI fixtures

Start with all simulators shut down. Run `scripts/run-ui-fixtures.sh PLATFORM --allow-simulator`
as described in the [fixture procedure](../../../docs/TESTING-STRATEGY.md#run-one-simulator-lane).
Choose `iphone`, `iphone69`, `ipad`, `duo`, `tvos`, `visionos` or `all` for a serial sweep.
Each lane keeps the host lock through shutdown and saves evidence under `build/ui-fixtures/`.

A Duo runtime must support the Duo device type. The folded display and an `appResize` inner-size
proxy provide different evidence. See [Duo capture limits](../../../docs/DEVELOPMENT.md#build-for-an-iphone-or-ipad-simulator).

## visionOS limits

Use [XCUITest element queries](../../../docs/TESTING-STRATEGY.md#visionos-xcuitest) for taps and
`scripts/agent-sim-run.sh launch-fixture-home-passive --allow-simulator` for a browse capture.
Never use coordinates or free-form synthetic clicks. Xcode Device Interaction is for iOS only.

- The simulator returns 1×1 in-process screenshots. Use `checkpoint("name")` in the test and wrap
  its command with `scripts/ui-test-checkpoints.py --udid "$SIMID" --out DIR -- …` to capture
  `DIR/name.png` from the host. Use `-collect-test-diagnostics never` for direct Xcode runs.
- The fixture servers exercise Play or Resume, pause and close back to Detail. Playback from a
  personal server still needs an authorized probe or the opt-in
  [live-catalog workflow](../../../docs/TESTING-STRATEGY.md#live-catalog-sign-in-tests).
  Keep gaze, pinch-drag, immersive UI and Cinema checks for a human or headset.
