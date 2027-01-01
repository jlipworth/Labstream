"""Build and drive the real Mac app for scripts/fixture-app-check.py and scripts/fixture-benchmark.py.

scripts/fixture-simulator-check.py shares its check of the fixture servers."""
from __future__ import annotations

import json
import plistlib
import re
import subprocess
import time
from pathlib import Path

# What Stats says before the app has chosen how to play the film.
NOT_DELIVERED = ("Not playing yet", "Waiting for permission to transcode")

REPO = Path(__file__).resolve().parents[1]
DRIVER = REPO / "build/agent-macos-ax-driver"


def quality_arguments(kbps: int) -> list[str]:
    """Overrides the saved quality for every route. The app calls these servers remote or home."""
    return [part for route in ("remoteMax", "homeMax", "max") for part in (f"-{route}VideoBitrateKbps", str(kbps))]


class CheckFailed(Exception):
    pass


def run(*command: object, timeout: float = 60) -> subprocess.CompletedProcess:
    return subprocess.run([str(part) for part in command], cwd=REPO, capture_output=True, text=True, timeout=timeout)


def require_fixture_servers() -> None:
    """Stop with what `status` says is wrong. Starting servers that do run can disturb other runs."""
    status = run("scripts/fixture-servers.py", "status", timeout=120)
    if status.returncode:
        raise SystemExit("\n".join(filter(None, (status.stdout.strip(), status.stderr.strip()))))


def screen_is_locked(registry: bytes) -> bool:
    """Reads the output of `ioreg -n Root -d1 -a`."""
    return any(user.get("CGSSessionScreenIsLocked") for user in plistlib.loads(registry).get("IOConsoleUsers", []))


def require_unlocked_screen() -> None:
    # While locked, macOS hides every window from the driver, so each step would fail as "not found".
    if screen_is_locked(subprocess.run(["/usr/sbin/ioreg", "-n", "Root", "-d1", "-a"], capture_output=True, check=True).stdout):
        raise SystemExit("Blocked: this Mac's screen is locked. Unlock it, and keep it unlocked during the run.")


class App:
    """One launch of the staged app. Only ever signals the process this object started."""

    def __init__(self, app: Path, arguments: list[str]):
        require_unlocked_screen()
        # Run the executable directly, so the process ID is ours and not a guess. Launched this way,
        # macOS would restore the last run's window as hidden, so turn restoration off.
        self.started_at = time.time()
        self.process = subprocess.Popen([app / "Contents/MacOS/Labstream", *arguments, "-ApplePersistenceIgnoreState", "YES"],
                                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def wait_until_registered(self) -> None:
        # macOS registers the app a moment after the process starts. The driver rejects it until then.
        deadline = time.monotonic() + 10
        while self.ui("dump", required=False).get("errorCode") == "process_unavailable":
            if self.process.poll() is not None or time.monotonic() > deadline:
                raise CheckFailed("the app exited or never registered with macOS")
            time.sleep(0.2)

    def quit(self) -> None:
        self.process.terminate()
        try:
            self.process.wait(10)
        except subprocess.TimeoutExpired:
            self.process.kill()

    def show_sidebar(self) -> None:
        """A narrow window hides the sidebar, for example when a window manager tiles it."""
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:  # Neither is there while the player closes.
            if self.ui("count", "--identifier", "performance.mac.sidebar.home").get("matches"):
                return
            if self.ui("count", "--label", "Show Sidebar").get("matches"):
                self.ui("press", "--label", "Show Sidebar", "--first")
            time.sleep(0.2)

    def ui(self, operation: str, *arguments: object, required: bool = True) -> dict:
        in_sidebar = operation == "press" and any(str(part).startswith("performance.mac.sidebar.") for part in arguments)
        # A window manager can narrow the window again just after the sidebar opened, so try once more.
        for _ in range(2 if in_sidebar else 1):
            if in_sidebar:
                self.show_sidebar()
            result = run(DRIVER, "live", operation, "--pid", self.process.pid, *arguments)
            payload = json.loads(result.stdout or "{}")
            if payload.get("errorCode") != "target_not_found":
                break
        if result.returncode == 2:
            raise SystemExit(f"Blocked: {payload.get('errorCode')}. Grant this terminal Accessibility and Screen Recording.")
        if required and result.returncode:
            raise CheckFailed(f"{operation} {' '.join(map(str, arguments))}: {payload.get('errorCode', 'failed')}")
        return payload

    def lines(self) -> list[str]:
        return self.ui("dump").get("lines", [])


def player_seconds(lines: list[str]) -> int | None:
    """The elapsed time: the smallest clock on screen (the other one is the duration)."""
    clocks = [m.group(1) for line in lines if (m := re.search(r"AXValue=(\d+(?::\d\d)+)\b", line))]
    values = [sum(int(part) * 60 ** n for n, part in enumerate(reversed(clock.split(":")))) for clock in clocks]
    return min(values) if values else None


def build(suffix: str, configuration: str = "Debug", skip: bool = False, needs_screen: bool = True) -> Path:
    """Stage the app under its own bundle ID and return its path. `skip` reuses the staged app."""
    if needs_screen:
        require_unlocked_screen()
    result = run("scripts/deploy-macos-to-host.sh", "--bundle-id-suffix", suffix, "--configuration", configuration,
                 *(["--no-build"] if skip else []), timeout=1800)
    if result.returncode:
        raise SystemExit(result.stdout[-2000:] + result.stderr[-2000:])
    source = REPO / "scripts/agent-macos-ax-driver.swift"
    if not DRIVER.exists() or DRIVER.stat().st_mtime < source.stat().st_mtime:
        compiled = run("xcrun", "swiftc", source, "-o", DRIVER, timeout=300)
        if compiled.returncode:
            raise SystemExit(compiled.stderr[-2000:])
    return next(Path(line.split(None, 1)[1]) for line in result.stdout.splitlines() if line.startswith("app:"))
