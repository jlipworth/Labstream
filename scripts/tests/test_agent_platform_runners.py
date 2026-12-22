import json
import os
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]


def stub(path: Path, body: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/usr/bin/env bash\nset -eu\n" + textwrap.dedent(body))
    path.chmod(0o755)


class AgentPlatformRunnerTests(unittest.TestCase):
    def run_script(self, name: str, *arguments: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [str(ROOT / "scripts" / name), *arguments],
            cwd=ROOT,
            text=True,
            capture_output=True,
        )

    def test_platform_runner_help_advertises_scenarios(self) -> None:
        for script, tokens in (
            ("agent-mobile-run.sh", ("fixture-home-passive", "fixture-detail-semantic")),
            ("agent-macos-run.sh", ("fixture-home-passive", "fixture-detail")),
            ("agent-tvos-run.sh",
             ("fixture-home-passive", "fixture-home-semantic", "fixture-player-basic")),
        ):
            with self.subTest(name=script):
                result = self.run_script(script, "--help")
                self.assertEqual(result.returncode, 0, result.stderr)
                for token in tokens:
                    self.assertIn(token, result.stdout)

    def test_simulator_runners_require_explicit_lease_assertion(self) -> None:
        for name, arguments in (
            ("agent-sim-run.sh", ("launch-fixture-home-passive",)),
            ("agent-mobile-run.sh", ("iphone", "fixture-detail-semantic")),
            ("agent-tvos-run.sh", ("fixture-home-semantic",)),
        ):
            with self.subTest(name=name):
                result = self.run_script(name, *arguments)
                self.assertEqual(result.returncode, 2)
                self.assertIn("without --allow-simulator", result.stderr)

    def test_extra_arguments_cannot_pass_non_fixture_switches_as_values(self) -> None:
        for script, args in (
            ("agent-mobile-run.sh", ("iphone", "fixture-home-passive")),
            ("agent-tvos-run.sh", ("fixture-home-passive",)),
            ("agent-sim-run.sh", ("launch-fixture-home-passive",)),
            ("agent-macos-run.sh", ("fixture-home-passive",)),
        ):
            for switch in ("--vp-probe-backend", "-NonFixtureSetting"):
                with self.subTest(script=script, switch=switch):
                    result = self.run_script(script, *args, "--launch-arg", switch)
                    self.assertEqual(result.returncode, 2)
                    self.assertIn("Rejected launch argument", result.stderr)

    def run_fixture(self, script: str, *arguments: str, running_pid: int = 1234, expected_exit: int = 0,
                    mismatched_dylib: bool = False, fatal: bool = False, resize_error: str = "",
                    checkpoint: str = "valid") -> dict:
        """Exercise argument handling, test selection and receipts with no Apple tools or devices."""
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        scripts = root / "scripts"
        scripts.mkdir()
        common = "agent-simulator-common.sh"
        (scripts / common).symlink_to(ROOT / "scripts" / common)

        stub(scripts / "git", 'if [[ $2 == --show-toplevel ]]; then pwd; else echo stub; fi')
        stub(scripts / "worktree-sim.sh", "echo STUB-SIM")
        if arguments[0] == "duo":
            stub(scripts / "sleep", 'exec /bin/sleep 0.2')
        (scripts / "xcodebuild-lease.py").write_text("raise SystemExit(0)\n")
        stub(scripts / "run-bounded-command.py", r"""
            if [[ $6 == xcrun ]]; then
                output=$4
                shift 5
                exec "$@" > "$output"
            fi
            printf '%s\n' "$@" > invocation
            while (($#)); do
                case "$1" in
                    --output) echo stub > "$2" ;;
                    -resultBundlePath)
                        mkdir -p "$2"
                        echo stub > "$2/Info.plist"
                        # Let the asynchronous recording stub start before the runner stops it.
                        for _ in {1..100}; do
                            [[ ! -f "${2%/*}/screen-recording.mp4" ]] || break
                            sleep 0.01
                        done ;;
                esac
                shift
            done
        """)
        (scripts / "record.py").write_text(textwrap.dedent("""
            import pathlib, signal, sys
            signal.signal(signal.SIGINT, lambda *_: sys.exit(0))
            signal.alarm(10)
            pathlib.Path(sys.argv[1]).write_bytes(b"stub")
            signal.pause()
        """))
        stub(scripts / "xcrun", r"""
            case "$1 $2" in
                "devicectl device")
                    [[ $3 == appResize && $4 == start ]] || exit 1
                    echo attempt >> resize-attempts
                    if [[ $RESIZE_ERROR == other ]]; then exit 1; fi
                    if [[ $RESIZE_ERROR == persistent ||
                          ($RESIZE_ERROR == transient && $(wc -l < resize-attempts) -eq 1) ]]; then
                        echo "There is no foreground application to move to the resizable display." >&2
                        exit 1
                    fi
                    exec python3 scripts/record.py resizing ;;
                "simctl list") echo '{"devices":{"test":[{"udid":"STUB-SIM","state":"Shutdown"}]}}' ;;
                "simctl io")
                    if [[ ${5:-} == --display=* ]]; then echo "$4 $5" >> displays; fi
                    if [[ $4 == recordVideo ]]; then
                        exec python3 scripts/record.py "${!#}"
                    fi
                    echo stub > "${!#}" ;;
                "simctl spawn")
                    if [[ $4 == launchctl ]]; then
                        echo "$RUNNING_PID 0 UIKitApplication:org.labstream.Labstream[stub]"
                    elif [[ $SIMULATE_FATAL == 1 ]]; then
                        echo "Fatal error: fixture crash"
                    else
                        echo stub
                    fi ;;
                "simctl launch") echo "org.labstream.Labstream: 1234" ;;
                "simctl get_app_container") echo "$PWD/installed" ;;
                "xcresulttool get")
                    printf '{"result":"Passed","passedTests":%s,"failedTests":0}' "$(grep -c '^-only-testing:' invocation)" ;;
                "xcresulttool export")
                    [[ $CHECKPOINT != missing ]] || exit 1
                    case $(grep '^-only-testing:' invocation | tail -1) in
                        */testJellyfinFixture*) label=fixture-detail-jellyfin ;;
                        */testEmbyFixture*) label=fixture-detail-emby ;;
                        */testFixtureHome*) label=fixture-detail-plex ;;
                        */testRemoteBrowses*) label="TV leaf detail" ;;
                        */testBasicPlayback*) label="basic playback chrome revealed" ;;
                        *) exit 1 ;;
                    esac
                    if [[ $CHECKPOINT == wrong ]]; then label='other screen'; fi
                    printf '[{"attachments":[{"suggestedHumanReadableName":"%s_0_id.png","exportedFileName":"shot.png"}]}]' \
                        "$label" > "$7/manifest.json"
                    if [[ $CHECKPOINT == empty ]]; then touch "$7/shot.png"; else echo image > "$7/shot.png"; fi ;;
            esac
        """)
        if "--skip-build" in arguments:
            lane, sdk = {
                "agent-mobile-run.sh": (arguments[0], "iphonesimulator"),
                "agent-tvos-run.sh": ("tvos-passive", "appletvsimulator"),
                "agent-sim-run.sh": ("visionos", "xrsimulator"),
            }[script]
            products = root / "build" / f"DerivedData-agent-{lane}" / "Build" / "Products"
            product = products / f"Debug-{sdk}" / "Labstream.app"
            stub(product / "Labstream", "exit 0")
            stub(root / "installed" / "Labstream", "exit 0")
            (product / "Labstream.debug.dylib").write_text("current")
            (root / "installed" / "Labstream.debug.dylib").write_text("stale" if mismatched_dylib else "current")
        result = subprocess.run(
            [str(ROOT / "scripts" / script), *arguments, "--allow-simulator"],
            cwd=root, env=dict(os.environ, PATH=f"{scripts}{os.pathsep}{os.environ['PATH']}",
                               RUNNING_PID=str(running_pid), SIMULATE_FATAL=str(int(fatal)),
                               RESIZE_ERROR=resize_error, CHECKPOINT=checkpoint),
            capture_output=True, text=True, timeout=15,
        )
        self.assertEqual(result.returncode, expected_exit, result.stdout + result.stderr)
        receipt = json.loads(next(root.glob("artifacts/*/*/run.json")).read_text())
        self.assertEqual(receipt["exitCode"], expected_exit)
        for path in receipt["artifacts"].values():
            self.assertTrue((root / path).exists(), path)
        if (root / "invocation").exists():
            command = (root / "invocation").read_text().splitlines()
            self.assertEqual(command[command.index("-collect-test-diagnostics") + 1], "never")
            self.assertEqual(command[command.index("-parallel-testing-enabled") + 1], "NO")
            receipt["selectors"] = [arg for arg in command if arg.startswith("-only-testing:")]
        if (root / "displays").exists():
            receipt["displays"] = (root / "displays").read_text().splitlines()
        if (root / "resize-attempts").exists():
            receipt["resizeAttempts"] = len((root / "resize-attempts").read_text().splitlines())
        return receipt

    def test_mac_capture_uses_only_its_new_process(self) -> None:
        with tempfile.TemporaryDirectory(prefix="Mac fixture ") as temporary:
            root = Path(temporary)
            scripts = root / "scripts"
            stub(scripts / "git", 'if [[ $2 == --show-toplevel ]]; then pwd; else echo stub; fi')
            (scripts / "xcodebuild-lease.py").write_text("raise SystemExit(0)\n")
            # Alpine has no macOS shasum. Check the worktree input and the resulting identity.
            stub(scripts / "shasum", r"""
                [[ $1 == -a && $2 == 256 && $(cat) == "$PWD" ]]
                echo "0123456789abcdef  -"
            """)
            stub(scripts / "deploy-macos-to-host.sh", r"""
                [[ $1 == --bundle-id-suffix && $2 == agent-fixture-01234567 && $3 == --no-build ]]
                echo "app: $PWD/Labstream Dev.app"
            """)
            stub(root / "Labstream Dev.app/Contents/MacOS/Labstream", "exit 1")
            stub(scripts / "open", '[[ $1 == -n ]]; touch launched')
            stub(scripts / "pkill", 'echo unexpected >> signals; exit 1')
            stub(scripts / "xcrun", "exit 1")
            stub(scripts / "ps", r"""
                command="$PWD/Labstream Dev.app/Contents/MacOS/Labstream --ui-testing --ui-testing-backend plex"
                if [[ $1 == -axww ]]; then
                    echo "  80000001 $command"
                    if [[ -f launched ]]; then echo "  80000002 $command"; fi
                else
                    [[ $3 == 80000002 && ! -e ended ]] && echo "$command"
                fi
            """)
            # Stub the Bash builtin too. The test never signals a real process.
            (root / "env.sh").write_text('kill() { [[ $1 != -0 ]] || return 1; echo "$*" >> signals; touch ended; }\n')
            stub(scripts / "run-bounded-command.py", 'echo collected > "$4"')
            stub(root / "build/agent-macos-ax-driver", r"""
                [[ $1 == --pid && $2 == 80000002 ]]
                echo '{"status":"passed"}' > "$4"
                echo image > "$6"
                echo image > "$8"
            """)
            command = [str(ROOT / "scripts/agent-macos-run.sh"), "fixture-home-passive",
                       "--fixture", "player", "--launch-arg", "--ui-testing-player-paused", "--skip-build"]
            result = subprocess.run(
                command, cwd=root, env=dict(os.environ, BASH_ENV=str(root / "env.sh"),
                                            PATH=f"{scripts}{os.pathsep}{os.environ['PATH']}"),
                text=True, capture_output=True, timeout=15,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            receipt = json.loads(next(root.glob("artifacts/*/*/run.json")).read_text())
            self.assertEqual(receipt["appPID"], 80000002)
            self.assertEqual(receipt["fixture"], "player")
            self.assertEqual(receipt["launchArguments"][-1], "--ui-testing-player-paused")
            self.assertEqual((root / "signals").read_text().splitlines(), ["80000002"])

    def test_duo_inner_records_the_resizable_display_for_the_entire_capture(self) -> None:
        args = ("agent-mobile-run.sh", "duo", "fixture-home-passive", "--duo-display", "inner",
                "--skip-build", "--duration", "1")
        receipt = self.run_fixture(*args)
        self.assertEqual(receipt["duoDisplay"], "inner")
        self.assertEqual(receipt["displays"], [
            "screenshot --display=resizable", "recordVideo --display=resizable", "screenshot --display=resizable",
        ])
        self.assertEqual(receipt["resizeAttempts"], 1)
        failed = self.run_fixture(*args, resize_error="other", expected_exit=1)
        self.assertEqual(failed["status"], "failed")
        self.assertEqual(failed["resizeAttempts"], 1)

    def test_duo_retries_only_a_missing_foreground_app_with_the_original_pid(self) -> None:
        args = ("agent-mobile-run.sh", "duo", "fixture-home-passive", "--duo-display", "inner",
                "--skip-build", "--duration", "1")
        recovered = self.run_fixture(*args, resize_error="transient")
        self.assertEqual(recovered["resizeAttempts"], 2)
        self.assertEqual(recovered["status"], "passed")
        self.assertEqual(recovered["displays"].count("recordVideo --display=resizable"), 1)
        failed = self.run_fixture(*args, resize_error="persistent", expected_exit=1)
        self.assertEqual(failed["resizeAttempts"], 2)
        self.assertEqual(failed["status"], "failed")
        replaced = self.run_fixture(*args, resize_error="transient", running_pid=4567, expected_exit=1)
        self.assertEqual(replaced["resizeAttempts"], 1)
        for receipt in (failed, replaced):
            self.assertNotIn("recordVideo --display=resizable", receipt["displays"])

    def test_manual_duo_shot_selects_a_display_before_invoking_simctl(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory) / "scripts"
            folder.mkdir()
            helper = folder / "duo-appresize.sh"
            helper.write_text((ROOT / "scripts" / helper.name).read_text())
            (folder / "worktree-sim.sh").write_text("#!/bin/bash\necho STUB-SIM\n")
            (folder / "xcrun").write_text(textwrap.dedent("""\
                #!/bin/bash
                if [[ $2 == list ]]; then echo 'Test (STUB-SIM) (Booted)'; else echo "$@"; fi
            """))
            for path in folder.iterdir():
                path.chmod(0o755)
            for args, display in (([], "resizable"), (["--display", "primary"], "primary"),
                                  (["--display", "primary-1"], "primary-1"), (["--display", "bad"], None)):
                with self.subTest(args=args):
                    call = subprocess.run(
                        [helper, "shot", "test.png", *args], cwd=directory, text=True, capture_output=True,
                        env=dict(os.environ, PATH=f"{folder}{os.pathsep}{os.environ['PATH']}"),
                    )
                    if display is None:
                        self.assertNotEqual(call.returncode, 0)
                        self.assertEqual(call.stdout, "")
                    else:
                        self.assertEqual(call.returncode, 0, call.stderr)
                        self.assertEqual(call.stdout.strip(),
                                         f"simctl io STUB-SIM screenshot --display={display} test.png")

    def test_semantic_mobile_selects_the_requested_backend_and_records_its_card(self) -> None:
        for backend, prefix in (("plex", ""), ("jellyfin", "Jellyfin"), ("emby", "Emby")):
            with self.subTest(backend=backend):
                receipt = self.run_fixture("agent-mobile-run.sh", "iphone", "fixture-detail-semantic",
                                           "--backend", backend)
                method = f"test{prefix}FixtureHomeOpensDetailSemantically"
                selector = f"-only-testing:LabstreamMobileUITests/LabstreamMobileFixtureUITests/{method}"
                self.assertEqual(receipt["selectors"], [selector])
                self.assertEqual(receipt["testMethod"], method)
                rail = f"{backend}-fixture-resume" if prefix else "fixture-resume"
                self.assertEqual(receipt["semanticTargets"]["firstHomeItem"],
                                 f"labstream.home.{rail}.{backend}-orbit")
                self.assertEqual(receipt["semanticTargets"]["detailText"], "A research crew follows a signal")
                self.assertNotIn("installLog", receipt["artifacts"])
                self.assertEqual(Path(receipt["artifacts"]["screenCheckpoint"]), Path(receipt["attachments"]) / "shot.png")
                self.assertTrue(Path(receipt["testSummary"]).is_file())

    def test_passive_evidence_omits_test_results_and_browse_targets_for_player(self) -> None:
        for script, args in (("agent-mobile-run.sh", ("iphone",)), ("agent-tvos-run.sh", ())):
            with self.subTest(script=script):
                receipt = self.run_fixture(script, *args, "fixture-home-passive", "--skip-build",
                                           "--fixture", "player", "--duration", "1")
                self.assertEqual(receipt["driver"], "simctl-passive-fixture")
                self.assertEqual(receipt["appPID"], 1234)
                self.assertEqual(receipt["fixture"], "player")
                self.assertNotIn("semanticTargets", receipt)
                self.assertIn("launchLog", receipt["artifacts"])
                self.assertTrue({"testResult", "testSummary", "attachments", "screenCheckpoint"}.isdisjoint(receipt["artifacts"]))

    def test_semantic_tv_records_actual_test_artifacts(self) -> None:
        for scenario in ("fixture-home-semantic", "fixture-player-basic"):
            with self.subTest(scenario=scenario):
                receipt = self.run_fixture("agent-tvos-run.sh", scenario)
                self.assertEqual(receipt["driver"], "xcuitest-xcuiremote")
                artifacts = receipt["artifacts"]
                self.assertIn("testResult", artifacts)
                self.assertIn("testSummary", artifacts)
                self.assertEqual(Path(artifacts["screenCheckpoint"]), Path(artifacts["attachments"]) / "shot.png")
                self.assertNotIn("launchLog", artifacts)

    def test_semantic_run_requires_its_own_screenshot_after_the_app_exits(self) -> None:
        for args in (("agent-mobile-run.sh", "ipad", "fixture-detail-semantic"),
                     ("agent-tvos-run.sh", "fixture-home-semantic")):
            for fault in ("wrong", "missing", "empty"):
                with self.subTest(script=args[0], fault=fault):
                    receipt = self.run_fixture(*args, checkpoint=fault, expected_exit=1)
                    self.assertEqual(receipt["status"], "failed")
                    self.assertEqual(receipt["assertions"]["result"], "Passed")
                    self.assertIn("screenEnd", receipt["artifacts"])
                    self.assertNotIn("screenCheckpoint", receipt["artifacts"])

    def test_vision_fixture_requires_the_same_running_pid_after_capture(self) -> None:
        args = ("agent-sim-run.sh", "launch-fixture-home-passive", "--skip-build", "--duration", "1",
                "--fixture", "player", "--launch-arg", "--ui-testing-player-paused")
        receipt = self.run_fixture(*args)
        self.assertEqual(receipt["status"], "passed")
        self.assertEqual(receipt["fixture"], "player")
        self.assertEqual(receipt["launchArguments"][-2:], ["player", "--ui-testing-player-paused"])
        self.assertEqual(receipt["appPID"], 1234)
        self.assertEqual(receipt["driver"], "simctl-passive-fixture")
        self.assertIn("screenRecording", receipt["artifacts"])
        stale = self.run_fixture(*args, running_pid=4321, expected_exit=1)
        self.assertEqual(stale["status"], "failed")

    def test_normal_vision_launch_rejects_fixture_options(self) -> None:
        result = self.run_script("agent-sim-run.sh", "launch-home-passive", "--fixture", "player")
        self.assertEqual(result.returncode, 2)
        self.assertIn("require launch-fixture-home-passive", result.stderr)

    def test_semantic_runners_preserve_xcresult_and_machine_summary(self) -> None:
        mobile = (ROOT / "scripts" / "agent-mobile-run.sh").read_text()
        tv = (ROOT / "scripts" / "agent-tvos-run.sh").read_text()
        for source in (mobile, tv):
            self.assertIn("export_test_checkpoint", source)
            self.assertIn("test-summary.json", source)
            self.assertIn("run.json", source)
            self.assertIn("log_start=$(date '+%Y-%m-%d %H:%M:%S')", source)
        common = (ROOT / "scripts" / "agent-simulator-common.sh").read_text()
        self.assertIn("xcresulttool get test-results summary", common)
        self.assertIn("xcresulttool export attachments", common)
        self.assertIn('log show --start "$log_start"', common)

    def test_semantic_evidence_failure_preserves_the_xcode_result(self) -> None:
        for args in (("agent-mobile-run.sh", "iphone", "fixture-detail-semantic"),
                     ("agent-tvos-run.sh", "fixture-player-basic")):
            with self.subTest(script=args[0]):
                receipt = self.run_fixture(*args, fatal=True, expected_exit=1)
                self.assertEqual(receipt["status"], "failed")
                self.assertEqual(receipt["assertions"]["result"], "Passed")

    def test_wrong_pid_stale_debug_code_and_fatal_logs_cannot_pass(self) -> None:
        for args, fault in (
            (("agent-tvos-run.sh", "fixture-home-passive"), {"running_pid": 4321}),
            (("agent-mobile-run.sh", "iphone", "fixture-home-passive"), {"running_pid": 4321}),
            (("agent-mobile-run.sh", "iphone", "fixture-home-passive"), {"fatal": True}),
            (("agent-sim-run.sh", "launch-fixture-home-passive"), {"mismatched_dylib": True}),
        ):
            with self.subTest(script=args[0], fault=fault):
                receipt = self.run_fixture(*args, "--skip-build", "--duration", "1",
                                           expected_exit=1, **fault)
                self.assertEqual(receipt["status"], "failed")

    def test_bounded_command_records_output_and_times_out_process_group(self) -> None:
        runner = ROOT / "scripts" / "run-bounded-command.py"
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "command.log"
            passed = subprocess.run(
                [str(runner), "--timeout", "2", "--output", str(output), "--",
                 "/bin/sh", "-c", "echo bounded-pass"],
                text=True,
                capture_output=True,
            )
            self.assertEqual(passed.returncode, 0, passed.stderr)
            self.assertEqual(output.read_text(), "bounded-pass\n")

            timed_out = subprocess.run(
                [str(runner), "--timeout", "1", "--output", str(output), "--",
                 "/bin/sh", "-c", "sleep 10"],
                text=True,
                capture_output=True,
            )
            self.assertEqual(timed_out.returncode, 124, timed_out.stderr)
            self.assertIn("timed out after 1 seconds", output.read_text())


if __name__ == "__main__":
    unittest.main()
