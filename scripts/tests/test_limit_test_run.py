"""Run the limiter on real processes that print what xcodebuild and swift test print."""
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
sys.path.insert(0, str(SCRIPTS / "tests"))
sys.path.insert(0, str(SCRIPTS))
from _script_loader import load_script  # noqa: E402
import xcode_lease  # noqa: E402

limiter = load_script("limit_test_run", SCRIPTS / "limit-test-run.py")
LIMIT = 60  # Only stops a broken test.
LIST = "import sys, time\nfor line in sys.argv[1:]:\n    print(line, flush=True)\n"


class ProgressTests(unittest.TestCase):
    def running(self, *lines):
        progress = limiter.Progress()
        self.moved = [progress.read(line) for line in lines]
        return progress

    def test_swift_testing_names_are_followed_from_start_to_end(self):
        progress = self.running(
            "◇ Test run started.", "◇ Suite Downloads started.", "◇ Test loads() started.",
            '􀟈  Test "Waits, then passes after a while" started.', "◇ Test retries(count:) started.",
            "◇ Test case passing 1 argument count → 1 to retries(count:) started.",
            "✔ Test loads() passed after 0.001 seconds.", "✔ Test retries(count:) with 2 test cases passed after 0.2 seconds.")
        self.assertEqual(progress.describe(), ['still running: "Waits, then passes after a while"'])
        self.assertEqual(self.moved, [False, False, True, True, True, False, True, True])

    def test_every_way_a_swift_test_ends_counts(self):
        for end in ("✘ Test a() failed after 1.0 seconds with 1 issue.", "➜ Test a() skipped.",
                    '➜ Test a() skipped: "not here"', "✔ Test a() passed after 0.1 seconds with 1 known issue.",
                    "✔ Test run with 9 tests in 2 suites passed after 3.1 seconds.",
                    "✘ Test run with 9 tests failed after 3.1 seconds with 1 issue."):
            with self.subTest(end=end):
                self.assertFalse(self.running("◇ Test a() started.", end).running)

    def test_an_issue_line_is_not_an_end(self):
        self.assertTrue(self.running("◇ Test a() started.", "✘ Test a() recorded an issue at A.swift:3:5: x").running)

    def test_app_log_output_inside_a_line_does_not_hide_the_end_of_a_test(self):
        progress = self.running(
            "◇ Test duplicateRelease() started.", "◇ Test encodeDoesNotGuessTheOutput() started.", "◇ Test hangs() started.",
            "stOutputBarrier✔ Test duplicateRelease() passed after 7.772 seconds.",
            "✔ Test encodeDoesNot2026-12-28 23:45:19.180382-0500 App[1:2] [Downloads] using injected session",
            "2026-12-28 23:45:19.180390-0500 App[1:2] another line",
            "GuessTheOutput() passed after 5.733 seconds.")
        self.assertEqual(progress.describe(), ["still running: hangs()"])

    def test_two_swift_tests_with_one_name_are_counted_separately(self):
        progress = self.running("◇ Test a() started.", "◇ Test a() started.", "✔ Test a() passed after 1 seconds.")
        self.assertEqual(progress.describe(), ["still running: a()"])

    def test_xctest_runs_one_test_at_a_time(self):
        progress = self.running("Test Case '-[App.A testOne]' started.", "log Test Case '-[App.A testTwo]' started.")
        self.assertEqual(progress.describe(), ["still running: -[App.A testTwo]"])
        progress.read("Test Case '-[App.A testTwo]' passed (0.001 seconds).")
        self.assertEqual(progress.describe(), ["no test was running. The last one was -[App.A testTwo]."])
        self.assertTrue(self.running("Test Case 'A.testLinux' started at 2026-01-01 10:00:00.000").running)

    def test_a_long_list_is_cut_short(self):
        progress = self.running(*(f"◇ Test t{number}() started." for number in range(22)))
        self.assertEqual(progress.describe()[-1], "and 2 more")


class LimitedRunTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()

    def command(self, code, *lines, stall=LIMIT, limit=LIMIT, extra=()):
        return [sys.executable, str(SCRIPTS / "limit-test-run.py"), "--stall", str(stall), "--run", str(limit),
                "--", sys.executable, "-c", LIST + code, *lines, *extra]

    def limited(self, *args, env=None, **options):
        return subprocess.run(self.command(*args, **options), capture_output=True, text=True, timeout=LIMIT,
                              env={**os.environ, **(env or {})})

    def wait(self, check):
        deadline = time.monotonic() + LIMIT
        while not check():
            self.assertLess(time.monotonic(), deadline)
            time.sleep(.02)

    def test_a_healthy_run_keeps_its_output_and_status(self):
        for code in (0, 65):
            result = self.limited(f"sys.exit({code})", "◇ Test a() started.", "✔ Test a() passed after 1 seconds.")
            self.assertEqual((result.returncode, result.stderr), (code, ""))
            self.assertEqual(result.stdout, "◇ Test a() started.\n✔ Test a() passed after 1 seconds.\n")

    def test_a_hung_test_is_named_and_stopped(self):
        for line, name in (("◇ Test hangs() started.", "hangs()"), ("Test Case '-[App.A testHangs]' started.", "-[App.A testHangs]")):
            with self.subTest(name=name):
                result = self.limited("time.sleep(600)", line, stall=1)
                self.assertEqual(result.returncode, 124)
                self.assertIn(f"limit-test-run: still running: {name}\n", result.stderr)

    def test_output_that_is_not_about_a_test_does_not_postpone_the_limit(self):
        result = self.limited("while True:\n    print('noise', flush=True)\n    time.sleep(.05)", "◇ Test hangs() started.", stall=1)
        self.assertEqual(result.returncode, 124)

    def test_a_hung_swift_test_is_named_and_its_test_process_stops(self):
        fake = self.root / "swift"
        fake.write_text(f"#!{sys.executable}\nimport time\nprint('\\x1b[90m◇\\x1b[0m Test hangs() started.')\n"
                        "import subprocess\nchild = subprocess.Popen(['sleep', '600'], start_new_session=True)\n"
                        f"open({str(self.root / 'pid')!r}, 'w').write(str(child.pid))\ntime.sleep(600)\n",
                        encoding="utf-8")
        fake.chmod(0o755)
        result = subprocess.run([sys.executable, str(SCRIPTS / "limit-test-run.py"), "--stall", "1", "--run", str(LIMIT),
                                 "--", str(fake), "test"], capture_output=True, text=True, timeout=2 * LIMIT)
        self.assertEqual(result.returncode, 124)
        self.assertIn("limit-test-run: still running: hangs()\n", result.stderr)
        self.assertTrue(result.stdout.endswith("started.\n"))  # Not a terminal's line ending.
        # SwiftPM gives the test process a group of its own, which stopping `swift test` doesn't reach.
        self.assertFalse(self.alive(int((self.root / "pid").read_text())))

    def test_the_stall_limit_waits_for_the_first_test_but_the_run_limit_does_not(self):
        built = self.limited("time.sleep(2)\nprint('◇ Test a() started.')\nprint('✔ Test a() passed after 1 seconds.')", stall=1)
        self.assertEqual(built.returncode, 0, built.stderr)
        stuck = self.limited("time.sleep(600)", limit=1)
        self.assertEqual(stuck.returncode, 124)
        self.assertIn("longer than 1 seconds.\nlimit-test-run: no test had started.", stuck.stderr)

    def test_the_environment_overrides_the_limits(self):
        result = self.limited("time.sleep(600)", env={"LABSTREAM_TEST_RUN_LIMIT": "1"})
        self.assertEqual(result.returncode, 124)
        self.assertIn("positive number", self.limited("", env={"LABSTREAM_TEST_RUN_LIMIT": "0"}).stderr)

    def test_everything_it_started_ends_and_the_lease_is_free(self):
        """A child, and an app from the run's own build that isn't in its process group."""
        app = self.root / "Build/Products/Debug/App"
        app.parent.mkdir(parents=True)
        app.symlink_to(shutil.which("bash"))
        pids = self.root / "pids"
        code = (f"import subprocess\nchild = subprocess.Popen(['sleep', '600'])\n"
                f"app = subprocess.Popen([{str(app)!r}, '-c', 'while :; do sleep 1; done'], start_new_session=True)\n"
                f"time.sleep(.5)\nassert app.poll() is None\n"
                f"open({str(pids)!r}, 'w').write(f'{{child.pid}} {{app.pid}}')\ntime.sleep(600)")
        lock = self.root / "lease"
        env = {k: v for k, v in os.environ.items() if k not in (xcode_lease.FD_ENV, xcode_lease.TOKEN_ENV)}
        lease = [sys.executable, str(SCRIPTS / "xcodebuild-lease.py"), "--lock", str(lock), "run", "--"]
        result = subprocess.run([*lease, *self.command(code, "◇ Test hangs() started.", stall=2,
                                                       extra=("-derivedDataPath", str(self.root)))],
                                capture_output=True, text=True, timeout=LIMIT, env=env)
        self.assertEqual(result.returncode, 124, result.stderr)
        self.assertFalse(xcode_lease.status(lock)["active"])
        for pid in map(int, pids.read_text().split()):
            self.wait(lambda: not self.alive(pid))

    def alive(self, pid):
        state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
        return bool(state) and not state.startswith("Z")

    def test_only_a_time_limit_turns_the_simulator_off(self):
        calls = self.root / "calls"
        fake = self.root / "xcrun"
        fake.write_text(f'#!/bin/sh\necho "$@" >> {calls}\n')
        fake.chmod(0o755)
        udid = "01234567-89AB-CDEF-0123-456789ABCDEF"
        env = {"PATH": f"{self.root}{os.pathsep}{os.environ['PATH']}"}
        for destination in (f"platform=iOS Simulator,id={udid}", f"id={udid}"):
            self.limited("time.sleep(600)", limit=1, extra=("-destination", destination), env=env)
            self.assertEqual(calls.read_text(), f"simctl shutdown {udid}\n")
            calls.unlink()
        self.limited("time.sleep(600)", limit=1, extra=("-destination", "platform=macOS,arch=arm64"), env=env)
        self.limited("", extra=("-destination", f"id={udid}"), env=env)
        self.assertFalse(calls.exists())

    def test_an_interrupted_run_also_names_the_test_and_stops(self):
        proc = subprocess.Popen(self.command("import os\nprint(os.getpid(), flush=True)\ntime.sleep(600)", "◇ Test slow() started."),
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.addCleanup(lambda: proc.kill() if proc.poll() is None else None)
        proc.stdout.readline()
        child = int(proc.stdout.readline())
        proc.send_signal(signal.SIGTERM)
        _, error = proc.communicate(timeout=LIMIT)
        self.assertEqual(proc.returncode, 130)
        self.assertIn("limit-test-run: still running: slow()", error)
        self.assertFalse(self.alive(child))

    def test_a_cancel_during_the_cleanup_still_stops_a_stubborn_test_and_frees_the_lease(self):
        pid = self.root / "pid"
        code = ("import os, signal\nsignal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
                f"open({str(pid)!r}, 'w').write(str(os.getpid()))\nprint('ready', flush=True)\ntime.sleep(600)")
        lock = self.root / "lease"
        env = {k: v for k, v in os.environ.items() if k not in (xcode_lease.FD_ENV, xcode_lease.TOKEN_ENV)}
        for limit, wait in ((1, 2), (LIMIT, 0)):  # Once while a limit is being handled, once before.
            with self.subTest(limit=limit):
                proc = subprocess.Popen([sys.executable, str(SCRIPTS / "xcodebuild-lease.py"), "--lock", str(lock), "run", "--",
                                         *self.command(code, limit=limit)], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env)
                self.addCleanup(lambda: proc.kill() if proc.poll() is None else None)
                self.assertEqual(proc.stdout.readline(), b"ready\n")
                time.sleep(wait)
                proc.terminate()
                proc.communicate(timeout=LIMIT)
                self.wait(lambda: not self.alive(int(pid.read_text())))
                self.assertFalse(xcode_lease.status(lock)["active"])

    def test_a_closed_output_does_not_skip_the_cleanup(self):
        """As when Ctrl-C ends the `grep` that live-probe.sh pipes the output through."""
        for closed in ("stderr", "stdout"):
            with self.subTest(closed=closed):
                read, write = os.pipe()
                pid = self.root / f"pid-{closed}"
                code = f"import os\nopen({str(pid)!r}, 'w').write(str(os.getpid()))\nwhile True:\n    print('x', flush=True)\n    time.sleep(.05)"
                streams = {"stdout": subprocess.DEVNULL, "stderr": subprocess.DEVNULL, closed: write}
                proc = subprocess.Popen(self.command(code), **streams)
                self.addCleanup(lambda: proc.kill() if proc.poll() is None else None)
                os.close(write)
                self.wait(lambda: pid.exists() and pid.read_text())
                os.close(read)
                if closed == "stderr":
                    proc.terminate()
                self.assertEqual(proc.wait(timeout=LIMIT), 130)
                self.assertFalse(self.alive(int(pid.read_text())))

    def test_the_xcodebuild_wrapper_limits_only_test_actions(self):
        fake = self.root / "xcodebuild"
        fake.write_text("#!/bin/sh\necho \"parent: $(ps -o command= -p $PPID)\"\necho \"$@\"\n")
        fake.chmod(0o755)
        env = {k: v for k, v in os.environ.items() if k not in (xcode_lease.FD_ENV, xcode_lease.TOKEN_ENV)}
        env |= {"PATH": f"{self.root}{os.pathsep}{os.environ['PATH']}", xcode_lease.PATH_ENV: str(self.root / "lease")}
        for action, plan, limited, timeouts in (
            ("test", "AppTests", True, False), ("test-without-building", "AppUITests", True, True),
            ("build", "", False, False), ("build-for-testing", "AppUITests", False, False)):
            with self.subTest(action=action):
                output = subprocess.run([str(SCRIPTS / "xcodebuild-versioned.sh"), "-testPlan", plan, action], env=env,
                                        capture_output=True, text=True, timeout=LIMIT, check=True).stdout
                self.assertEqual("limit-test-run.py" in output, limited, output)
                # Xcode's own timeouts made hosted tests stall and fail (#823).
                self.assertEqual("-test-timeouts-enabled YES -default-test-execution-time-allowance 480 " in output,
                                 timeouts, output)
                self.assertEqual("-test-timeouts-enabled" in output, timeouts, output)


class HangCheckTests(unittest.TestCase):
    """The parts of check-test-limits.py that need no Mac."""

    def setUp(self):
        self.check = load_script("check_test_limits", SCRIPTS / "check-test-limits.py")

    def test_each_hosted_lane_runs_only_the_hanging_test(self):
        lanes = self.check.matrix.load_manifest(self.check.matrix.DEFAULT_MANIFEST)["lanes"]
        for lane, target in (("macos-hosted", "LabstreamMacTests"), ("mobile-hosted", "LabstreamTests"), ("tvos-hosted", "LabstreamTVTests")):
            command = self.check.hanging_command(lanes[lane]["command"], "Hang")
            self.assertEqual([part for part in command if "-testing:" in part], [f"-only-testing:{target}/Hang"])

    def test_the_hanging_tests_exist_and_stay_out_of_ordinary_runs(self):
        source = (SCRIPTS.parent / "LabstreamTests/TestLimitHangTests.swift").read_text()
        code = [line for line in source.splitlines() if line and not line.startswith("//")]
        self.assertEqual((code[0], code[-1]), ("#if LABSTREAM_HANGING_TESTS", "#endif"))
        for suite, test in self.check.HANGS.items():
            self.assertIn(suite, source)
            self.assertIn(test.removesuffix("()"), source)

    def test_each_leftover_is_a_failure(self):
        good = dict(code=124, output="limit-test-run: still running: a()", test="a()", products=Path("/b/Products"),
                    processes="7 /other/App", simulator_state="Shutdown", lease={"active": False})
        self.assertEqual(self.check.problems(**good), [])
        for bad in (dict(code=65), dict(output="a()"), dict(processes="7 /b/Products/Debug/App"),
                    dict(simulator_state="Booted"), dict(lease={"active": True})):
            self.assertEqual(len(self.check.problems(**{**good, **bad})), 1, bad)


if __name__ == "__main__":
    unittest.main()
