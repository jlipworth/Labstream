"""Run the whole native check against a fake Mac: fake Xcode, simulators and tests, real repo scripts."""
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPTS = Path(__file__).resolve().parents[1]
IPHONE, TV, OTHER = (f"{digit * 8}-0000-0000-0000-000000000000" for digit in "123")

FAKE = '''#!{python}
import json, os, sys, time
from pathlib import Path
name, args, state = Path(sys.argv[0]).name, sys.argv[1:], Path(os.environ["FAKE_STATE"])
devices = json.loads((state / "devices.json").read_text())
fails = os.environ.get("FAKE_FAIL", "").split(",")

def save():
    (state / "devices.json").write_text(json.dumps(devices))

def log(text):
    booted = [udid for udid, device in devices.items() if device["state"] == "Booted"]
    with (state / "events").open("a") as events:
        events.write(json.dumps([text, booted]) + "\\n")

def stuck(what):
    if f"stuck {{what}}" in fails:
        (state / f"stuck-{{os.getpid()}}").touch()
        time.sleep(120)

if name == "uname":
    print("arm64" if args == ["-m"] else "Darwin")
elif name == "sw_vers":
    print("27.0")
elif name == "xcode-select":
    stuck("xcode-select")
    print(state)
elif name == "swift":
    log("swift test")
    print("Executed 3 tests, with 0 failures\\nTest run with 4 tests in 2 suites passed after 0.1 seconds.")
    sys.exit("pmskit" in fails)
elif name == "xcodebuild":
    if "-scheme" not in args:
        stuck(args[0])
        print("Xcode 27.1")
        sys.exit()
    scheme = args[args.index("-scheme") + 1]
    action = "test" if "test" in args else "build"
    log(f"{{action}} {{scheme}}")
    if f"slow {{scheme}}" in fails and action == "test":
        time.sleep(60)
    if action == "test":
        bundle = Path(args[args.index("-derivedDataPath") + 1]) / "Logs/Test/Run.xcresult"
        bundle.mkdir(parents=True)
        passed = 0 if f"empty {{scheme}}" in fails else 5
        failed = f"test {{scheme}}" in fails
        (bundle / "summary").write_text(json.dumps(dict(
            passedTests=passed, failedTests=int(failed), skippedTests=1, expectedFailures=2,
            testFailures=[dict(testName="breaks()")] if failed else [])))
        if root := os.environ.get("TEST_RUNNER_LABSTREAM_DOWNLOAD_TEST_ROOT"):
            (Path(root) / ".used").touch()
        print("◇ Test hangs() started.", flush=True)
        if f"hang {{scheme}}" in fails:
            (state / "hung.pid").write_text(str(os.getpid()))
            time.sleep(120)
        print("✔ Test hangs() passed after 0.1 seconds.", flush=True)
    sys.exit(65 if f"{{action}} {{scheme}}" in fails else 0)
elif args[0] == "--sdk":
    stuck("sdk")
    print("27.0")
elif args[0] == "xcresulttool":
    print((Path(args[args.index("--path") + 1]) / "summary").read_text())
elif args[1:3] == ["list", "devices"]:
    if "list" in fails:
        sys.exit(1)
    stuck("list")
    if (state / "events").exists() and '"shutdown ' in (state / "events").read_text():
        stuck("list after shutdown")
    if args[3:] == ["booted"]:
        for udid, device in devices.items():
            if device["state"] == "Booted":
                print(f"    {{device['name']}} ({{udid}}) (Booted) ")
    else:
        print(json.dumps(dict(devices=dict(all=[dict(udid=udid, **device) for udid, device in devices.items()]))))
elif args[1:3] == ["list", "runtimes"]:
    print(json.dumps(dict(runtimes=[dict(identifier=f"com.apple.CoreSimulator.SimRuntime.{{system}}-27-0", version="27.0")
                                    for system in ("iOS", "tvOS")])))
elif args[1:3] == ["list", "devicetypes"]:
    print(json.dumps(dict(devicetypes=[dict(identifier=f"com.apple.CoreSimulator.SimDeviceType.{{kind}}", name=kind)
                                       for kind in ("iPhone-17-Pro", "Apple-TV-4K-3rd-generation-4K")])))
elif args[1] == "create":
    udid = "{iphone}" if "iPhone" in args[3] else "{tv}"
    devices[udid] = dict(name=args[2], state="Shutdown")
    save()
    print(udid)
elif args[1] in ("bootstatus", "shutdown", "delete"):
    log(f"{{args[1]}} {{args[2]}}")
    if f"{{args[1]}} {{args[2]}}" in fails:
        sys.exit(1)
    if args[1] == "shutdown":
        time.sleep(float(os.environ.get("FAKE_SLOW_SHUTDOWN", 0)))
        devices = json.loads((state / "devices.json").read_text())
    if args[1] == "delete":
        del devices[args[2]]
    else:
        devices[args[2]]["state"] = "Booted" if args[1] == "bootstatus" else "Shutdown"
    save()
else:
    sys.exit(f"unexpected {{name}} {{args}}")
'''


class NativeCheckRunTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.repo, self.state, tools = self.root / "repo", self.root / "state", self.root / "bin"
        shutil.copytree(SCRIPTS, self.repo / "scripts", ignore=shutil.ignore_patterns("tests", "__pycache__"))
        (self.repo / ".gitignore").write_text(".simid*\nbuild/\n__pycache__/\n")
        self.state.mkdir()
        tools.mkdir()
        self.devices({})
        fake = FAKE.format(python=sys.executable, iphone=IPHONE, tv=TV)
        for name in ("uname", "sw_vers", "xcode-select", "swift", "xcodebuild", "xcrun"):
            (tools / name).write_text(fake)
            (tools / name).chmod(0o755)
        self.env = {key: value for key, value in os.environ.items()
                    if not key.startswith(("LABSTREAM_", "MACOS_CI_", "GIT_", "CI_", "WOODPECKER_"))}
        self.env |= {"PATH": f"{tools}:{Path(sys.executable).parent}:{os.environ['PATH']}", "FAKE_STATE": str(self.state),
                     "LABSTREAM_XCODE_LEASE_PATH": str(self.root / "xcode.lease"), "MACOS_CI_MIN_FREE_GB": "0"}
        for command in (["init", "-q", "--initial-branch=main"], ["add", "-A"],
                        ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false",
                         "commit", "-qm", "baseline"]):
            subprocess.run(["git", *command], cwd=self.repo, env=self.env, check=True)

    def devices(self, value=None):
        path = self.state / "devices.json"
        if value is not None:
            path.write_text(json.dumps(value))
        return json.loads(path.read_text())

    def start(self, *arguments, fail="", **env):
        return subprocess.Popen([str(self.repo / "scripts/ci-macos-apple-platforms.sh"), *arguments],
                                env={**self.env, "FAKE_FAIL": fail, **env}, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

    def shorten_queries(self):
        """Questions to Xcode and the simulators get 2 seconds, so a stuck one ends this test soon."""
        script = self.repo / "scripts/ci-macos-apple-platforms.sh"
        text = script.read_text()
        self.assertEqual(text.count("query_limit=120\n"), 1)
        script.write_text(text.replace("query_limit=120\n", "query_limit=2\n"))

    def check(self, *arguments, code, **options):
        process = self.start(*arguments, **options)
        output, _ = process.communicate(timeout=120)
        self.assertEqual(process.returncode, code, output)
        return self.finished(output)

    def finished(self, output):
        """What must hold after every run. Returns {(platform, check): (result, rest of the row)}."""
        self.events = [json.loads(line) for line in (self.state / "events").read_text().splitlines()]
        for event, booted in self.events:
            # A boot is logged before it happens, so nothing may be on then.
            self.assertLessEqual(len(booted), 0 if event.startswith("bootstatus") else 1, self.events)
        runs = self.repo / "build/ci-macos"
        self.assertEqual(list(runs.glob("*/work")), [], "build output was left behind")
        summary = max(runs.glob("*/evidence/summary.txt"), key=lambda path: path.stat().st_mtime_ns)
        self.summary = text = summary.read_text()
        self.assertIn(text.strip(), output)
        rows = {}
        for line in text.strip().splitlines()[2:]:
            if "not selected" not in line:
                rows[line[:9].strip(), line[10:27].strip()] = (line[28:36].strip(), line[45:])
        return rows

    def results(self, rows):
        return {key: result for key, (result, _) in rows.items()}

    ALL_PASSED = {("pmskit", "package tests"): "passed", ("visionos", "app build"): "passed",
                  ("visionos", "app-hosted tests"): "none",
                  **{(platform, check): "passed" for platform in ("macos", "iphone", "tvos")
                     for check in ("app build", "app-hosted tests")}}

    def test_everything_runs_and_no_simulator_is_left(self):
        rows = self.check(code=0)
        self.assertEqual(self.results(rows), self.ALL_PASSED)
        self.assertEqual(rows["pmskit", "package tests"][1], "7 tests")
        self.assertEqual(rows["iphone", "app-hosted tests"][1], "5 passed, 1 skipped, 2 failed as expected")
        self.assertEqual(self.devices(), {}, "simulators this run created must be deleted")
        tests = {event: booted for event, booted in self.events if event.startswith("test ")}
        self.assertEqual(tests, {"test LabstreamMac": [], "test LabstreamMobile": [IPHONE], "test LabstreamTV": [TV]})

    def test_failures_on_some_platforms_do_not_stop_the_others(self):
        rows = self.check(code=1, fail="build Labstream,test LabstreamMac,test LabstreamMobile")
        self.assertEqual(self.results(rows), {
            **self.ALL_PASSED, ("visionos", "app build"): "FAILED", ("macos", "app-hosted tests"): "FAILED",
            ("iphone", "app-hosted tests"): "FAILED"})
        self.assertIn("1 failed", rows["iphone", "app-hosted tests"][1])
        self.assertIn("breaks()", rows["iphone", "app-hosted tests"][1])

    def test_a_failed_package_test_fails_the_run(self):
        self.assertEqual(self.results(self.check("--platform", "pmskit", code=1, fail="pmskit")),
                         {("pmskit", "package tests"): "FAILED"})

    def test_a_failed_build_skips_its_tests_and_the_run_fails(self):
        rows = self.check("--platform", "iphone,tvos", code=1, fail="build LabstreamMobile")
        self.assertEqual(self.results(rows), {
            ("iphone", "app build"): "FAILED", ("iphone", "app-hosted tests"): "SKIPPED",
            ("tvos", "app build"): "passed", ("tvos", "app-hosted tests"): "passed"})

    def test_a_test_run_in_which_nothing_passed_is_a_failure(self):
        rows = self.check("--platform", "macos", code=1, fail="empty LabstreamMac")
        self.assertEqual(rows["macos", "app-hosted tests"], ("FAILED", "0 passed, 1 skipped, 2 failed as expected"))

    def test_a_simulator_that_does_not_boot_is_shut_down_and_reported(self):
        rows = self.check("--platform", "iphone", "--platform", "tvos", code=1, fail=f"bootstatus {IPHONE}")
        self.assertEqual(rows["iphone", "app-hosted tests"][0], "SKIPPED")
        self.assertEqual(rows["tvos", "app-hosted tests"][0], "passed")
        self.assertIn([f"shutdown {IPHONE}", []], self.events)

    def test_another_booted_simulator_is_left_alone_and_none_is_added(self):
        self.devices({OTHER: {"name": "Someone else's", "state": "Booted"}})
        rows = self.check("--platform", "tvos", code=1)
        self.assertEqual(rows["tvos", "app-hosted tests"][0], "SKIPPED")
        self.assertIn("already booted", rows["tvos", "app-hosted tests"][1])
        self.assertEqual(self.devices(), {OTHER: {"name": "Someone else's", "state": "Booted"}})

    def test_a_simulator_that_stays_on_blocks_the_next_one(self):
        rows = self.check("--platform", "iphone,tvos", code=1, fail=f"shutdown {IPHONE}")
        self.assertEqual(rows["iphone", "shut down"][0], "FAILED")
        self.assertEqual(rows["tvos", "app-hosted tests"][0], "SKIPPED")

    def test_an_existing_simulator_is_kept_and_turned_off_first(self):
        self.devices({TV: {"name": "tvwt-mine", "state": "Booted"}})
        (self.repo / ".simid-tvos").write_text(TV + "\n")
        self.check("--platform", "tvos", code=0)
        self.assertEqual(self.devices()[TV]["state"], "Shutdown")

    def test_a_hung_test_is_named_and_the_next_platform_still_runs(self):
        rows = self.check("--platform", "iphone,tvos", code=1, fail="hang LabstreamMobile", LABSTREAM_TEST_STALL_LIMIT="1")
        self.assertIn("still running: hangs()", rows["iphone", "app-hosted tests"][1])
        self.assertEqual(rows["tvos", "app-hosted tests"][0], "passed")

    def wait_for(self, condition, message):
        deadline = time.monotonic() + 60
        while not condition():
            self.assertLess(time.monotonic(), deadline, message)
            time.sleep(0.05)

    def interrupt(self, number, **env):
        """Interrupt a run whose iPhone tests hang. Returns its output."""
        process = self.start("--platform", "iphone", fail="hang LabstreamMobile", **env)
        self.addCleanup(process.kill)
        self.wait_for((self.state / "hung.pid").exists, "the tests never started")
        process.send_signal(number)
        output, _ = process.communicate(timeout=60)
        self.assertNotEqual(process.returncode, 0, output)
        [summary] = (self.repo / "build/ci-macos").glob("*/evidence/summary.txt")
        self.assertRegex(summary.read_text(), r"iphone +app-hosted tests +stopped +\d+s")
        return output

    def is_off(self):
        return self.devices().get(IPHONE, {}).get("state") != "Booted"

    def test_an_interrupted_run_turns_its_simulator_off_and_the_next_one_cleans_up(self):
        for number in (signal.SIGTERM, signal.SIGHUP):
            with self.subTest(number=number):
                shutil.rmtree(self.repo / "build", ignore_errors=True)
                (self.state / "hung.pid").unlink(missing_ok=True)
                output = self.interrupt(number)
                self.assertTrue(self.is_off(), output)
                self.check("--platform", "visionos", code=0)
                self.assertEqual(self.devices(), {})
                self.assertFalse((self.repo / ".simid-iphone").exists())

    def test_a_limit_reached_before_any_test_says_so(self):
        rows = self.check("--platform", "macos", code=1, fail="slow LabstreamMac", LABSTREAM_TEST_RUN_LIMIT="2")
        self.assertIn("than 2 seconds; no test had started; no test results", rows["macos", "app-hosted tests"][1])

    def test_nohup_still_protects_a_run_from_a_closed_terminal(self):
        process = subprocess.Popen(
            ["nohup", sys.executable, str(self.repo / "scripts/xcodebuild-lease.py"), "run", "--", sys.executable,
             str(self.repo / "scripts/run-bounded-command.py"), "--timeout", "60", "--output", str(self.root / "log"),
             "--", "sh", "-c", f"touch {self.root}/started; sleep 1; echo finished"],
            env=self.env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.addCleanup(process.kill)
        self.wait_for((self.root / "started").exists, "it never started")
        process.send_signal(signal.SIGHUP)
        process.communicate(timeout=60)
        self.assertEqual(process.returncode, 0)
        self.assertIn("finished", (self.root / "log").read_text())

    def test_a_slow_shutdown_does_not_cost_the_results(self):
        self.interrupt(signal.SIGTERM, FAKE_SLOW_SHUTDOWN="7")
        self.wait_for(self.is_off, "the simulator stayed on")

    def test_a_run_inside_its_callers_lease_stops_its_step_when_only_it_is_stopped(self):
        caller = ('"$1" --platform iphone & echo $! > "$FAKE_STATE/script.pid"; wait $!; '
                  'case "$(ps -o stat= -p "$(cat "$FAKE_STATE/hung.pid")")" in ""|Z*) echo step-ended ;; esac')
        process = subprocess.Popen(
            [sys.executable, str(self.repo / "scripts/xcodebuild-lease.py"), "run", "--", "bash", "-c", caller, "caller",
             str(self.repo / "scripts/ci-macos-apple-platforms.sh")],
            env={**self.env, "FAKE_FAIL": "hang LabstreamMobile"}, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.addCleanup(process.kill)
        self.wait_for((self.state / "hung.pid").exists, "the tests never started")
        os.kill(int((self.state / "script.pid").read_text()), signal.SIGTERM)
        output, _ = process.communicate(timeout=60)
        self.assertIn("step-ended", output)
        self.assertEqual(self.finished(output)["iphone", "app-hosted tests"][0], "stopped")
        self.assertEqual(self.devices(), {}, output)

    def test_old_evidence_is_never_read_as_new(self):
        old = self.root / "chosen"
        (old / "evidence").mkdir(parents=True)
        process = self.start("--platform", "macos", MACOS_CI_OUTPUT_DIR=str(old))
        self.assertIn("already holds evidence", process.communicate(timeout=60)[0])
        self.assertEqual(process.returncode, 1)

    def test_only_a_simulator_this_run_created_is_deleted(self):
        setup = ["scripts/worktree-sim.sh", "--platform", "tvos", "setup"]
        subprocess.run(setup, cwd=self.repo, env=self.env, check=True, capture_output=True)
        (self.repo / ".simid-tvos").unlink()
        self.check("--platform", "tvos", code=0)
        self.assertEqual(list(self.devices()), [TV], "it existed before, although its record was missing")
        self.devices({})
        self.check("--platform", "tvos", code=0)
        self.assertEqual(self.devices(), {}, "the record was outdated, so this run created it")

    def test_nothing_boots_when_the_simulators_cannot_be_listed(self):
        rows = self.check("--platform", "tvos", code=1, fail="list")
        self.assertEqual(rows["tvos", "app-hosted tests"][0], "SKIPPED")
        self.assertFalse([event for event, _ in self.events if event.startswith("bootstatus")])

    def test_only_the_chosen_platforms_are_checked(self):
        self.check("--platform", "visionos", code=0)
        self.assertEqual([event for event, _ in self.events], ["build Labstream"])
        self.assertIn("tvos      not selected", self.summary)
        process = self.start("--platform", "watchos")
        self.assertIn("unknown platform: watchos", process.communicate(timeout=60)[0])
        self.assertEqual(process.returncode, 2)

    def test_the_next_run_removes_what_an_interrupted_one_left(self):
        old = self.repo / "build/ci-macos/old"
        (old / "work").mkdir(parents=True)
        (old / ".ci-macos-run").touch()
        self.check("--platform", "visionos", code=0)
        self.assertFalse((old / "work").exists())
        self.assertTrue(old.exists())

    def test_cleaning_up_never_leaves_the_runs_folder_or_touches_other_folders(self):
        runs, outside = self.repo / "build/ci-macos", self.root / "outside"
        runs.mkdir(parents=True)
        for folder in (outside, runs / "someone-elses"):
            (folder / "work").mkdir(parents=True)
        (outside / ".ci-macos-run").touch()  # A whole run folder can have been moved and linked back.
        (runs / "linked").symlink_to(outside)
        (runs / "linked-work").mkdir()
        (runs / "linked-work/.ci-macos-run").touch()
        (runs / "linked-work/work").symlink_to(outside / "work")
        (runs / "linked-marker/work").mkdir(parents=True)
        (runs / "linked-marker/.ci-macos-run").symlink_to(outside / ".ci-macos-run")
        self.finished = lambda output: None  # Its check for leftovers would find these.
        self.check("--platform", "visionos", code=0)
        self.assertTrue((outside / "work").is_dir(), "the work folder behind a link was deleted")
        self.assertTrue((runs / "someone-elses/work").is_dir(), "this script didn't make that folder")
        self.assertTrue((runs / "linked-work/work").is_symlink())
        self.assertTrue((runs / "linked-marker/work").is_dir(), "the marker was only a link")

    def test_a_work_folder_that_was_already_there_is_never_deleted(self):
        chosen = self.root / "chosen"
        (chosen / "work").mkdir(parents=True)
        process = self.start("--platform", "visionos", MACOS_CI_OUTPUT_DIR=str(chosen))
        self.assertIn("already holds work", process.communicate(timeout=60)[0])
        self.assertEqual(process.returncode, 1)
        self.assertTrue((chosen / "work").is_dir())

    def test_a_linked_marker_is_never_written_through(self):
        chosen, precious = self.root / "chosen", self.root / "precious"
        precious.write_text("keep")
        chosen.mkdir()
        (chosen / ".ci-macos-run").symlink_to(precious)
        process = self.start("--platform", "visionos", MACOS_CI_OUTPUT_DIR=str(chosen))
        self.assertIn("already holds .ci-macos-run", process.communicate(timeout=60)[0])
        self.assertEqual(process.returncode, 1)
        self.assertEqual(precious.read_text(), "keep")

    def test_a_simulator_that_cannot_be_deleted_fails_the_run_until_a_later_one_deletes_it(self):
        marker = self.repo / f"build/ci-macos/created-simulator-{IPHONE}"
        rows = self.check("--platform", "iphone", code=1, fail=f"delete {IPHONE}")
        self.assertEqual(rows["iphone", "app-hosted tests"][0], "passed")
        self.assertEqual(rows["iphone", "delete simulator"][0], "FAILED")
        self.assertIn(IPHONE, rows["iphone", "delete simulator"][1])
        self.assertTrue(marker.exists())
        rows = self.check("--platform", "visionos", code=1, fail=f"delete {IPHONE}")
        self.assertEqual(rows["-", "delete simulator"][0], "FAILED")
        self.assertTrue(marker.exists())
        self.check("--platform", "visionos", code=0)
        self.assertEqual(self.devices(), {})
        self.assertFalse(marker.exists())

    def test_simulators_of_other_platforms_stay_on(self):
        on = {"name": "iphonewt-mine", "state": "Booted"}
        self.devices({IPHONE: on})
        (self.repo / ".simid-iphone").write_text(IPHONE + "\n")
        self.check("--platform", "pmskit", code=0)
        self.assertEqual(self.devices(), {IPHONE: on})

    def test_a_stuck_question_to_xcode_ends_the_run(self):
        self.shorten_queries()
        for what, message in (("xcode-select", "no active Xcode"), ("-version", "xcodebuild doesn't answer"),
                              ("sdk", "required SDK is unavailable"), ("-showsdks", "couldn't list its SDKs")):
            with self.subTest(what):
                process = self.start("--platform", "visionos", fail=f"stuck {what}")
                self.addCleanup(process.kill)
                output, _ = process.communicate(timeout=60)
                self.assertEqual(process.returncode, 1, output)
                self.assertIn(message, output)

    def test_a_stuck_simulator_list_is_reported_and_the_next_platform_still_runs(self):
        self.shorten_queries()
        rows = self.check("--platform", "iphone,macos", code=1, fail="stuck list")
        self.assertEqual(rows["iphone", "app-hosted tests"], ("SKIPPED", "the simulators couldn't be listed"))
        self.assertEqual(rows["macos", "app-hosted tests"][0], "passed")

    def test_a_simulator_list_that_sticks_at_shutdown_or_deletion_fails_the_run(self):
        self.shorten_queries()
        rows = self.check("--platform", "iphone", code=1,
                          fail=f"shutdown {IPHONE},stuck list after shutdown")
        self.assertEqual(rows["iphone", "shut down"][0], "FAILED")
        self.devices({})
        shutil.rmtree(self.repo / "build")
        (self.repo / "build/ci-macos").mkdir(parents=True)
        (self.repo / f"build/ci-macos/created-simulator-{OTHER}").touch()
        rows = self.check("--platform", "visionos", code=1, fail="stuck list")
        self.assertEqual(rows["-", "delete simulator"][0], "FAILED")


class NativeCheckLaneTests(unittest.TestCase):
    def test_vision_pro_still_has_no_hosted_tests(self):
        """When this fails, add the new lane to ci-macos-apple-platforms.sh, which reports "none" for it."""
        lanes = json.loads((SCRIPTS / "native-test-matrix.json").read_text())["lanes"]
        self.assertEqual(lanes["visionos-hosted"]["status"], "planned")

    def test_every_build_and_hosted_lane_is_covered(self):
        lanes = json.loads((SCRIPTS / "native-test-matrix.json").read_text())["lanes"]
        self.assertEqual({name for name, lane in lanes.items() if lane["kind"] in ("build", "hosted", "correctness")},
                         {"pmskit-correctness", "visionos-build", "visionos-hosted", "macos-build", "macos-hosted",
                          "mobile-build", "mobile-hosted", "tvos-build", "tvos-hosted"})


if __name__ == "__main__":
    unittest.main()
