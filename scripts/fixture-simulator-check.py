#!/usr/bin/env python3
"""Run server-backed UI tests on this worktree's simulator against the local fixture servers.

    scripts/fixture-simulator-check.py iphone|iphone69|ipad|duo|tvos|visionos --allow-simulator [--skip-build] [--only TEST]

Uses scripts/fixture-servers.py (run `up` first). Every platform signs in to Jellyfin with the real
sign-in form, browses the Movies library and plays a film. The rest of each platform's journeys use
a direct session. Before the tests the servers' watch state is rewound and the app forgets the sort
and filter it saved for them. A few tests need a failed or slow request; they reach the servers
through scripts/fault_proxy.py, which this script runs. With --own-plex the Plex tests use a throwaway
copy of the Plex server instead of the shared one, for a test that deletes something. The build finishes before the simulator
boots, and the simulator is always shut down after.
Screenshots land in build/fixture-simulator-check/<platform>/. Playback passing here is not proof of
a correct picture, so look at them. XCTest can wait a minute for animations and still pass a test, so the
run also prints how often each test did, and saves the counts in animation-timeouts.json there.
"""
from __future__ import annotations

import argparse
import contextlib
import importlib.util
import json
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from urllib.parse import urlsplit

import ui_checkpoint_driver
import ui_fixture_results
from fault_proxy import FaultProxy
from fixture_app import require_fixture_servers
from xcode_lease import acquire, default_path

REPO = Path(__file__).resolve().parents[1]
SERVERS = REPO / "scripts/fixture-servers.py"
LEASE_WAIT_SECONDS = 3600
COMMAND_LIMIT = 120  # Seconds for one simulator or result command. They can hang, and this run holds the Xcode lease.
BUILD_LIMIT = 900  # Seconds. A clean build takes a few minutes.
MOBILE = ("LabstreamMobile", "LabstreamTests", ["LabstreamMobileUITests/LabstreamMobileLiveCatalogUITests",
                                                "LabstreamMobileUITests/LabstreamMobileLiveFixtureServerUITests"])
DUO = (*MOBILE[:2], ["LabstreamMobileUITests/LabstreamMobileLiveDuoUITests", *MOBILE[2]])
PLATFORMS = {"iphone": MOBILE, "iphone69": MOBILE, "ipad": MOBILE, "duo": DUO,
             "tvos": ("LabstreamTV", "LabstreamTVUITests", ["LabstreamTVUITests/LabstreamTVLiveCatalogUITests",
                                                    "LabstreamTVUITests/LabstreamTVLiveFixtureServerUITests"]),
             "visionos": ("Labstream", "LabstreamVisionUITests", ["LabstreamVisionUITests/LabstreamVisionLiveCatalogUITests",
                                                              "LabstreamVisionUITests/LabstreamVisionLiveFixtureServerUITests"])}


# Deletes one of the film's files, so it runs only with --own-plex.
OWN_PLEX_TEST = "testAPlexDownloadReportsAVersionRemovedFromTheServer"
OWN_PLEX_FOLDER = "Movies/Copper Lantern (2019)"


@contextlib.contextmanager
def own_plex():
    """The port of a disposable Plex server: the saved state of the shared one, with its own copy of one film."""
    spec = importlib.util.spec_from_file_location("fixture_servers", SERVERS)
    servers = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(servers)
    shared = servers.container("plex")
    media = Path(servers.load_state()["media"])
    saved = servers.CACHE / "states" / f"plex-{servers.running()[shared]}"  # What the shared server started from.
    # Docker Desktop shares the home folder but not every temporary one.
    with tempfile.TemporaryDirectory(prefix="own-plex-", dir=servers.CACHE) as folder:
        copy = Path(folder) / "film"
        shutil.copytree(media / OWN_PLEX_FOLDER, copy)
        name = servers.docker("create", "--cpus", "2", "-p", "127.0.0.1::32400", "-v", f"{media}:/media:ro",
                              "-v", f"{copy}:/media/{OWN_PLEX_FOLDER}", "-e", "ALLOWED_NETWORKS=0.0.0.0/0.0.0.0",
                              "-e", "TZ=UTC", servers.docker("inspect", "--format", "{{.Image}}", shared))
        try:
            with (saved / "config.tar").open("rb") as archive:
                subprocess.run(["docker", "cp", "-a", "-", f"{name}:/config"], stdin=archive, check=True)
            servers.docker("start", name)
            port = int(servers.docker("port", name, "32400/tcp").split()[0].rsplit(":", 1)[1])
            servers.PORTS["plex"] = (port, 32400)
            servers.wait_until_ready("plex", json.loads((saved / "session.json").read_text()))
            servers.call("plex", "/:/prefs", "PUT", query={"allowMediaDeletion": 1})
            yield port
        finally:
            servers.docker("rm", "-f", "-v", name)


def output(*command: object, timeout: float | None = None) -> str:
    return subprocess.run([str(part) for part in command], cwd=REPO, check=True, capture_output=True, text=True,
                          timeout=timeout or COMMAND_LIMIT).stdout


def shut_down(simulator: str) -> bool:
    """False unless the simulator is known to be off. simctl also fails when it was off already."""
    try:
        if not subprocess.run(["xcrun", "simctl", "shutdown", simulator], capture_output=True, timeout=COMMAND_LIMIT).returncode:
            return True
        if simulator not in active_simulators():
            return True
    except (subprocess.SubprocessError, ValueError, LookupError):
        pass  # It hangs, or the simulators can't be listed.
    print(f"Simulator {simulator} couldn't be shut down. It may still be running.", file=sys.stderr)
    return False


def active_simulators() -> dict[str, str]:
    """Names of the simulators that are not shut down, by UDID."""
    runtimes = json.loads(output("xcrun", "simctl", "list", "devices", "--json"))["devices"].values()
    return {device["udid"]: device["name"] for devices in runtimes for device in devices if device["state"] != "Shutdown"}


def runner_environment(proxies: dict[str, FaultProxy], plex_port: int | None = None) -> dict[str, str]:
    """xcodebuild passes TEST_RUNNER_ variables to the tests. These are throwaway local values."""
    arguments = {backend: output(SERVERS, "launch-args", backend).split() for backend in ("plex", "jellyfin", "emby")}
    if plex_port:
        plex = arguments["plex"]
        plex[plex.index("--fixture-server-url") + 1] = f"http://127.0.0.1:{plex_port}"
    jellyfin = arguments["jellyfin"]
    values = {f"LABSTREAM_FIXTURE_ARGS_{backend.upper()}": " ".join(parts) for backend, parts in arguments.items()}
    for backend, parts in arguments.items():  # Tests that need a failed or slow request use these addresses.
        upstream = urlsplit(parts[parts.index("--fixture-server-url") + 1]).port
        proxies[backend] = FaultProxy(upstream)
        values[f"LABSTREAM_FIXTURE_FAULTS_{backend.upper()}"] = f"http://127.0.0.1:{proxies[backend].server_port}"
    values |= {"LABSTREAM_LIVE_CATALOG_ALLOWED": "1", "LABSTREAM_LIVE_LIBRARY": "Movies", "LABSTREAM_LIVE_TITLE": "Amber Coast",
               "LABSTREAM_LIVE_AUTH_SERVER": jellyfin[jellyfin.index("--fixture-server-url") + 1],
               "LABSTREAM_LIVE_AUTH_USERNAME": "fixture", "LABSTREAM_LIVE_AUTH_PASSWORD": "fixture-password"}
    if plex_port:
        values["LABSTREAM_FIXTURE_OWN_PLEX"] = "1"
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


def report_animation_timeouts(platform: str, results: Path, tests: dict | None = None) -> None:
    """Warn about tests that waited a minute for animations, passed or not. `tests` adds their durations."""
    nodes = ui_fixture_results.test_cases(tests) if tests else []
    warnings = ui_fixture_results.animation_warnings(results / "test-without-building.log", nodes)
    ui_fixture_results.print_animation_warnings(platform, warnings)
    (results / "animation-timeouts.json").write_text(json.dumps(
        {"animationTimeouts": {platform: warnings} if warnings else {}}, sort_keys=True, indent=2) + "\n")


def finish(platform: str, results: Path, exit_code: int) -> int:
    """Print what the tests found and return this script's exit code."""
    log = results / "test-without-building.log"
    if exit_code == 124:  # The result bundle of a stopped run may be unusable.
        report_animation_timeouts(platform, results)
        print(*(line for line in log.read_text(errors="replace").splitlines() if line.startswith("limit-test-run:")), sep="\n")
        print(f"Screenshots and logs: {results}")
        return 1
    if platform != "visionos":
        try:  # The run is meant to be checked by its screenshots.
            output("xcrun", "xcresulttool", "export", "attachments", "--path", results / "result.xcresult",
                   "--output-path", results / "screenshots")
        except subprocess.SubprocessError as error:
            print(f"The screenshots weren't exported: {error} {getattr(error, 'stderr', None) or ''}", file=sys.stderr)
            exit_code = exit_code or 1
    summary = json.loads(output("xcrun", "xcresulttool", "get", "test-results", "summary", "--path", results / "result.xcresult"))
    print(f"{platform}: {summary['passedTests']} passed, {summary['failedTests']} failed, {summary['skippedTests']} skipped")
    for failure in summary.get("testFailures", []):
        print(f"  {failure['testName']}: {failure['failureText']}")
    try:
        report_animation_timeouts(platform, results, json.loads(output(
            "xcrun", "xcresulttool", "get", "test-results", "tests", "--path", results / "result.xcresult")))
    except subprocess.TimeoutExpired as error:
        report_animation_timeouts(platform, results)
        print(f"The test details couldn't be read: {error}", file=sys.stderr)
        exit_code = exit_code or 1
    except (subprocess.CalledProcessError, ValueError, LookupError, TypeError, AttributeError):
        report_animation_timeouts(platform, results)  # The details are unusable, so leave out the durations.
    print(f"Screenshots and logs: {results}")
    # A skipped test means the servers or arguments never reached it.
    return 1 if exit_code or summary["skippedTests"] or not summary["passedTests"] else 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("platform", choices=PLATFORMS)
    parser.add_argument("--allow-simulator", action="store_true", help="confirm this run holds the one-simulator lease")
    parser.add_argument("--skip-build", action="store_true", help="reuse the last build; only while sources are unchanged")
    parser.add_argument("--only", action="append", metavar="TEST", help="run just this test method, or Class/method for another class; repeatable")
    parser.add_argument("--own-plex", action="store_true", help=f"use a throwaway Plex server; needed by {OWN_PLEX_TEST}")
    args = parser.parse_args()
    if OWN_PLEX_TEST in (args.only or []) and not args.own_plex:
        parser.error(f"{OWN_PLEX_TEST} deletes a file; pass --own-plex")
    if not args.allow_simulator:
        parser.error("this boots a simulator; pass --allow-simulator once you hold the lease")
    require_fixture_servers()
    scheme, plan, tests = PLATFORMS[args.platform]
    simulator = output("scripts/worktree-sim.sh", "--platform", args.platform, "id", timeout=300).split()[-1]  # It can create one.
    derived = REPO / f"build/DerivedData-fixture-{args.platform}"
    results = REPO / f"build/fixture-simulator-check/{args.platform}"
    if args.only:  # Server journeys live in each platform's last class.
        target, _ = tests[-1].split("/")
        tests = [f"{target}/{name}" if "/" in name else f"{tests[-1]}/{name}" for name in args.only]
    common = ["scripts/xcodebuild-versioned.sh", "-project", "Labstream.xcodeproj", "-scheme", scheme, "-testPlan", plan,
              "-destination", f"id={simulator}", "-derivedDataPath", str(derived), "CODE_SIGNING_ALLOWED=NO",
              "-parallel-testing-enabled", "NO", "-collect-test-diagnostics", "never",
              *(f"-only-testing:{test}" for test in tests)]
    if not args.own_plex and not args.only and scheme == MOBILE[0]:
        common.append(f"-skip-testing:{MOBILE[2][-1]}/{OWN_PLEX_TEST}")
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
            log = results / "build-for-testing.log"
            if subprocess.run([sys.executable, REPO / "scripts/run-bounded-command.py", "--timeout", str(BUILD_LIMIT),
                               "--output", log, "--", *common, "build-for-testing"], cwd=REPO, pass_fds=(lease,)).returncode:
                raise SystemExit(f"Build failed or took over {BUILD_LIMIT // 60} minutes. See {log}")
    # Look for other simulators while holding the lease, so none can start in between.
    result = {}
    with acquire(default_path(), lane, LEASE_WAIT_SECONDS, result), (
            own_plex() if args.own_plex else contextlib.nullcontext()) as plex_port:
        active = active_simulators()
        if active.pop(simulator, None):  # Left on by an earlier step in this worktree.
            output("xcrun", "simctl", "shutdown", simulator)
        if active:
            raise SystemExit(f"{', '.join(active.values())} is active. Wait for its owner, then rerun with --skip-build.")
        subprocess.run([SERVERS, "rewind"], check=True)  # Shows its message when it waits for another command.
        proxies: dict[str, FaultProxy] = {}
        environment = runner_environment(proxies, plex_port)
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
            is_off = shut_down(simulator)
        for backend, proxy in proxies.items():
            if proxy.requests:  # Only the tests that use these proxies.
                log = "\n".join(map(json.dumps, proxy.requests))
                (results / f"requests-{backend}.jsonl").write_text(re.sub(r"((?:api_key|Token)=)[^&\"]+", r"\1x", log))
        for log in containers.glob("*/Library/Application Support/Labstream/Diagnostics/app-diagnostics.jsonl*"):  # Older parts end in .1, .2 and so on.
            shutil.copy2(log, results)  # Written only by tests that turn diagnostics on.
    code = finish(args.platform, results, result["exit_code"])
    return code if is_off else 1


if __name__ == "__main__":
    sys.exit(main())
