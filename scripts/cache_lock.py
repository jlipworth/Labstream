"""One lock per cache directory, for scripts/fixture-servers.py, codec-check.py and codec_media.py."""
from __future__ import annotations

import contextlib
import fcntl
import os
import sys
from pathlib import Path


@contextlib.contextmanager
def lock(cache: Path, command: str):
    """Let one command at a time change the servers and the cache.

    The system drops the lock when this process ends, however it ends. Python does not pass the open
    file on to child processes, so a Docker command that outlives this one cannot keep the lock.
    """
    cache.mkdir(parents=True, exist_ok=True)
    with (cache / "lock").open("a+") as file:
        try:
            fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            try:
                file.seek(0)
                print(f"Waiting for {file.read() or f'another {command.split()[0]} command'} to finish.", file=sys.stderr, flush=True)
                fcntl.flock(file, fcntl.LOCK_EX)
            except KeyboardInterrupt:
                print("Stopped waiting. Nothing was changed.", file=sys.stderr)
                raise SystemExit(130) from None
        file.truncate(0)
        file.write(f"{command} (process {os.getpid()}, {Path(__file__).resolve().parents[1]})")
        file.flush()
        try:
            yield
        finally:
            file.truncate(0)
