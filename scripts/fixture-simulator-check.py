#!/usr/bin/env python3
"""Run server-backed UI tests on this worktree's simulator against the local fixture servers.

    scripts/fixture-simulator-check.py iphone|iphone69|ipad|duo|tvos|visionos --allow-simulator [--skip-build] [--only TEST]

Uses scripts/fixture-servers.py (run `up` first). Every platform signs in to Jellyfin with the real
sign-in form, browses the Movies library and plays a film. The rest of each platform's journeys use
a direct session. Before the tests the servers' watch state is rewound and the app forgets the sort
and filter it saved for them. A few tests need a failed or slow request; they reach the servers
through scripts/fault_proxy.py, which this script runs. The build finishes before the simulator
boots, and the simulator is always shut down after.
Screenshots land in build/fixture-simulator-check/<platform>/. Playback passing here is not proof of
a correct picture, so look at them.
"""
from __future__ import annotations

import argparse
import json
import plistlib
import re
import shutil
import subprocess
import sys
from pathlib import Path
from urllib.parse import urlsplit

import ui_checkpoint_driver
from fault_proxy import FaultProxy
from xcode_lease import acquire, default_path

REPO = Path(__file__).resolve().parents[1]
SERVERS = REPO / "scripts/fixture-servers.py"
LEASE_WAIT_SECONDS = 3600
MOBILE = ("LabstreamMobile", "LabstreamTests", ["LabstreamMobileUITests/LabstreamMobileLiveCatalogUITests",
                                                "LabstreamMobileUITests/LabstreamMobileLiveFixtureServerUITests"])
DUO = (*MOBILE[:2], ["LabstreamMobileUITests/LabstreamMobileLiveDuoUITests", *MOBILE[2]])
PLATFORMS = {"iphone": MOBILE, "iphone69": MOBILE, "ipad": MOBILE, "duo": DUO,
             "tvos": ("LabstreamTV", "LabstreamTVUITests", ["LabstreamTVUITests/LabstreamTVLiveCatalogUITests",
                                                    "LabstreamTVUITests/LabstreamTVLiveFixtureServerUITests"]),
             "visionos": ("Labstream", "LabstreamVisionUITests", ["LabstreamVisionUITests/LabstreamVisionLiveCatalogUITests",
                                                              "LabstreamVisionUITests/LabstreamVisionLiveFixtureServerUITests"])}


def output(*command: object) -> str:
    return subprocess.run([str(part) for part in command], cwd=REPO, check=True, capture_output=True, text=True).stdout


def active_simulators() -> dict[str, str]:
    """Names of the simulators that are not shut down, by UDID."""
    runtimes = json.loads(output("xcrun", "simctl", "list", "devices", "--json"))["devices"].values()
    return {device["udid"]: device["name"] for devices in runtimes for device in devices if device["state"] != "Shutdown"}


def runner_environment(proxies: dict[str, FaultProxy]) -> dict[str, str]:
    """xcodebuild passes TEST_RUNNER_ variables to the tests. These are throwaway local values."""
    arguments = {backend: output(SERVERS, "launch-args", backend).split() for backend in ("plex", "jellyfin", "emby")}
    jellyfin = arguments["jellyfin"]
    values = {f"LABSTREAM_FIXTURE_ARGS_{backend.upper()}": " ".join(parts) for backend, parts in arguments.items()}
    for backend, parts in arguments.items():  # Tests that need a failed or slow request use these addresses.
        upstream = urlsplit(parts[parts.index("--fixture-server-url") + 1]).port
        proxies[backend] = FaultProxy(upstream)
        values[f"LABSTREAM_FIXTURE_FAULTS_{backend.upper()}"] = f"http://127.0.0.1:{proxies[backend].server_port}"
    values |= {"LABSTREAM_LIVE_CATALOG_ALLOWED": "1", "LABSTREAM_LIVE_LIBRARY": "Movies", "LABSTREAM_LIVE_TITLE": "Amber Coast",
               "LABSTREAM_LIVE_AUTH_SERVER": jellyfin[jellyfin.index("--fixture-server-url") + 1],
               "LABSTREAM_LIVE_AUTH_USERNAME": "fixture", "LABSTREAM_LIVE_AUTH_PASSWORD": "fixture-password"}
    return ui_checkpoint_driver.runner_environment(values)


def server_key(server_id: str) -> str:
    """The app's saved key for a server: FNV-1a, as in PMSKit's SessionIdentity."""
    value = 14695981039346656037
    for byte in f"sid:{server_id}".encode():
        value = ((value ^ byte) * 1099511628211) % 2**64
    return f"sid#{value:016x}"


def forget_library_choices(preferences: Path, server_ids: list[str]) -> None:
    """Drop saved sort and filter choices for the fixture servers only.

    The app remembers them per library, so a test that stopped halfway would change the next run.
    """
    values = plistlib.loads(preferences.read_bytes())
    kept = {key: value for key, value in values.items()
            if not (key.startswith("libraryBrowse.") and any(server_key(server) in key for server in server_ids))}
    if kept != values:
        preferences.write_bytes(plistlib.dumps(kept, fmt=plistlib.FMT_BINARY))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("platform", choices=PLATFORMS)
    parser.add_argument("--allow-simulator", action="store_true", help="confirm this run holds the one-simulator lease")
    parser.add_argument("--skip-build", action="store_true", help="reuse the last build; only while sources are unchanged")
    parser.add_argument("--only", action="append", metavar="TEST", help="run just this test method, or Class/method for another class; repeatable")
    args = parser.parse_args()
    if not args.allow_simulator:
        parser.error("this boots a simulator; pass --allow-simulator once you hold the lease")
    if subprocess.run([SERVERS, "status"], cwd=REPO, capture_output=True).returncode:
        raise SystemExit("Run scripts/fixture-servers.py up first.")
    scheme, plan, tests = PLATFORMS[args.platform]
    simulator = output("scripts/worktree-sim.sh", "--platform", args.platform, "id").split()[-1]
    derived = REPO / f"build/DerivedData-fixture-{args.platform}"
    results = REPO / f"build/fixture-simulator-check/{args.platform}"
    if args.only:  # Server journeys live in each platform's last class.
        target, _ = tests[-1].split("/")
        tests = [f"{target}/{name}" if "/" in name else f"{tests[-1]}/{name}" for name in args.only]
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
    result = {}
    with acquire(default_path(), lane, LEASE_WAIT_SECONDS, result):
        active = active_simulators()
        if active.pop(simulator, None):  # Left on by an earlier step in this worktree.
            output("xcrun", "simctl", "shutdown", simulator)
        if active:
            raise SystemExit(f"{', '.join(active.values())} is active. Wait for its owner, then rerun with --skip-build.")
        subprocess.run([SERVERS, "rewind"], check=True)  # Shows its message when it waits for another command.
        proxies: dict[str, FaultProxy] = {}
        environment = runner_environment(proxies)
        arguments = [environment[f"TEST_RUNNER_LABSTREAM_FIXTURE_ARGS_{name}"].split() for name in ("PLEX", "JELLYFIN", "EMBY")]
        containers = Path.home() / f"Library/Developer/CoreSimulator/Devices/{simulator}/data/Containers/Data/Application"
        for preferences in containers.glob("*/Library/Preferences/org.labstream.Labstream.plist"):  # Safe while shut down.
            forget_library_choices(preferences, [parts[parts.index("--fixture-server-id") + 1] for parts in arguments])
        if args.platform == "visionos":  # Screenshots taken inside a visionOS test are black.
            environment |= ui_checkpoint_driver.runner_environment({ui_checkpoint_driver.CHECKPOINT_ENV: str(checkpoints)})
        try:
            result["exit_code"], _ = ui_checkpoint_driver.run(
                [*common, "-resultBundlePath", str(results / "result.xcresult"), "test-without-building"],
                checkpoint_dir=checkpoints, on_checkpoint=capture, log_path=results / "test-without-building.log",
                env=environment, cwd=REPO)
        finally:
            subprocess.run(["xcrun", "simctl", "shutdown", simulator], capture_output=True)
        for backend, proxy in proxies.items():
            if proxy.requests:  # Only the tests that use these proxies.
                log = "\n".join(map(json.dumps, proxy.requests))
                (results / f"requests-{backend}.jsonl").write_text(re.sub(r"((?:api_key|Token)=)[^&\"]+", r"\1x", log))
        for log in containers.glob("*/Library/Application Support/Labstream/Diagnostics/app-diagnostics.jsonl"):
            shutil.copy2(log, results)  # Written only by tests that turn diagnostics on.
    if args.platform != "visionos":
        subprocess.run(["xcrun", "xcresulttool", "export", "attachments", "--path", str(results / "result.xcresult"),
                        "--output-path", str(screenshots)], capture_output=True)
    summary = json.loads(output("xcrun", "xcresulttool", "get", "test-results", "summary", "--path", results / "result.xcresult"))
    print(f"{args.platform}: {summary['passedTests']} passed, {summary['failedTests']} failed, {summary['skippedTests']} skipped")
    for failure in summary.get("testFailures", []):
        print(f"  {failure['testName']}: {failure['failureText']}")
    print(f"Screenshots and logs: {results}")
    # A skipped test means the servers or arguments never reached it.
    return 1 if result["exit_code"] or summary["skippedTests"] or not summary["passedTests"] else 0


if __name__ == "__main__":
    sys.exit(main())
