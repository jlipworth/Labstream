#!/usr/bin/env python3
"""Count the images Home requests on a first and a second launch, in a simulator.

    scripts/poster-launch-check.py iphone|iphone69|ipad|duo|tvos|visionos --allow-simulator [--backend plex] [--skip-build]

Launches the real app against each fixture server (run scripts/fixture-servers.py up first): once
without saved posters, then once more. The second launch must request no image that the first one
saved. It also searches the saved posters for the token and the server's address. No taps are needed,
so the Mac may stay locked. Screenshots and counts land in build/poster-launch-check/<platform>/.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import shutil
import subprocess
import sys
import time
import urllib.parse
from pathlib import Path

from xcode_lease import acquire, default_path

REPO = Path(__file__).resolve().parents[1]
BUNDLE = "org.labstream.Labstream"
SCHEMES = {"tvos": "LabstreamTV", "visionos": "Labstream"}
# Plex's own stand-ins, such as /:/resources/movie-fanart.jpg, have no version, so they are never saved.
UNSAVED = "/:/resources/"


def load(name: str):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), REPO / "scripts" / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


benchmark, simulators = load("fixture-benchmark"), load("fixture-simulator-check")


def images(requests: list[dict]) -> tuple[int, int]:
    """How many images were requested, and how many of those can be saved."""
    paths = [r["path"] for r in requests if benchmark.kind(r["path"]) == "image"]
    return len(paths), sum(UNSAVED not in urllib.parse.unquote(path) for path in paths)


def leaks(folder: Path, secrets: list[str]) -> list[str]:
    """Names of saved files that hold one of the secrets in their name or contents."""
    return [file.name for file in folder.rglob("*") if file.is_file()
            and any(secret in str(file.relative_to(folder)) or secret.encode() in file.read_bytes() for secret in secrets)]


def check(backend: str, simulator: str, results: Path) -> dict:
    arguments = simulators.output("scripts/fixture-servers.py", "launch-args", backend).split()
    position = arguments.index("--fixture-server-url") + 1
    url = urllib.parse.urlsplit(arguments[position])
    row = {}
    for launch in ("first", "second"):
        proxy = benchmark.Proxy(url.port, 0.04)
        arguments[position] = f"http://127.0.0.1:{proxy.port}{url.path}"
        extra = ["--fixture-server-fresh-posters"] if launch == "first" else []
        try:
            simulators.output("xcrun", "simctl", "launch", "--terminate-running-process", simulator, BUNDLE, *arguments, *extra)
            deadline = time.monotonic() + 60
            while not proxy.requests and time.monotonic() < deadline:
                time.sleep(0.1)
            proxy.settle(quiet=3, timeout=60)
            simulators.output("xcrun", "simctl", "io", simulator, "screenshot", results / f"{backend}-{launch}.png")
            simulators.output("xcrun", "simctl", "terminate", simulator, BUNDLE)  # Fails if the app is gone.
        finally:
            proxy.close()
        row[launch], row[f"{launch}_savable"] = images(proxy.requests)
    data = Path(simulators.output("xcrun", "simctl", "get_app_container", simulator, BUNDLE, "data").strip())
    folder = data / "Library/Caches/FixturePosters"
    files = [file for file in folder.rglob("*") if file.is_file() and file.name != "owner"]
    token = arguments[arguments.index("--fixture-server-token") + 1]
    row |= {"files": len(files), "kilobytes": sum(file.stat().st_size for file in files) // 1024,
            "leaks": len(leaks(folder, [token, "127.0.0.1", "X-Plex-Token", "/photo/", "http://"]))}
    row["passed"] = bool(row["first_savable"] and row["files"] and not row["second_savable"] and not row["leaks"])
    return row


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("platform", choices=simulators.PLATFORMS)
    parser.add_argument("--allow-simulator", action="store_true", help="confirm this run holds the one-simulator lease")
    parser.add_argument("--backend", action="append", choices=benchmark.BACKENDS)
    parser.add_argument("--skip-build", action="store_true", help="reuse the last build; only while sources are unchanged")
    args = parser.parse_args()
    if not args.allow_simulator:
        parser.error("this boots a simulator; pass --allow-simulator once you hold the lease")
    if subprocess.run([simulators.SERVERS, "status"], cwd=REPO, capture_output=True).returncode:
        raise SystemExit("Run scripts/fixture-servers.py up first.")
    simulator = simulators.output("scripts/worktree-sim.sh", "--platform", args.platform, "id").split()[-1]
    derived, results = REPO / f"build/DerivedData-posters-{args.platform}", REPO / f"build/poster-launch-check/{args.platform}"
    shutil.rmtree(results, ignore_errors=True)
    results.mkdir(parents=True)
    lane = f"poster-launch-{args.platform}"
    if not args.skip_build:
        shutil.rmtree(derived, ignore_errors=True)  # An incremental build can skip linking.
        with acquire(default_path(), lane, simulators.LEASE_WAIT_SECONDS) as lease, (results / "build.log").open("w") as log:
            if subprocess.run(["scripts/xcodebuild-versioned.sh", "-project", "Labstream.xcodeproj", "-scheme", SCHEMES.get(args.platform, "LabstreamMobile"),
                               "-configuration", "Debug", "-destination", f"id={simulator}", "-derivedDataPath", str(derived),
                               "build", "CODE_SIGNING_ALLOWED=NO"], cwd=REPO, stdout=log, stderr=log, pass_fds=(lease,)).returncode:
                raise SystemExit(f"Build failed. See {log.name}")
    app = next(derived.glob("Build/Products/Debug-*simulator/*.app"))
    rows = {}
    with acquire(default_path(), lane, simulators.LEASE_WAIT_SECONDS):
        active = simulators.active_simulators()
        active.pop(simulator, None)
        if active:
            raise SystemExit(f"{', '.join(active.values())} is active. Wait for its owner, then rerun with --skip-build.")
        try:
            simulators.output("xcrun", "simctl", "bootstatus", simulator, "-b")
            simulators.output("xcrun", "simctl", "install", simulator, app)
            for backend in args.backend or benchmark.BACKENDS:
                rows[backend] = check(backend, simulator, results)
                print(f"{backend:<9} " + ", ".join(f"{key} {value}" for key, value in rows[backend].items()), flush=True)
        finally:
            subprocess.run(["xcrun", "simctl", "shutdown", simulator], capture_output=True)
    (results / "counts.json").write_text(json.dumps(rows, indent=1))
    return 0 if all(row["passed"] for row in rows.values()) else 1


if __name__ == "__main__":
    sys.exit(main())
