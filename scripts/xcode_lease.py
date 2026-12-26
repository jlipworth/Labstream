#!/usr/bin/env python3
"""Queue Xcode/GUI lanes across worktrees in FIFO order with an inherited OS lock."""
import argparse
from contextlib import contextmanager
import fcntl
import json
import math
import os
from pathlib import Path
import re
import secrets
import signal
import subprocess
import sys
import time

from bounded_process import terminate_process_group

FD_ENV = "LABSTREAM_XCODE_LEASE_FD"
TOKEN_ENV = "LABSTREAM_XCODE_LEASE_TOKEN"
PATH_ENV = "LABSTREAM_XCODE_LEASE_PATH"


def default_path():
    return Path(os.environ.get(PATH_ENV, str(Path.home() / ".cache/labstream/xcode.lease"))).expanduser().resolve()


def read_owner(path):
    try:
        data = json.loads(Path(str(path) + ".json").read_text())
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def inherited(path):
    try:
        fd = int(os.environ[FD_ENV])
        if not os.environ[TOKEN_ENV]:
            return None
        actual, expected = os.fstat(fd), path.stat()
        return fd if (actual.st_dev, actual.st_ino) == (expected.st_dev, expected.st_ino) and \
            secrets.compare_digest(read_owner(path).get("token", ""), os.environ[TOKEN_ENV]) else None
    except (KeyError, ValueError, OSError, TypeError):
        return None


def open_lock(path):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    return os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)


def _try_lock(fd, mode=fcntl.LOCK_EX):
    try:
        fcntl.flock(fd, mode | fcntl.LOCK_NB)
        return True
    except BlockingIOError:
        return False


def _waiter(ticket):
    """A live waiter holds an exclusive lock. Shared probes never block each other."""
    try:
        with os.fdopen(os.open(ticket, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)) as handle:
            if not _try_lock(handle, fcntl.LOCK_SH):
                data = json.load(handle)
                if time.monotonic() < data["deadline"]:
                    return data
            # Dead or expired, even if the PID was reused or the process is suspended.
            ticket.unlink(missing_ok=True)
    except FileNotFoundError:
        pass  # The waiter left while we were inspecting the queue.
    return None


def _take_turn(path, fd, lane, timeout):
    """Snapshot predecessors and publish our ticket under a short registration lock."""
    directory = Path(str(path) + ".queue")
    started = time.monotonic()
    deadline = started + timeout

    def remaining():
        now = time.monotonic()
        if now >= deadline:
            raise TimeoutError(f"Xcode lease is busy after {now - started:.1f}s. Inspect xcodebuild-lease.py status")
        return deadline - now

    with os.fdopen(open_lock(directory / "registration")) as gate:
        while not _try_lock(gate):
            time.sleep(min(.01, remaining()))

        # Only earlier registrations can delay us. Once they leave, the original
        # flock still excludes older wrappers and inherited command descriptors.
        ahead = sorted(directory.glob("*.wait"), reverse=True)

        def try_admit():
            while ahead and not _waiter(ahead[-1]):
                ahead.pop()
            if ahead or not _try_lock(fd):
                return False
            if timeout:
                remaining()  # A suspended waiter may have expired before taking the lock.
            return True

        if try_admit():
            return
        remaining()  # A zero-timeout try never queues or passes an earlier waiter.

        # Publish only locked, complete tickets. A crash before rename leaves a
        # reusable scratch file. Unique names keep late cleanup from removing a successor.
        pending = directory / "pending"
        ticket = directory / f"{time.monotonic_ns():020d}-{secrets.token_hex(8)}.wait"
        with os.fdopen(open_lock(pending), "w") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            handle.truncate(0)
            json.dump({"pid": os.getpid(), "lane": lane, "started": started, "deadline": deadline}, handle)
            handle.flush()
            try:
                pending.rename(ticket)
                fcntl.flock(gate, fcntl.LOCK_UN)
                while not try_admit():
                    time.sleep(min(.1, remaining()))
            finally:
                ticket.unlink(missing_ok=True)


def _lane(value):
    return value if isinstance(value, str) and re.fullmatch(r"[\w.-]{1,80}", value) else "<redacted>"


def status(path):
    queue = []
    now = time.monotonic()
    for ticket in sorted(Path(str(path) + ".queue").glob("*.wait")):
        waiter = _waiter(ticket)
        if waiter:
            queue.append({"position": len(queue) + 1, "pid": waiter["pid"], "lane": _lane(waiter["lane"]),
                          "waited_seconds": round(max(0, now - waiter["started"]), 1)})
    if not path.exists():
        return {"active": False, "owner": None, "queue": queue}
    fd = open_lock(path)
    try:
        if not _try_lock(fd):
            owner = {k: v for k, v in read_owner(path).items() if k in ("pid", "lane", "workspace", "started_at")}
            if "lane" in owner:
                owner["lane"] = _lane(owner["lane"])
            started = owner.get("started_at")
            elapsed = round(max(0, time.time() - started), 1) if isinstance(started, (int, float)) and math.isfinite(started) else None
            return {"active": True, "owner": owner, "elapsed_seconds": elapsed, "queue": queue}
        return {"active": False, "owner": None, "queue": queue}
    finally:
        os.close(fd)


@contextmanager
def acquire(path, lane, timeout):
    existing = inherited(path)
    if existing is not None:
        yield existing
        return
    lane = _lane(lane)
    fd = open_lock(path)
    try:
        _take_turn(path, fd, lane, timeout)
        token = secrets.token_hex(24)
        owner = {"pid": os.getpid(), "lane": lane, "workspace": str(Path.cwd()),
                 "started_at": time.time(), "token": token}
        owner_path = Path(str(path) + ".json")
        owner_fd = os.open(owner_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
        with os.fdopen(owner_fd, "w") as handle:
            json.dump(owner, handle)
        previous = {key: os.environ.get(key) for key in (FD_ENV, TOKEN_ENV, PATH_ENV)}
        os.environ.update({FD_ENV: str(fd), TOKEN_ENV: token, PATH_ENV: str(path)})
        try:
            yield fd
        finally:
            for key, value in previous.items():
                if value is None:
                    os.environ.pop(key, None)
                else:
                    os.environ[key] = value
    finally:
        os.close(fd)


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--lock", type=Path, default=default_path(), help="Use one common path across all cooperating lanes")
    sub = p.add_subparsers(dest="action", required=True)
    sub.add_parser("status")
    sub.add_parser("held")
    r = sub.add_parser("run")
    r.add_argument("--lane", default="xcodebuild", help="Short non-sensitive label for status")
    r.add_argument("--wait-timeout", type=float, default=3600,
                   help="Wait up to %(default)s seconds by default. Use 0 to try once without passing queued work.")
    r.add_argument("command", nargs=argparse.REMAINDER)
    args = p.parse_args(argv)
    path = args.lock.expanduser().resolve()
    try:
        if args.action == "status":
            print(json.dumps(status(path), indent=2))
            return 0
        if args.action == "held":
            return 0 if inherited(path) is not None else 1
        command = args.command[1:] if args.command[:1] == ["--"] else args.command
        if not command or not math.isfinite(args.wait_timeout) or args.wait_timeout < 0:
            p.error("a command and nonnegative wait timeout are required")
        def interrupted(signum, frame):
            raise KeyboardInterrupt
        signal.signal(signal.SIGTERM, interrupted)
        with acquire(path, args.lane, args.wait_timeout) as fd:
            # Hold SIGTERM/SIGINT while spawning: an interrupt that lands inside Popen, after the
            # fork but before `child` is bound, would otherwise orphan a child that keeps the
            # inherited lease fd (and the Xcode lease) for its whole run. The child gets the
            # caller's original mask back before exec.
            interrupts = {signal.SIGTERM, signal.SIGINT}
            mask = signal.pthread_sigmask(signal.SIG_BLOCK, interrupts)
            try:
                child = subprocess.Popen(command, start_new_session=True, pass_fds=(fd,),
                                         preexec_fn=lambda: signal.pthread_sigmask(signal.SIG_SETMASK, mask))
            except BaseException:
                signal.pthread_sigmask(signal.SIG_SETMASK, mask)
                raise
            try:
                # A pending interrupt is delivered here, inside the block that stops the child.
                signal.pthread_sigmask(signal.SIG_SETMASK, mask)
                code = child.wait()
            finally:
                # Also reap descendants if the leader exited, as Xcode diagnostics can outlive it.
                terminate_process_group(child)
            return code if code >= 0 else 128 - code
    except TimeoutError as exc:
        print(f"xcode-lease: {exc}", file=sys.stderr)
        return 75
    except KeyboardInterrupt:
        return 130
    except (OSError, ValueError) as exc:
        print(f"xcode-lease: {type(exc).__name__}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
