#!/usr/bin/env bash
set -euo pipefail

repo_root=$(git rev-parse --show-toplevel 2>/dev/null) || { printf 'ERROR: not inside a git repository\n' >&2; exit 1; }
cd "$repo_root"

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

require_file() {
  local path="$1"
  [[ -f "$path" ]] || fail "required file is missing: $path"
}

tracked_file() {
  git ls-files --error-unmatch -- "$1" >/dev/null 2>&1
}

require_file README.md
require_file docs/DEVELOPMENT.md
require_file Signing.xcconfig

printf '== git whitespace check ==\n'
has_unstaged_changes=false
has_staged_changes=false

if ! git diff --quiet; then
  has_unstaged_changes=true
fi

if ! git diff --cached --quiet; then
  has_staged_changes=true
fi

if [[ "$has_unstaged_changes" == true || "$has_staged_changes" == true ]]; then
  if [[ "$has_unstaged_changes" == true ]]; then
    printf 'Working tree has unstaged changes; checking whitespace in unstaged diff.\n'
    git diff --check
  fi

  if [[ "$has_staged_changes" == true ]]; then
    printf 'Index has staged changes; checking whitespace in staged diff.\n'
    git diff --cached --check
  fi
elif git rev-parse --verify HEAD^ >/dev/null 2>&1; then
  printf 'No local staged or unstaged changes; checking whitespace in HEAD against parent.\n'
  git diff --check HEAD^ HEAD
else
  printf 'No parent commit available; checking default git diff whitespace.\n'
  git diff --check
fi

check_pbxproj_churn() {
  local label="$1"
  shift
  local diff_output
  diff_output=$(git diff --unified=0 "$@" -- Labstream.xcodeproj/project.pbxproj)
  [[ -n "$diff_output" ]] || return 0

  # New Swift/resources under the synchronized Labstream root are discovered by
  # Xcode without PBXFileReference/PBXBuildFile churn. Keep allowing project
  # build-setting/version edits, but stop accidental file-reference/build-phase
  # noise before it reaches CI or review.
  #
  # SDK framework linkage cannot be inferred from a synchronized group, so allow the
  # specific frameworks the project intentionally links (AVKit for the tvOS target) the
  # same way PMSKit's local-package link is allowed. Keep this an explicit list — a
  # blanket *.framework exemption would let unrelated framework churn through the guard.
  local pbx_churn
  pbx_churn=$(printf '%s\n' "$diff_output" \
    | grep -E '^[+-].*(isa = PBX(BuildFile|FileReference)|/\* (Begin|End) PBX(BuildFile|FileReference) section \*/|/\* .* in (Sources|Resources) \*/)' \
    | grep -Ev 'Labstream(Mobile|TV)?\.app|Labstream(Mac|TV|Vision)?(UI)?Tests\.xctest|PMSKit in Frameworks|AVKit\.framework in Frameworks|AVKit\.framework \*/ = \{isa = PBXFileReference' || true)
  if [[ -n "$pbx_churn" ]]; then
    printf '%s\n' "$pbx_churn" >&2
    fail "unexpected project.pbxproj file-reference/build-file churn in $label; synchronized groups should pick up new Swift/resource files without pbxproj edits"
  fi
}

printf '== Xcode project churn guard ==\n'
if [[ "$has_unstaged_changes" == true ]]; then
  check_pbxproj_churn "unstaged diff"
fi
if [[ "$has_staged_changes" == true ]]; then
  check_pbxproj_churn "staged diff" --cached
elif [[ "$has_unstaged_changes" != true ]] && git rev-parse --verify HEAD^ >/dev/null 2>&1; then
  check_pbxproj_churn "HEAD against parent" HEAD^ HEAD
fi



printf '== Download lifecycle writes go through the reducer ==\n'
# P3a: production code changes a download's status only through lifecycle events. Legacy status
# setters survive as DEBUG test fixtures, marked `P3a-legacy-fixture`.
if git grep -n -E 'setAttemptStatus\(|\.submitStatus\(for:|\.setStatus\((for|ratingKey):' -- 'Labstream/*.swift'; then
  fail "download status written outside the lifecycle reducer; submit a DownloadLifecycleEvent instead"
fi
# Any `<name>.status = ` in the downloads capability (no `\b`: BSD/macOS git grep -E lacks it).
if git grep -n -E '[A-Za-z_][A-Za-z0-9_]*\.status = ' -- 'Labstream/Capabilities/Downloads/*.swift' | grep -v 'P3a-legacy-fixture'; then
  fail "direct download row status assignment; submit a DownloadLifecycleEvent instead"
fi
# Lifecycle is assigned only from a reducer result (`next.lifecycle`) or the legacy decode bridge.
if git grep -n -E '\.lifecycle = ' -- 'Labstream/*.swift' \
    | grep -v -E '\.lifecycle = (next\.lifecycle|Self\.legacyLifecycle\()' | grep -v 'P3a-legacy-fixture'; then
  fail "download lifecycle assigned outside the reducer; submit a DownloadLifecycleEvent instead"
fi

# Single-pass Python hygiene scanner over `git ls-files -z`:
# - signing/credential artifact tracking guard
# - stale bundle IDs across all tracked text files
# - built-in & runtime-injected extra forbidden strings (secrets never echoed)
# - one-way SHA-256 fingerprints for scrubbed host/IP and Apple Team/cert IDs
# - archive-doc machine-local path and private-LAN IP guard
python3 - <<'PY'
from __future__ import annotations

import fnmatch
import hashlib
import os
import re
import subprocess
import sys
from pathlib import Path


def fail(message: str) -> None:
    print(f"ERROR: {message}", file=sys.stderr)
    raise SystemExit(1)


tracked_raw = subprocess.check_output(["git", "ls-files", "-z"])
tracked = [p.decode("utf-8", "surrogateescape") for p in tracked_raw.split(b"\0") if p]
tracked_set = set(tracked)

if "Signing.local.xcconfig" in tracked_set:
    fail("Signing.local.xcconfig must not be tracked")

for path in tracked:
    if path == "Signing.xcconfig":
        continue
    if any(
        fnmatch.fnmatch(path, pat)
        for pat in ("*.local.xcconfig", "Signing.*.xcconfig", "*.mobileprovision", "*.p12", "*.cer")
    ):
        fail(f"tracked signing credential/profile artifact: {path}")

local_forbidden_file = "scripts/ci-hygiene.local"
if local_forbidden_file in tracked_set:
    fail(f"{local_forbidden_file} is tracked by git — it must stay untracked (it may contain sensitive strings)")

# Generic token markers — patterns, not secrets.
builtin_forbidden = [
    "X-Plex-Token:",
    "PLEX_TOKEN=",
]

extra_forbidden: list[str] = []


def append_forbidden_lines(text: str) -> None:
    for raw in text.splitlines():
        line = raw.rstrip("\r")
        if not line or line.startswith("#"):
            continue
        extra_forbidden.append(line)


if Path(local_forbidden_file).is_file():
    append_forbidden_lines(Path(local_forbidden_file).read_text(encoding="utf-8", errors="replace"))

extra_file_env = os.environ.get("CI_EXTRA_FORBIDDEN_FILE", "")
if extra_file_env:
    extra_path = Path(extra_file_env)
    if not extra_path.is_file():
        fail(f"CI_EXTRA_FORBIDDEN_FILE points to a missing file: {extra_file_env}")
    append_forbidden_lines(extra_path.read_text(encoding="utf-8", errors="replace"))

extra_inline_env = os.environ.get("CI_EXTRA_FORBIDDEN", "")
if extra_inline_env:
    append_forbidden_lines(extra_inline_env)

# Construct stale bundle IDs indirectly so this script does not match itself.
stale_bundle_ids = [
    "com.personal." + "Labstream",
    "com." + "jlip" + "worth.Labstream",
]

# One-way SHA-256 fingerprints of scrubbed server identity (host/IP) and signing IDs.
forbidden_host_digests = {
    "ab73d7c622719b37d8ea581bff9feccc782de51f8dcc39552d61de82a55e026d",
    "0ce6409dfa31d2f8f686f103b17c0174774da6d763e7f83dc26462fd1b6f2574",
}
forbidden_id_digests = {
    "e8ca5e1278c94c76b351af689f194cd28094ecd15bbb8ea4d055a4579bfa2dfe",
    "047834168b9826ba6e2c297e12de4082820a8126ca50e15bb29f1c1e3543bc86",
}

host_ip_re = re.compile(r"([a-z0-9-]+\.)+[a-z]{2,}|([0-9]{1,3}\.){3}[0-9]{1,3}", re.IGNORECASE)
signing_id_re = re.compile(r"[A-Za-z0-9]{10}")
archive_leak_re = re.compile(
    r"/Users/[A-Za-z0-9._-]+|/home/[A-Za-z0-9._-]+|/private/var/folders"
    r"|\b10\.([0-9]{1,3}\.){2}[0-9]{1,3}\b"
    r"|\b192\.168\.[0-9]{1,3}\.[0-9]{1,3}\b"
    r"|\b172\.(1[6-9]|2[0-9]|3[0-1])\.[0-9]{1,3}\.[0-9]{1,3}\b"
)

stale_hits: dict[str, list[str]] = {s: [] for s in stale_bundle_ids}
builtin_hits: dict[str, list[str]] = {s: [] for s in builtin_forbidden}
extra_hits: list[list[str]] = [[] for _ in extra_forbidden]
archive_hits: list[str] = []
seen_host_tokens: set[str] = set()
seen_id_tokens: set[str] = set()
host_digest_hit = False
id_digest_hit = False

for path in tracked:
    file_path = Path(path)
    if not file_path.is_file() or file_path.is_symlink():
        continue
    try:
        raw = file_path.read_bytes()
    except OSError:
        continue
    # Match `git grep -I` binary file heuristic.
    if b"\x00" in raw[:8192]:
        continue
    text = raw.decode("utf-8", errors="replace")

    for stale in stale_bundle_ids:
        if stale in text:
            for lineno, line in enumerate(text.splitlines(), 1):
                if stale in line:
                    stale_hits[stale].append(f"{path}:{lineno}:{line}")

    is_archive = path.startswith("docs/archive/")
    if is_archive:
        for lineno, line in enumerate(text.splitlines(), 1):
            if archive_leak_re.search(line) and "/Users/AuthenticateByName" not in line:
                archive_hits.append(f"{path}:{lineno}:{line}")

    # Intentional guardrail/historical mentions are allowed in these files.
    if path in (".gitignore", "scripts/ci-hygiene.sh") or is_archive:
        continue

    for marker in builtin_forbidden:
        if marker in text:
            for lineno, line in enumerate(text.splitlines(), 1):
                if marker in line:
                    builtin_hits[marker].append(f"{path}:{lineno}:{line}")

    for idx, secret in enumerate(extra_forbidden):
        if secret in text:
            extra_hits[idx].append(path)

    if not host_digest_hit:
        for match in host_ip_re.finditer(text):
            token = match.group(0).lower()
            if token not in seen_host_tokens:
                seen_host_tokens.add(token)
                if hashlib.sha256(token.encode("utf-8")).hexdigest() in forbidden_host_digests:
                    host_digest_hit = True
                    break

    if not id_digest_hit:
        for match in signing_id_re.finditer(text):
            token = match.group(0).lower()
            if token not in seen_id_tokens:
                seen_id_tokens.add(token)
                if hashlib.sha256(token.encode("utf-8")).hexdigest() in forbidden_id_digests:
                    id_digest_hit = True
                    break

for stale, lines in stale_hits.items():
    if lines:
        print("\n".join(lines))
        fail(f"stale bundle identifier {stale} found")

for marker, lines in builtin_hits.items():
    if lines:
        print("\n".join(lines))
        fail(f"forbidden string found: {marker}")

for idx, paths in enumerate(extra_hits, 1):
    if paths:
        print("\n".join(paths))
        fail(f"extra forbidden string #{idx} found (value redacted; offending files listed above)")

if host_digest_hit:
    fail("reintroduced a scrubbed server hostname/IP (matched a forbidden fingerprint)")

if id_digest_hit:
    fail("reintroduced a scrubbed Apple Team ID / signing cert id (matched a forbidden fingerprint)")

if archive_hits:
    print("\n".join(archive_hits))
    fail("public archive docs contain machine-local paths or private-LAN IP examples; scrub to placeholders such as /path/to/labstream or 192.0.2.10")
PY

if [[ -f pyproject.toml && -d scripts/tests ]]; then
  printf '== Python tooling tests ==\n'
  python3 - <<'PY'
from __future__ import annotations

import collections
import concurrent.futures
import json
import os
import queue
import subprocess
import sys
import unittest
from pathlib import Path

TESTS_DIR = Path("scripts/tests").resolve()
sys.path.insert(0, str(TESTS_DIR))

WORKER_CODE = r"""
import io, json, os, sys, time, unittest

tests_dir = sys.argv[1]
result_fd = int(sys.argv[2])
sys.path.insert(0, tests_dir)
result_out = os.fdopen(result_fd, "w", encoding="utf-8", buffering=1)
loader = unittest.TestLoader()
base_cwd = os.getcwd()

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    test_ids = json.loads(raw)
    t0 = time.monotonic()
    buf = io.StringIO()
    suite = unittest.TestSuite()
    load_error = None
    try:
        for test_id in test_ids:
            suite.addTests(loader.loadTestsFromName(test_id))
    except Exception as exc:
        load_error = repr(exc)
    if load_error is not None:
        payload = {
            "ids": test_ids,
            "ran": 0,
            "ok": False,
            "elapsed": time.monotonic() - t0,
            "output": f"Failed to load {test_ids}: {load_error}\n",
        }
    else:
        runner = unittest.TextTestRunner(stream=buf, verbosity=2)
        res = runner.run(suite)
        os.chdir(base_cwd)
        payload = {
            "ids": test_ids,
            "ran": res.testsRun,
            "ok": res.wasSuccessful(),
            "elapsed": time.monotonic() - t0,
            "output": buf.getvalue(),
        }
    result_out.write(json.dumps(payload) + "\n")
    result_out.flush()
"""


def iter_cases(suite: unittest.TestSuite):
    for item in suite:
        if isinstance(item, unittest.TestSuite):
            yield from iter_cases(item)
        else:
            yield item


discovered = unittest.TestLoader().discover(str(TESTS_DIR))
cases = list(iter_cases(discovered))
if not cases:
    print("ERROR: no Python tests discovered under scripts/tests", file=sys.stderr)
    raise SystemExit(1)

class_groups: dict[type, list[str]] = collections.OrderedDict()
units: list[tuple[str, list[str]]] = []
discovery_errors: list[tuple[str, str]] = []

for case in cases:
    cls = case.__class__
    if cls.__name__ == "_FailedTest":
        buf_runner_out = []
        res = unittest.TestResult()
        case.run(res)
        for _, tb in res.errors + res.failures:
            buf_runner_out.append(tb)
        discovery_errors.append((case.id(), "\n".join(buf_runner_out)))
        continue
    has_class_fixture = (
        cls.setUpClass is not unittest.TestCase.setUpClass
        or cls.tearDownClass is not unittest.TestCase.tearDownClass
    )
    if has_class_fixture:
        class_groups.setdefault(cls, []).append(case.id())
    else:
        units.append((cls.__module__, [case.id()]))

for cls, ids in class_groups.items():
    units.append((cls.__module__, ids))

if discovery_errors:
    for test_id, tb in discovery_errors:
        print(f"ERROR loading {test_id}:\n{tb}", file=sys.stderr)
    raise SystemExit(1)

# Interleave units round-robin by module so slow tests in any single module start immediately.
by_module: dict[str, collections.deque[tuple[str, list[str]]]] = collections.OrderedDict()
for mod, ids in units:
    by_module.setdefault(mod, collections.deque()).append((mod, ids))

work_queue: queue.Queue[tuple[str, list[str]]] = queue.Queue()
while by_module:
    for mod in list(by_module.keys()):
        work_queue.put(by_module[mod].popleft())
        if not by_module[mod]:
            del by_module[mod]

env = os.environ.copy()
existing_pp = env.get("PYTHONPATH", "")
env["PYTHONPATH"] = f"{TESTS_DIR}{os.pathsep}{existing_pp}" if existing_pp else str(TESTS_DIR)

workers = min(len(units), max(1, min(12, os.cpu_count() or 4)))


def worker_loop() -> list[tuple[str, dict]]:
    r_fd, w_fd = os.pipe()
    proc = subprocess.Popen(
        [sys.executable, "-c", WORKER_CODE, str(TESTS_DIR), str(w_fd)],
        stdin=subprocess.PIPE,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
        pass_fds=(w_fd,),
        env=env,
    )
    os.close(w_fd)
    records: list[tuple[str, dict]] = []
    try:
        with os.fdopen(r_fd, "r", encoding="utf-8") as result_in:
            assert proc.stdin is not None
            while True:
                try:
                    mod, ids = work_queue.get_nowait()
                except queue.Empty:
                    break
                proc.stdin.write(json.dumps(ids) + "\n")
                proc.stdin.flush()
                line = result_in.readline()
                if not line:
                    err = proc.stderr.read() if proc.stderr else ""
                    records.append((
                        mod,
                        {
                            "ids": ids,
                            "ran": 0,
                            "ok": False,
                            "elapsed": 0.0,
                            "output": f"Worker exited unexpectedly while running {ids}:\n{err}",
                        },
                    ))
                    break
                records.append((mod, json.loads(line)))
            proc.stdin.close()
    finally:
        stderr_tail = proc.stderr.read() if proc.stderr else ""
        rc = proc.wait()
        if rc != 0 and all(r["ok"] for _, r in records):
            records.append((
                "<worker>",
                {
                    "ids": ["<worker>"],
                    "ran": 0,
                    "ok": False,
                    "elapsed": 0.0,
                    "output": f"Worker exited with code {rc}:\n{stderr_tail}",
                },
            ))
    return records


all_records: list[tuple[str, dict]] = []
with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
    futures = [pool.submit(worker_loop) for _ in range(workers)]
    for fut in futures:
        all_records.extend(fut.result())

per_mod_count: dict[str, int] = collections.defaultdict(int)
per_mod_elapsed: dict[str, float] = collections.defaultdict(float)
failures: list[tuple[str, dict]] = []
total_tests = 0

for mod, rec in all_records:
    per_mod_count[mod] += rec["ran"]
    per_mod_elapsed[mod] += rec["elapsed"]
    total_tests += rec["ran"]
    if not rec["ok"]:
        failures.append((mod, rec))

for mod in sorted(per_mod_count):
    print(f"ok   {mod} ({per_mod_count[mod]} tests, {per_mod_elapsed[mod]:.2f}s cpu)")

if failures:
    for mod, rec in failures:
        print(f"\n--- FAIL {mod}: {', '.join(rec['ids'])} ---", file=sys.stderr)
        print(rec["output"], file=sys.stderr)
    raise SystemExit(1)

if total_tests != len(cases):
    print(f"ERROR: expected {len(cases)} tests, ran {total_tests}", file=sys.stderr)
    raise SystemExit(1)

print(f"Python tooling tests: {total_tests} tests across {len(per_mod_count)} modules ok ({workers} workers)")
PY
fi

# Gated on mkdocs.yml so the tooling tests' minimal sandbox repos (which exercise the
# earlier guards' success paths) don't fail here; the real repo always has it.
if [[ -f mkdocs.yml ]]; then
  if ! command -v uv >/dev/null 2>&1; then
    fail "uv is required to build published docs with mkdocs; install uv or run outside this hygiene gate"
  fi
  printf '== Published documentation ==\n'
  [[ -f requirements.txt ]] || fail "mkdocs.yml present but requirements.txt missing; docs build cannot run"
  uv run --with-requirements requirements.txt mkdocs build --strict
  # labstream.app publishes the same PRIVACY.md, SUPPORT.md and CREDITS.md; these copies must name it
  # canonical (front matter in docs/privacy.md, docs/support.md and docs/credits.md, applied by
  # scripts/mkdocs_canonical_hook.py).
  for page in privacy support credits; do
    grep -qF "<link rel=\"canonical\" href=\"https://labstream.app/$page/\">" "site/$page/index.html" \
      || fail "site/$page/index.html is missing its https://labstream.app/$page/ canonical tag"
  done
  python3 scripts/check-doc-links.py --site-dir site
  python3 scripts/check-docs-mermaid.py
fi

echo "ci-hygiene: ok"
