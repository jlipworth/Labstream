"""Exercise the fixture sweep without booting devices or requiring Xcode."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import textwrap
import unittest


class UIFixtureRunnerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        scripts = self.root / "scripts"
        scripts.mkdir()
        self.runner = scripts / "run-ui-fixtures.sh"
        for script in (self.runner.name, "agent-simulator-common.sh", "ui_fixture_results.py"):
            shutil.copy2(Path(__file__).resolve().parents[1] / script, scripts / script)
        (scripts / "native-test-matrix.json").write_text(json.dumps({"lanes": {
            f"{p}-ui-full": {"command": ["-only-testing:Target/Browse", "-only-testing:Target/Player"]}
            for p in ("iphone", "iphone69", "ipad", "duo", "tvos", "visionos")
        }}))
        target = self.root / "Target"
        target.mkdir()
        (target / "Tests.swift").write_text(textwrap.dedent("""\
            final class Browse: XCTestCase {
                func testMovie() throws {}
                // func testDisabled() {}
                func testHelper(_ name: String) {}
            }
            @MainActor final class Player: XCTestCase {
                func testVideo() {}
            }
            final class Live: XCTestCase {
                func testSignIn() {}
            }
        """))
        (target / "Browse+Resize.swift").write_text(textwrap.dedent("""\
            extension Browse {
                @MainActor func testResize() throws {}
            }
        """))

        def stub(name, code):
            path = scripts / name
            path.write_text("#!/usr/bin/env bash\nset -eu\n" + textwrap.dedent(code))
            path.chmod(0o755)

        stub("xcodebuild-lease.py", """
            if [[ $1 == held ]]; then [[ ${HAS_LEASE:-} == yes ]]; exit; fi
            [[ $1 == run && $2 == --lane && $4 == -- ]]
            shift 4
            HAS_LEASE=yes exec "$@"
        """)
        stub("worktree-sim.sh", """
            [[ $HAS_LEASE == yes && $1 == --platform && $3 == id ]]
            echo "$2" > requested
            echo "worktree-$2"
        """)
        stub("run-bounded-command.py", '[[ $5 == -- ]]; shift 5; exec "$@"')
        stub("ui-test-checkpoints.py", """
            [[ $2 == worktree-visionos && $3 == --out && $5 == -- ]]
            echo image > "$4/home.png"
            shift 5
            exec "$@"
        """)
        stub("native-test-matrix.py", """
            [[ $HAS_LEASE == yes && $1 == full && $4 == --allow-simulator && $5 == --run ]]
            platform=${3#worktree-}
            [[ $2 == "--$platform-sim-id" && $6 == --lane && $7 == "$platform-ui-full" && $8 == --output-dir ]]
            mkdir -p "$9/$7/Build"
            echo 'fixture log' > "$9/test.log"
            if [[ $platform == ipad ]]; then echo "${IPAD_LOG:-}" >> "$9/test.log"; fi
            if [[ -n ${NO_RESULT_CODE:-} ]]; then exit "$NO_RESULT_CODE"; fi
            mkdir -p "$9/$7/Logs/Test/Test.xcresult"
            if [[ -n ${EXTRA_RESULT:-} ]]; then mkdir "$9/$7/Logs/Test/Extra.xcresult"; fi
            if [[ $platform == "${FAIL_LANE:-}" ]]; then exit 65; fi
        """)
        stub("xcrun", r"""
            [[ $HAS_LEASE == yes ]]
            case "$1 $2" in
                "simctl list") printf '{"devices":{"sim":[{"udid":"worktree-%s","state":"%s"}]}}\n' "${DEVICE:-$(cat requested)}" "${STATE:-Shutdown}" ;;
                "simctl bootstatus") echo "boot $3" >> events; [[ -z ${FAIL_BOOT:-} ]] ;;
                "simctl shutdown") echo "stop $3" >> events ;;
                "xcresulttool get")
                    status=Passed
                    name=testResize
                    if [[ $(cat requested) != ipad || -n ${ALL_SKIPPED:-} ]]; then status=Skipped; fi
                    if [[ $(cat requested) == duo && -n ${DRIFT:-} ]]; then name=testOther; fi
                    if [[ $4 == tests ]]; then
                        printf '{"testNodes":[{"nodeType":"Test Plan","children":[
                          {"nodeType":"Test Case","nodeIdentifier":"Browse/testMovie()","result":"Passed","durationInSeconds":152.34},
                          {"nodeType":"Test Case","nodeIdentifier":"Browse/%s()","result":"%s"},
                          {"nodeType":"Test Case","nodeIdentifier":"%s/testVideo()","result":"Passed"}
                        ]}]}' "$name" "$status" "${SUITE:-Player}"
                    elif [[ $status == Passed || -n ${BAD_COUNTS:-} ]]; then
                        echo '{"passedTests":3,"skippedTests":0,"failedTests":0,"result":"Passed"}'
                    else
                        echo '{"passedTests":2,"skippedTests":1,"failedTests":0,"result":"Passed"}'
                    fi ;;
                "xcresulttool export")
                    mkdir "$7"
                    if [[ -z ${NO_SCREEN:-} && "$7" != */visionos-* && "$7" != */visionos/screens ]]; then echo image > "$7/home.png"; fi ;;
                *) exit 1 ;;
            esac
        """)

    def invoke(self, *args, **env):
        return subprocess.run(
            [self.runner, *args], cwd=self.root, capture_output=True, text=True, timeout=15,
            env={**os.environ, "PATH": f"{self.root}/scripts:{os.environ['PATH']}", **env},
        )

    def test_fails_closed_before_boot(self):
        for args in (("all",), ("unknown", "--allow-simulator"), ("ipad", "--allow-simulator", "--live")):
            self.assertEqual(self.invoke(*args).returncode, 2)
        for state in ("Booted", "Booting", "Shutting Down"):
            self.assertNotEqual(self.invoke("iphone", "--allow-simulator", STATE=state).returncode, 0)
        self.assertNotEqual(self.invoke("duo", "--allow-simulator", DEVICE="iphone").returncode, 0)
        self.assertFalse((self.root / "events").exists())

    def test_all_runs_serially_and_propagates_a_failed_lane(self):
        result = self.invoke("all", "--allow-simulator", FAIL_LANE="ipad")
        self.assertEqual(result.returncode, 1)
        self.assertIn("Unsuccessful fixtures: ipad", result.stderr)
        self.assertEqual((self.root / "events").read_text().splitlines(),
                         [f"{action} worktree-{p}" for p in ("iphone", "iphone69", "ipad", "duo", "tvos", "visionos")
                          for action in ("boot", "stop")])
        outputs = list((self.root / "build/ui-fixtures").glob("all-*/*/rc"))
        self.assertEqual(len(outputs), 6)
        for receipt in outputs:
            out = receipt.parent
            self.assertEqual((out / "rc").read_text().strip(), "65" if out.name == "ipad" else "0")
            self.assertTrue((out / "Test.xcresult").is_dir())
            self.assertTrue((out / "summary.json").is_file())
            self.assertFalse(list(out.glob("*-ui-full")))

    def test_all_records_coverage_across_devices_and_requires_a_pass_for_each_case(self):
        result = self.invoke("all", "--allow-simulator")
        self.assertEqual(result.returncode, 0, result.stderr)
        report = next((self.root / "build/ui-fixtures").glob("all-*/coverage.json"))
        data = json.loads(report.read_text())
        self.assertEqual(len(data["byCase"]), 3)
        self.assertEqual(data["byCase"]["Browse/testResize()"]["ipad"], "Passed")
        self.assertEqual(data["byCase"]["Browse/testResize()"]["iphone"], "Skipped")
        self.assertTrue(data["verified"])
        self.assertEqual(data["animationTimeouts"], {})
        for option in ("ALL_SKIPPED", "DRIFT"):
            with self.subTest(option=option):
                result = self.invoke("all", "--allow-simulator", **{option: "1"})
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Browse/testResize()", result.stderr)

    def test_animation_timeouts_are_reported_only_for_the_matching_case_and_device(self):
        warning = "    t =    72.32s App animations complete notification not received, will attempt to continue."
        log = "\n".join([
            warning,
            "Test Case '-[Target.Browse testMovie]' started.",
            warning, warning,
            "Test Case '-[Target.Browse testMovie]' passed (152.34 seconds).",
            warning,
            "Test Case '-[Target.Live testSignIn]' started.",
            warning,
            "Test Case '-[Target.Player testVideo]' started.",
            "Ignored diagnostic text " + warning,
            warning,
        ])
        result = self.invoke("all", "--allow-simulator", IPAD_LOG=log)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("ipad Browse/testMovie()", result.stderr)
        self.assertIn("152.3s", result.stderr)
        self.assertNotIn("testSignIn", result.stderr)
        report = next((self.root / "build/ui-fixtures").glob("all-*/coverage.json"))
        data = json.loads(report.read_text())
        self.assertTrue(data["verified"])
        self.assertEqual(data["animationTimeouts"], {"ipad": {
            "Browse/testMovie()": {"count": 2, "testSeconds": 152.34},
            "Player/testVideo()": {"count": 1, "testSeconds": None},
        }})

    def test_summary_must_account_for_every_reported_test(self):
        result = self.invoke("tvos", "--allow-simulator", BAD_COUNTS="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("counts", result.stderr)

    def test_extension_omitted_from_every_export_fails_even_when_counts_match(self):
        (self.root / "Target/Player+Remote.swift").write_text(textwrap.dedent("""\
            extension Player {
                func testRemoteBack() {}
            }
        """))
        for platform in ("tvos", "all"):
            with self.subTest(platform=platform):
                result = self.invoke(platform, "--allow-simulator")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Missing ['Player/testRemoteBack()']", result.stderr)

    def test_boot_failure_shuts_down_and_missing_screenshots_fail(self):
        for options in (dict(FAIL_BOOT="1"), dict(NO_SCREEN="1")):
            self.assertNotEqual(self.invoke("duo", "--allow-simulator", **options).returncode, 0)
        for out in (self.root / "build/ui-fixtures").iterdir():
            self.assertNotEqual((out / "rc").read_text().strip(), "0")
        self.assertEqual((self.root / "events").read_text().splitlines(),
                         ["boot worktree-duo", "stop worktree-duo"] * 2)

    def test_green_summary_cannot_hide_a_missing_or_unexpected_fixture_class(self):
        for suite in ("Browse", "Unexpected"):
            result = self.invoke("tvos", "--allow-simulator", SUITE=suite)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Missing ['Player']", result.stderr)
        for out in (self.root / "build/ui-fixtures").iterdir():
            self.assertNotEqual((out / "rc").read_text().strip(), "0")

    def test_failed_build_without_result_cleans_only_its_own_lane(self):
        old_run = self.root / "build/ui-fixtures/iphone-old/iphone-ui-full"
        old_run.mkdir(parents=True)
        marker = old_run / "keep"
        marker.touch()
        result = self.invoke("iphone", "--allow-simulator", NO_RESULT_CODE="65")
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(marker.exists())
        out = next((self.root / "build/ui-fixtures").glob("*/test.log")).parent
        self.assertEqual((out / "rc").read_text().strip(), "65")
        self.assertFalse((out / "iphone-ui-full").exists())

    def test_cancellation_stops_the_sweep_and_releases_the_first_device(self):
        result = self.invoke("all", "--allow-simulator", NO_RESULT_CODE="130")
        self.assertEqual(result.returncode, 130, result.stderr)
        self.assertEqual((self.root / "events").read_text().splitlines(),
                         ["boot worktree-iphone", "stop worktree-iphone"])
        out = next((self.root / "build/ui-fixtures").glob("all-*/*/rc")).parent
        self.assertEqual((out / "rc").read_text().strip(), "130")
        self.assertFalse((out / "iphone-ui-full").exists())

    def test_ambiguous_results_are_preserved_for_investigation(self):
        result = self.invoke("tvos", "--allow-simulator", EXTRA_RESULT="1")
        self.assertNotEqual(result.returncode, 0)
        out = next((self.root / "build/ui-fixtures").iterdir())
        self.assertEqual(len(list(out.rglob("*.xcresult"))), 2)
        self.assertNotEqual((out / "rc").read_text().strip(), "0")
