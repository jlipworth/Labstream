import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "scripts" / "check-tla-specs.sh"
SPECS = REPO / "specs"
sys.path.insert(0, str(REPO / "scripts"))
import tla_configs  # noqa: E402


class TlaSpecRunnerTests(unittest.TestCase):
    """Config selection and the no-Java failure. Neither needs a JDK."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / "Model.tla").write_text("---- MODULE Model ----\n====\n", encoding="utf-8")
        self.config("Small", "\\* SPEC: Model\n\\* EXPECT: pass\n")
        self.config("Deep-Large", "\\* SPEC: Model\n\\* EXPECT: pass\n\\* TIER: deep\n")

    def config(self, name: str, text: str) -> Path:
        path = self.root / f"{name}.cfg"
        path.write_text(text + "SPECIFICATION Spec\n", encoding="utf-8")
        return path

    def run_script(self, *args: str, **env: str) -> subprocess.CompletedProcess:
        clean = {key: value for key, value in os.environ.items() if not key.startswith("TLC_")}
        return subprocess.run(["bash", str(SCRIPT), *args], capture_output=True, text=True,
                              env={**clean, **env})

    def listed(self, *args: str, **env: str) -> list[str]:
        result = self.run_script("--list", *args, **env)
        self.assertEqual(result.returncode, 0, result.stderr)
        return [Path(line).name for line in result.stdout.splitlines()]

    def test_deep_configs_are_skipped_by_default(self):
        self.assertEqual(self.listed(str(self.root)), ["Small.cfg"])

    def test_deep_flag_and_environment_include_them(self):
        both = ["Deep-Large.cfg", "Small.cfg"]
        self.assertEqual(self.listed("--deep", str(self.root)), both)
        self.assertEqual(self.listed(str(self.root), TLC_TIER="deep"), both)

    def test_deep_only_selects_just_the_deep_configs(self):
        self.assertEqual(self.listed("--deep-only", str(self.root)), ["Deep-Large.cfg"])
        self.assertEqual(self.listed(str(self.root), TLC_TIER="deep-only"), ["Deep-Large.cfg"])

    def test_a_named_config_runs_whatever_its_tier(self):
        self.assertEqual(self.listed(str(self.root / "Deep-Large.cfg")), ["Deep-Large.cfg"])

    def test_naming_the_module_applies_the_tier(self):
        self.assertEqual(self.listed(str(self.root / "Model.tla")), ["Small.cfg"])

    def test_unknown_tier_values_are_errors(self):
        self.config("Odd", "\\* SPEC: Model\n\\* TIER: nightly\n")
        result = self.run_script("--list", str(self.root))
        self.assertEqual(result.returncode, 2)
        self.assertIn("unrecognized TIER header: nightly", result.stderr)
        result = self.run_script("--list", str(self.root / "Small.cfg"), TLC_TIER="nightly")
        self.assertEqual(result.returncode, 2)
        self.assertIn("unknown tier", result.stderr)

    def test_missing_java_fails_with_a_clear_message(self):
        result = self.run_script(str(self.root / "Small.cfg"), JAVA=str(self.root / "no-java"))
        self.assertEqual(result.returncode, 2)
        self.assertIn("TLC needs a JDK", result.stderr)
        self.assertIn("no spec was checked", result.stderr)
        self.assertNotIn("all checks passed", result.stdout)

    def test_a_java_that_does_not_run_fails_the_same_way(self):
        fake = self.root / "java"
        fake.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
        fake.chmod(0o755)
        result = self.run_script(str(self.root / "Small.cfg"), JAVA=str(fake))
        self.assertEqual(result.returncode, 2)
        self.assertIn("does not run", result.stderr)
        self.assertNotIn("all checks passed", result.stdout)


class TlaSpecLayoutTests(unittest.TestCase):
    """specs/<area>/<module>/ folders with shared modules in <area>/base/. No JDK needed."""

    FAKE_JAVA = r"""#!/bin/sh
# Stands in for java: records each call, passes SANY, and plays TLC from the config it is given.
# Directives are comment lines in the config (the runner's config copies keep them):
#   \* FAKE-OUT: <line>      print this line instead of the default liveness violation
#   \* FAKE-EXIT: <status>   exit status (default 13)
#   \* FAKE-FINISH: no       leave out the state count and the "Finished in" line
#   \* FAKE-VIOLATES: A B    a liveness violation when the PROPERTY list names A or B, else a pass
printf '%s|%s\n' "$PWD" "$*" >> "$FAKE_JAVA_LOG"
case "$*" in *tlc2.TLC*) ;; *) exit 0 ;; esac
config=""
previous=""
for argument in "$@"; do
  if [ "$previous" = "-config" ]; then config="$argument"; fi
  previous="$argument"
done
cp "$config" "$FAKE_JAVA_LOG.$(basename "$config")"
directive() { sed -n "s/^\\\\\* *$1: *//p" "$config"; }
status="$(directive FAKE-EXIT)"
violates="$(directive FAKE-VIOLATES)"
if [ -n "$(directive FAKE-OUT)" ]; then
  directive FAKE-OUT
elif [ -n "$violates" ]; then
  status=0
  for name in $violates; do
    if grep -v '^\\\*' "$config" | grep -Eq "(^| )$name( |\$)"; then status=13; fi
  done
  if [ "$status" = 13 ]; then echo "Error: Temporal properties were violated."
  else echo "Model checking completed. No error has been found."; fi
else
  echo "Error: Temporal properties were violated."
fi
if [ "$(directive FAKE-FINISH)" != no ]; then
  echo "10 states generated, 7 distinct states found, 0 states left on queue."
  echo "Finished in 00s at (2026-01-01 00:00:00)"
fi
exit "${status:-13}"
"""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.area = self.root / "specs" / "area"
        self.write("base/Shared.tla", "---- MODULE Shared ----\n====\n")
        self.write("base/Shared-Check.cfg", "\\* SPEC: Shared\n\\* EXPECT: pass\n")
        self.write("alpha/Alpha.tla", "---- MODULE Alpha ----\nEXTENDS Shared\n====\n")
        self.write("alpha/AlphaHelper.tla", "---- MODULE AlphaHelper ----\n====\n")
        self.write("alpha/Current-One.cfg", "\\* SPEC: Alpha\n\\* EXPECT: pass\n")
        self.write("alpha/Deep-One.cfg", "\\* SPEC: Alpha\n\\* EXPECT: pass\n\\* TIER: deep\n")
        self.write("alpha/AlphaHelper-Current-One.cfg", "\\* SPEC: AlphaHelper\n\\* EXPECT: pass\n")
        self.write("alpha/Projection-Alpha.cfg", "\\* SPEC: Shared\n\\* EXPECT: pass\n")
        self.write("beta/Beta.tla", "---- MODULE Beta ----\n====\n")
        self.write("beta/Current-One.cfg", "\\* SPEC: Beta\n\\* EXPECT: pass\n")

    def write(self, relative: str, text: str) -> Path:
        path = self.area / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        return path

    def run_script(self, *args: str, cwd: Path | None = None, **env: str) -> subprocess.CompletedProcess:
        clean = {key: value for key, value in os.environ.items() if not key.startswith("TLC_")}
        return subprocess.run(["bash", str(SCRIPT), *args], capture_output=True, text=True,
                              cwd=cwd, env={**clean, **env})

    def listed(self, *args: str, cwd: Path | None = None) -> list[str]:
        result = self.run_script("--list", *args, cwd=cwd)
        self.assertEqual(result.returncode, 0, result.stderr)
        return [Path(line).relative_to(self.area).as_posix() for line in result.stdout.splitlines()]

    def test_a_directory_is_searched_recursively(self):
        self.assertEqual(sorted(self.listed(str(self.root / "specs"))), [
            "alpha/AlphaHelper-Current-One.cfg", "alpha/Current-One.cfg", "alpha/Projection-Alpha.cfg",
            "base/Shared-Check.cfg", "beta/Current-One.cfg"])

    def test_a_module_folder_selects_only_its_configs(self):
        self.assertEqual(self.listed(str(self.area / "beta")), ["beta/Current-One.cfg"])
        self.assertEqual(self.listed("--deep-only", str(self.area / "alpha")), ["alpha/Deep-One.cfg"])

    def test_a_relative_path_works(self):
        self.assertEqual(self.listed("area/beta", cwd=self.root / "specs"), ["beta/Current-One.cfg"])
        self.assertEqual(self.listed("Current-One.cfg", cwd=self.area / "alpha"), ["alpha/Current-One.cfg"])

    def test_same_named_configs_in_two_folders_both_run(self):
        self.assertEqual(self.listed(str(self.area / "alpha" / "Current-One.cfg"),
                                     str(self.area / "beta" / "Current-One.cfg")),
                         ["alpha/Current-One.cfg", "beta/Current-One.cfg"])

    def test_naming_a_module_selects_the_configs_that_declare_it(self):
        self.assertEqual(self.listed(str(self.area / "alpha" / "Alpha.tla")), ["alpha/Current-One.cfg"])
        self.assertEqual(self.listed(str(self.area / "alpha" / "AlphaHelper.tla")),
                         ["alpha/AlphaHelper-Current-One.cfg"])

    def test_naming_a_shared_module_finds_its_configs_in_every_folder(self):
        self.assertEqual(self.listed(str(self.area / "base" / "Shared.tla")),
                         ["alpha/Projection-Alpha.cfg", "base/Shared-Check.cfg"])

    def test_a_missing_path_is_an_error(self):
        result = self.run_script("--list", str(self.area / "gamma"))
        self.assertEqual(result.returncode, 2)
        self.assertIn("no such spec, config or directory", result.stderr)

    def fake_run(self, *args: str) -> tuple[subprocess.CompletedProcess, list[str]]:
        fake = self.root / "java"
        fake.write_text(self.FAKE_JAVA, encoding="utf-8")
        fake.chmod(0o755)
        jar = self.root / "cache" / "tla2tools-v1.7.4.jar"
        jar.parent.mkdir(exist_ok=True)
        jar.write_bytes(b"")
        log = self.root / "java.log"
        log.unlink(missing_ok=True)
        # Pin the empty fixture jar so even fake runs exercise the real cache check.
        script = self.root / "scripts" / "check.sh"
        script.parent.mkdir(exist_ok=True)
        for helper in ("limit-test-run.py", "bounded_process.py", "xcode_lease.py"):
            shutil.copy(REPO / "scripts" / helper, script.parent)
        digest = hashlib.sha256(jar.read_bytes()).hexdigest()
        runner, pins = re.subn(r'^TLA_JAR_SHA256="[0-9a-f]{64}"$', f'TLA_JAR_SHA256="{digest}"',
                               SCRIPT.read_text(encoding="utf-8"), flags=re.MULTILINE)
        self.assertEqual(pins, 1)
        script.write_text(runner, encoding="utf-8")
        clean = {key: value for key, value in os.environ.items() if not key.startswith("TLC_")}
        result = subprocess.run(["bash", str(script), *args], capture_output=True, text=True,
                                env={**clean, "PATH": f"{self.root}{os.pathsep}{clean['PATH']}",
                                     "JAVA": str(fake), "FAKE_JAVA_LOG": str(log),
                                     "TLA_CACHE_DIR": str(jar.parent),
                                     "TLA_CONFIGS_PY": str(REPO / "scripts" / "tla_configs.py")})
        return result, (log.read_text(encoding="utf-8").splitlines() if log.exists() else [])

    def test_swift_tables_are_selected_verified_and_cached_independently(self):
        swift = self.root / "swift"
        swift.write_text("""#!/bin/sh
set -eu
out="${LABSTREAM_WRITE_PRESENTATION_TABLE_PATH:-${LABSTREAM_WRITE_REDUCER_TABLE_PATH:-}}"
echo "$*" >> "$FAKE_JAVA_LOG.swift"
printf 'fixture' > "$out"
""", encoding="utf-8")
        swift.chmod(0o755)
        calls = self.root / "java.log.swift"
        generated = self.root / "cache" / "generated"
        self.write("alpha/Current-One.cfg", "\\* SPEC: Alpha\n\\* EXPECT: pass\n"
                   "\\* FAKE-OUT: Model checking completed. No error has been found.\n\\* FAKE-EXIT: 0\n")
        for folder, name in [("status", "DownloadsPresentationTable"), ("base", "DownloadsReducerTable")]:
            with self.subTest(name=name):
                calls.unlink(missing_ok=True)
                module = self.write("alpha/Alpha.tla",
                                    f"---- MODULE Alpha ----\nEXTENDS Shared, {name}\n====\n")
                digest = self.root / "specs" / "downloads" / folder / f"{name}.sha256"
                digest.parent.mkdir(parents=True)
                digest.write_text(hashlib.sha256(b"fixture").hexdigest() + "\n")
                self.listed(str(module))
                self.assertFalse(calls.exists())
                result, java = self.fake_run(str(module))
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertTrue(any(f":{generated}" in line for line in java))
                self.assertEqual((generated / f"{name}.tla").read_bytes(), b"fixture")
                result, _ = self.fake_run(str(module))
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(len(calls.read_text().splitlines()), 1)
                calls.unlink()

                digest.write_text("0" * 64)
                result, _ = self.fake_run(str(module))
                self.assertEqual(result.returncode, 2)
                self.assertIn("SHA-256 mismatch", result.stderr)
                self.assertFalse((generated / f"{name}.tla").exists())
                calls.unlink()
                digest.unlink()
                result, _ = self.fake_run(str(module))
                self.assertEqual(result.returncode, 2)
                self.assertIn("missing digest", result.stderr)

    def test_mentioning_a_table_in_a_comment_needs_no_swift(self):
        module = self.write("alpha/Alpha.tla", r"""---- MODULE Alpha ----
(* EXTENDS DownloadsReducerTable *)
(* A commented-out instance (* even across lines *)
   Old == INSTANCE DownloadsPresentationTable *)
EXTENDS Shared \* , DownloadsPresentationTable
Note == "(* INSTANCE DownloadsReducerTable *)"
====
""")
        _, calls = self.fake_run(str(module))
        self.assertTrue(any("tla2sany.SANY" in line for line in calls))
        self.assertFalse(any("generated" in line for line in calls))

    def test_swift_tables_are_found_through_helpers_and_split_imports(self):
        module = self.write("alpha/Alpha.tla",
                            "---- MODULE Alpha ----\nEXTENDS AlphaHelper\n====\n")
        self.write("alpha/AlphaHelper.tla", "---- MODULE AlphaHelper ----\nEXTENDS Shared\n====\n")
        for name, clause in [
            ("DownloadsReducerTable", "EXTENDS Naturals, \\* generated below\n  DownloadsReducerTable"),
            ("DownloadsPresentationTable", "T == INSTANCE DownloadsPresentationTable"),
        ]:
            with self.subTest(name=name):
                self.write("base/Shared.tla", f"---- MODULE Shared ----\n{clause}\n====\n")
                result, _ = self.fake_run(str(module))
                self.assertEqual(result.returncode, 2)
                self.assertIn(f"missing digest for {name}.tla", result.stderr)

    def test_java_standard_modules_are_extracted_in_a_private_run_directory(self):
        # SANY and TLC both extract library files (e.g. TLC.tla) and remove them
        # on exit. Another checkout can otherwise lose a module while parsing.
        def run_directory():
            _, calls = self.fake_run(str(self.area / "alpha" / "Current-One.cfg"))
            paths = []
            for tool in ("tla2sany.SANY", "tlc2.TLC"):
                call = next(line for line in calls if tool in line)
                temp = re.search(r"-Djava\.io\.tmpdir=(.+?) -", call)
                self.assertIsNotNone(temp, call)
                paths.append(Path(temp.group(1)))
            self.assertEqual(paths[0], paths[1])
            self.assertTrue(paths[0].is_absolute())
            self.assertFalse(paths[0].exists(), "the runner must remove the directory on exit")
            return paths[0]

        self.assertNotEqual(run_directory(), run_directory())

    def test_runs_use_the_folder_and_the_shared_library_path(self):
        _, calls = self.fake_run(str(self.area / "alpha" / "Projection-Alpha.cfg"))
        base = self.area / "base"
        sany = [call for call in calls if "tla2sany.SANY" in call]
        self.assertEqual(len(sany), 1)
        self.assertTrue(sany[0].startswith(f"{base}|"), sany[0])
        self.assertNotIn("TLA-Library", sany[0])
        tlc = [call for call in calls if "tlc2.TLC" in call]
        self.assertEqual(len(tlc), 1)
        self.assertTrue(tlc[0].startswith(f"{self.area / 'alpha'}|"), tlc[0])
        self.assertIn(f"-DTLA-Library={base}", tlc[0])
        self.assertTrue(tlc[0].endswith("-config Projection-Alpha.cfg Shared.tla"), tlc[0])

    def test_a_module_folder_parses_with_the_shared_library_path(self):
        _, calls = self.fake_run(str(self.area / "alpha" / "Current-One.cfg"))
        sany = [call for call in calls if "tla2sany.SANY" in call]
        self.assertEqual(len(sany), 1)
        self.assertIn(f"-DTLA-Library={self.area / 'base'}", sany[0])
        self.assertTrue(sany[0].endswith("Alpha.tla"), sany[0])

    def test_a_temporal_violation_names_the_single_property(self):
        cfg = self.write("alpha/Finding-One.cfg",
                         "\\* SPEC: Alpha\n\\* EXPECT: violation TEMPORAL\nSPECIFICATION FairSpec\n"
                         "INVARIANT TypeOK\nPROPERTY Settles \\* the liveness property\nCHECK_DEADLOCK FALSE\n")
        result, _ = self.fake_run(str(cfg))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("[expect: violation TEMPORAL; got: TEMPORAL (Settles); 7 distinct;", result.stdout)

    # --- A result needs the exit status, the banner and a clean finish to agree (R3 item 4) ---

    def outcome(self, name: str, text: str) -> subprocess.CompletedProcess:
        result, _ = self.fake_run(str(self.write(f"alpha/{name}.cfg", "\\* SPEC: Alpha\n" + text)))
        return result

    def assert_failed(self, result: subprocess.CompletedProcess, why: str):
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("FAIL  tlc", result.stdout)
        self.assertIn(why, result.stdout)
        self.assertNotIn("all checks passed", result.stdout)

    def test_a_crash_after_the_expected_banner_is_a_failure(self):
        # The reviewer's scenario: the expected banner, then an out-of-memory kill.
        result = self.outcome("Finding-Crash", "\\* EXPECT: violation TEMPORAL\nPROPERTY Settles\n"
                              "\\* FAKE-OUT: Error: Temporal properties were violated.\n"
                              "\\* FAKE-OUT: java.lang.OutOfMemoryError: Java heap space\n"
                              "\\* FAKE-EXIT: 137\n\\* FAKE-FINISH: no\n")
        self.assert_failed(result, "got: TLC crashed (exit 137): java.lang.OutOfMemoryError")

    def test_a_crash_is_a_failure_even_with_a_violation_exit_status(self):
        result = self.outcome("Finding-Crash", "\\* EXPECT: violation Safe\nINVARIANT Safe\n"
                              "\\* FAKE-OUT: Error: Invariant Safe is violated.\n"
                              "\\* FAKE-OUT: Exception in thread \"main\" java.lang.StackOverflowError\n"
                              "\\* FAKE-EXIT: 12\n")
        self.assert_failed(result, "got: TLC crashed (exit 12)")

    def test_a_truncated_run_is_a_failure(self):
        result = self.outcome("Finding-Cut", "\\* EXPECT: violation TEMPORAL\nPROPERTY Settles\n"
                              "\\* FAKE-EXIT: 13\n\\* FAKE-FINISH: no\n")
        self.assert_failed(result, "got: TLC did not finish (exit 13)")

    def test_an_abnormal_exit_status_is_a_failure(self):
        for status in ("255", "1", "75", "150", "0"):
            result = self.outcome("Finding-Odd", "\\* EXPECT: violation TEMPORAL\nPROPERTY Settles\n"
                                  f"\\* FAKE-EXIT: {status}\n")
            self.assert_failed(result, "got: TLC ex")

    def test_the_exit_status_must_match_the_kind_of_banner(self):
        result = self.outcome("Finding-Kind", "\\* EXPECT: violation Safe\nINVARIANT Safe\n"
                              "\\* FAKE-OUT: Error: Invariant Safe is violated.\n\\* FAKE-EXIT: 11\n")
        self.assert_failed(result, "TLC exit 11 does not match its banner (Safe)")

    def test_an_evaluation_error_beside_the_banner_is_a_failure(self):
        result = self.outcome("Finding-Eval", "\\* EXPECT: violation Safe\nINVARIANT Safe\n"
                              "\\* FAKE-OUT: Error: Invariant Safe is violated.\n"
                              "\\* FAKE-OUT: Error: Evaluating invariant Safe failed.\n\\* FAKE-EXIT: 12\n")
        self.assert_failed(result, "TLC reported an error (exit 12): Evaluating invariant Safe failed.")

    def test_two_violation_banners_are_a_failure(self):
        result = self.outcome("Finding-Two", "\\* EXPECT: violation Safe\nINVARIANT Safe\n"
                              "\\* FAKE-OUT: Error: Invariant Safe is violated.\n"
                              "\\* FAKE-OUT: Error: Invariant Other is violated.\n\\* FAKE-EXIT: 12\n")
        self.assert_failed(result, "TLC exit 12 with 2 violation banners")

    def test_tabbed_expectation_requires_the_violation(self):
        result = self.outcome("Current-Tab", "\\*\tEXPECT: violation Small\n"
                              "\\* FAKE-OUT: Model checking completed. No error has been found.\n"
                              "\\* FAKE-EXIT: 0\n")
        self.assert_failed(result, "expect: violation Small")

    def test_duplicate_expectation_is_invalid(self):
        result = self.outcome("Current-Duplicate", "\\* EXPECT: pass\n\\*\tEXPECT: pass\n")
        self.assertEqual(result.returncode, 2)
        self.assertIn("duplicate", result.stderr)

    def test_single_line_properties_require_a_named_violation(self):
        result = self.outcome("Finding-Inline", "\\* EXPECT: violation TEMPORAL\nPROPERTY A B\n")
        self.assert_failed(result, "several properties (A, B)")

    def test_invariant_named_deadlock_is_not_a_deadlock(self):
        result = self.outcome("Finding-Deadlock", "\\* EXPECT: violation DEADLOCK\n"
                              "\\* FAKE-OUT: Error: Invariant DEADLOCK is violated.\n\\* FAKE-EXIT: 12\n")
        self.assert_failed(result, "got: invariant DEADLOCK")

    def test_named_safety_violations_and_deadlock(self):
        cases = [("Invariant Safe is violated.", "12", "Safe"), ("Action property Safe is violated.", "13", "Safe"),
                 ("Deadlock reached.", "11", "DEADLOCK")]
        for banner, status, name in cases:
            text = f"\\* FAKE-OUT: Error: {banner}\n\\* FAKE-EXIT: {status}\n"
            result = self.outcome("Finding-Named", f"\\* EXPECT: violation {name}\n" + text)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn(f"got: {name};", result.stdout)
            result = self.outcome("Finding-Named", "\\* EXPECT: violation Different\n" + text)
            self.assert_failed(result, f"got: {name};")

    # --- The outcome kind and the property are compared separately (review of PR #505) ---

    def test_a_crash_never_matches_an_expectation_spelled_broken(self):
        # The reviewer's scenario: a simulated JVM out-of-memory kill, exit 137, used to satisfy
        # `EXPECT: violation BROKEN` because a broken run's RESULT was the word BROKEN.
        crash = ("INVARIANT Safe\n\\* FAKE-OUT: java.lang.OutOfMemoryError: Java heap space\n"
                 "\\* FAKE-EXIT: 137\n\\* FAKE-FINISH: no\n")
        for word in ("BROKEN", "broken"):
            result = self.outcome("Finding-Reserved", f"\\* EXPECT: violation {word}\n" + crash)
            self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
            self.assertIn(f"EXPECT names the reserved word {word} as a property", result.stderr)
            self.assertNotIn("all checks passed", result.stdout)

    def test_a_clean_run_never_matches_an_expectation_spelled_pass(self):
        # `EXPECT: violation pass` used to accept a run that found no violation at all.
        clean = "INVARIANT Safe\n\\* FAKE-OUT: Model checking completed. No error has been found.\n\\* FAKE-EXIT: 0\n"
        for word in ("pass", "PASS", "violation"):
            result = self.outcome("Finding-Reserved", f"\\* EXPECT: violation {word}\n" + clean)
            self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
            self.assertIn(f"EXPECT names the reserved word {word} as a property", result.stderr)
            self.assertNotIn("all checks passed", result.stdout)

    def test_a_named_temporal_property_may_not_be_a_reserved_word(self):
        result = self.outcome("Finding-Reserved", "\\* EXPECT: violation TEMPORAL BROKEN\nPROPERTY BROKEN\n")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("EXPECT names the reserved word BROKEN as a property", result.stderr)

    def test_a_property_named_like_an_outcome_is_compared_by_kind(self):
        # `Broken` is an ordinary TLA+ name. A crash is still not its violation, and its real
        # violation is accepted.
        crash = ("INVARIANT Broken\n\\* FAKE-OUT: java.lang.OutOfMemoryError: Java heap space\n"
                 "\\* FAKE-EXIT: 137\n\\* FAKE-FINISH: no\n")
        self.assert_failed(self.outcome("Finding-Kind", "\\* EXPECT: violation Broken\n" + crash),
                           "got: TLC crashed (exit 137)")
        violated = "INVARIANT Broken\n\\* FAKE-OUT: Error: Invariant Broken is violated.\n\\* FAKE-EXIT: 12\n"
        result = self.outcome("Finding-Kind", "\\* EXPECT: violation Broken\n" + violated)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("got: Broken;", result.stdout)

    def test_a_crash_never_passes_a_pass_expectation(self):
        crash = ("INVARIANT Safe\n\\* FAKE-OUT: java.lang.OutOfMemoryError: Java heap space\n"
                 "\\* FAKE-EXIT: 137\n\\* FAKE-FINISH: no\n")
        self.assert_failed(self.outcome("Current-Crash", "\\* EXPECT: pass\n" + crash),
                           "got: TLC crashed (exit 137)")

    def test_a_pass_needs_status_zero_the_banner_and_a_finish(self):
        good = "\\* EXPECT: pass\n\\* FAKE-OUT: Model checking completed. No error has been found.\n"
        result = self.outcome("Current-Good", good + "\\* FAKE-EXIT: 0\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("all checks passed", result.stdout)
        self.assert_failed(self.outcome("Current-Bad", good + "\\* FAKE-EXIT: 1\n"), "got: TLC exit 1")
        self.assert_failed(self.outcome("Current-Bad", good + "\\* FAKE-EXIT: 0\n\\* FAKE-FINISH: no\n"),
                           "TLC did not finish")
        self.assert_failed(self.outcome("Current-Bad", "\\* EXPECT: pass\n\\* FAKE-OUT: Starting...\n"
                                        "\\* FAKE-EXIT: 0\n"), "TLC exited 0 without a clean")
        self.assert_failed(self.outcome("Current-Bad", good + "\\* FAKE-EXIT: 0\n"
                                        "\\* FAKE-OUT: java.lang.OutOfMemoryError: Java heap space\n"),
                           "TLC crashed (exit 0)")

    # --- Several temporal properties: the expectation names one, and each side is checked ---

    TWO = "SPECIFICATION FairSpec\nINVARIANT TypeOK\nPROPERTIES\n    Settles \\* liveness\n    Served\nCONSTANTS\n    Rows = {r1}\n"

    def split_run(self, expect: str, violates: str):
        cfg = self.write("alpha/Finding-Two.cfg",
                         f"\\* SPEC: Alpha\n\\* EXPECT: {expect}\n\\* FAKE-VIOLATES: {violates}\n" + self.TWO)
        result, calls = self.fake_run(str(cfg))
        return result, [call for call in calls if "tlc2.TLC" in call]

    def test_an_unnamed_temporal_expectation_over_several_properties_fails(self):
        result, tlc = self.split_run("violation TEMPORAL", "Settles")
        self.assert_failed(result, "not run: the config checks several properties (Settles, Served)")
        self.assertIn("EXPECT: violation TEMPORAL <Property>", result.stdout)
        self.assertEqual(tlc, [])

    def test_a_named_temporal_property_is_checked_alone_and_the_others_must_hold(self):
        result, tlc = self.split_run("violation TEMPORAL Settles", "Settles")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("[expect: violation TEMPORAL Settles; got: TEMPORAL (Settles); the others hold (Served);",
                      result.stdout)
        self.assertEqual(len(tlc), 2)
        self.assertRegex(tlc[0], r"-config /\S+/only-Settles\.cfg Alpha\.tla$")
        self.assertRegex(tlc[1], r"-config /\S+/without-Settles\.cfg Alpha\.tla$")
        only = (self.root / "java.log.only-Settles.cfg").read_text(encoding="utf-8")
        rest = (self.root / "java.log.without-Settles.cfg").read_text(encoding="utf-8")
        self.assertIn("PROPERTY Settles\n", only)
        self.assertNotIn("Served", only)
        self.assertIn("PROPERTY Served\n", rest)
        self.assertNotIn("    Settles", rest)
        for text in (only, rest):
            self.assertIn("INVARIANT TypeOK\n", text)
            self.assertIn("CONSTANTS\n    Rows = {r1}\n", text)
            self.assertIn("SPECIFICATION FairSpec\n", text)

    def test_naming_the_property_that_holds_fails(self):
        result, tlc = self.split_run("violation TEMPORAL Served", "Settles")
        self.assert_failed(result, "[expect: violation TEMPORAL Served; got: no violation;")
        self.assertEqual(len(tlc), 1)

    def test_a_second_violated_property_fails(self):
        result, _ = self.split_run("violation TEMPORAL Settles", "Settles Served")
        self.assert_failed(result, "got: TEMPORAL (Settles); also violated among the others (Served): TEMPORAL;")

    def test_a_crash_while_checking_the_other_properties_fails(self):
        cfg = self.write("alpha/Finding-Two.cfg", "\\* SPEC: Alpha\n\\* EXPECT: violation TEMPORAL Settles\n"
                         "\\* FAKE-FINISH: no\n\\* FAKE-VIOLATES: Settles\n" + self.TWO)
        result, _ = self.fake_run(str(cfg))
        self.assert_failed(result, "TLC did not finish")

    def test_naming_a_property_the_config_does_not_check_is_an_error(self):
        result, tlc = self.split_run("violation TEMPORAL Missing", "Settles")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("not in the config's PROPERTY list", result.stderr)
        self.assertEqual(tlc, [])

    def test_a_named_single_property_runs_the_config_once(self):
        cfg = self.write("alpha/Finding-One.cfg", "\\* SPEC: Alpha\n\\* EXPECT: violation TEMPORAL Settles\n"
                         "PROPERTY Settles\n")
        result, calls = self.fake_run(str(cfg))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        tlc = [call for call in calls if "tlc2.TLC" in call]
        self.assertEqual(len(tlc), 1)
        self.assertTrue(tlc[0].endswith("-config Finding-One.cfg Alpha.tla"), tlc[0])

    def test_a_temporal_violation_fails_a_config_that_expects_a_pass(self):
        result, _ = self.fake_run(str(self.area / "beta" / "Current-One.cfg"))
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("FAIL  tlc", result.stdout)

    def test_configs_json_manifest_lists_materializes_and_runs_virtual_cfg(self):
        import json
        gamma = self.area / "gamma"
        gamma.mkdir(parents=True, exist_ok=True)
        (gamma / "Gamma.tla").write_text("---- MODULE Gamma ----\nEXTENDS Shared\n====\n", encoding="utf-8")
        (gamma / "GammaHelper.tla").write_text("---- MODULE GammaHelper ----\n====\n", encoding="utf-8")
        manifest = {
            "defaults": {
                "spec": "Gamma",
                "specification": "Spec",
                "check_deadlock": False,
                "symmetry": "RowSym",
                "constants": {"Rows": "{r1}", "Flag": "TRUE", "DropMe": "1"},
                "overrides": {"Op": "Impl"},
                "invariants": ["TypeOK", "Safe"],
            },
            "presets": {
                "GammaHelper": {
                    "spec": "GammaHelper",
                    "specification": "Spec",
                    "check_deadlock": False,
                    "constants": {"Mode": "\"fast\""},
                    "invariants": ["HelperOK"],
                }
            },
            "configs": {
                "Current-Small": {"expect": "pass", "constraints": ["StateBound"]},
                "Deep-Large": {"expect": "pass", "tier": "deep", "constants": {"Rows": "{r1, r2}"}},
                "Liveness-Two": {
                    "expect": "violation TEMPORAL Settles",
                    "specification": "FairSpec",
                    "symmetry": None,
                    "constants": {"DropMe": None},
                    "overrides": {"Op": "AltImpl"},
                    "invariants_remove": ["Safe"],
                    "invariants_add": ["ExtraOK"],
                    "properties": ["Settles", "Served"],
                },
                "GammaHelper-Current-One": {"preset": "GammaHelper", "expect": "pass"},
                "Projection-Gamma": {
                    "spec": "Shared",
                    "expect": "pass",
                    "specification": "Spec",
                    "check_deadlock": False,
                    "invariants": ["TypeOK"],
                },
            },
        }
        (gamma / "configs.json").write_text(json.dumps(manifest), encoding="utf-8")

        # Listing, tier filters, direct manifest, virtual .cfg path, and base/ expansion.
        self.assertEqual(self.listed(str(gamma)), [
            "gamma/Current-Small.cfg",
            "gamma/GammaHelper-Current-One.cfg",
            "gamma/Liveness-Two.cfg",
            "gamma/Projection-Gamma.cfg",
        ])
        self.assertEqual(self.listed("--deep-only", str(gamma)), ["gamma/Deep-Large.cfg"])
        self.assertEqual(self.listed(str(gamma / "Deep-Large.cfg")), ["gamma/Deep-Large.cfg"])
        self.assertEqual(self.listed(str(gamma / "configs.json")), [
            "gamma/Current-Small.cfg",
            "gamma/GammaHelper-Current-One.cfg",
            "gamma/Liveness-Two.cfg",
            "gamma/Projection-Gamma.cfg",
        ])
        # Selecting base/ expands to sibling-folder configs targeting shared base modules.
        self.assertIn("gamma/Projection-Gamma.cfg", self.listed(str(self.area / "base")))
        self.assertIn("alpha/Projection-Alpha.cfg", self.listed(str(self.area / "base")))
        # --deep-only on a manifest with zero deep configs exits 0 with empty listing.
        delta = self.area / "delta"
        delta.mkdir(parents=True, exist_ok=True)
        (delta / "Delta.tla").write_text("---- MODULE Delta ----\n====\n", encoding="utf-8")
        (delta / "configs.json").write_text(
            json.dumps({
                "defaults": {"spec": "Delta", "specification": "Spec"},
                "configs": {"Current-Only": {"expect": "pass"}},
            }),
            encoding="utf-8",
        )
        res_empty = self.run_script("--list", "--deep-only", str(delta / "configs.json"))
        self.assertEqual(res_empty.returncode, 0, res_empty.stderr)
        self.assertEqual(res_empty.stdout, "")

        # Verify rendered directives for presets, overrides, null removal, symmetry clear, invariants delta.
        resolved = {c.name: c for c in tla_configs.load_manifest(gamma / "configs.json")}
        self.assertEqual(dict(resolved["Liveness-Two"].constants), {"Rows": "{r1}", "Flag": "TRUE"})
        self.assertEqual(dict(resolved["Liveness-Two"].overrides), {"Op": "AltImpl"})
        self.assertIsNone(resolved["Liveness-Two"].symmetry)
        self.assertEqual(resolved["Liveness-Two"].invariants, ("TypeOK", "ExtraOK"))
        self.assertEqual(resolved["Liveness-Two"].properties, ("Settles", "Served"))
        rendered_live = resolved["Liveness-Two"].render_cfg()
        self.assertIn("Op <- AltImpl", rendered_live)
        self.assertNotIn("SYMMETRY", rendered_live)
        self.assertNotIn("DropMe", rendered_live)
        self.assertIn("CONSTRAINT StateBound", resolved["Current-Small"].render_cfg())
        self.assertEqual(resolved["GammaHelper-Current-One"].spec, "GammaHelper")
        self.assertEqual(dict(resolved["GammaHelper-Current-One"].constants), {"Mode": "\"fast\""})
        # Explicit spec override does not inherit unrelated defaults.
        self.assertEqual(dict(resolved["Projection-Gamma"].constants), {})

        # End-to-end execution through check-tla-specs.sh (with fake_run) verifies cwd, -DTLA-Library,
        # generated -config path, passing exit 0, and split temporal runs.
        orig_fake = self.FAKE_JAVA
        try:
            # Make fake java treat Current-Small as clean pass and Liveness-Two as violating Settles only.
            self.FAKE_JAVA = orig_fake.replace(
                'violates="$(directive FAKE-VIOLATES)"',
                'violates="$(directive FAKE-VIOLATES)"; '
                'if [ -z "$violates" ]; then '
                '  case "$(basename "$config")" in '
                '    Current-Small.cfg) violates="NONE" ;; '
                '    only-Settles.cfg|without-Settles.cfg|Liveness-Two.cfg) violates="Settles" ;; '
                '  esac; fi',
            )
            res, calls = self.fake_run(str(gamma / "Current-Small.cfg"))
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("all checks passed", res.stdout)
            tlc = [c for c in calls if "tlc2.TLC" in c]
            self.assertEqual(len(tlc), 1)
            self.assertTrue(tlc[0].startswith(f"{gamma}|"), tlc[0])
            self.assertIn(f"-DTLA-Library={self.area / 'base'}", tlc[0])
            self.assertIn("generated-cfgs", tlc[0])
            self.assertTrue(tlc[0].endswith("Current-Small.cfg Gamma.tla"), tlc[0])

            res_split, calls_split = self.fake_run(str(gamma / "Liveness-Two.cfg"))
            self.assertEqual(res_split.returncode, 0, res_split.stdout + res_split.stderr)
            self.assertIn(
                "[expect: violation TEMPORAL Settles; got: TEMPORAL (Settles); the others hold (Served);",
                res_split.stdout,
            )
            tlc_split = [c for c in calls_split if "tlc2.TLC" in c]
            self.assertEqual(len(tlc_split), 2)
            self.assertRegex(tlc_split[0], r"-config /\S+/only-Settles\.cfg Gamma\.tla$")
            self.assertRegex(tlc_split[1], r"-config /\S+/without-Settles\.cfg Gamma\.tla$")
        finally:
            self.FAKE_JAVA = orig_fake

    def test_manifest_validation_rejects_traversal_duplicates_unknown_fields_and_bad_types(self):
        import json
        bad_dir = self.area / "bad"
        bad_dir.mkdir(parents=True, exist_ok=True)
        (bad_dir / "Bad.tla").write_text("---- MODULE Bad ----\n====\n", encoding="utf-8")

        def run_raw(text: str) -> subprocess.CompletedProcess:
            (bad_dir / "configs.json").write_text(text, encoding="utf-8")
            return self.run_script("--list", str(bad_dir))

        # Path traversal, slashes, absolute names, empty names, trailing newlines, control chars.
        for bad_name in ("../escape", "/tmp/evil", "a/b", "", "bad\nname", "Current-One\n", ".."):
            payload = json.dumps({"defaults": {"spec": "Bad"}, "configs": {bad_name: {"expect": "pass"}}})
            res = run_raw(payload)
            self.assertEqual(res.returncode, 2, f"expected exit 2 for {bad_name!r}: {res.stdout}{res.stderr}")
            self.assertIn("invalid config name", res.stderr)

        # Case-folded config name collisions (macOS case-insensitive FS) are rejected.
        res_case = run_raw(json.dumps({
            "defaults": {"spec": "Bad"},
            "configs": {"Current-AB": {"expect": "pass"}, "Current-Ab": {"expect": "pass"}},
        }))
        self.assertEqual(res_case.returncode, 2, res_case.stderr)
        self.assertIn("case-colliding", res_case.stderr)

        # Duplicate JSON keys are rejected instead of silently overwriting.
        dup = '{"defaults":{"spec":"Bad"},"configs":{"One":{"expect":"pass"},"One":{"expect":"pass"}}}'
        res = run_raw(dup)
        self.assertEqual(res.returncode, 2, res.stderr)
        self.assertIn("duplicate JSON key", res.stderr)

        # Missing configs object, unknown fields, wrong types, malformed JSON all exit 2.
        for payload, needle in [
            ('{"defaults":{"spec":"Bad"}}', "'configs' must be an object"),
            ('{"defaults":{"spec":"Bad"},"configs":{"One":{"expect":"pass","invariants_ad":["X"]}}}', "unknown field"),
            ('{"defaults":{"spec":"Bad","check_deadlock":"false"},"configs":{"One":{"expect":"pass"}}}', "expected boolean"),
            ('{"defaults":{"spec":"Bad"},"configs":{"One":{"expect":"pass","constants":{"K":true}}}}', "expected non-empty string"),
            ('{"defaults":{"spec":"../Bad"},"configs":{"One":{"expect":"pass"}}}', "invalid module name"),
            ('{not json', "invalid JSON"),
        ]:
            res = run_raw(payload)
            self.assertEqual(res.returncode, 2, f"{payload}: {res.stderr}")
            self.assertIn(needle, res.stderr)

        # Conflicting standalone .cfg and manifest entry in the same folder are rejected.
        (bad_dir / "configs.json").write_text(
            json.dumps({"defaults": {"spec": "Bad"}, "configs": {"Same": {"expect": "pass"}}}),
            encoding="utf-8",
        )
        (bad_dir / "Same.cfg").write_text("\\* SPEC: Bad\n\\* EXPECT: pass\nSPECIFICATION Spec\n", encoding="utf-8")
        res = self.run_script("--list", str(bad_dir))
        self.assertEqual(res.returncode, 2, res.stderr)
        self.assertIn("conflicting standalone", res.stderr)

    def test_standalone_cfg_multiline_constants_and_first_header_semantics(self):
        cfg = self.write(
            "alpha/Current-Multi.cfg",
            "\\* SPEC: Alpha\n\\* SPEC: IgnoredSecond\n\\* EXPECT: pass\n"
            "SPECIFICATION Spec\nCONSTANTS\n    K\n    = 2\n",
        )
        parsed = tla_configs.parse_standalone_cfg(cfg)
        self.assertEqual(parsed.spec, "Alpha")
        self.assertTrue(parsed.has_explicit_spec)
        self.assertIn("alpha/Current-Multi.cfg", self.listed(str(cfg)))

    def test_external_folders_with_same_basename_do_not_collide_on_materialization(self):
        import json
        out_dir = self.root / "gen"
        d1 = self.root / "ext1" / "gamma"
        d2 = self.root / "ext2" / "gamma"
        for d, val in ((d1, "1"), (d2, "2")):
            d.mkdir(parents=True)
            (d / "Gamma.tla").write_text("---- MODULE Gamma ----\n====\n", encoding="utf-8")
            (d / "configs.json").write_text(
                json.dumps({
                    "defaults": {"spec": "Gamma", "specification": "Spec"},
                    "configs": {"Current-Same": {"expect": "pass", "constants": {"X": val}}},
                }),
                encoding="utf-8",
            )
        _, cfgs, _ = tla_configs.resolve_targets([str(d1), str(d2)], self.root / "specs", "default")
        pairs = tla_configs.materialize_configs(cfgs, out_dir, self.root / "specs")
        self.assertEqual(len(pairs), 2)
        self.assertNotEqual(pairs[0][1], pairs[1][1])
        texts = sorted(p.read_text(encoding="utf-8") for _, p in pairs)
        self.assertTrue(any("X = 1" in t for t in texts))
        self.assertTrue(any("X = 2" in t for t in texts))


class PassedCheckTests(unittest.TestCase):
    """TLC_PASSED_DIR: a check that already passed with the same inputs is not run again.

    A stand-in plays TLC. It lists the modules it was told to read, as TLC does, and follows the
    config's FAKE line: `pass` (default), `violation`, `fail`, `crash`, `stop` (kills the runner)
    `edit FILE` (changes that file during the check, then restores its text and modified time) or
    `hide FILE` (puts a module there only while the check runs).
    """

    JAVA = r"""#!/bin/sh
case "$*" in
  *-version*) echo "openjdk version ${FAKE_JAVA_VERSION:-21}" >&2; cat .java-version 2>/dev/null; exit 0 ;;
  *tlc2.TLC*) ;;
  *) exit 0 ;;
esac
library=""
while [ $# -gt 0 ]; do
  case "$1" in
    -config) config="$2" ;;
    -DTLA-Library=*) library="$(echo "${1#*=}" | tr : ' ')" ;;
  esac
  shift
done
basename "$config" .cfg >> "$FAKE_LOG"
set -- $(sed -n 's/^\\\* FAKE: //p' "$config")
if [ "$1" = hide ]; then echo > "$2"; fi
for module in ${FAKE_PARSED-Alpha Shared Naturals}; do
  for folder in "$PWD" $library /unpacked; do
    if [ -e "$folder/$module.tla" ]; then break; fi
  done
  echo "Parsing file $folder/$module.tla"
done
if [ -e "$FAKE_LOG.stop" ] && [ "$1" = stop ]; then kill -9 0; fi
case "${1:-pass}" in
  violation) echo "Error: Invariant Small is violated."; status=12 ;;
  fail) echo "Error: Invariant Other is violated."; status=12 ;;
  crash) echo "Exception in thread main"; exit 1 ;;
  edit) cp -p "$2" "$FAKE_LOG.copy"; echo changed >> "$2"
        cat "$FAKE_LOG.copy" > "$2"; touch -r "$FAKE_LOG.copy" "$2" ;;
  hide) rm "$2" ;;
esac
[ -n "${status:-}" ] || echo "Model checking completed. No error has been found."
echo "10 states generated, 7 distinct states found, 0 states left on queue."
echo "Finished in 00s at (2026-01-01 00:00:00)"
exit "${status:-0}"
"""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name).resolve()
        self.passed = self.tmp / "passed"
        self.log = self.tmp / "tlc-runs"
        self.root = self.checkout("one")

    def checkout(self, name: str) -> Path:
        """A small worktree with its own copy of the scripts and a stand-in java and jar."""
        root = self.tmp / name
        (root / "scripts").mkdir(parents=True)
        shutil.copy(REPO / "scripts" / "tla_configs.py", root / "scripts")
        (root / "build" / "tla").mkdir(parents=True)
        self.set_jar(root, b"jar")
        java = root / "java"
        java.write_text(self.JAVA, encoding="utf-8")
        java.chmod(0o755)
        area = root / "specs" / "area"
        self.put(area / "base" / "Shared.tla", "---- MODULE Shared ----\nEXTENDS Naturals\n====\n")
        self.put(area / "alpha" / "Alpha.tla", "---- MODULE Alpha ----\nEXTENDS Shared\n====\n")
        self.put(area / "alpha" / "Current-One.cfg",
                 "\\* SPEC: Alpha\n\\* EXPECT: pass\nSPECIFICATION Spec\n")
        return root

    @staticmethod
    def put(path: Path, text: str) -> Path:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        return path

    @staticmethod
    def set_jar(root: Path, content: bytes):
        (root / "build" / "tla" / "tla2tools-v1.7.4.jar").write_bytes(content)
        runner = re.sub(r'^TLA_JAR_SHA256="[0-9a-f]{64}"$',
                        f'TLA_JAR_SHA256="{hashlib.sha256(content).hexdigest()}"',
                        SCRIPT.read_text(encoding="utf-8"), flags=re.MULTILINE)
        (root / "scripts" / "check-tla-specs.sh").write_text(runner, encoding="utf-8")

    def alpha(self, name: str = "", root: Path | None = None) -> Path:
        return (root or self.root) / "specs" / "area" / "alpha" / name

    def config(self, name: str, fake: str, expect: str = "pass", body: str = "") -> Path:
        return self.put(self.alpha(f"{name}.cfg"), f"\\* SPEC: Alpha\n\\* EXPECT: {expect}\n"
                        f"\\* FAKE: {fake}\nSPECIFICATION Spec\n{body}")

    def check(self, *targets: Path, root: Path | None = None, passed: str | None = "",
              **env: str) -> tuple[subprocess.CompletedProcess, list[str]]:
        """Run the script. Returns its result and the configs TLC was started for."""
        root = root or self.root
        self.log.unlink(missing_ok=True)
        clean = {key: value for key, value in os.environ.items()
                 if not key.startswith(("TLC_", "TLA_", "LC_")) and not key.endswith("JAVA_OPTIONS")
                 and key not in ("LANG", "JAVA_TOOL_OPTIONS")}
        if passed is not None:
            clean["TLC_PASSED_DIR"] = passed or str(self.passed)
        result = subprocess.run(
            ["bash", str(root / "scripts" / "check-tla-specs.sh"), *map(str, targets or [root / "specs"])],
            capture_output=True, text=True, start_new_session=True,  # `stop` kills this whole group.
            env={**clean, "JAVA": str(root / "java"), "FAKE_LOG": str(self.log),
                 "TMPDIR": str(self.tmp), **env})
        return result, self.log.read_text().split() if self.log.exists() else []

    def assert_ran(self, *names: str, **options):
        result, ran = self.check(**options)
        self.assertEqual(ran, list(names), result.stdout + result.stderr)
        return result

    def saved(self) -> list[Path]:
        return sorted(self.passed.glob("*")) if self.passed.exists() else []

    def test_a_passed_check_is_reused_and_counted_separately(self):
        first = self.assert_ran("Current-One")
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertIn("TLC checks: 1 run now, 0 reused from earlier runs", first.stdout)
        second = self.assert_ran()
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertRegex(second.stdout, r"(?m)^reuse tlc    specs/area/alpha/Current-One\.cfg  \[expect: pass; "
                         r"got: no violation; 7 distinct; passed \d{4}-\d\d-\d\d \d\d:\d\d:\d\d UTC, not run again\]$")
        self.assertIn("TLC checks: 0 run now, 1 reused from earlier runs", second.stdout)

    def test_nothing_is_saved_reused_or_reported_without_the_variable(self):
        self.assert_ran("Current-One")
        before = [(path, path.read_bytes()) for path in self.saved()]
        for env in ({}, {"TLC_PASSED_DIR": ""}):
            result = self.assert_ran("Current-One", passed=None, **env)
            self.assertNotIn("reuse", result.stdout + result.stderr)
            self.assertNotIn("run now", result.stdout)
        self.assertEqual([(path, path.read_bytes()) for path in self.saved()], before)

    def test_each_kind_of_input_is_part_of_the_fingerprint(self):
        script = self.root / "scripts" / "check-tla-specs.sh"
        helper = self.root / "scripts" / "tla_configs.py"
        shared = self.alpha("../base/Shared.tla")

        def append(path: Path, text: str):
            return lambda: path.write_text(path.read_text(encoding="utf-8") + text, encoding="utf-8")

        changes = {
            "model comment": append(self.alpha("Alpha.tla"), "\\* note\n"),
            "model spacing": append(self.alpha("Alpha.tla"), " \n"),
            "imported base module": append(shared, "\n"),
            "module in the config's folder that hides the base one": lambda: self.put(
                self.alpha("Shared.tla"), shared.read_text(encoding="utf-8")),
            "module that hides a standard one": lambda: self.put(
                self.alpha("Sequences.tla"), "---- MODULE Sequences ----\n====\n"),
            "config": append(self.alpha("Current-One.cfg"), "INVARIANT Small\n"),
            "runner": append(script, "\n"),
            "config helper": append(helper, "\n"),
            "java program": append(self.root / "java", "\n"),
            "java chosen by the config's folder": lambda: self.put(self.alpha(".java-version"), "22\n"),
            "TLC": lambda: self.set_jar(self.root, b"another jar"),
        }
        self.assert_ran("Current-One")
        for name, change in changes.items():
            with self.subTest(name):
                self.assert_ran()
                change()
                self.assert_ran("Current-One")
        for name, env in {
            "java version": {"FAKE_JAVA_VERSION": "22"}, "heap": {"TLC_HEAP": "1g"},
            "workers": {"TLC_WORKERS": "1"}, "locale": {"LC_ALL": "C"},
        }.items():
            with self.subTest(name):
                self.assert_ran()
                self.assert_ran("Current-One", **env)
                self.assert_ran(**env)

    def test_manifest_settings_are_compared_after_defaults_and_presets(self):
        self.alpha("Current-One.cfg").unlink()

        def manifest(size: str, preset: str, note: str, expect: str = "pass"):
            self.put(self.alpha("configs.json"), json.dumps({
                "defaults": {"spec": "Alpha", "constants": {"Size": size}},
                "presets": {"Big": {"spec": "Alpha", "constants": {"Size": preset}}},
                "configs": {"Current-A": {"expect": expect, "note": note},
                            "Current-B": {"expect": "pass", "preset": "Big"}}}))

        manifest("1", "2", "")
        self.assert_ran("Current-A", "Current-B")
        manifest("1", "2", "A note changes nothing.")
        self.assert_ran()
        manifest("3", "2", "")
        self.assert_ran("Current-A")
        manifest("3", "4", "")
        self.assert_ran("Current-B")
        manifest("3", "4", "", "violation Small")
        self.assertEqual(self.assert_ran("Current-A").returncode, 1)

    def test_a_generated_table_is_part_of_the_fingerprint(self):
        name = "DownloadsReducerTable"
        self.put(self.alpha("Alpha.tla"), f"---- MODULE Alpha ----\nEXTENDS Shared, {name}\n====\n")

        def table(text: str):
            self.put(self.root / "build" / "tla" / "generated" / f"{name}.tla", text)
            self.put(self.root / "specs" / "downloads" / "base" / f"{name}.sha256",
                     hashlib.sha256(text.encode()).hexdigest())

        env = {"FAKE_PARSED": f"Alpha Shared {name}"}
        table("one")
        self.assert_ran("Current-One", **env)
        self.assert_ran(**env)
        table("two")
        self.assert_ran("Current-One", **env)

    def test_a_stopped_section_continues_with_the_remaining_checks(self):
        self.config("Current-Three", "stop")
        self.config("Current-Two", "pass")
        stop = Path(f"{self.log}.stop")
        stop.touch()
        result, ran = self.check()
        self.assertLess(result.returncode, 0)
        self.assertEqual(ran, ["Current-One", "Current-Three"])
        stop.unlink()
        result = self.assert_ran("Current-Three", "Current-Two")
        self.assertIn("TLC checks: 2 run now, 1 reused from earlier runs", result.stdout)
        self.assert_ran()

    def test_only_the_expected_result_is_saved(self):
        self.alpha("Current-One.cfg").unlink()
        self.config("Bad-Crash", "crash")
        self.config("Bad-CrashExpectingViolation", "crash", "violation Small")
        self.config("Bad-Other", "fail", "violation Small")
        self.config("Bad-Pass", "pass", "violation Small")
        self.config("Bad-Violation", "violation")
        bad = ["Bad-Crash", "Bad-CrashExpectingViolation", "Bad-Other", "Bad-Pass", "Bad-Violation"]
        for _ in range(2):
            self.assertEqual(self.assert_ran(*bad).returncode, 1)
            self.assertEqual(self.saved(), [])

    def test_a_result_that_can_depend_on_timing_is_never_reused(self):
        self.alpha("Current-One.cfg").unlink()
        self.config("Current-Symmetry", "pass", body="SYMMETRY Perms\n")
        self.config("Current-View", "pass", body="VIEW\n  Small\n")
        self.config("Finding-One", "violation", "violation Small", "INVARIANT Small\nCHECK_DEADLOCK FALSE\n")
        for _ in range(2):
            result = self.assert_ran("Current-Symmetry", "Current-View", "Finding-One")
            self.assertEqual((result.returncode, result.stderr), (0, ""), result.stdout)
        self.assertEqual(self.saved(), [])

    def test_a_split_check_is_never_saved(self):
        java = self.root / "java"
        java.write_text(java.read_text(encoding="utf-8").replace(
            '[ -n "${status', 'case "$config" in *only-*) echo "Error: Temporal properties were violated."; '
            'status=13 ;; esac\n[ -n "${status', 1), encoding="utf-8")
        self.alpha("Current-One.cfg").unlink()
        self.config("Finding-Two", "pass", "violation TEMPORAL Settles",
                    "CHECK_DEADLOCK FALSE\nPROPERTY Settles Served\n")
        for _ in range(2):
            self.assertEqual(self.assert_ran("only-Settles", "without-Settles").returncode, 0)
        self.assertEqual(self.saved(), [])

    def test_an_input_that_changes_during_the_check_drops_the_result(self):
        # The stand-in restores the text, so only the file's change time shows it.
        for path in (self.alpha("Alpha.tla"), self.alpha("../base/Shared.tla"),
                     self.alpha("Current-One.cfg"), self.root / "build/tla/tla2tools-v1.7.4.jar"):
            self.config("Current-One", f"edit {path}")
            for _ in range(2):
                result = self.assert_ran("Current-One")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("an input changed during the check", result.stderr)
            self.assertEqual(self.saved(), [])

    def test_a_module_that_is_there_only_during_the_check_drops_the_result(self):
        self.config("Current-One", f"hide {self.alpha('Shared.tla')}")
        for _ in range(2):
            self.assertIn("not saving", self.assert_ran("Current-One").stderr)
        self.assertEqual(self.saved(), [])

    def test_a_script_that_changes_during_the_run_stops_reuse(self):
        self.config("Current-Two", "pass")
        self.assert_ran("Current-One", "Current-Two")
        for path in self.saved():
            path.unlink()
        helper = self.root / "scripts" / "tla_configs.py"
        java = self.root / "java"
        java.write_text(java.read_text(encoding="utf-8").replace(
            "set -- ", f'echo "# more" >> "{helper}"\nset -- ', 1), encoding="utf-8")
        result = self.assert_ran("Current-One", "Current-Two")
        self.assertIn("the check scripts changed during this run", result.stderr)
        self.assertEqual(self.saved(), [])

    def test_two_worktrees_with_identical_files_share_a_result(self):
        other = self.checkout("two")
        self.assert_ran("Current-One")
        self.assert_ran(root=other)
        self.put(self.alpha("Alpha.tla", other), "---- MODULE Alpha ----\nEXTENDS Shared\n\n====\n")
        self.assert_ran("Current-One", root=other)
        self.assert_ran()

    def test_doubtful_inputs_are_never_saved(self):
        model = self.alpha("Alpha.tla")
        text = model.read_text(encoding="utf-8")
        beside_jar = self.root / "build" / "tla" / "CommunityModules.jar"
        cases = [
            ("unknown import", "Missing was not found", "EXTENDS Shared, Missing", {}),
            ("random standard module", "Randomization can differ", "EXTENDS Shared, Randomization", {}),
            ("random operator", "mentions RandomElement", "EXTENDS Shared, TLC\nX == RandomElement({1})", {}),
            ("java options", "JAVA_TOOL_OPTIONS is set", None, {"JAVA_TOOL_OPTIONS": "-Dx=y"}),
            ("a module our import search missed", "TLC also read /unpacked/Hidden.tla", None,
             {"FAKE_PARSED": "Alpha Shared Hidden"}),
            ("no list of modules", "does not list the modules", None, {"FAKE_PARSED": ""}),
            ("extra class path", "CommunityModules.jar is beside", None, {}),
        ]
        for name, reason, clause, env in cases:
            with self.subTest(name):
                model.write_text(text.replace("EXTENDS Shared", clause) if clause else text, encoding="utf-8")
                if name == "extra class path":
                    beside_jar.touch()
                for _ in range(2):
                    result = self.assert_ran("Current-One", **env)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn(reason, result.stderr)
                self.assertEqual(self.saved(), [])

    def test_a_damaged_result_counts_as_not_checked(self):
        self.assert_ran("Current-One")
        [path] = self.saved()
        good = path.read_bytes()
        record = json.loads(good)
        for damaged in (b"", good[:-20], b"\xff\xfe", b"[]", b"null",
                        json.dumps({**record, "key": "0" * 64}).encode(),
                        json.dumps({**record, "passed": "yesterday"}).encode(),
                        json.dumps({**record, "got": 1}).encode()):
            with self.subTest(damaged):
                path.write_bytes(damaged)
                self.assert_ran("Current-One")
                self.assert_ran()
        self.assertEqual(self.saved(), [path], "no temporary files may stay behind")

    def test_an_unusable_folder_is_an_error(self):
        result, ran = self.check(passed="relative/folder")
        self.assertEqual((result.returncode, ran), (2, []))
        self.assertIn("must be an absolute path", result.stderr)
        self.passed.write_text("a file")
        result, ran = self.check()
        self.assertEqual((result.returncode, ran), (2, []))
        self.assertIn("cannot be created", result.stderr)

    def test_no_pipeline_sets_the_folder(self):
        pipelines = list((REPO / ".woodpecker").glob("*.yml"))
        self.assertTrue(pipelines)
        for path in pipelines:
            self.assertNotIn("TLC_PASSED_DIR", path.read_text(encoding="utf-8"), path.name)


class FingerprintTests(unittest.TestCase):
    """tla_configs.fingerprint() directly, for inputs the runner can't vary one at a time."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.search = [self.root / "alpha", self.root / "base"]
        for folder in self.search:
            folder.mkdir()
        self.model = self.write("alpha/Alpha.tla", "---- MODULE Alpha ----\nEXTENDS Shared\n====\n")
        self.shared = self.write("base/Shared.tla", "---- MODULE Shared ----\n====\n")
        self.config = self.write("alpha/One.cfg", "SPECIFICATION Spec\n")
        self.jar = self.write("tla2tools.jar", "jar")
        self.java = self.write("java", "java")
        clean = {key: value for key, value in os.environ.items() if key not in
                 (*tla_configs.JAVA_OPTION_VARIABLES, *tla_configs.LOCALE_VARIABLES)}
        patch = mock.patch.dict(os.environ, clean, clear=True)
        patch.start()
        self.addCleanup(patch.stop)

    def write(self, relative: str, text: str) -> Path:
        path = self.root / relative
        path.write_text(text, encoding="utf-8")
        return path

    def parts(self, expect: str = "pass", values: tuple = ("4",)) -> tuple[str, str]:
        return tla_configs.fingerprint(self.config, "Alpha", expect, self.search, self.jar,
                                       [self.java], list(values))[:2]

    def assert_refused(self, reason: str, expect: str = "pass"):
        with self.assertRaisesRegex(tla_configs.NotReusable, reason):
            self.parts(expect)

    def test_the_key_covers_content_and_the_stamp_covers_every_rewrite(self):
        for path in (self.model, self.shared, self.config, self.jar, self.java):
            with self.subTest(path.name):
                key, stamp = self.parts()
                self.assertEqual(self.parts(), (key, stamp))
                times, data = path.stat(), path.read_bytes()
                time.sleep(0.02)  # Longer than the file system's clock step.
                path.write_bytes(data)
                os.utime(path, ns=(times.st_atime_ns, times.st_mtime_ns))
                self.assertEqual(self.parts()[0], key)
                self.assertNotEqual(self.parts()[1], stamp)
                path.write_bytes(data + b"\n")
                self.assertNotEqual(self.parts()[0], key)

    def test_the_key_covers_values_locale_system_and_module_position(self):
        keys = {self.parts()[0], self.parts(values=("2",))[0]}
        for name in tla_configs.LOCALE_VARIABLES:
            with mock.patch.dict(os.environ, {name: "C"}):
                keys.add(self.parts()[0])
        for name in ("system", "machine"):
            with mock.patch.object(tla_configs.platform, name, return_value="Other"):
                keys.add(self.parts()[0])
        self.shared.rename(self.root / "alpha" / "Shared.tla")
        keys.add(self.parts()[0])
        self.assertEqual(len(keys), 8)

    def test_everything_doubtful_is_refused(self):
        for name in tla_configs.JAVA_OPTION_VARIABLES:
            with mock.patch.dict(os.environ, {name: "-Dx=y"}):
                self.assert_refused(name)
        for word in ("RandomElement", "JavaTime", "TLCGet", "TLCSet"):
            for path in (self.config, self.shared):
                text = path.read_text(encoding="utf-8")
                path.write_text(f"{text}X <- {word}\n", encoding="utf-8")
                self.assert_refused(f"mentions {word}")
                path.write_text(text, encoding="utf-8")
        for folder in self.search:
            (folder / "Shared.class").touch()
            self.assert_refused("class file")
            (folder / "Shared.class").unlink()
        for name in ("Randomization", "RealTime", "Toolbox"):
            self.model.write_text(f"---- MODULE Alpha ----\nEXTENDS {name}\n====\n", encoding="utf-8")
            self.assert_refused("can differ between runs")
            self.write(f"base/{name}.tla", f"---- MODULE {name} ----\n====\n")  # A copy changes nothing.
            self.assert_refused("can differ between runs")

    def test_the_stamp_notices_a_file_that_came_and_went(self):
        for folder in self.search:
            key, stamp = self.parts()
            time.sleep(0.02)
            (folder / "Shared.class").touch()
            (folder / "Shared.class").unlink()
            self.assertEqual(self.parts()[0], key)
            self.assertNotEqual(self.parts()[1], stamp)

    def test_every_file_tlc_read_must_be_one_the_fingerprint_expected(self):
        passed = self.root / "passed"
        passed.mkdir()
        modules = {"Alpha": [self.model], "Shared": [self.shared], "Naturals": []}
        good = [str(self.model), str(self.shared), "/unpacked/Naturals.tla"]
        for paths, saved in ((good, True), ([*good, f"{self.root}/alpha/Shared.tla"], False),
                             ([*good, f"{self.root}/base/Naturals.tla"], False),
                             ([*good, "/unpacked/Randomization.tla"], False), ([], False)):
            with self.subTest(paths):
                log = self.write("tlc.log", "".join(f"Parsing file {path}\n" for path in paths))
                try:
                    tla_configs.save_passed(passed, "k", modules, self.search, log, "ok", "1")
                except tla_configs.NotReusable:
                    pass
                self.assertEqual([path.name for path in passed.iterdir()], ["k.json"] if saved else [])
                (passed / "k.json").unlink(missing_ok=True)

    def test_a_result_is_renamed_into_place(self):
        log = self.write("tlc.log", f"Parsing file {self.model}\n")
        passed = self.root / "passed"
        passed.mkdir()
        with mock.patch.object(tla_configs.os, "replace", side_effect=OSError("stopped")):
            with self.assertRaises(OSError):
                tla_configs.save_passed(passed, "k", {"Alpha": [self.model]}, self.search, log, "ok", "1")
        self.assertEqual(list(passed.iterdir()), [])


def real_java() -> str | None:
    """A JDK the runner would use, when the pinned jar is already cached. Never downloads."""
    if not list((REPO / "build" / "tla").glob("tla2tools-*.jar")):
        return None
    candidates = [os.environ.get("JAVA")]
    brew = shutil.which("brew")
    if brew:
        prefix = subprocess.run([brew, "--prefix", "openjdk"], capture_output=True, text=True).stdout.strip()
        candidates.append(f"{prefix}/bin/java" if prefix else None)
    if sys.platform != "darwin":
        candidates.append(shutil.which("java"))
    for candidate in candidates:
        if candidate and os.access(candidate, os.X_OK):
            return candidate
    return None


@unittest.skipUnless(real_java(), "needs a JDK and the cached tla2tools.jar (run check-tla-specs.sh once)")
class RealTlcOutcomeTests(unittest.TestCase):
    """The runner against the real TLC: its exit statuses and banners, and the property split."""

    MODULE = """---- MODULE Tiny ----
EXTENDS Naturals
VARIABLE x
Init == x = 0
Next == x' = (x + 1) % 3
Spec == Init /\\ [][Next]_x /\\ WF_x(Next)
Valid == x < 3
Small == x < 2
Grows == [][x' > x]_x
StaysOne == <>[](x = 1)
StaysTwo == <>[](x = 2)
ReachesTwo == []<>(x = 2)
Step == x = 0 /\\ x' = 1
Halts == Init /\\ [][Step]_x
Broken == x + "one" = 2
====
"""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        (self.root / "Tiny.tla").write_text(self.MODULE, encoding="utf-8")

    def check(self, expect: str, body: str, **env: str) -> subprocess.CompletedProcess:
        cfg = self.root / "Case.cfg"
        cfg.write_text(f"\\* SPEC: Tiny\n\\* EXPECT: {expect}\n{body}", encoding="utf-8")
        clean = {key: value for key, value in os.environ.items() if not key.startswith("TLC_")}
        return subprocess.run(["bash", str(SCRIPT), str(cfg)], capture_output=True, text=True,
                              env={**clean, "JAVA": real_java(), "TLC_WORKERS": "1", "TLC_HEAP": "512m", **env})

    def assert_ok(self, expect: str, body: str, got: str):
        result = self.check(expect, body)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"got: {got};", result.stdout)

    def assert_failed(self, expect: str, body: str, got: str):
        result = self.check(expect, body)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(f"got: {got}", result.stdout)
        self.assertNotIn("all checks passed", result.stdout)

    def test_each_kind_of_result_is_recognised(self):
        self.assert_ok("pass", "SPECIFICATION Spec\nPROPERTY ReachesTwo\n", "no violation")
        self.assert_ok("violation Small", "SPECIFICATION Spec\nINVARIANT Small\n", "Small")
        self.assert_ok("violation Grows", "SPECIFICATION Spec\nPROPERTY Grows\n", "Grows")
        self.assert_ok("violation DEADLOCK", "SPECIFICATION Halts\n", "DEADLOCK")
        self.assert_ok("violation TEMPORAL", "SPECIFICATION Spec\nPROPERTY StaysOne\n", "TEMPORAL (StaysOne)")

    def test_a_real_pass_is_saved_and_reused(self):
        # Fails if TLC's list of the files it read no longer looks as tla_configs.py expects.
        for line in ("1 run now, 0 reused", "0 run now, 1 reused"):
            result = self.check("pass", "SPECIFICATION Spec\nINVARIANT Valid\n",
                                TLC_PASSED_DIR=str(self.root / "passed"))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn(f"TLC checks: {line}", result.stdout, result.stderr)

    def test_a_different_result_fails(self):
        self.assert_failed("violation Small", "SPECIFICATION Spec\nPROPERTY ReachesTwo\n", "no violation;")
        self.assert_failed("violation TEMPORAL", "SPECIFICATION Spec\nINVARIANT Small\n", "Small;")
        self.assert_failed("pass", "SPECIFICATION Spec\nPROPERTY StaysOne\n", "TEMPORAL (StaysOne);")

    def test_tlc_errors_are_never_the_expected_violation(self):
        # An invariant TLC cannot evaluate, and a property the module does not define.
        self.assert_failed("violation Broken", "SPECIFICATION Spec\nINVARIANT Broken\n", "TLC ")
        self.assert_failed("violation TEMPORAL", "SPECIFICATION Spec\nPROPERTY Missing\n", "TLC ")

    def test_several_temporal_properties_are_told_apart(self):
        two = "SPECIFICATION Spec\nPROPERTIES\n    StaysOne\n    ReachesTwo\n"
        self.assert_ok("violation TEMPORAL StaysOne", two, "TEMPORAL (StaysOne); the others hold (ReachesTwo)")
        self.assert_failed("violation TEMPORAL ReachesTwo", two, "no violation;")
        unnamed = self.check("violation TEMPORAL", two)
        self.assertEqual(unnamed.returncode, 1, unnamed.stdout)
        self.assertIn("not run: the config checks several properties (StaysOne, ReachesTwo)", unnamed.stdout)
        both = "SPECIFICATION Spec\nPROPERTY StaysOne StaysTwo ReachesTwo\n"
        self.assert_failed("violation TEMPORAL StaysOne", both,
                           "TEMPORAL (StaysOne); also violated among the others (StaysTwo, ReachesTwo): TEMPORAL;")


class RepositorySpecConventionTests(unittest.TestCase):
    """The conventions DownloadsBase.tla asks every config to follow."""

    def configs(self) -> list[tla_configs.ResolvedConfig]:
        configs = tla_configs.iter_configs(SPECS)
        self.assertTrue(configs)
        return configs

    def test_every_config_declares_a_module_and_an_expectation(self):
        for config in self.configs():
            where = str(config.logical_path.relative_to(SPECS))
            self.assertTrue(config.has_explicit_spec, f"{where}: no explicit SPEC header")
            self.assertTrue(config.spec, f"{where}: no spec")
            # The module sits beside the config, or is shared from the area's base folder.
            homes = [config.folder, config.folder.parent / "base"]
            self.assertTrue(any((home / f"{config.spec}.tla").is_file() for home in homes),
                            f"{where}: no {config.spec}.tla")
            self.assertTrue(config.expect, f"{where}: no expect")
            self.assertRegex(config.expect, r"^(pass|violation [A-Za-z0-9_]+|violation TEMPORAL [A-Za-z0-9_]+)$",
                             where)
            self.assertIn(config.tier, {"default", "deep"}, where)

    def test_a_temporal_expectation_over_several_properties_names_one(self):
        # TLC does not name the liveness property that failed, so the config must (the runner
        # then checks that property alone and the others without it).
        for config in self.configs():
            if not config.expect.startswith("violation TEMPORAL"):
                continue
            properties = list(config.properties)
            named = config.expect.removeprefix("violation TEMPORAL").strip()
            where = str(config.logical_path.relative_to(SPECS))
            if named:
                self.assertIn(named, properties, where)
            else:
                self.assertLessEqual(len(properties), 1, f"{where}: write `EXPECT: violation TEMPORAL "
                                     f"<Property>`; the config checks {', '.join(properties)}")

    def test_layout_is_one_folder_per_module(self):
        loose = [path.name for path in (SPECS / "downloads").iterdir() if path.is_file()]
        self.assertEqual(loose, [], "specs/downloads/ holds module folders only")
        for folder in sorted(path for path in (SPECS / "downloads").iterdir() if path.is_dir()):
            self.assertTrue(list(folder.glob("*.tla")), f"{folder.name}: no module")
            self.assertTrue(tla_configs.iter_folder_configs(folder), f"{folder.name}: no config")

    def test_a_config_name_starts_with_its_kind_or_a_helper_module(self):
        kinds = {"Current", "Liveness", "Faithful", "Mutant", "Finding", "Proposed", "Witness", "Deep", "Projection"}
        for config in self.configs():
            first = config.name.split("-")[0]
            if first in kinds or config.name == "Reducer-Conformance":
                continue
            # A helper module's configs carry its name without the area prefix:
            # downloads/wake/WakeLaunchGate-Current-Gate.cfg, playback/base/BaseSmoke-Current-Smoke.cfg.
            area = config.logical_path.relative_to(SPECS).parts[0].capitalize()
            self.assertEqual(f"{area}{first}", config.spec, config.logical_path.relative_to(SPECS))
            self.assertIn(config.name.split("-")[1], kinds, config.logical_path.relative_to(SPECS))

    def test_expectation_matches_the_kind_in_the_name(self):
        for config in self.configs():
            kinds = set(config.name.split("-"))
            if kinds & {"Faithful", "Mutant", "Finding", "Witness"}:
                self.assertTrue(config.expect.startswith("violation "), config.name)
            elif kinds & {"Current", "Liveness", "Proposed"}:
                self.assertEqual(config.expect, "pass", config.name)

    def test_liveness_configs_do_not_use_symmetry(self):
        for config in self.configs():
            if ("Liveness" in config.name or "FairSpec" in (config.specification or "")
                    or config.expect.startswith("violation TEMPORAL")):
                self.assertIsNone(config.symmetry, f"{config.name}: SYMMETRY is unsound for liveness")

    def test_no_passing_manifest_run_repeats_a_stronger_check(self):
        # Compare effective inputs after applying presets and overrides. A smaller set
        # of assertions over the same graph buys no coverage. Standalone files may
        # contain other TLC directives that the manifest representation cannot see.
        graphs = {}
        for config in self.configs():
            if config.expect != "pass" or config.standalone_path:
                continue
            graph = (config.module_path(), config.tier, config.specification, config.check_deadlock,
                     config.symmetry, config.constraints, frozenset(config.constants), frozenset(config.overrides))
            checks = ({("invariant", name) for name in config.invariants}
                      | {("property", name) for name in config.properties})
            runs = graphs.setdefault(graph, [])
            for previous, other in runs:
                self.assertFalse(checks <= other or other <= checks,
                                 f"consolidate redundant checks in {previous} and {config.logical_path}")
            runs.append((config.logical_path, checks))

    def test_every_faithful_or_mutant_config_has_a_passing_counterpart_module(self):
        modules = {config.spec for config in self.configs()
                   if set(config.name.split("-")) & {"Faithful", "Mutant"}}
        passing = {config.spec for config in self.configs() if config.expect == "pass"}
        self.assertLessEqual(modules, passing)


class TlaPipelineTests(unittest.TestCase):
    def test_macos_pipeline_keeps_the_local_backend_trust_boundary(self):
        result = subprocess.run(
            ["python3", str(REPO / "scripts" / "validate-macos-pipeline.py"),
             str(REPO / ".woodpecker" / "tla.yml"), "--default-branch", "main"],
            capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        pipeline = (REPO / ".woodpecker" / "tla.yml").read_text(encoding="utf-8")
        self.assertNotIn("pull_request", pipeline.split("when:", 1)[1])
        self.assertIn("./scripts/check-tla-specs.sh", pipeline)
        self.assertIn("scripts/check-tla-drift.py", pipeline)
        hygiene = (REPO / ".woodpecker" / "hygiene.yml").read_text(encoding="utf-8")
        self.assertIn("validate-macos-pipeline.py .woodpecker/tla.yml", hygiene)

    def test_pull_requests_run_the_drift_guard_without_the_local_backend(self):
        pipeline = (REPO / ".woodpecker" / "tla-drift.yml").read_text(encoding="utf-8")
        self.assertIn("event: pull_request", pipeline)
        self.assertNotIn("backend: local", pipeline)
        # The range starts at the pull request's own target branch, read at run time.
        self.assertIn('TARGET="$${CI_COMMIT_TARGET_BRANCH:?', pipeline)
        self.assertIn('scripts/check-tla-drift.py "origin/$$TARGET...HEAD"', pipeline)
        self.assertIn('--unshallow origin "+refs/heads/$$TARGET:refs/remotes/origin/$$TARGET"', pipeline)
        commands = [line for line in pipeline.splitlines() if line.lstrip().startswith("- ")]
        self.assertFalse([line for line in commands if "main" in line], "no command may hard-code main")

    def test_woodpecker_pipelines_have_no_unescaped_dollar_signs(self):
        """Woodpecker substitutes variables over the whole file, comments included, before it
        parses the YAML. A lone `$` is replaced by the server (usually with nothing) or, as a
        `${...}` in a comment once did, fails the whole pipeline with "unable to parse variable
        name", so no check reports at all. Shell dollars must be written `$$`."""
        for name in ("tla.yml", "tla-drift.yml"):
            text = (REPO / ".woodpecker" / name).read_text(encoding="utf-8")
            lone = [line for line in text.splitlines() if "$" in line.replace("$$", "")]
            self.assertEqual(lone, [], f".woodpecker/{name} has an unescaped $")

    def test_the_drift_step_compares_against_the_target_branch(self):
        """Run the pipeline's own commands against a PR that targets a release branch."""
        pipeline = (REPO / ".woodpecker" / "tla-drift.yml").read_text(encoding="utf-8")
        commands = [line.strip()[2:] for line in pipeline.split("commands:", 1)[1].splitlines()
                    if line.strip().startswith("- ")]
        # Woodpecker's pre-processing turns every `$$` into `$`; the image setup needs no test. A Mac
        # has no `timeout`.
        steps = [re.sub(r"timeout -k \d+ \d+ ", "", command).replace("$$", "$")
                 .replace("python scripts/", f"{sys.executable} {REPO}/scripts/")
                 .replace("check-tla-drift.py ", "check-tla-drift.py --repo . ")
                 for command in commands if "apt-get" not in command and "rm -rf /var/lib/apt" not in command]
        self.assertEqual(len(steps), 4, steps)
        with tempfile.TemporaryDirectory() as tmp:
            origin, clone = Path(tmp) / "origin", Path(tmp) / "clone"

            def git(*args):
                subprocess.run(["git", *args], cwd=origin, check=True, capture_output=True, text=True)

            def write(relative, text):
                path = origin / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text, encoding="utf-8")

            def commit(message):
                git("add", "-A")
                git("-c", "user.email=test@example.invalid", "-c", "user.name=Tooling Test",
                    "-c", "commit.gpgsign=false", "commit", "-q", "-m", message)

            origin.mkdir()
            git("init", "-q", "--initial-branch=main")
            write("Sources/Session.swift", "// session\n")
            write("specs/area/core/Core.tla", "---- MODULE Core ----\n\\* MODELS: Sources/Session.swift\n====\n")
            commit("baseline")
            # The release branch already holds a spec edit that main does not have.
            git("checkout", "-q", "-b", "release")
            write("specs/area/core/Core.tla",
                  "---- MODULE Core ----\n\\* MODELS: Sources/Session.swift\n\\* updated\n====\n")
            commit("release: update the spec")
            git("checkout", "-q", "-b", "pr", "release")
            write("Sources/Session.swift", "// session\n// pr\n")
            commit("pr: change the session, no spec, no trailer")
            subprocess.run(["git", "clone", "-q", "--depth", "1", "--branch", "pr", origin.as_uri(), str(clone)],
                           check=True, capture_output=True)

            def run(**env):
                clean = {key: value for key, value in os.environ.items() if key != "CI_COMMIT_TARGET_BRANCH"}
                return subprocess.run(["sh", "-ec", "\n".join(steps)], cwd=clone, capture_output=True,
                                      text=True, env={**clean, **env})

            unset = run()
            self.assertNotEqual(unset.returncode, 0, unset.stdout)
            self.assertIn("no target branch", unset.stderr)
            self.assertNotEqual(run(CI_COMMIT_TARGET_BRANCH="bad..name").returncode, 0)
            release = run(CI_COMMIT_TARGET_BRANCH="release")
            self.assertEqual(release.returncode, 1, release.stdout + release.stderr)
            self.assertIn("Sources/Session.swift changed, but its spec did not", release.stdout)
            self.assertIn("in origin/release...HEAD", release.stderr)
            # Measured from main, as the pipeline used to, the same pull request passes: the
            # release branch's earlier spec edit lands in the range and covers the PR's change.
            main = run(CI_COMMIT_TARGET_BRANCH="main")
            self.assertEqual(main.returncode, 0, main.stdout + main.stderr)


if __name__ == "__main__":
    unittest.main()
