#!/usr/bin/env python3
"""Count the images Home requests on a first and a second launch, in a simulator.

    scripts/poster-launch-check.py iphone|iphone69|ipad|duo|tvos|visionos --allow-simulator [--backend plex] [--skip-build]

Launches the real app against each fixture server (run scripts/fixture-servers.py up first): once
without saved posters, then once more. The second launch must request no image that the first one
saved. It may request others: Home drops rows below the screen while it loads, and a cancelled
download is not saved. The check works out each file's name from the request, as PosterCacheRequest
does. It also searches the saved posters for the token and the server's address. No taps are needed,
so the Mac may stay locked. Screenshots and counts land in build/poster-launch-check/<platform>/.
"""
from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import re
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


def load(name: str):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), REPO / "scripts" / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


benchmark, simulators = load("fixture-benchmark"), load("fixture-simulator-check")


def file_name(backend: str, server: str, user: str, request: str) -> str:
    """The name PMSKit's PosterCacheRequest gives the image of this request."""
    parts = urllib.parse.urlsplit(request)
    query = dict(urllib.parse.parse_qsl(parts.query))
    if backend == "plex":
        path = query.get("url", "")
    else:
        item, kind = re.search(r"/Items/([^/]+)/Images/([^/]+)", parts.path).groups()
        path = f"{backend}://item/{item}/{kind}?tag={query.get('tag', '')}"
    user = "" if backend == "plex" else user.replace("-", "").lower()
    fields = ["poster", backend, server, user, path, query.get("width", ""), query.get("height", "")]
    material = b"labstream-poster-cache-v1" + b"".join(len(f.encode()).to_bytes(8, "big") + f.encode() for f in fields)
    return hashlib.sha256(material).hexdigest()


def saved_posters(folder: Path) -> list[Path]:
    return [file for file in folder.rglob("*") if file.is_file() and file.name != "owner"]


def leaks(folder: Path, secrets: list[str]) -> list[str]:
    """Names of saved files that hold one of the secrets in their name or contents."""
    return [file.name for file in folder.rglob("*") if file.is_file()
            and any(secret in str(file.relative_to(folder)) or secret.encode() in file.read_bytes() for secret in secrets)]


def check(backend: str, simulator: str, results: Path) -> dict:
    arguments = simulators.output("scripts/fixture-servers.py", "launch-args", backend).split()
    position = arguments.index("--fixture-server-url") + 1
    url = urllib.parse.urlsplit(arguments[position])
    def value(flag: str) -> str:
        return arguments[arguments.index(flag) + 1] if flag in arguments else ""

    data = Path(simulators.output("xcrun", "simctl", "get_app_container", simulator, BUNDLE, "data").strip())
    folder = data / "Library/Caches/FixturePosters"
    row, saved = {}, set()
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
        names = [file_name(backend, value("--fixture-server-id"), value("--fixture-server-user"), r["path"])
                 for r in proxy.requests if benchmark.kind(r["path"]) == "image"]
        row[launch] = len(names)
        if launch == "first":
            saved = {file.name for file in saved_posters(folder)}
            row |= {"saved": len(saved), "unknown": len(saved - set(names))}  # Unknown: a name no request explains.
        else:
            row["requested_again"] = sum(name in saved for name in names)
    files = saved_posters(folder)
    row |= {"kilobytes": sum(file.stat().st_size for file in files) // 1024,
            "leaks": len(leaks(folder, [value("--fixture-server-token"), "127.0.0.1", "X-Plex-Token", "/photo/", "http://"]))}
    row["passed"] = bool(row["saved"] and not row["unknown"] and not row["requested_again"] and not row["leaks"])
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
