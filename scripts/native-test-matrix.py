#!/usr/bin/env python3
"""Plan and explicitly run Labstream's native Apple validation matrix.

Planning is the default. Execution is lane-at-a-time so this tool never silently
claims a simulator lease or boots multiple platform simulators.
"""

from __future__ import annotations

import argparse
import fnmatch
import json
import os
import shlex
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
from xcode_lease import default_path, inherited


SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
DEFAULT_MANIFEST = SCRIPT_DIR / "native-test-matrix.json"
SIMULATOR_ID_FILES = {
    "iphone": ".simid-iphone",
    "iphone69": ".simid-iphone69",
    "ipad": ".simid-ipad",
    "duo": ".simid-duo",
    "tvos": ".simid-tvos",
    "visionos": ".simid",
}
# DownloadTestFiles.swift reads this name. xcodebuild strips TEST_RUNNER_ and passes on the rest.
DOWNLOAD_ROOT_ENV = "TEST_RUNNER_LABSTREAM_DOWNLOAD_TEST_ROOT"
DOWNLOAD_ROOT_MARKER = ".used"


class MatrixError(RuntimeError):
    pass


def load_manifest(path: Path) -> dict[str, Any]:
    try:
        data = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError) as error:
        raise MatrixError(f"cannot read matrix manifest {path}: {error}") from error
    validate_manifest(data)
    return data


def validate_manifest(data: dict[str, Any]) -> None:
    if data.get("version") != 1:
        raise MatrixError("matrix manifest version must be 1")
    lanes = data.get("lanes")
    tiers = data.get("tiers")
    rules = data.get("affected_rules")
    if not isinstance(lanes, dict) or not lanes:
        raise MatrixError("matrix manifest requires non-empty lanes")
    if not isinstance(tiers, dict) or set(tiers) != {"smoke", "full"}:
        raise MatrixError("matrix manifest requires exactly smoke and full tiers")
    if not isinstance(rules, list):
        raise MatrixError("matrix manifest affected_rules must be a list")

    known = set(lanes)
    for tier, names in tiers.items():
        _validate_lane_names(names, known, f"tier {tier}")
    for index, rule in enumerate(rules):
        if not isinstance(rule.get("patterns"), list) or not rule["patterns"]:
            raise MatrixError(f"affected rule {index} requires patterns")
        _validate_lane_names(rule.get("lanes"), known, f"affected rule {index}")

    for name, lane in lanes.items():
        status = lane.get("status", "ready")
        if status not in {"ready", "planned"}:
            raise MatrixError(f"lane {name} has unsupported status {status!r}")
        command = lane.get("command")
        if status == "planned":
            if command is not None or not lane.get("reason"):
                raise MatrixError(f"planned lane {name} needs a reason and no command")
        elif not isinstance(command, list) or not all(isinstance(x, str) for x in command):
            raise MatrixError(f"ready lane {name} requires a string command array")
        simulator = lane.get("simulator")
        if simulator not in {None, *SIMULATOR_ID_FILES}:
            raise MatrixError(f"lane {name} has unsupported simulator {simulator!r}")
        if not isinstance(lane.get("private_download_root", False), bool):
            raise MatrixError(f"lane {name} private_download_root must be true or false")


def _validate_lane_names(names: Any, known: set[str], owner: str) -> None:
    if not isinstance(names, list) or not all(isinstance(x, str) for x in names):
        raise MatrixError(f"{owner} lanes must be a string array")
    unknown = set(names) - known
    if unknown:
        raise MatrixError(f"{owner} references unknown lanes: {', '.join(sorted(unknown))}")


def affected_lanes(manifest: dict[str, Any], changed_paths: list[str]) -> list[str]:
    selected: set[str] = set()
    lane_order = list(manifest["lanes"])
    for raw_path in changed_paths:
        path = raw_path.removeprefix("./")
        for rule in manifest["affected_rules"]:
            if any(fnmatch.fnmatchcase(path, pattern) for pattern in rule["patterns"]):
                selected.update(rule["lanes"])
                if rule.get("exclusive"):
                    break
    return [name for name in lane_order if name in selected]


def changed_paths(repo: Path, base: str, head: str, include_working_tree: bool) -> list[str]:
    commands = [["git", "diff", "--name-only", "--no-renames", "-z", f"{base}...{head}"]]
    if include_working_tree:
        commands.extend(
            [
                ["git", "diff", "--name-only", "--no-renames", "-z", "HEAD"],
                ["git", "ls-files", "--others", "--exclude-standard", "-z"],
            ]
        )
    paths: set[str] = set()
    for command in commands:
        result = subprocess.run(command, cwd=repo, text=True, capture_output=True)
        if result.returncode:
            detail = result.stderr.strip() or "git command failed"
            raise MatrixError(detail)
        paths.update(line for line in result.stdout.split("\0") if line)
    return sorted(paths)


def require_worktree_simulator(platform: str, supplied_udid: str, repo: Path = REPO_ROOT) -> None:
    id_file = repo / SIMULATOR_ID_FILES[platform]
    try:
        owned_udid = id_file.read_text().strip()
    except OSError as error:
        raise MatrixError(
            f"cannot read {id_file.name}; provision this worktree's {platform} simulator "
            f"with scripts/worktree-sim.sh --platform {platform} setup"
        ) from error
    if not owned_udid:
        raise MatrixError(f"worktree simulator record is empty: {id_file.name}")
    if supplied_udid != owned_udid:
        raise MatrixError(
            f"supplied {platform} simulator is not this worktree's {id_file.name} simulator"
        )

    result = subprocess.run(
        ["xcrun", "simctl", "list", "devices", "--json"], text=True, capture_output=True
    )
    if result.returncode:
        raise MatrixError(result.stderr.strip() or "cannot inspect simulator state")
    try:
        devices = json.loads(result.stdout)["devices"]
    except (json.JSONDecodeError, KeyError, TypeError) as error:
        raise MatrixError(f"cannot decode simulator inventory: {error}") from error
    all_devices = [device for runtime in devices.values() for device in runtime]
    matches = [device for device in all_devices if device.get("udid") == supplied_udid]
    if not matches:
        raise MatrixError(f"worktree simulator is not installed: {supplied_udid}")
    if matches[0].get("state") != "Booted":
        raise MatrixError(
            f"worktree simulator {supplied_udid} is not Booted; acquire the lease and boot it "
            "explicitly first"
        )
    additional_booted = sorted(
        device.get("udid", "<unknown>")
        for device in all_devices
        if device.get("state") == "Booted" and device.get("udid") != supplied_udid
    )
    if additional_booted:
        raise MatrixError(
            "one-simulator invariant violated: shut down every simulator except this worktree's "
            f"{platform} simulator (additional booted: {', '.join(additional_booted)})"
        )


def render_lane(
    name: str,
    lane: dict[str, Any],
    *,
    output_dir: Path,
    simulator_ids: dict[str, str | None],
) -> dict[str, Any]:
    entry: dict[str, Any] = {
        "name": name,
        "kind": lane["kind"],
        "status": lane.get("status", "ready"),
    }
    if entry["status"] == "planned":
        entry["reason"] = lane["reason"]
        return entry

    values = {
        f"{platform}_sim_id": simulator_ids.get(platform) or f"<required:{platform}-sim-id>"
        for platform in SIMULATOR_ID_FILES
    }
    command = [part.format(output_dir=output_dir, **values) for part in lane["command"]]
    simulator = lane.get("simulator")
    missing = simulator is not None and not simulator_ids.get(simulator)
    entry.update(
        {
            "simulator": simulator,
            "executable": not missing,
            "command": command,
        }
    )
    if missing:
        entry["reason"] = (
            f"requires --{simulator}-sim-id matching this worktree's simulator and the "
            "one-simulator lease"
        )
    return entry


def run_command(command: list[str], *, env: dict[str, str] | None = None) -> int:
    lease_fd = inherited(default_path())
    return subprocess.run(command, cwd=REPO_ROOT, env=env,
                          pass_fds=() if lease_fd is None else (lease_fd,)).returncode


def run_with_download_root(command: list[str], parent: Path) -> int:
    """Give one hosted run its own download fixture folder, and fail if it leaves anything there.

    macOS ignores TMPDIR for FileManager.temporaryDirectory, so the folder is passed by name.
    It lives in the lane's build output: a killed run leaves it there, not in the shared
    temporary directory.
    """
    parent.mkdir(parents=True, exist_ok=True)
    root = Path(tempfile.mkdtemp(prefix="download-tests-", dir=parent))
    try:
        code = run_command(command, env={**os.environ, DOWNLOAD_ROOT_ENV: str(root)})
        names = {path.name for path in root.iterdir()}
        left = sorted(names - {DOWNLOAD_ROOT_MARKER})
        if left:
            shown = [f"{name}: {', '.join(sorted(p.name for p in (root / name).glob('*'))) or 'empty'}"
                     for name in left[:20]]
            print(f"native-test-matrix: the run left {len(left)} download test folder(s):\n  "
                  + "\n  ".join(shown), file=sys.stderr)
        if code == 0 and DOWNLOAD_ROOT_MARKER not in names:
            print("native-test-matrix: the tests did not use the download folder they were given",
                  file=sys.stderr)
            return 1
        return code or int(bool(left))
    finally:
        shutil.rmtree(root, ignore_errors=True)


def parser() -> argparse.ArgumentParser:
    result = argparse.ArgumentParser(description=__doc__)
    result.add_argument("tier", choices=("smoke", "affected", "full"))
    result.add_argument("--manifest", type=Path, default=DEFAULT_MANIFEST)
    result.add_argument("--base", default="main")
    result.add_argument("--head", default="HEAD")
    result.add_argument("--include-working-tree", action="store_true")
    result.add_argument("--changed-file", action="append", default=[])
    for platform, record in SIMULATOR_ID_FILES.items():
        result.add_argument(f"--{platform}-sim-id", help=f"this worktree's simulator UDID ({record})")
    result.add_argument("--output-dir", type=Path, default=REPO_ROOT / "build" / "native-test-matrix")
    result.add_argument("--format", choices=("text", "json"), default="text")
    result.add_argument("--run", action="store_true", help="execute one explicitly selected lane")
    result.add_argument("--lane", help="lane to execute; required with --run")
    result.add_argument(
        "--allow-simulator",
        action="store_true",
        help="confirm the caller owns the one-simulator lease for a simulator-hosted lane",
    )
    return result


def main(argv: list[str] | None = None) -> int:
    args = parser().parse_args(argv)
    try:
        manifest = load_manifest(args.manifest)
        if args.tier == "affected":
            paths = sorted(set(args.changed_file)) if args.changed_file else changed_paths(
                REPO_ROOT, args.base, args.head, args.include_working_tree
            )
            names = affected_lanes(manifest, paths)
        else:
            paths = []
            names = list(manifest["tiers"][args.tier])
        output_dir = args.output_dir.resolve()
        simulator_ids = {platform: getattr(args, f"{platform}_sim_id") for platform in SIMULATOR_ID_FILES}
        entries = [
            render_lane(
                name,
                manifest["lanes"][name],
                output_dir=output_dir,
                simulator_ids=simulator_ids,
            )
            for name in names
        ]

        if args.run:
            if not args.lane:
                raise MatrixError("--run requires exactly one --lane")
            entry = next((item for item in entries if item["name"] == args.lane), None)
            if entry is None:
                raise MatrixError(f"lane {args.lane!r} is not selected by the {args.tier} tier")
            if entry["status"] != "ready":
                raise MatrixError(f"lane {args.lane} is planned, not executable: {entry['reason']}")
            if not entry["executable"]:
                raise MatrixError(f"lane {args.lane} is blocked: {entry['reason']}")
            if entry.get("simulator") and not args.allow_simulator:
                raise MatrixError("simulator lane requires --allow-simulator after acquiring the lease")
            if entry.get("simulator"):
                simulator_id = simulator_ids[entry["simulator"]]
                assert simulator_id is not None
                require_worktree_simulator(entry["simulator"], simulator_id)
            output_dir.mkdir(parents=True, exist_ok=True)
            if manifest["lanes"][args.lane].get("private_download_root"):
                return run_with_download_root(entry["command"], output_dir / args.lane)
            return run_command(entry["command"])

        payload = {"tier": args.tier, "changed_paths": paths, "lanes": entries}
        if args.format == "json":
            print(json.dumps(payload, indent=2, sort_keys=True))
        else:
            print(f"native-test-matrix: tier={args.tier} lanes={len(entries)}")
            if paths:
                print("changed paths:")
                for path in paths:
                    print(f"  - {path}")
            for entry in entries:
                suffix = f" [{entry['kind']}]"
                if entry["status"] == "planned":
                    print(f"- {entry['name']}{suffix}: PLANNED - {entry['reason']}")
                elif entry["executable"]:
                    print(f"- {entry['name']}{suffix}: {shlex.join(entry['command'])}")
                else:
                    print(f"- {entry['name']}{suffix}: BLOCKED - {entry['reason']}")
        return 0
    except MatrixError as error:
        print(f"native-test-matrix: ERROR: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
