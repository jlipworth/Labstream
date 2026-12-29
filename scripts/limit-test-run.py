#!/usr/bin/env python3
"""Run one test command and stop it when a test hangs or the whole run takes too long.

    scripts/limit-test-run.py [--stall SECONDS] [--run SECONDS] -- xcodebuild test ...

Xcode's per-test timeouts, which xcodebuild-versioned.sh turns on for UI tests, end one hung UI test
and let the others go on. This is the limit for everything else: hosted app tests, `swift test`, a
run that hangs between tests, and a run that takes too long as a whole.

It watches the output, which names every XCTest and Swift Testing test as it starts and ends. That
works the same for both libraries, and for xcodebuild and `swift test`.

Two limits apply. `--stall` is the longest time without any test starting or ending, counted from the
first test. A slow run keeps making progress, so only a hang reaches it. `--run` covers everything,
including the build. LABSTREAM_TEST_STALL_LIMIT and LABSTREAM_TEST_RUN_LIMIT override both.

At a limit this names the tests that were running, stops the command and everything it started, shuts
down the simulator named by its destination and exits with 124. Otherwise the output and exit status
are the command's own. Start it after taking the Xcode lease, so time in the queue doesn't count.
"""
from __future__ import annotations

import argparse
import errno
from collections import Counter
import os
from pathlib import Path
import re
import selectors
import signal
import subprocess
import sys
import termios
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from bounded_process import terminate_process_group
from xcode_lease import default_path, inherited

# Longer than the `.timeLimit` of any hosted test, so that test can fail with its own message.
STALL_LIMIT, RUN_LIMIT = 6 * 60, 20 * 60
# One UI test can work for minutes, and a full UI suite takes much longer than a hosted one.
UI_STALL_LIMIT, UI_RUN_LIMIT = 10 * 60, 30 * 60
TIMED_OUT = 124
SHOWN = 20

# Xcode's format for parallel runs, which doesn't say when a test starts.
PARALLEL = re.compile(r"Test case '.+' (passed|failed|skipped) on '")
ESCAPES = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
XCTEST = re.compile(r"Test Case '(.+?)' (started|passed|failed|skipped)\b")
# For example "◇ Test loads() started." and "✔ Test "Loads" with 2 test cases passed after 0.1 seconds."
# The app's log can come before it on the same line. The symbol is an SF Symbol in some terminals.
MARK = r"(?:^|[◇✔✘➜━\U00100000-\U0010ffff])\s*"
SWIFT_TESTING = re.compile(MARK + r"Test (?!run |case |Case |Suite )(.+?)(?: with \d+ test cases?)? "
                           r"(started\.|passed after |failed after |skipped)")
SWIFT_TESTING_ENDED = re.compile(MARK + r"Test run with .+ (?:passed|failed) after ")
# The app's log can also cut such a line in two. The rest follows on a later line.
CUT = re.compile(r"([◇✔✘➜\U00100000-\U0010ffff]\s*Test .*?)\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.")


class Progress:
    """The tests that have started and not ended, from the lines a test command prints."""

    def __init__(self) -> None:
        self.running: Counter[str] = Counter()
        self.last = ""  # The last test that started or ended.
        self.xctest = ""
        self.cut = ""

    def read(self, line: str) -> bool:
        """Return whether the line shows progress."""
        line = ESCAPES.sub("", line)
        if match := XCTEST.search(line):
            name, event = match.groups()
            # XCTest runs one test at a time, so a new one also ends one whose last line was lost.
            self.running.pop(self.xctest, None)
            self.xctest = name if event == "started" else ""
            if self.xctest:
                self.running[name] = 1
        elif match := SWIFT_TESTING.search(line) or (self.cut and SWIFT_TESTING.search(self.cut + line)):
            self.cut = ""
            name, event = match.groups()
            self.running[name] += 1 if event == "started." else -1
            self.running = +self.running
        elif SWIFT_TESTING_ENDED.search(line):
            self.running = Counter({self.xctest: 1} if self.xctest else {})
            return True
        else:
            if match := CUT.search(line):
                self.cut = match[1]
            return bool(PARALLEL.search(line))
        self.last = name
        return True

    def describe(self) -> list[str]:
        if names := list(self.running):
            more = [f"and {len(names) - SHOWN} more"] if len(names) > SHOWN else []
            return [*(f"still running: {name}" for name in names[:SHOWN]), *more]
        return [f"no test was running. The last one was {self.last}." if self.last else "no test had started."]


def argument(command: list[str], name: str) -> str:
    return next((value for flag, value in zip(command, command[1:]) if flag == name), "")


def products(command: list[str]) -> Path | None:
    """The folder that holds this run's own built apps and test runners."""
    if derived := argument(command, "-derivedDataPath"):
        return Path(derived).resolve() / "Build/Products"
    if xctestrun := argument(command, "-xctestrun"):
        return Path(xctestrun).resolve().parent
    return None


def processes(parent: int) -> dict[int, str]:
    """Everything below a process, with start times so a reused PID is never taken for the old one."""
    listing = subprocess.run(["ps", "-axo", "pid=,ppid=,lstart="], capture_output=True, text=True).stdout
    rows = [line.split(None, 2) for line in listing.splitlines()]
    children: dict[int, list[tuple[int, str]]] = {}
    for pid, parent_pid, start in rows:
        children.setdefault(int(parent_pid), []).append((int(pid), start.strip()))
    found: dict[int, str] = {}
    waiting = [parent]
    while waiting:
        for pid, start in children.get(waiting.pop(), []):
            found[pid] = start
            waiting.append(pid)
    return found


def stop_left(before: dict[int, str]) -> None:
    """Stop those that left the process group, as the test process of `swift test` does."""
    for pid, start in before.items():
        now = subprocess.run(["ps", "-o", "lstart=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
        if now == start:
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass


def stop_apps(folder: Path) -> None:
    """Stop apps from this run's own build. macOS doesn't start a test host as xcodebuild's child."""
    listing = subprocess.run(["ps", "-axww", "-o", "pid=,command="], capture_output=True, text=True).stdout
    for line in listing.splitlines():
        pid, _, path = line.strip().partition(" ")
        if path.lstrip().startswith(f"{folder}/"):
            try:
                os.kill(int(pid), signal.SIGKILL)
            except ProcessLookupError:
                pass


def shut_down_simulator(command: list[str]) -> None:
    match = re.search(r"(?:^|,)id=([0-9A-Fa-f-]{36})(?:,|$)", argument(command, "-destination"))
    if not match:
        return
    try:
        # It fails for a simulator that is already off, and for this Mac, which also has an ID.
        subprocess.run(["xcrun", "simctl", "shutdown", match[1]], capture_output=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as error:
        print(f"limit-test-run: could not shut down the simulator: {error}", file=sys.stderr)


def write(descriptor: int, data: bytes) -> None:
    """Unbuffered, so nothing is left to fail at exit when the reader has gone."""
    while data:
        data = data[os.write(descriptor, data):]


def report(lines: list[str]) -> None:
    """Every line carries the prefix, so callers that filter the output can keep them."""
    try:
        write(2, "".join(f"\nlimit-test-run: {line}" for line in lines).encode() + b"\n")
    except OSError:
        pass  # Whoever read the output has gone.


def output_pair(command: list[str]) -> tuple[int, int]:
    """Where to read the command's output, and where the command writes it."""
    if "swift" not in (os.path.basename(part) for part in command):
        return os.pipe()  # xcodebuild writes each line at once.
    # The tests that `swift test` runs hold their output back unless it goes to a terminal, so a
    # test that hangs would never be named.
    reader, writer = os.openpty()
    settings = termios.tcgetattr(writer)
    settings[1] &= ~termios.OPOST  # Keep line endings as they are.
    termios.tcsetattr(writer, termios.TCSANOW, settings)
    return reader, writer


def read_output(reader: int) -> bytes:
    try:
        return os.read(reader, 65536)
    except OSError as error:
        if error.errno == errno.EIO:  # How Linux reports that a terminal's writers have gone.
            return b""
        raise


def watch(process: subprocess.Popen, reader: int, progress: Progress, stall: float, limit: float) -> str:
    """Pass the output on until the command ends. Return why it has to be stopped, if it does."""
    started, moved, pending, reading = time.monotonic(), None, b"", True
    with selectors.DefaultSelector() as selector:
        selector.register(reader, selectors.EVENT_READ)
        while True:
            if reading and selector.select(timeout=0.5):
                if chunk := read_output(reader):
                    # Read the lines before passing them on, so an interrupt never misses a printed one.
                    *lines, pending = (pending + chunk).split(b"\n")
                    # A list, because every line has to be read.
                    if any([progress.read(line.decode(errors="replace")) for line in lines]):
                        moved = time.monotonic()
                    write(1, chunk)
                else:
                    reading = False
            elif process.poll() is not None:
                return ""  # Something it started can keep the output open after it ends.
            elif not reading:
                time.sleep(0.05)
            now = time.monotonic()
            if now - started > limit:
                return f"stopped a run that took longer than {limit:g} seconds."
            if moved is not None and now - moved > stall:
                return f"stopped a run in which no test started or ended for {stall:g} seconds."


def run(command: list[str], stall: float, limit: float) -> int:
    interruptible = True

    def interrupted(signum, frame):
        # Once at most, and never during the cleanup, which would leave the command running.
        nonlocal interruptible
        if interruptible:
            interruptible = False
            raise KeyboardInterrupt

    signals = {signal.SIGINT, signal.SIGTERM, signal.SIGHUP}
    for number in signals:
        signal.signal(number, interrupted)
    lease_fd = inherited(default_path())
    progress = Progress()
    reader, writer = output_pair(command)
    # As in xcode_lease, an interrupt waits until the new process group has an owner.
    mask = signal.pthread_sigmask(signal.SIG_BLOCK, signals)
    try:
        # TERM keeps SwiftPM from redrawing its progress line now that it writes to a terminal.
        process = subprocess.Popen(command, stdout=writer, start_new_session=True,
                                   env={**os.environ, "NSUnbufferedIO": "YES", "TERM": "dumb"},
                                   pass_fds=() if lease_fd is None else (lease_fd,),
                                   preexec_fn=lambda: signal.pthread_sigmask(signal.SIG_SETMASK, mask))
    except OSError as error:
        signal.pthread_sigmask(signal.SIG_SETMASK, mask)
        print(f"limit-test-run: {error}", file=sys.stderr)
        return 127
    finally:
        os.close(writer)
    stopped, at_limit = "was interrupted.", False
    try:
        try:
            signal.pthread_sigmask(signal.SIG_SETMASK, mask)
            stopped = watch(process, reader, progress, stall, limit)
            at_limit = bool(stopped)
        finally:
            interruptible = False
    except KeyboardInterrupt:
        stopped, at_limit = "was interrupted.", False
    except BrokenPipeError:
        stopped = "lost the reader of its output."
    finally:
        # Look first. Once their parent has ended, they can't be told apart from anything else.
        below = processes(process.pid)
        # A caller that cancels this waits only 5 seconds before it kills it.
        terminate_process_group(process, grace=3)
        stop_left(below)
        os.close(reader)
    if not stopped:
        return process.returncode if process.returncode >= 0 else 128 - process.returncode
    if folder := products(command):
        stop_apps(folder)
    report([stopped, *progress.describe()])
    if at_limit:
        shut_down_simulator(command)  # Otherwise the caller does this.
    return TIMED_OUT if at_limit else 130


def seconds(name: str, value: int | None, default: int) -> float:
    text = os.environ.get(name) or value or default
    try:
        if (number := float(text)) > 0:
            return number
    except ValueError:
        pass
    raise SystemExit(f"limit-test-run: {name} must be a positive number of seconds")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--stall", type=int, help=f"default: {STALL_LIMIT}, or {UI_STALL_LIMIT} for UI tests")
    parser.add_argument("--run", type=int, help=f"default: {RUN_LIMIT}, or {UI_RUN_LIMIT} for UI tests")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        parser.error("a command is required after --")
    ui = any("UITests" in part for part in command)
    return run(command,
               seconds("LABSTREAM_TEST_STALL_LIMIT", args.stall, UI_STALL_LIMIT if ui else STALL_LIMIT),
               seconds("LABSTREAM_TEST_RUN_LIMIT", args.run, UI_RUN_LIMIT if ui else RUN_LIMIT))


if __name__ == "__main__":
    sys.exit(main())
