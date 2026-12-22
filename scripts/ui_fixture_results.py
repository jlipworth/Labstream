"""Check one exported XCTest result or summarize a complete server-free UI sweep."""
from collections import Counter, defaultdict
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


def cases(platform: str, folder: Path) -> dict[str, str]:
    pending = json.loads((folder / "tests.json").read_text())["testNodes"]
    found = {}
    while pending:
        node = pending.pop()
        pending.extend(node.get("children", []))
        if node.get("nodeType") != "Test Case":
            continue
        key = node["nodeIdentifier"]
        if key in found or node["result"] not in ("Passed", "Skipped"):
            raise SystemExit(f"Duplicate or unsuccessful test: {key}")
        found[key] = node["result"]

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
    return found


def check_lane(platform: str, folder: Path) -> None:
    summary = json.loads((folder / "summary.json").read_text())
    passed, skipped, failed = (summary[k] for k in ("passedTests", "skippedTests", "failedTests"))
    print(f"{platform}: {passed} passed, {skipped} skipped, {failed} failed")
    if summary["result"] != "Passed" or not passed or failed:
        raise SystemExit(1)

    results = cases(platform, folder)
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
    for platform in platforms:
        lane = folder / platform
        results = cases(platform, lane)
        if not results or (lane / "rc").read_text().strip() != "0":
            raise SystemExit(f"{platform}: incomplete fixture run")
        for key, status in results.items():
            by_case[key][platform] = status
    errors = []
    for key, results in sorted(by_case.items()):
        if "Passed" not in results.values():
            errors.append(f"{key} did not pass on any device")
    report = folder / "coverage.json"
    report.write_text(json.dumps({"verified": not errors, "byCase": by_case, "errors": errors},
                                 sort_keys=True, indent=2) + "\n")
    print(f"{len(by_case)} distinct UI tests. Coverage: {report}")
    if errors:
        raise SystemExit("\n".join(errors))


if __name__ == "__main__":
    if sys.argv[1] == "all":
        check_sweep(Path(sys.argv[2]), sys.argv[3:])
    else:
        check_lane(sys.argv[1], Path(sys.argv[2]))
