"""Exercise FIFO admission with real processes and private, per-test lease files."""
import fcntl
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
from xcode_lease import FD_ENV, TOKEN_ENV, acquire, status

CLI = [sys.executable, str(SCRIPTS / "xcodebuild-lease.py")]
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


class LeaseQueueTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.lock = self.root / "lease"
        self.directory = self.root / "lease.queue"
        self.order = self.root / "order"
        self.order.touch()

    def request(self, lane, timeout=None):
        options = [] if timeout is None else ["--wait-timeout", str(timeout)]
        env = {k: v for k, v in os.environ.items() if k not in (FD_ENV, TOKEN_ENV)}
        proc = self.enterContext(subprocess.Popen(
            [*CLI, "--lock", self.lock, "run", "--lane", lane, *options,
             "--", sys.executable, "-c", COMMAND, lane, "private-argument"],
            cwd=self.root, env=env, text=True, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE))
        self.addCleanup(lambda: proc.kill() if proc.poll() is None else None)
        return proc

    def finish(self, proc, code=0):
        _, err = proc.communicate(timeout=8)
        self.assertEqual(proc.returncode, code, err)
        self.assertNotIn("private-argument", err)
        return err

    def queued(self, *processes):
        deadline = time.monotonic() + 5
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
                           pass_fds=(fd,), check=True, timeout=5)
            wrong_token = subprocess.run([*CLI, "held"], env={**os.environ, TOKEN_ENV: "wrong"},
                                         pass_fds=(fd,), timeout=5)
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
        with acquire(self.lock, "holder", 0):
            stalled = self.request("stalled", 2)
            self.queued(stalled)
            follower = self.request("follower")
            self.queued(stalled, follower)
            self.suspend(stalled)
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
            raw = subprocess.check_output([*CLI, "--lock", self.lock, "status"], text=True, timeout=5)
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
