"""Exercise FIFO admission with real processes and private, per-test lease files."""
import fcntl
import json
import os
from pathlib import Path
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import xcode_lease
from xcode_lease import FD_ENV, TOKEN_ENV, acquire, status

CLI = [sys.executable, str(SCRIPTS / "xcodebuild-lease.py")]
LIMIT = 60  # Only stops a broken test. No check depends on how fast the machine is.
# Exclusive creation detects overlapping commands. Closing stdin releases one holder.
COMMAND = """
from pathlib import Path
import sys
with Path("inside").open("x"):
    with Path("order").open("a") as log:
        print(sys.argv[1], file=log)
    sys.stdin.read()
Path("inside").unlink()
"""
# Once the file "later" exists, an hour has passed on the queue's clock.
SKIPPING_CLOCK = """
import runpy, sys, time
from pathlib import Path
real, later = time.clock_gettime, Path("later").absolute()
time.clock_gettime = lambda clock: real(clock) + 3600 * later.exists()
sys.argv = sys.argv[1:]
sys.path.insert(0, str(Path(sys.argv[0]).parent))
runpy.run_path(sys.argv[0], run_name="__main__")
"""
# Run the CLI as Apple's Python 3.9 would: time.monotonic() starts near zero in each process.
PRIVATE_CLOCK = """
import runpy, sys, time
real, base = time.monotonic_ns, time.monotonic_ns()
time.monotonic_ns = lambda: real() - base
time.monotonic = lambda: (real() - base) / 1e9
sys.argv = sys.argv[1:]
sys.path.insert(0, str(__import__("pathlib").Path(sys.argv[0]).parent))
runpy.run_path(sys.argv[0], run_name="__main__")
"""


class LeaseQueueTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.lock = self.root / "lease"
        self.directory = self.root / "lease.queue"
        self.order = self.root / "order"
        self.order.touch()

    def enterContext(self, cm):  # Python 3.9 and 3.10 don't have it.
        value = cm.__enter__()
        self.addCleanup(cm.__exit__, None, None, None)
        return value

    def request(self, lane, timeout=None, clock=None):
        options = [] if timeout is None else ["--wait-timeout", str(timeout)]
        env = {k: v for k, v in os.environ.items() if k not in (FD_ENV, TOKEN_ENV)}
        proc = self.enterContext(subprocess.Popen(
            [sys.executable, *(["-c", clock] if clock else []), CLI[1],
             "--lock", self.lock, "run", "--lane", lane, *options,
             "--", sys.executable, "-c", COMMAND, lane, "private-argument"],
            cwd=self.root, env=env, text=True, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE))
        self.addCleanup(lambda: proc.kill() if proc.poll() is None else None)
        return proc

    def finish(self, proc, code=0):
        _, err = proc.communicate(timeout=LIMIT)
        self.assertEqual(proc.returncode, code, err)
        self.assertNotIn("private-argument", err)
        return err

    def queued(self, *processes):
        deadline = time.monotonic() + LIMIT
        while True:
            snapshot = status(self.lock)
            if [w["pid"] for w in snapshot["queue"]] == [p.pid for p in processes]:
                return snapshot
            self.assertLess(time.monotonic(), deadline, snapshot)
            time.sleep(.01)

    def suspend(self, proc):
        proc.send_signal(signal.SIGSTOP)
        self.assertTrue(os.WIFSTOPPED(os.waitpid(proc.pid, os.WUNTRACED)[1]))

    def test_fifo_including_immediate_repeat_and_nested_command(self):
        with acquire(self.lock, "platform", 0) as fd:
            first = self.request("hosted")
            self.queued(first)
            second = self.request("build")
            self.queued(first, second)
            # Registration of the second waiter proves the first has left the gate.
            self.suspend(first)
            subprocess.run([*CLI, "run", "--wait-timeout", "0", "--", *CLI, "held"],
                           pass_fds=(fd,), check=True, timeout=LIMIT)
            wrong_token = subprocess.run([*CLI, "held"], env={**os.environ, TOKEN_ENV: "wrong"},
                                         pass_fds=(fd,), timeout=LIMIT)
            self.assertEqual(wrong_token.returncode, 1)
            self.queued(first, second)

        # The main flock is free, but the head hasn't had a chance to take it.
        with self.assertRaises(TimeoutError), acquire(self.lock, "platform", 0):
            self.fail("immediate repeat passed queued work")
        repeat = self.request("platform")
        self.queued(first, second, repeat)
        self.finish(self.request("try", 0), 75)
        self.assertFalse(status(self.lock)["active"])
        first.send_signal(signal.SIGCONT)
        for proc, rest in ((first, [second, repeat]), (second, [repeat]), (repeat, [])):
            self.queued(*rest)
            with self.lock.open("r+") as probe, self.assertRaises(BlockingIOError):
                fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.finish(proc)
        self.assertEqual(self.order.read_text().splitlines(), ["hosted", "build", "platform"])
        self.assertFalse(status(self.lock)["active"])
        self.assertEqual(list(self.directory.glob("*.wait")), [])

    def test_cancelled_and_killed_waiters_leave_no_obstruction(self):
        with self.lock.open("w") as legacy:
            fcntl.flock(legacy, fcntl.LOCK_EX)
            cancelled = self.request("cancel")
            self.queued(cancelled)
            killed = self.request("kill")
            self.queued(cancelled, killed)
            follower = self.request("follower")
            self.queued(cancelled, killed, follower)
            killed.kill()
            self.finish(killed, -signal.SIGKILL)
            cancelled.terminate()
            self.finish(cancelled, 130)
        # No status call to clean up for the follower.
        self.finish(follower)
        self.assertEqual(self.order.read_text(), "follower\n")
        self.assertEqual(list(self.directory.glob("*.wait")), [])

    def test_abandoned_ticket_with_a_live_pid_does_not_block_a_try(self):
        with acquire(self.lock, "holder", 0):
            abandoned = self.request("abandoned")
            self.queued(abandoned)
            abandoned.kill()
            self.finish(abandoned, -signal.SIGKILL)
            ticket, = self.directory.glob("*.wait")
            # Simulate PID reuse before the next request observes the abandoned ticket.
            data = json.loads(ticket.read_text())
            ticket.write_text(json.dumps({**data, "pid": os.getpid()}))
        self.finish(self.request("next", 0))
        self.assertFalse(ticket.exists())

    def test_expired_suspended_waiter_cannot_block_or_start_late(self):
        # The clock moves only when the test says so. A real 2-second timeout could run out before
        # both waiters had joined (#794).
        with acquire(self.lock, "holder", 0):
            stalled = self.request("stalled", 1800, SKIPPING_CLOCK)
            self.queued(stalled)
            ticket, = self.directory.glob("*.wait")
            follower = self.request("follower", 7200, SKIPPING_CLOCK)
            self.queued(stalled, follower)
            self.suspend(stalled)
        self.queued(stalled, follower)  # The lease is free, but the first waiter still has its turn.
        os.utime(ticket, (time.time() - 3600,) * 2)
        (self.root / "later").touch()
        self.finish(follower)
        stalled.send_signal(signal.SIGCONT)
        self.finish(stalled, 75)
        self.assertEqual(self.order.read_text(), "follower\n")
        self.assertEqual(list(self.directory.glob("*.wait")), [])

    def test_timeout_includes_registration_and_waiting_on_the_lease(self):
        self.directory.mkdir()
        with (self.directory / "registration").open("w") as gate:
            fcntl.flock(gate, fcntl.LOCK_EX)
            for timeout in (0, .2):
                self.finish(self.request("registration", timeout), 75)
        with acquire(self.lock, "holder", 0):
            self.assertIn("busy", self.finish(self.request("wait", .2), 75))
        self.assertEqual(self.order.read_text(), "")
        self.assertEqual(list(self.directory.glob("*.wait")), [])
        self.finish(self.request("uncontended", 0))

    def test_status_reports_positions_and_durations_without_secrets(self):
        with acquire(self.lock, "holder", 0):
            first = self.request("hosted")
            self.queued(first)
            ticket = json.loads(next(self.directory.glob("*.wait")).read_text())
            self.assertAlmostEqual(ticket["deadline"] - ticket["started"], 3600)
            second = self.request("label --private-argument")
            self.queued(first, second)
            raw = subprocess.check_output([*CLI, "--lock", self.lock, "status"], text=True, timeout=LIMIT)
            self.assertNotIn(os.environ[TOKEN_ENV], raw)
            self.assertNotIn("private-argument", raw)
            snapshot = json.loads(raw)
            self.assertEqual(set(snapshot["owner"]), {"pid", "lane", "workspace", "started_at"})
            self.assertEqual(snapshot["owner"]["lane"], "holder")
            self.assertGreaterEqual(snapshot["elapsed_seconds"], 0)
            waiting = snapshot["queue"]
            self.assertEqual([(w["position"], w["lane"]) for w in waiting], [(1, "hosted"), (2, "<redacted>")])
            self.assertGreaterEqual(waiting[0]["waited_seconds"], waiting[1]["waited_seconds"])
        self.finish(first)
        self.finish(second)
        self.assertEqual(status(self.lock), {"active": False, "owner": None, "queue": []})

    def test_waiters_with_different_monotonic_starts_keep_their_order(self):
        with acquire(self.lock, "holder", 0):
            waiters = []
            for lane, private in (("first", False), ("second", True), ("third", False), ("fourth", True)):
                waiters.append(self.request(lane, clock=PRIVATE_CLOCK if private else None))
                snapshot = self.queued(*waiters)
            time.sleep(.3)
            snapshot = status(self.lock)
            self.assertTrue(all(w["waited_seconds"] >= .3 for w in snapshot["queue"]), snapshot)
        for proc in waiters:
            self.finish(proc)
        self.assertEqual(self.order.read_text().split(), ["first", "second", "third", "fourth"])

    def test_ticket_from_an_older_copy_on_python_3_9_keeps_its_place(self):
        with acquire(self.lock, "holder", 0):
            newer = self.request("newer")
            self.queued(newer)
            # Files written moments apart can get the same time, and then sort by name (#794).
            joined = time.time()
            os.utime(next(self.directory.glob("*.wait")), (joined - 2,) * 2)
            # The older copy counts from its own start, so its deadline looks long past.
            ticket = self.directory / f"{20_000_000:020d}-old.wait"
            with ticket.open("w") as old:
                fcntl.flock(old, fcntl.LOCK_EX)
                json.dump({"pid": 1, "lane": "old", "started": .02, "deadline": 60.02}, old)
                old.flush()
                os.utime(ticket, (joined - 1,) * 2)
                last = self.request("last")
                deadline = time.monotonic() + LIMIT
                while len(status(self.lock)["queue"]) < 3 and time.monotonic() < deadline:
                    time.sleep(.01)
                queue = status(self.lock)["queue"]
                self.assertEqual([w["lane"] for w in queue], ["newer", "old", "last"])
                self.assertLess(queue[1]["waited_seconds"], time.time() - joined + 2)
                # It still expires once it has really waited past its timeout.
                os.utime(ticket, (time.time() - 61,) * 2)
                self.assertEqual([w["lane"] for w in status(self.lock)["queue"]], ["newer", "last"])
                self.assertFalse(ticket.exists())
        self.finish(newer)
        self.finish(last)


class LeaseLogTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.lock = self.root / "xcode.lease"
        self.log = self.root / "xcode-lease-log.jsonl"
        self.env = {k: v for k, v in os.environ.items() if k not in (FD_ENV, TOKEN_ENV)}

    def start(self, code, *options):
        proc = subprocess.Popen([*CLI, "--lock", self.lock, "run", "--lane", "job", *options,
                                 "--", sys.executable, "-c", code, "private-argument"],
                                env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(lambda: (proc.kill(), proc.wait()) if proc.poll() is None else None)
        return proc

    def run_job(self, code="pass", *options):
        return self.start(code, *options).wait(timeout=LIMIT)

    def records(self):
        return [json.loads(line) for line in self.log.read_text().split("\n") if line]

    def summary(self):
        return subprocess.check_output([*CLI, "--lock", self.lock, "status", "--today"],
                                       env=self.env, text=True, timeout=LIMIT)

    def test_jobs_timeouts_and_cancelled_waits_are_logged(self):
        self.assertEqual(self.run_job("raise SystemExit(7)"), 7)
        self.assertEqual(self.run_job("import os; os.kill(os.getpid(), 9)"), 137)
        with acquire(self.lock, "holder", 0):
            self.assertEqual(self.run_job("pass", "--wait-timeout", "0"), 75)
            self.assertEqual(self.run_job("pass", "--wait-timeout", ".2"), 75)
            cancelled = self.start("pass")
            deadline = time.monotonic() + LIMIT
            while not status(self.lock)["queue"] and time.monotonic() < deadline:
                time.sleep(.01)
            cancelled.terminate()
            self.assertEqual(cancelled.wait(timeout=LIMIT), 130)
            # A nested wrapper reuses the lease, so it isn't a separate job.
            subprocess.run([*CLI, "--lock", self.lock, "run", "--", sys.executable, "-c", "pass"],
                           pass_fds=(int(os.environ[FD_ENV]),), check=True, timeout=LIMIT)
        records = self.records()
        self.assertEqual([(r["lane"], r["exit_code"], r["started"] is not None) for r in records],
                         [("job", 7, True), ("job", 137, True), ("job", 75, False), ("job", 130, False),
                          ("holder", None, True)])
        for record in records:
            self.assertEqual(set(record), {"lane", "asked", "started", "ended", "exit_code"})
            self.assertLessEqual(record["asked"], record["started"] or record["ended"])
            self.assertLessEqual(record["started"] or record["asked"], record["ended"])
        self.assertNotIn("private-argument", self.log.read_text())
        self.assertNotIn(str(self.root), self.log.read_text())
        self.assertEqual(stat.S_IMODE(self.log.stat().st_mode), 0o600)

    def test_unusable_log_never_changes_a_job(self):
        elsewhere = self.root / "elsewhere"
        for make in (self.log.mkdir, lambda: self.log.symlink_to(elsewhere), lambda: os.mkfifo(self.log)):
            make()
            self.assertEqual(self.run_job("raise SystemExit(7)"), 7)
            self.assertIn("Held today", self.summary())
            self.log.rmdir() if self.log.is_dir() else self.log.unlink()
        self.assertFalse(elsewhere.exists())
        with mock.patch.object(xcode_lease.os, "write", side_effect=OSError), acquire(self.lock, "full", 0):
            pass
        self.log.write_bytes(b'\xff\n[]\n{"lane": 1}\n{"lane": "cut sho')
        self.assertEqual(self.run_job(), 0)
        self.assertIn("by 1 job(s)", self.summary())
        with mock.patch.object(Path, "read_text", side_effect=PermissionError):
            self.assertIn("can't be read (PermissionError)", xcode_lease.today(self.lock))

    def test_interrupt_while_logging_keeps_the_jobs_exit_code(self):
        def interrupt(*_):
            raise KeyboardInterrupt

        previous = signal.getsignal(signal.SIGTERM)
        self.addCleanup(signal.signal, signal.SIGTERM, previous)
        with mock.patch.dict(os.environ, self.env, clear=True), \
                mock.patch.object(xcode_lease, "_log", side_effect=interrupt):
            for code in (0, 7):
                self.assertEqual(xcode_lease.main(["--lock", str(self.lock), "run", "--", sys.executable,
                                                   "-c", f"raise SystemExit({code})"]), code)

    def test_nested_command_without_the_lease_fails_instead_of_waiting_for_itself(self):
        nested = [*CLI, "--lock", str(self.lock), "run", "--lane", "nested", "--wait-timeout", str(10 * LIMIT), "--", "true"]
        with acquire(self.lock, "job", 0):
            hidden = subprocess.run(nested, capture_output=True, text=True, timeout=LIMIT)  # Closes the descriptor.
            self.assertEqual(hidden.returncode, 2)
            self.assertIn("close_fds=False", hidden.stderr)
            self.assertNotIn(os.environ[TOKEN_ENV], hidden.stderr)
            leftover = dict(os.environ)  # For a process that outlives this job.
        self.assertEqual([record["lane"] for record in self.records()], ["job"])  # It never queued.
        # After the job, its token means nothing, whether the lease is free or someone else has it.
        subprocess.run(nested, env=leftover, check=True, timeout=LIMIT)
        with acquire(self.lock, "other", 0):
            busy = subprocess.run([*nested[:-3], "0", "--", "true"], env=leftover, capture_output=True, timeout=LIMIT)
        self.assertEqual(busy.returncode, 75)

    def test_python_callers_log_failures(self):
        for error, code in ((SystemExit("failed"), 1), (SystemExit(3), 3), (SystemExit(), 0), (RuntimeError(), 1)):
            with self.assertRaises(type(error)), acquire(self.lock, "caller", 0):
                raise error
            self.assertEqual(self.records()[-1]["exit_code"], code)
        with acquire(self.lock, "caller", 0, {"exit_code": 65}):
            pass
        self.assertEqual(self.records()[-1]["exit_code"], 65)

    def test_today_ignores_the_owner_file_of_an_ended_job(self):
        with acquire(self.lock, "ended", 0):
            pass
        with self.lock.open("r+") as probe:  # As a concurrent status call would.
            fcntl.flock(probe, fcntl.LOCK_EX)
            self.assertTrue(status(self.lock)["active"])
            self.assertNotIn("still running", self.summary())

    def test_concurrent_lines_stay_whole_and_rotation_bounds_the_log(self):
        code = """
import sys
from pathlib import Path
import xcode_lease
xcode_lease.LOG_BYTES = int(sys.argv[2])
for number in range(200):
    xcode_lease._log(Path(sys.argv[1]), {"writer": sys.argv[3], "number": number})
"""
        older = Path(f"{self.log}.1")
        for limit in (1_000_000, 20_000, 2_000):
            writers = [subprocess.Popen([sys.executable, "-c", code, self.lock, str(limit), str(n)],
                                        env={**self.env, "PYTHONPATH": str(SCRIPTS)}) for n in range(4)]
            self.assertEqual([w.wait(timeout=LIMIT) for w in writers], [0] * 4)
            files = [f for f in (self.log, older) if f.exists()]
            records = [json.loads(line) for f in files for line in f.read_text().split("\n") if line]
            if limit > 20_000:  # Nothing is lost before the older file is replaced.
                self.assertEqual(len({(r["writer"], r["number"]) for r in records}), 800)
            # A writer that stalls while it rotates lets the others run past the limit meanwhile, so
            # how far they get depends on the machine. The next write must bring the log back.
            with mock.patch.object(xcode_lease, "LOG_BYTES", limit):
                xcode_lease._log(self.lock, {"writer": "last"})
                self.assertLessEqual(self.log.stat().st_size if self.log.exists() else 0, limit)
                for file in (self.log, older):
                    file.unlink(missing_ok=True)
                # One writer never passes the limit by more than the line that crosses it.
                for number in range(2 * limit // 1_000 if limit <= 20_000 else 0):
                    xcode_lease._log(self.lock, {"writer": "x" * 900, "number": number})
                    for file in (self.log, older):
                        self.assertLess(file.stat().st_size if file.exists() else 0, limit + 1_000)
            for file in (self.log, older):
                file.unlink(missing_ok=True)

    def test_today_reports_totals_and_warnings(self):
        now = time.mktime((2026, 1, 15, 12, 0, 0, 0, 0, -1))
        midnight, minute = now - 12 * 3600, 60

        def write(*jobs):
            self.log.write_text("".join(json.dumps(dict(zip(
                ("lane", "asked", "started", "ended", "exit_code"), (*job, 0)))) + "\n" for job in jobs))
            with mock.patch.object(xcode_lease.time, "time", return_value=now):
                return xcode_lease.today(self.lock)

        self.assertEqual(write(), "Held today: 0m 00s by 0 job(s)\nWaits: none logged")
        text = write(("yesterday", midnight - 7200, midnight - 7000, midnight - 10),
                     ("iphone-ui-full", midnight - 600, midnight - 600, midnight + 10 * minute),
                     ("build", now - 3600, now - 3600 + 2 * minute, now - 3600 + 22 * minute),
                     ("gave-up", now - 1200, None, now - 600))
        self.assertIn("Held today: 30m 00s by 2 job(s)", text)  # Only the part after midnight.
        self.assertIn("Waits: median 6m 00s, longest 10m 00s, from 2 request(s)", text)
        self.assertIn("  20m 00s  build  (11:02 to 11:22)", text)
        self.assertIn("Warning: held longer than 15m 00s: 20m 00s  build", text)
        self.assertIn("Warning: the median wait is longer than 5m 00s.", text)
        self.assertNotIn("held longer than 25m", text)
        self.assertNotIn("yesterday", text)
        self.assertIn("Warning: held longer than 25m 00s", write(("tvos-ui-full", now - 1600, now - 1600, now)))
        self.assertNotIn("Warning", write(("fixture-simulator-iphone", now - 1200, now - 1200, now)))
        self.assertNotIn("Warning", write(("build", now - 600, now - 600, now)))

        with acquire(self.lock, "current", 0):
            self.assertRegex(xcode_lease.today(self.lock), r"current  \(\d\d:\d\d to still running\)")
