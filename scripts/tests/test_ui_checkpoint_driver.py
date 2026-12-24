from __future__ import annotations

import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import ui_checkpoint_driver as driver  # noqa: E402
from xcode_lease import acquire  # noqa: E402

# A stand-in UI test: reaches two checkpoints, waits for each acknowledgement, prints a secret.
FAKE_TEST = r'''
import os, sys, time, pathlib
d = pathlib.Path(os.environ["LABSTREAM_UI_CHECKPOINT_DIR"])
for name in ("home", "detail"):
    (d / f"{name}.ready").touch()
    for _ in range(200):
        done = d / f"{name}.done"
        if done.exists():
            if done.read_text().startswith("fail"):
                print("FAILED", name); sys.exit(1)
            break
        time.sleep(0.05)
    else:
        sys.exit(3)
print("Type 'hunter22' into SecureTextField and https://review.example.invalid")
'''


class CheckpointDriverTests(unittest.TestCase):
    def run_fake(self, directory: Path, on_checkpoint):
        return driver.run([sys.executable, "-c", FAKE_TEST], checkpoint_dir=directory / "cp",
                          on_checkpoint=on_checkpoint, log_path=directory / "test.log",
                          env={driver.CHECKPOINT_ENV: str(directory / "cp")},
                          secrets=["hunter22", "https://review.example.invalid", ""], timeout=60)

    def test_checkpoints_are_captured_in_order_and_secrets_redacted(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            directory = Path(raw)
            captured: list[str] = []
            code, seen = self.run_fake(directory, captured.append)
            log = (directory / "test.log").read_text()
        self.assertEqual(code, 0)
        self.assertEqual(seen, ["home", "detail"])
        self.assertEqual(captured, ["home", "detail"])
        self.assertNotIn("hunter22", log)
        self.assertNotIn("review.example.invalid", log)
        self.assertIn("<redacted>", log)

    def test_partial_log_line_cannot_block_a_checkpoint_or_leak_a_split_secret(self) -> None:
        sample = """
import os, pathlib, sys, time
d = pathlib.Path(os.environ['LABSTREAM_UI_CHECKPOINT_DIR'])
print('partial hunter', end='', flush=True)
time.sleep(0.1)
(d / 'frame.ready').touch()
for _ in range(100):
    if (d / 'frame.done').exists():
        break
    time.sleep(0.02)
else:
    sys.exit(2)
print('22', end='', flush=True)
"""
        with tempfile.TemporaryDirectory() as raw:
            directory = Path(raw)
            code, seen = driver.run(
                [sys.executable, "-c", sample], checkpoint_dir=directory / "cp",
                on_checkpoint=lambda _: None, log_path=directory / "test.log",
                env={driver.CHECKPOINT_ENV: str(directory / "cp")}, secrets=["hunter22"], timeout=5)
            log = (directory / "test.log").read_text()
        self.assertEqual((code, seen), (0, ["frame"]))
        self.assertIn("partial <redacted>", log)
        self.assertNotIn("hunter", log)

    def test_capture_failure_fails_the_test(self) -> None:
        def explode(name: str) -> None:
            raise RuntimeError(f"no display for hunter22 at {name}")
        with tempfile.TemporaryDirectory() as raw:
            directory = Path(raw)
            code, seen = self.run_fake(directory, explode)
            log = (directory / "test.log").read_text()
        self.assertEqual(code, 1)
        self.assertEqual(seen, [])
        self.assertNotIn("hunter22", log)

    def test_runner_environment_uses_test_runner_prefix(self) -> None:
        self.assertEqual(driver.runner_environment({"A": "1"}), {"TEST_RUNNER_A": "1"})

    def test_nested_build_can_use_the_held_host_lease(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            directory = Path(raw)
            with acquire(directory / "lease", "outer", 0):
                code, _ = driver.run(
                    [sys.executable, str(ROOT / "scripts" / "xcodebuild-lease.py"), "held"],
                    checkpoint_dir=directory / "cp", on_checkpoint=self.fail,
                    log_path=directory / "test.log", timeout=10)
        self.assertEqual(code, 0)

    def test_terminating_checkpoint_cli_stops_the_detached_test_and_releases_its_lease(self) -> None:
        sample = """
import os, pathlib, signal, sys, time
def stop(*_):
    pathlib.Path('stopped').touch()
    sys.exit(0)
signal.signal(signal.SIGTERM, stop)
signal.alarm(10)
os.fstat(int(os.environ['LABSTREAM_XCODE_LEASE_FD']))
pathlib.Path('started').touch()
time.sleep(30)
"""
        with tempfile.TemporaryDirectory() as raw:
            directory = Path(raw)
            lease = directory / "lease"
            with acquire(lease, "fake-sweep", 0) as fd:
                process = subprocess.Popen(
                    [sys.executable, str(ROOT / "scripts/ui-test-checkpoints.py"),
                     "--udid", "STUB", "--out", raw, "--", sys.executable, "-c", sample],
                    cwd=directory, pass_fds=(fd,))
                try:
                    deadline = time.monotonic() + 5
                    while not (directory / "started").exists() and time.monotonic() < deadline:
                        if process.poll() is not None:
                            break
                        time.sleep(0.02)
                    self.assertTrue((directory / "started").exists())
                    process.terminate()
                    self.assertEqual(process.wait(timeout=8), 130)
                    self.assertTrue((directory / "stopped").exists())
                finally:
                    if process.poll() is None:
                        process.kill()
                        process.wait()
            # An orphaned child would still have the lock even after its owner closed the FD.
            with acquire(lease, "next-fake-sweep", 0):
                pass


if __name__ == "__main__":
    unittest.main()
