#!/usr/bin/env python3
"""Queue Xcode/GUI lanes across worktrees in FIFO order with an inherited OS lock."""
import argparse
from contextlib import contextmanager
from datetime import datetime
import fcntl
import json
import math
import os
from pathlib import Path
import re
import secrets
import signal
import stat
import statistics
import subprocess
import sys
import time

from bounded_process import terminate_process_group

FD_ENV = "LABSTREAM_XCODE_LEASE_FD"
TOKEN_ENV = "LABSTREAM_XCODE_LEASE_TOKEN"
PATH_ENV = "LABSTREAM_XCODE_LEASE_PATH"

# Queue times are compared between processes, so they need a clock that all processes share.
# Apple's Python 3.9 starts time.monotonic() near zero in each process. CLOCK_UPTIME_RAW counts
# from boot and is what newer Pythons use for time.monotonic() on macOS, so older copies of this
# script agree with it. It stops while the Mac sleeps, so sleep doesn't use up a waiter's timeout.
# Linux has no such clock, and its CLOCK_MONOTONIC is already shared.
QUEUE_CLOCK = getattr(time, "CLOCK_UPTIME_RAW", time.CLOCK_MONOTONIC)

# `status --today` warns past these limits, in seconds. They are starting guesses.
HOLD_LIMIT = 15 * 60
UI_HOLD_LIMIT = 25 * 60
UI_LANE = re.compile(r"(^|[._-])ui([._-]|$)|^fixture-simulator-")  # For example, iphone-ui-full.
MEDIAN_WAIT_LIMIT = 5 * 60
LONGEST_HOLDS = 5
LOG_BYTES = 1_000_000  # The log rotates once past this size and keeps one older file.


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


class HiddenLeaseError(ValueError):
    """This process runs inside the job that holds the lease, but can't see the lease."""


def _check_not_hidden(path):
    """Refuse to queue behind the job we are part of, which would wait for us until the timeout."""
    token = os.environ.get(TOKEN_ENV)
    if not token or not secrets.compare_digest(str(read_owner(path).get("token", "")).encode(), token.encode()):
        return
    with os.fdopen(open_lock(path)) as probe:
        if _try_lock(probe, fcntl.LOCK_SH):
            return  # That job has ended. Its owner file stays behind.
    raise HiddenLeaseError("This command is part of the job that holds the Xcode lease, but the lease wasn't "
                           "passed on to it, so it would wait for itself. In Python, start it with close_fds=False.")


def open_lock(path):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    return os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)


def _try_lock(fd, mode=fcntl.LOCK_EX):
    try:
        fcntl.flock(fd, mode | fcntl.LOCK_NB)
        return True
    except BlockingIOError:
        return False


def _now():
    return time.clock_gettime(QUEUE_CLOCK)


def _waiter(ticket):
    """A live waiter holds an exclusive lock. Shared probes never block each other."""
    try:
        with os.fdopen(os.open(ticket, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)) as handle:
            if not _try_lock(handle, fcntl.LOCK_SH):
                data = json.load(handle)
                written = os.fstat(handle.fileno()).st_mtime
                # An older copy of this script on Python 3.9 writes times from its own private
                # clock, which look very old. The file's age shows how long it has really waited.
                waited = max(0, min(_now() - data["started"], time.time() - written))
                if waited < data["deadline"] - data["started"]:
                    return {**data, "written": written, "waited": waited}
            # Dead or expired, even if the PID was reused or the process is suspended.
            ticket.unlink(missing_ok=True)
    except FileNotFoundError:
        pass  # The waiter left while we were inspecting the queue.
    return None


def _take_turn(path, fd, lane, timeout):
    """Snapshot predecessors and publish our ticket under a short registration lock."""
    directory = Path(str(path) + ".queue")
    started = _now()
    deadline = started + timeout

    def remaining():
        now = _now()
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
        ticket = directory / f"{time.clock_gettime_ns(QUEUE_CLOCK):020d}-{secrets.token_hex(8)}.wait"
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
    waiters = filter(None, map(_waiter, sorted(Path(str(path) + ".queue").glob("*.wait"))))
    # Tickets from an older copy on Python 3.9 sort first by name, whenever they joined.
    queue = [{"position": position, "pid": waiter["pid"], "lane": _lane(waiter["lane"]),
              "waited_seconds": round(waiter["waited"], 1)}
             for position, waiter in enumerate(sorted(waiters, key=lambda w: w["written"]), 1)]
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


def log_path(path):
    return path.with_name(f"{path.name.removesuffix('.lease')}-lease-log.jsonl")  # xcode-lease-log.jsonl


def _log(path, record):
    """Append one line. The log is optional, so no failure here may reach the job."""
    try:
        log = log_path(path)
        fd = os.open(log, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                return
            # A single append keeps lines whole when several jobs end together. The leading
            # newline separates this line from one that a full disk cut short.
            os.write(fd, f"\n{json.dumps(record)}\n".encode())
            # Never wait for this lock. If another job holds it, that job is rotating the log.
            if os.fstat(fd).st_size > LOG_BYTES and _try_lock(fd) and \
                    os.path.samestat(os.fstat(fd), os.stat(log)):
                os.replace(log, f"{log}.1")
        finally:
            os.close(fd)
    except Exception:
        pass


def _exit_code(exc):
    if isinstance(exc, TimeoutError):
        return 75
    if isinstance(exc, KeyboardInterrupt):
        return 130
    if isinstance(exc, SystemExit):
        return exc.code if isinstance(exc.code, int) else int(exc.code is not None)
    return 2 if isinstance(exc, (OSError, ValueError)) else 1


@contextmanager
def acquire(path, lane, timeout, result=None):
    """Hold the lease. A caller that knows its exit code can log it as result["exit_code"]."""
    existing = inherited(path)
    if existing is not None:
        yield existing
        return
    _check_not_hidden(path)
    lane = _lane(lane)
    result = {} if result is None else result
    asked, started = time.time(), None
    fd = open_lock(path)
    try:
        _take_turn(path, fd, lane, timeout)
        started = time.time()
        token = secrets.token_hex(24)
        owner = {"pid": os.getpid(), "lane": lane, "workspace": str(Path.cwd()),
                 "started_at": started, "token": token}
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
    except BaseException as exc:
        result.setdefault("exit_code", _exit_code(exc))  # A finished job keeps its own code.
        raise
    finally:
        ended = time.time()
        os.close(fd)
        # Log after the release, so the next job never waits for it. A failed try didn't wait.
        if started is not None or timeout:
            _log(path, {"lane": lane, "asked": asked, "started": started, "ended": ended,
                        "exit_code": result.get("exit_code")})


def _read_log(path):
    """Return (lane, asked, started, ended) for each usable line."""
    lines = {}  # Unique lines, in case the log rotates between the two reads.
    for log in (log_path(path), Path(f"{log_path(path)}.1")):
        if log.is_file():
            lines.update(dict.fromkeys(log.read_text(errors="replace").splitlines()))
    jobs = []
    for line in lines:
        try:
            data = json.loads(line)
            asked, started, ended = data["asked"], data["started"], data["ended"]
            if all(0 <= value < 2**33 for value in (asked, ended, asked if started is None else started)):
                jobs.append((_lane(data["lane"]), asked, started, ended))
        except (ValueError, TypeError, KeyError):
            pass  # A damaged line loses only that job.
    return jobs


def _duration(seconds):
    minutes, seconds = divmod(round(seconds), 60)
    hours, minutes = divmod(minutes, 60)
    return f"{hours}h {minutes:02}m" if hours else f"{minutes}m {seconds:02}s"


def today(path):
    """Summarize the lease since local midnight, including a job that is still running."""
    now = time.time()
    midnight = datetime.fromtimestamp(now).replace(hour=0, minute=0, second=0, microsecond=0).timestamp()
    notes = []
    try:
        jobs = _read_log(path)
    except OSError as exc:
        jobs = []
        notes.append(f"The lease log can't be read ({type(exc).__name__}).")
    holds = [(max(0, ended - started), lane, started, ended)
             for lane, _, started, ended in jobs if started is not None and ended >= midnight]
    waits = [max(0, until - asked) for _, asked, started, ended in jobs
             for until in [ended if started is None else started] if until >= midnight]
    # The owner file outlives its job, and another status call can hold the lock for a moment.
    # Count a running job only if two looks agree and it hasn't already been logged as ended.
    first = status(path)
    time.sleep(.05)
    current = status(path)
    begun = (current["owner"] or {}).get("started_at")
    if first["active"] and current.get("elapsed_seconds") is not None and first["owner"] == current["owner"] and \
            all(begun != started for _, _, started, _ in jobs):
        holds.append((max(0, now - begun), current["owner"].get("lane", "<unknown>"), begun, None))
    holds.sort(key=lambda hold: hold[0], reverse=True)

    def describe(hold):
        seconds, lane, started, ended = hold
        end = "still running" if ended is None else f"{datetime.fromtimestamp(ended):%H:%M}"
        return f"{_duration(seconds)}  {lane}  ({datetime.fromtimestamp(started):%H:%M} to {end})"

    held = sum(max(0, (now if ended is None else ended) - max(started, midnight)) for _, _, started, ended in holds)
    lines = [f"Held today: {_duration(held)} by {len(holds)} job(s)"]
    median = statistics.median(waits) if waits else 0
    lines.append(f"Waits: median {_duration(median)}, longest {_duration(max(waits))}, from {len(waits)} request(s)"
                 if waits else "Waits: none logged")
    if holds:
        lines += ["Longest holds:", *(f"  {describe(hold)}" for hold in holds[:LONGEST_HOLDS])]
    for hold in holds:
        limit = UI_HOLD_LIMIT if UI_LANE.search(hold[1]) else HOLD_LIMIT
        if hold[0] > limit:
            notes.append(f"Warning: held longer than {_duration(limit)}: {describe(hold)}")
    if median > MEDIAN_WAIT_LIMIT:
        notes.append(f"Warning: the median wait is longer than {_duration(MEDIAN_WAIT_LIMIT)}.")
    return "\n".join(lines + notes)


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--lock", type=Path, default=default_path(), help="Use one common path across all cooperating lanes")
    sub = p.add_subparsers(dest="action", required=True)
    s = sub.add_parser("status", help="Print the owner and queue as JSON")
    s.add_argument("--today", action="store_true", help="Summarize today's waits and holds as text instead")
    sub.add_parser("held")
    r = sub.add_parser("run")
    r.add_argument("--lane", default="xcodebuild", help="Short non-sensitive label for status")
    r.add_argument("--wait-timeout", type=float, default=3600,
                   help="Wait up to %(default)s seconds by default. Use 0 to try once without passing queued work.")
    r.add_argument("command", nargs=argparse.REMAINDER)
    args = p.parse_args(argv)
    path = args.lock.expanduser().resolve()
    result = {}
    try:
        if args.action == "status":
            print(today(path) if args.today else json.dumps(status(path), indent=2))
            return 0
        if args.action == "held":
            return 0 if inherited(path) is not None else 1
        command = args.command[1:] if args.command[:1] == ["--"] else args.command
        if not command or not math.isfinite(args.wait_timeout) or args.wait_timeout < 0:
            p.error("a command and nonnegative wait timeout are required")
        def interrupted(signum, frame):
            raise KeyboardInterrupt
        signal.signal(signal.SIGTERM, interrupted)
        if signal.getsignal(signal.SIGHUP) != signal.SIG_IGN:  # nohup ignores it.
            signal.signal(signal.SIGHUP, interrupted)  # A closed terminal or a lost SSH connection.
        with acquire(path, args.lane, args.wait_timeout, result) as fd:
            # Hold these signals while spawning: an interrupt that lands inside Popen, after the
            # fork but before `child` is bound, would otherwise orphan a child that keeps the
            # inherited lease fd (and the Xcode lease) for its whole run. The child gets the
            # caller's original mask back before exec.
            interrupts = {signal.SIGTERM, signal.SIGINT, signal.SIGHUP}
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
            result["exit_code"] = code if code >= 0 else 128 - code
        return result["exit_code"]
    except KeyboardInterrupt as exc:
        # An interrupt after the job finished, such as while logging, doesn't change its code.
        return result.get("exit_code", _exit_code(exc))
    except (OSError, ValueError) as exc:
        shown = exc if isinstance(exc, (TimeoutError, HiddenLeaseError)) else type(exc).__name__
        print(f"xcode-lease: {shown}", file=sys.stderr)
        return _exit_code(exc)


if __name__ == "__main__":
    sys.exit(main())
