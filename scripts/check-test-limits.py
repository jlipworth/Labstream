#!/usr/bin/env python3
"""Prove that a hanging test ends in time, for XCTest and Swift Testing.

    scripts/check-test-limits.py macos-hosted
    scripts/check-test-limits.py mobile-hosted --iphone-sim-id UDID --allow-simulator
    scripts/check-test-limits.py tvos-hosted --tvos-sim-id UDID --allow-simulator

Runs one hosted lane of native-test-matrix.json twice, each time with only one test, which hangs on
purpose (LabstreamTests/TestLimitHangTests.swift). Each run must stop at the limit, name the test,
leave no process from its own build behind, turn its simulator off and give the Xcode lease back.
Boot this worktree's simulator first. It is booted again for the second run and off at the end.
"""
from __future__ import annotations

import argparse
import importlib.util
import os
from pathlib import Path
import re
import subprocess
import sys

SCRIPTS = Path(__file__).resolve().parent
ROOT = SCRIPTS.parent
sys.path.insert(0, str(SCRIPTS))
import xcode_lease  # noqa: E402

_spec = importlib.util.spec_from_file_location("native_test_matrix", SCRIPTS / "native-test-matrix.py")
matrix = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(matrix)

HANGS = {"TestLimitSwiftTestingHang": "swiftTestingHangsOnPurpose()",
         "TestLimitXCTestHang": "testXCTestHangsOnPurpose"}
# A clean build takes minutes, so only the time without progress is short.
STALL_LIMIT = 90


def hanging_command(command: list[str], suite: str) -> list[str]:
    """The lane's own command, with one hanging test instead of its usual selection."""
    plan = command[command.index("-testPlan") + 1]  # Each hosted plan is named after its target.
    kept = [part for part in command if not part.startswith(("-only-testing:", "-skip-testing:"))]
    return [*kept, f"-only-testing:{plan}/{suite}", "OTHER_SWIFT_FLAGS=$(inherited) -D LABSTREAM_HANGING_TESTS"]


def problems(code: int, output: str, test: str, products: Path, processes: str, simulator_state: str | None,
             lease: dict) -> list[str]:
    found = []
    if code != 124:
        found.append(f"exit status {code} instead of 124")
    if not re.search(rf"^limit-test-run: still running: .*{re.escape(test)}", output, re.MULTILINE):
        found.append(f"{test} was not named")
    if left := [line for line in processes.splitlines() if f"{products}/" in line]:
        found.append("still running: " + "; ".join(left))
    if simulator_state not in (None, "Shutdown"):
        found.append(f"the simulator is {simulator_state}")
    if lease["active"]:
        found.append("the Xcode lease is still held")
    return found


def simulator_state(udid: str) -> str:
    listing = subprocess.run(["xcrun", "simctl", "list", "devices"], capture_output=True, text=True, check=True).stdout
    return re.search(rf"{re.escape(udid)}\) \((\w+)", listing)[1]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("lane", choices=("macos-hosted", "mobile-hosted", "tvos-hosted"))
    parser.add_argument("--iphone-sim-id")
    parser.add_argument("--tvos-sim-id")
    parser.add_argument("--allow-simulator", action="store_true")
    args = parser.parse_args()
    lane = matrix.load_manifest(matrix.DEFAULT_MANIFEST)["lanes"][args.lane]
    platform = lane.get("simulator")
    udid = {"iphone": args.iphone_sim_id, "tvos": args.tvos_sim_id}.get(platform)
    if platform and not (udid and args.allow_simulator):
        parser.error(f"{args.lane} needs --{platform}-sim-id and --allow-simulator")
    output_dir = ROOT / "build/test-limits"
    output_dir.mkdir(parents=True, exist_ok=True)
    command = matrix.render_lane(args.lane, lane, output_dir=output_dir, simulator_ids={platform: udid})["command"]
    products = output_dir / args.lane / "Build/Products"
    # Run inside a held lease, only the runner that took it can give it back.
    held = xcode_lease.inherited(xcode_lease.default_path())
    failed = False
    for suite, test in HANGS.items():
        if platform:
            subprocess.run(["xcrun", "simctl", "bootstatus", udid, "-b"], check=True, capture_output=True, timeout=300)
            matrix.require_worktree_simulator(platform, udid)
        log = output_dir / f"{args.lane}-{suite}.log"
        with log.open("w") as handle:
            code = subprocess.run(hanging_command(command, suite), cwd=ROOT, stdout=handle, stderr=subprocess.STDOUT,
                                  env={**os.environ, "LABSTREAM_TEST_STALL_LIMIT": str(STALL_LIMIT)},
                                  pass_fds=() if held is None else (held,)).returncode
        processes = subprocess.run(["ps", "-axww", "-o", "pid=,command="], capture_output=True, text=True).stdout
        lease = {"active": False} if held is not None else xcode_lease.status(xcode_lease.default_path())
        found = problems(code, log.read_text(errors="replace"), test, products, processes,
                         simulator_state(udid) if platform else None, lease)
        failed |= bool(found)
        print(f"{'FAIL' if found else 'PASS'} {args.lane} {test}" + "".join(f"\n  {line}" for line in found)
              + f"\n  log: {log}", flush=True)
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
