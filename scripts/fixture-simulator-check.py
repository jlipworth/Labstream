#!/usr/bin/env python3
"""Run server-backed UI tests on this worktree's simulator against the local fixture servers.

    scripts/fixture-simulator-check.py iphone|ipad|tvos|visionos --allow-simulator [--skip-build]

Uses scripts/fixture-servers.py (run `up` first). Every platform signs in to Jellyfin with the real
sign-in form, browses the Movies library and plays a film. iPhone and iPad also play from Plex and
Emby. The build finishes before the simulator boots, and the simulator is always shut down after.
Screenshots land in build/fixture-simulator-check/<platform>/. Playback passing here is not proof of
a correct picture, so look at them.
"""
from __future__ import annotations

import argparse
import json
import shutil
import subprocess
import sys
from pathlib import Path

import ui_checkpoint_driver
from xcode_lease import acquire, default_path

REPO = Path(__file__).resolve().parents[1]
SERVERS = REPO / "scripts/fixture-servers.py"
LEASE_WAIT_SECONDS = 3600
MOBILE = ("LabstreamMobile", "LabstreamTests", ["LabstreamMobileUITests/LabstreamMobileLiveCatalogUITests",
                                                "LabstreamMobileUITests/LabstreamMobileLiveFixtureServerUITests"])
PLATFORMS = {"iphone": MOBILE, "ipad": MOBILE,
             "tvos": ("LabstreamTV", "LabstreamTVUITests", ["LabstreamTVUITests/LabstreamTVLiveCatalogUITests"]),
             "visionos": ("Labstream", "LabstreamVisionUITests", ["LabstreamVisionUITests/LabstreamVisionLiveCatalogUITests"])}


def output(*command: object) -> str:
    return subprocess.run([str(part) for part in command], cwd=REPO, check=True, capture_output=True, text=True).stdout


def active_simulators() -> list[str]:
    runtimes = json.loads(output("xcrun", "simctl", "list", "devices", "--json"))["devices"].values()
    return [device["name"] for devices in runtimes for device in devices if device["state"] != "Shutdown"]


def runner_environment() -> dict[str, str]:
    """xcodebuild passes TEST_RUNNER_ variables to the tests. These are throwaway local values."""
    arguments = {backend: output(SERVERS, "launch-args", backend).split() for backend in ("plex", "jellyfin", "emby")}
    jellyfin = arguments["jellyfin"]
    values = {f"LABSTREAM_FIXTURE_ARGS_{backend.upper()}": " ".join(parts) for backend, parts in arguments.items()}
    values |= {"LABSTREAM_LIVE_CATALOG_ALLOWED": "1", "LABSTREAM_LIVE_LIBRARY": "Movies", "LABSTREAM_LIVE_TITLE": "Amber Coast",
               "LABSTREAM_LIVE_AUTH_SERVER": jellyfin[jellyfin.index("--fixture-server-url") + 1],
               "LABSTREAM_LIVE_AUTH_USERNAME": "fixture", "LABSTREAM_LIVE_AUTH_PASSWORD": "fixture-password"}
    return ui_checkpoint_driver.runner_environment(values)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("platform", choices=PLATFORMS)
    parser.add_argument("--allow-simulator", action="store_true", help="confirm this run holds the one-simulator lease")
    parser.add_argument("--skip-build", action="store_true", help="reuse the last build; only while sources are unchanged")
    args = parser.parse_args()
    if not args.allow_simulator:
        parser.error("this boots a simulator; pass --allow-simulator once you hold the lease")
    if subprocess.run([SERVERS, "status"], cwd=REPO, capture_output=True).returncode:
        raise SystemExit("Run scripts/fixture-servers.py up first.")
    scheme, plan, tests = PLATFORMS[args.platform]
    simulator = output("scripts/worktree-sim.sh", "--platform", args.platform, "id").split()[-1]
    derived = REPO / f"build/DerivedData-fixture-{args.platform}"
    results = REPO / f"build/fixture-simulator-check/{args.platform}"
    common = ["scripts/xcodebuild-versioned.sh", "-project", "Labstream.xcodeproj", "-scheme", scheme, "-testPlan", plan,
              "-destination", f"id={simulator}", "-derivedDataPath", str(derived), "CODE_SIGNING_ALLOWED=NO",
              "-parallel-testing-enabled", "NO", "-collect-test-diagnostics", "never",
              *(f"-only-testing:{test}" for test in tests)]
    shutil.rmtree(results, ignore_errors=True)
    results.mkdir(parents=True)

    checkpoints, screenshots = results / "checkpoints", results / "screenshots"

    def capture(name: str) -> None:
        screenshots.mkdir(exist_ok=True)
        subprocess.run(["xcrun", "simctl", "io", simulator, "screenshot", str(screenshots / f"{name}.png")],
                       check=True, capture_output=True, timeout=30)

    lane = f"fixture-simulator-{args.platform}"
    if not args.skip_build:
        shutil.rmtree(derived, ignore_errors=True)  # An incremental build can skip linking.
        with acquire(default_path(), lane, LEASE_WAIT_SECONDS) as lease:
            with (results / "build-for-testing.log").open("w") as log:
                if subprocess.run([*common, "build-for-testing"], cwd=REPO, stdout=log, stderr=log, pass_fds=(lease,)).returncode:
                    raise SystemExit(f"Build failed. See {log.name}")
    # Look for other simulators while holding the lease, so none can start in between.
    with acquire(default_path(), lane, LEASE_WAIT_SECONDS):
        if active := active_simulators():
            raise SystemExit(f"{', '.join(active)} is active. Wait for its owner, then rerun with --skip-build.")
        environment = runner_environment()
        if args.platform == "visionos":  # Screenshots taken inside a visionOS test are black.
            environment |= ui_checkpoint_driver.runner_environment({ui_checkpoint_driver.CHECKPOINT_ENV: str(checkpoints)})
        try:
            code, _ = ui_checkpoint_driver.run(
                [*common, "-resultBundlePath", str(results / "result.xcresult"), "test-without-building"],
                checkpoint_dir=checkpoints, on_checkpoint=capture, log_path=results / "test-without-building.log",
                env=environment, cwd=REPO)
        finally:
            subprocess.run(["xcrun", "simctl", "shutdown", simulator], capture_output=True)
    if args.platform != "visionos":
        subprocess.run(["xcrun", "xcresulttool", "export", "attachments", "--path", str(results / "result.xcresult"),
                        "--output-path", str(screenshots)], capture_output=True)
    summary = json.loads(output("xcrun", "xcresulttool", "get", "test-results", "summary", "--path", results / "result.xcresult"))
    print(f"{args.platform}: {summary['passedTests']} passed, {summary['failedTests']} failed, {summary['skippedTests']} skipped")
    for failure in summary.get("testFailures", []):
        print(f"  {failure['testName']}: {failure['failureText']}")
    print(f"Screenshots and logs: {results}")
    # A skipped test means the servers or arguments never reached it.
    return 1 if code or summary["skippedTests"] or not summary["passedTests"] else 0


if __name__ == "__main__":
    sys.exit(main())
