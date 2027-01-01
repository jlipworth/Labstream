"""Check one exported XCTest result or summarize a complete server-free UI sweep."""
from collections import Counter, defaultdict
from collections.abc import Iterable, Iterator
import json
from pathlib import Path
import re
import sys


def declared_cases(selected: dict[str, set[str]]) -> set[str]:
    """Inventory zero-argument XCTest methods, including extensions in other files."""
    owner = re.compile(r"^(?:@\w+\s+)*(?:final\s+)?(?:class|extension)\s+(\w+)")
    test = re.compile(r"^\s+(?:@\w+\s+)*func\s+(test\w+)\s*\(\s*\)")
    tests = set()
    for target, suites in selected.items():
        for source in Path(target).rglob("*.swift"):
            suite = None
            for line in source.read_text().splitlines():
                if decl := owner.match(line):
                    suite = decl[1]
                elif line.startswith("}"):
                    suite = None
                elif suite in suites and (method := test.match(line)):
                    tests.add(f"{suite}/{method[1]}()")
    return tests


def animation_timeouts(log: Path) -> Counter[str]:
    """XCTest can wait a minute for animations and still pass the test."""
    counts = Counter()
    if not log.is_file():
        return counts
    start = re.compile(r"Test Case '-\[(?:\w+\.)?(\w+) (test\w+)\]' started\b")
    timeout = re.compile(r"\s*t =\s+[\d.]+s\s+App animations complete notification not received\b")
    current = None
    # The UI lanes disable parallel XCTest execution. Reset on every case boundary
    # so a diagnostic outside a test cannot be assigned to the preceding case.
    with log.open(errors="replace") as lines:
        for line in lines:
            if line.startswith("Test Case "):
                match = start.match(line)
                current = f"{match[1]}/{match[2]}()" if match else None
            elif current and timeout.match(line):
                counts[current] += 1
    return counts


def test_cases(report: dict) -> Iterator[dict]:
    """Every test case in `xcresulttool get test-results tests` output."""
    pending = list(report["testNodes"])
    while pending:
        node = pending.pop()
        pending.extend(node.get("children", []))
        if node.get("nodeType") == "Test Case":
            yield node


def animation_warnings(log: Path, nodes: Iterable[dict]) -> dict[str, dict]:
    """The tests that waited a minute for animations, how often, and how long each test took."""
    seconds = {node.get("nodeIdentifier"): value for node in nodes
               if isinstance(value := node.get("durationInSeconds"), (float, int))}
    return {case: {"count": count, "testSeconds": seconds.get(case)} for case, count in animation_timeouts(log).items()}


def print_animation_warnings(platform: str, warnings: dict[str, dict]) -> None:
    for case, warning in warnings.items():
        count, seconds = warning["count"], warning["testSeconds"]
        unit = "time" if count == 1 else "times"
        duration = f" The test took {seconds:.1f}s." if seconds is not None else ""
        print(f"warning: {platform} {case} timed out {count} {unit} waiting for animations.{duration}",
              file=sys.stderr)


def cases(platform: str, folder: Path) -> tuple[dict[str, str], dict[str, dict]]:
    nodes = list(test_cases(json.loads((folder / "tests.json").read_text())))
    found = {}
    for node in nodes:
        key = node["nodeIdentifier"]
        if key in found or node["result"] not in ("Passed", "Skipped"):
            raise SystemExit(f"Duplicate or unsuccessful test: {key}")
        found[key] = node["result"]
    warnings = {case: warning for case, warning in animation_warnings(folder / "test.log", nodes).items() if case in found}

    # A missing extension can disappear from every export, including the summary counts.
    manifest = json.loads(Path("scripts/native-test-matrix.json").read_text())
    selected = defaultdict(set)
    for arg in manifest["lanes"][platform + "-ui-full"]["command"]:
        if arg.startswith("-only-testing:"):
            target, suite = arg.removeprefix("-only-testing:").split("/")
            selected[target].add(suite)
    expected = set().union(*selected.values())
    ran = {key.split("/", 1)[0] for key, status in found.items() if status == "Passed"}
    if expected != ran:
        raise SystemExit(f"{platform}: fixture suite mismatch. Missing {sorted(expected - ran)}, "
                         f"unexpected {sorted(ran - expected)}")
    declared = declared_cases(selected)
    if declared != found.keys():
        raise SystemExit(f"{platform}: fixture method mismatch. Missing {sorted(declared - found.keys())}, "
                         f"unexpected {sorted(found.keys() - declared)}")
    return found, warnings


def check_lane(platform: str, folder: Path) -> None:
    summary = json.loads((folder / "summary.json").read_text())
    passed, skipped, failed = (summary[k] for k in ("passedTests", "skippedTests", "failedTests"))
    print(f"{platform}: {passed} passed, {skipped} skipped, {failed} failed")
    if summary["result"] != "Passed" or not passed or failed:
        raise SystemExit(1)

    results, warnings = cases(platform, folder)
    print_animation_warnings(platform, warnings)
    counts = Counter(results.values())
    if counts["Passed"] != passed or counts["Skipped"] != skipped:
        raise SystemExit(f"{platform}: test counts do not match the XCTest summary")

    images = folder.glob("*.png") if platform == "visionos" else (folder / "screens").iterdir()
    if not any(p.suffix.lower() in {".png", ".jpg", ".jpeg", ".heic"} and p.stat().st_size for p in images):
        raise SystemExit("No fixture screenshots captured")


def check_sweep(folder: Path, platforms: list[str]) -> None:
    # A size-based skip is useful coverage only when another device exercises the method.
    if not platforms:
        raise SystemExit("No fixture platforms supplied")
    by_case = defaultdict(dict)
    timeouts = {}
    for platform in platforms:
        lane = folder / platform
        results, warnings = cases(platform, lane)
        if warnings:
            timeouts[platform] = warnings
        if not results or (lane / "rc").read_text().strip() != "0":
            raise SystemExit(f"{platform}: incomplete fixture run")
        for key, status in results.items():
            by_case[key][platform] = status
    errors = []
    for key, results in sorted(by_case.items()):
        if "Passed" not in results.values():
            errors.append(f"{key} did not pass on any device")
    report = folder / "coverage.json"
    report.write_text(json.dumps({"verified": not errors, "byCase": by_case, "errors": errors,
                                  "animationTimeouts": timeouts},
                                 sort_keys=True, indent=2) + "\n")
    print(f"{len(by_case)} distinct UI tests. Coverage: {report}")
    if errors:
        raise SystemExit("\n".join(errors))


if __name__ == "__main__":
    if sys.argv[1] == "all":
        check_sweep(Path(sys.argv[2]), sys.argv[3:])
    else:
        check_lane(sys.argv[1], Path(sys.argv[2]))
