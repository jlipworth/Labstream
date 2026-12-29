"""Host side of the UI-test checkpoint handshake (see `UITestCheckpoint.swift`).

A UI test that reaches a named screen writes `<name>.ready` into the directory named by its
`LABSTREAM_UI_CHECKPOINT_DIR` runner variable and waits for `<name>.done`. This module runs the
test command, calls a capture callback for each checkpoint while the app is held on that screen,
and acknowledges it. A callback that raises writes `fail: <reason>` so the test fails instead of
moving on.

The test command's output can contain private live values (for example XCUITest's "Type '…'"
activity lines), so output is never echoed: every line is redacted against the caller's secret
values before it reaches the private log file.
"""
from __future__ import annotations

import os
import re
import selectors
import signal
import subprocess
import time
from pathlib import Path
from typing import Callable, Iterable, Mapping

from xcode_lease import default_path, inherited

CHECKPOINT_ENV = "LABSTREAM_UI_CHECKPOINT_DIR"
# limit-test-run.py stops UI tests after 30 minutes and names them. This gives it time to do so.
BACKSTOP = float(os.environ.get("LABSTREAM_TEST_RUN_LIMIT") or 30 * 60) + 5 * 60
_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$")


class CheckpointError(RuntimeError):
    pass


def redactor(secrets: Iterable[str]) -> Callable[[str], str]:
    """Return a function that replaces every non-trivial secret value with `<redacted>`."""
    values = sorted({value for value in secrets if value and len(value) >= 3}, key=len, reverse=True)

    def redact(text: str) -> str:
        for value in values:
            text = text.replace(value, "<redacted>")
        return text

    return redact


def runner_environment(values: Mapping[str, str]) -> dict[str, str]:
    """Map test-runner variables to xcodebuild's `TEST_RUNNER_` pass-through names."""
    return {f"TEST_RUNNER_{key}": value for key, value in values.items()}


def run(command: list[str], *, checkpoint_dir: Path, on_checkpoint: Callable[[str], None],
        log_path: Path, env: Mapping[str, str] | None = None, secrets: Iterable[str] = (),
        cwd: Path | None = None, timeout: float = BACKSTOP) -> tuple[int, list[str]]:
    """Run `command`, servicing checkpoints in order. Returns (exit code, checkpoint names)."""
    checkpoint_dir.mkdir(parents=True, exist_ok=True)
    for stale in checkpoint_dir.glob("*.ready"):
        stale.unlink()
    for stale in checkpoint_dir.glob("*.done"):
        stale.unlink()
    redact = redactor(secrets)
    seen: list[str] = []
    full_env = {**os.environ, **(env or {})}
    log_path.parent.mkdir(parents=True, exist_ok=True)
    deadline = time.monotonic() + timeout
    with log_path.open("w", buffering=1) as log, selectors.DefaultSelector() as selector:
        # A nested versioned xcodebuild must inherit the lease held by the checkpoint runner.
        lease_fd = inherited(default_path())
        # As in xcode_lease, defer cancellation until the new process group has
        # an owner. The child must still receive the caller's original signal mask.
        mask = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT, signal.SIGTERM, signal.SIGHUP})
        try:
            process = subprocess.Popen(
                command, cwd=cwd, env=full_env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                bufsize=0, start_new_session=True, pass_fds=() if lease_fd is None else (lease_fd,),
                preexec_fn=lambda: signal.pthread_sigmask(signal.SIG_SETMASK, mask))
        except BaseException:
            signal.pthread_sigmask(signal.SIG_SETMASK, mask)
            raise
        try:
            signal.pthread_sigmask(signal.SIG_SETMASK, mask)
            assert process.stdout is not None
            selector.register(process.stdout, selectors.EVENT_READ)
            open_stream = True
            pending = bytearray()
            while True:
                for ready in sorted(checkpoint_dir.glob("*.ready"), key=lambda p: p.stat().st_mtime):
                    name = ready.stem
                    ready.unlink()
                    done = checkpoint_dir / f"{name}.done"
                    if not _NAME.match(name):
                        done.write_text("fail: invalid checkpoint name")
                        continue
                    try:
                        on_checkpoint(name)
                    except Exception as error:  # surfaced to the test, which then fails
                        done.write_text(f"fail: {redact(str(error))[:300]}")
                        log.write(f"[checkpoint] {name}: capture failed: {redact(str(error))}\n")
                        continue
                    seen.append(name)
                    log.write(f"[checkpoint] {name}: captured\n")
                    done.write_text("ok")
                if open_stream:
                    if selector.select(timeout=0.25):
                        # A command may flush half a line, then wait for a capture.
                        # Read ready bytes only, redacting complete lines so a secret
                        # split across writes never leaks to the log.
                        chunk = os.read(process.stdout.fileno(), 65536)
                        if not chunk:
                            open_stream = False
                            selector.unregister(process.stdout)
                            log.write(redact(pending.decode(errors="replace")))
                        else:
                            pending.extend(chunk)
                            end = pending.rfind(b"\n") + 1
                            if end:
                                log.write(redact(pending[:end].decode(errors="replace")))
                                del pending[:end]
                else:
                    time.sleep(0.25)
                if not open_stream and process.poll() is not None:
                    break
                if time.monotonic() > deadline:
                    raise CheckpointError(f"test command exceeded {int(timeout)}s")
        except BaseException:
            from bounded_process import terminate_process_group
            terminate_process_group(process)
            raise
        finally:
            process.stdout.close()
    return process.returncode, seen
