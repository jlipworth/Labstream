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
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
import affected_suites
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
# Above this share of a lane's suites, the early check names the full lane instead.
TOO_MANY = 0.5
# This lane command boots this worktree's simulator itself, after its build.
BOOTS_ITS_SIMULATOR = "scripts/fixture-simulator-check.py"
# Questions to the simulators and result bundles can hang while the caller holds the Xcode lease.
QUERY_LIMIT = 120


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


def require_worktree_simulator(platform: str, supplied_udid: str, repo: Path = REPO_ROOT,
                               *, must_be_booted: bool = True) -> None:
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

    try:
        result = subprocess.run(
            ["xcrun", "simctl", "list", "devices", "--json"], text=True, capture_output=True, timeout=QUERY_LIMIT
        )
    except subprocess.TimeoutExpired as error:
        raise MatrixError(f"simctl did not list the simulators within {QUERY_LIMIT} seconds") from error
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
    if must_be_booted and matches[0].get("state") != "Booted":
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


def early_check(manifest: dict[str, Any], names: list[str], changed: list[str], sources: dict[str, str],
                changes: dict[str, affected_suites.Change], simulator_ids: dict[str, str | None]) -> dict[str, Any]:
    """The hosted suites that use the changed code, to run before the full lanes in the plan."""
    hosted = [name for name in names if manifest["lanes"][name]["kind"] == "hosted"
              and manifest["lanes"][name].get("status", "ready") == "ready"]
    # The Mac lane goes first, because it needs no simulator. The others add only what it didn't pick.
    hosted.sort(key=lambda name: manifest["lanes"][name].get("simulator") is not None)
    runs, covered, reached, unclear = [], set(), set(), set()
    untraced = {path for path in changed if path not in changes and not path.startswith("PMSKit/Tests/")
                and set(affected_lanes(manifest, [path])) & set(hosted)}
    for name in hosted:
        lane = manifest["lanes"][name]
        mine = lane_sources(manifest, name, sources)
        paths = lane_sources(manifest, name, changes)
        found = affected_suites.select(mine, paths, lane_platform(lane))
        reached |= found.reached
        unclear |= found.unclear
        skipped = lane_suites(lane, "-skip-testing:")
        suites = [suite for suite in found.suites if suite not in covered | skipped]
        covered.update(found.suites)
        if not suites:
            continue
        run = {"lane": name, "suites": suites, "total": len(found.available - skipped)}
        run["too_many"] = len(suites) > run["total"] * TOO_MANY
        if not run["too_many"]:
            simulator = lane.get("simulator")
            run["command"] = [
                "scripts/native-test-matrix.py", "full", "--run", "--lane", name,
                *([f"--{simulator}-sim-id", simulator_ids.get(simulator) or f"<required:{simulator}-sim-id>",
                   "--allow-simulator"] if simulator else []),
                *(part for suite in suites for part in ("--suite", suite)),
            ]
        runs.append(run)
    return {"runs": runs, "no_suite": sorted(untraced | unclear - reached),
            "partly_traced": sorted(unclear & reached), "full_lanes": hosted}


def print_early_check(check: dict[str, Any]) -> None:
    full = ", ".join(check["full_lanes"])
    if not full:
        return
    print("early check (can miss a suite, so the full lanes above still have to run):")
    for run in check["runs"]:
        count = f"{len(run['suites'])} of {run['total']} suites for the changed code"
        if run["too_many"]:
            print(f"- {run['lane']}: {count}. Too many to pick from, so run {run['lane']} in full.")
        else:
            print(f"- {run['lane']}: {count}: {shlex.join(run['command'])}")
    if not check["runs"]:
        print(f"- no hosted suite was found for this change. Run in full: {full}")
    for path in check["no_suite"]:
        print(f"- no suite found, only the full lanes cover it: {path}")
    for path in check["partly_traced"]:
        print(f"- only partly traced, so suites may be missing: {path}")


def lane_platform(lane: dict[str, Any]) -> str:
    destination = lane["command"][lane["command"].index("-destination") + 1]
    return re.search(r"platform=(\w+)", destination)[1]


def lane_target(lane: dict[str, Any]) -> str:
    """Each hosted test plan has the name of its one hosted target."""
    return lane["command"][lane["command"].index("-testPlan") + 1]


def lane_suites(lane: dict[str, Any], flag: str) -> set[str]:
    return {part.split("/", 1)[1] for part in lane["command"] if part.startswith(flag) and "/" in part}


def lane_sources(manifest: dict[str, Any], name: str, sources: dict[str, Any]) -> dict[str, Any]:
    """The files that a hosted lane compiles."""
    project = (REPO_ROOT / "Labstream.xcodeproj/project.pbxproj").read_text()
    excluded = affected_suites.excluded_tests(project, lane_target(manifest["lanes"][name]))
    return {path: source for path, source in sources.items()
            if path not in excluded and name in affected_lanes(manifest, [path])}


def only_suites(manifest: dict[str, Any], name: str, command: list[str], wanted: list[str],
                results: Path) -> list[str]:
    """Narrow a hosted lane's command to these suites, after checking that its target has them."""
    lane = manifest["lanes"][name]
    if lane["kind"] != "hosted":
        raise MatrixError(f"--suite needs a hosted lane, not {name}")
    platform = lane_platform(lane)
    sources = lane_sources(manifest, name, affected_suites.read_sources(REPO_ROOT))
    code = {path: affected_suites.compiled(text, platform) for path, text in sources.items()}
    available = affected_suites.suites(code).keys() - lane_suites(lane, "-skip-testing:")
    if missing := sorted(set(wanted) - available):
        raise MatrixError(f"{name} has no such suite: {', '.join(missing)}")
    target = lane_target(lane)
    command = [part for part in command if part != f"-only-testing:{target}"]
    at = command.index("-collect-test-diagnostics")
    return [*command[:at], "-resultBundlePath", str(results),
            *(f"-only-testing:{target}/{suite}" for suite in wanted), *command[at:]]


def check_suites_ran(results: Path, wanted: list[str]) -> int:
    """Fail unless a test passed in every suite. xcodebuild also succeeds when a filter matches nothing."""
    try:
        export = subprocess.run(["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", str(results)],
                                capture_output=True, text=True, timeout=QUERY_LIMIT)
    except subprocess.TimeoutExpired:
        print(f"native-test-matrix: cannot read the test results within {QUERY_LIMIT} seconds", file=sys.stderr)
        return 1
    if export.returncode:
        print(f"native-test-matrix: cannot read the test results: {export.stderr.strip()}", file=sys.stderr)
        return 1
    passed, pending = set(), json.loads(export.stdout)["testNodes"]
    while pending:
        node = pending.pop()
        pending.extend(node.get("children", []))
        if node.get("nodeType") == "Test Case" and node.get("result") == "Passed":
            passed.add(node["nodeIdentifier"].split("/", 1)[0])
    if missing := sorted(set(wanted) - passed):
        print(f"native-test-matrix: no test passed in: {', '.join(missing)}", file=sys.stderr)
        return 1
    print(f"native-test-matrix: tests passed in all {len(set(wanted))} suites")
    return 0


def run_with_download_root(command: list[str], parent: Path, *, must_use: bool = True) -> int:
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
        if code == 0 and must_use and DOWNLOAD_ROOT_MARKER not in names:
            print("native-test-matrix: the tests did not use the download folder they were given",
                  file=sys.stderr)
            return 1
        return code or int(bool(left))
    finally:
        shutil.rmtree(root, ignore_errors=True)


def read_sources(args: argparse.Namespace) -> tuple[dict[str, str], dict[str, affected_suites.Change]]:
    """All sources, and what changed in them. A file named by hand counts as changed on every line."""
    try:
        if args.changed_file:
            sources = affected_suites.read_sources(REPO_ROOT)
            paths = {path.removeprefix("./") for path in args.changed_file}
            return sources, {path: affected_suites.Change(new=sources[path], new_lines=None)
                             for path in sorted(paths & sources.keys())}
        # The files on disk belong to HEAD, not to another commit named by --head.
        ids = [affected_suites.git(REPO_ROOT, "rev-parse", name) for name in ("HEAD", args.head)]
        head = None if args.include_working_tree and ids[0] == ids[1] else args.head
        return (affected_suites.read_sources(REPO_ROOT, head),
                affected_suites.read_changes(REPO_ROOT, args.base, head))
    except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
        raise MatrixError(f"cannot read the sources: {error}") from error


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
    result.add_argument("--suite", action="append", default=[],
                        help="with --run and a hosted lane, run only this suite (repeatable)")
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
        if args.suite and not args.run:
            raise MatrixError("--suite requires --run")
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
                require_worktree_simulator(entry["simulator"], simulator_id,
                                           must_be_booted=entry["command"][0] != BOOTS_ITS_SIMULATOR)
            command = entry["command"]
            results = output_dir / args.lane / "suites.xcresult"
            if args.suite:
                command = only_suites(manifest, args.lane, command, args.suite, results)
                shutil.rmtree(results, ignore_errors=True)  # xcodebuild doesn't replace an old one.
            output_dir.mkdir(parents=True, exist_ok=True)
            if manifest["lanes"][args.lane].get("private_download_root"):
                # A few suites may not include one that uses the folder.
                code = run_with_download_root(command, output_dir / args.lane, must_use=not args.suite)
            else:
                code = run_command(command)
            return code or (check_suites_ran(results, args.suite) if args.suite else 0)

        payload = {"tier": args.tier, "changed_paths": paths, "lanes": entries}
        if args.tier == "affected":
            payload["early_check"] = early_check(manifest, names, paths, *read_sources(args), simulator_ids)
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
            if args.tier == "affected":
                print_early_check(payload["early_check"])
        return 0
    except MatrixError as error:
        print(f"native-test-matrix: ERROR: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
