#!/usr/bin/env python3
"""Play the synthetic films in the real Mac app against the local fixture servers.

    scripts/fixture-app-check.py --check-seeks
    scripts/fixture-app-check.py [--backend plex] [--film "Fen Light"] [--quality 8000] [--skip-build]
    scripts/fixture-app-check.py --vm      # any of the above, in a throwaway VM; the screen can stay locked

Uses scripts/fixture-servers.py (run `up` first; `reset` for clean watch history) and an isolated
dev build. For each film: open it from the Movies library, press Play or Resume, require the player
clock to advance, then close the player. Screenshots land in build/fixture-app-check/. Each frame
burns in the film title and a clock, so compare that clock with the scrubber. An advancing clock
alone does not prove the picture is right.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from urllib.parse import urlsplit

import fixture_media as media
from fixture_app import DRIVER, NOT_DELIVERED, App, CheckFailed, build, player_seconds, quality_arguments, run

REPO = Path(__file__).resolve().parents[1]
OUTPUT = REPO / "build/fixture-app-check"
BACKENDS = ["plex", "jellyfin", "emby"]
# Set up by the host's own tooling, not this repository. It clones a VM, runs one command and deletes it.
VM_RUNNER = Path(os.environ.get("LABSTREAM_MAC_TEST_VM", "/Volumes/MacTestVM/bin/mac-test-vm"))
VM_SCRIPTS = ["fixture-app-check.py", "fixture_app.py", "fixture_media.py"]
LEASE_WAIT_SECONDS = 3600


def server_arguments(backend: str) -> list[str]:
    return run("scripts/fixture-servers.py", "launch-args", backend).stdout.split()


def run_in_vm(args: argparse.Namespace, app: Path) -> int:
    """Repeat this check in a VM, with the app built here and the servers still on this Mac's loopback."""
    from xcode_lease import acquire, default_path  # Not copied to the VM.

    sessions = {backend: server_arguments(backend) for backend in args.backend or BACKENDS}
    ports = [urlsplit(session[session.index("--fixture-server-url") + 1]).port for session in sessions.values()]
    # Keep the options, less the ones that only make sense out here.
    options = ["--quality", args.quality, *(["--check-seeks"] if args.check_seeks else []),
               *(part for backend in sessions for part in ("--backend", backend)),
               *(part for film in args.film or [] if not args.check_seeks for part in ("--film", film))]
    with tempfile.TemporaryDirectory(prefix="labstream-vm-") as work:
        payload = Path(work)
        for script in VM_SCRIPTS:
            (payload / "scripts").mkdir(exist_ok=True)
            shutil.copy2(REPO / "scripts" / script, payload / "scripts" / script)
        (payload / "build").mkdir()
        shutil.copy2(DRIVER, payload / "build" / DRIVER.name)
        shutil.copytree(app, payload / app.name, symlinks=True)
        session_file = payload / "sessions.json"
        session_file.touch(mode=0o600)
        session_file.write_text(json.dumps(sessions))
        command = [VM_RUNNER, "run", "--push", payload, "--pull", f"build/{OUTPUT.name}:{OUTPUT}",
                   *(part for port in ports for part in ("--forward", port)), "--",
                   "python3", f"scripts/{Path(__file__).name}", "--inside-vm", *options]
        # The servers' watch state is shared, so keep other checks away until this one ends.
        result = {}
        with acquire(default_path(), "fixture-app-check-vm", LEASE_WAIT_SECONDS, result):
            code = result["exit_code"] = subprocess.run([str(part) for part in command]).returncode
    print(f"Copied screenshots to {OUTPUT}")
    return code


def delivery(lines: list[str]) -> str | None:
    """How the server delivers the film, from the Stats panel."""
    found = [m.group(1) for line in lines
             if (m := re.search(r"AXIdentifier=playback\.stats\.summary AXDescription=(.+?)(?: \[|$)", line))]
    if found:
        how = found[0].split(". ")[0]
        return None if how in NOT_DELIVERED else how
    # Expanded Stats keeps the path heading but hides the compact signal chain.
    if any("AXIdentifier=playback.stats.sections" in line for line in lines):
        for line in lines:
            if match := re.search(r"AXStaticText AXValue=(Direct play|Copying video|Transcoding)$", line):
                return match.group(1)
    return None


def buffer_ahead(lines: list[str]) -> float | None:
    """Read the buffer row in Network, ignoring other durations."""
    for line in lines:
        if match := re.search(r"AXValue=Buffer ahead, (\d+(?:\.\d+)?) s\b", line):
            return float(match.group(1))
    return None


def check_seek(app: App, picture: Path, chapter: int, duration: int, check_buffer: bool = True) -> str:
    """Amber Coast has five two-minute chapters. Verify both playback and the new buffer sample."""
    minute = 2 * (chapter - 1)
    target = minute * 60
    prefix = picture.with_name(f"{picture.stem}-part-{chapter}")
    reveal = ("action", "--identifier", "playback.surface", "--name", "Show playback controls")
    app.ui(*reveal)
    app.ui("press", "--identifier", "playback.menu.chapters")
    app.ui("press", "--label", f"Part {chapter}, {minute}:00", "--role", "AXButton")
    app.ui(*reveal)
    # A held seek can display the requested time before the player actually lands.
    deadline = time.monotonic() + 30
    first, polls = None, 0
    while True:
        lines = app.lines()
        polls += 1
        if polls == 12 and not check_buffer:  # A jump that waits (#694) shows the old scene here.
            app.ui("capture", "--output", prefix.with_suffix(".wait.png"))
        now = player_seconds(lines)
        if polls == 12 and now is not None and not target <= now < target + 30:
            raise CheckFailed(f"the timeline shows {now}s instead of the jump to {minute}:00")
        if now is not None and target <= now < target + 30:
            # Resume can start inside this same chapter. Discard the pre-seek
            # reading as soon as the clock jumps back to the chapter boundary.
            if first is None or now < first:
                first = now
            if now >= first + 2:
                break
        if time.monotonic() >= deadline or any("Playback failed" in line for line in lines):
            raise CheckFailed(f"seek to {minute}:00 did not advance (last clock: {now})")
        if now is None:  # A slow reopen can restart the controls' auto-hide timer.
            app.ui(*reveal)
        time.sleep(0.25)
    app.ui("capture", "--output", prefix.with_suffix(".png"))
    if not check_buffer:
        return f"{minute}:00 played"
    # Resuming playback can rearm auto-hide while the screenshot is being taken.
    app.ui(*reveal)
    app.ui("press", "--identifier", "playback.menu.stats")
    deadline = time.monotonic() + 8
    while True:
        ahead = buffer_ahead(app.lines())
        if ahead is not None and 0 < ahead <= duration - now + 1:
            break
        if time.monotonic() >= deadline:
            raise CheckFailed(f"unexpected buffer after seeking to {minute}:00: {ahead} s")
        time.sleep(0.5)
    app.ui("capture", "--output", prefix.with_suffix(".stats.png"))
    app.ui("press", "--identifier", "playback.menu.close")
    return f"{minute}:00 reached {now}s with {ahead:g}s buffered"


def dismiss_library_chooser(app: App) -> None:
    """The first run offers it shortly after Home, on top of everything. Every run in a new VM is a first run."""
    done, seen, deadline = ("--identifier", "performance.library-visibility.done"), False, time.monotonic() + 6
    while time.monotonic() < deadline:
        if app.ui("count", *done, required=False).get("matches"):
            if not seen:
                seen, deadline = True, time.monotonic() + 10
            # A press while it slides in is ignored, so repeat until it is gone. macOS can list the button twice.
            app.ui("press", *done, "--first", required=False)
        elif seen:
            return
        time.sleep(0.5)
    if seen:
        raise CheckFailed("the library chooser did not close")


def check_film(app: App, backend: str, film: media.Movie, check_seeks: bool = False) -> str:
    """Leaves the app on the film's page with the player closed."""
    # Home first: Movies does nothing while one of its films is still open.
    home = ("press", "--identifier", "performance.mac.sidebar.home", "--first", "--timeout")
    for _ in range(5):
        if app.ui(*home, 2, required=False).get("status") == "passed":
            break
        # The sidebar collapses when the window is narrow.
        app.ui("press", "--label", "Show Sidebar", "--role", "AXButton", "--first", "--timeout", 2, required=False)
    else:
        app.ui(*home, 2)
    app.ui("press", "--identifier", "performance.mac.sidebar.library", "--label", "Movies", "--first", "--timeout", 20)
    app.ui("press", "--label-prefix", film.title, "--role", "AXButton", "--first", "--timeout", 15)
    app.ui("wait", "--label", "Download", "--role", "AXButton", "--first", "--timeout", 15)
    # A film watched since the last reset offers Resume.
    if app.ui("press", "--label", "Resume", "--role", "AXButton", "--first", "--timeout", 1, required=False).get("status") != "passed":
        app.ui("press", "--label", "Play", "--role", "AXButton", "--first", "--timeout", 5)
    picture = OUTPUT / f"{backend}-{film.title.replace(' ', '-')}.png"
    deadline, first, now, how, asked = time.monotonic() + 30, None, None, None, ""
    while True:
        # The controls hide after five seconds, clock included. Opening and closing Stats, which
        # covers the clock, brings them back and says how the film is delivered.
        app.ui("press", "--identifier", "playback.menu.stats", "--timeout", 2, required=False)
        lines = app.lines()
        if any("Allow Video Transcoding" in line for line in lines):
            # At Original quality the app asks first. Stats is not meaningful until it is answered.
            app.ui("press", "--label", "Allow Video Transcoding", "--role", "AXButton", "--first")
            asked, how = " after asking", None
            continue
        how = delivery(lines) or how
        app.ui("press", "--identifier", "playback.menu.close", "--timeout", 1, required=False)
        lines += app.lines()
        now = player_seconds(lines)
        first = now if first is None else first
        if how and now is not None and now >= first + 3:
            break
        failed = any("Playback failed" in line for line in lines)
        if failed or time.monotonic() > deadline:
            app.ui("capture", "--output", picture.with_suffix(".failed.png"), required=False)
            raise CheckFailed("the app reports Playback failed" if failed else f"player clock went from {first} to {now}")
        time.sleep(0.5)
    app.ui("capture", "--output", picture)
    results = [f"{how}{asked}, {first}s to {now}s"]
    if check_seeks:
        try:
            for chapter in (5, 2):
                results.append(check_seek(app, picture, chapter, film.seconds))
            # Plex used to end playback at the sixth restart within a minute (#694).
            for jump, chapter in enumerate((5, 2, 4, 2, 5, 2, 4, 2), start=1):
                numbered = picture.with_name(f"{picture.stem}-jump-{jump}.png")
                began = time.monotonic()
                outcome = check_seek(app, numbered, chapter, film.seconds, check_buffer=False)
                results.append(f"{outcome} after {time.monotonic() - began:.0f}s")
        except CheckFailed:
            app.ui("capture", "--output", picture.with_suffix(".seek-failed.png"), required=False)
            raise
    # The controls can hide while the screenshot is taken.
    app.ui("action", "--identifier", "playback.surface", "--name", "Show playback controls")
    # Closing also ends the server's transcode, which would otherwise keep running.
    app.ui("press", "--identifier", "playback.close")
    deadline = time.monotonic() + 10
    while any("playback.surface" in line for line in app.lines()):
        if time.monotonic() > deadline:
            raise CheckFailed("the player did not close")
        time.sleep(0.3)
    return ", ".join(results)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--backend", action="append", choices=BACKENDS)
    parser.add_argument("--film", action="append", choices=[movie.title for movie in media.MOVIES])
    parser.add_argument("--quality", type=int, default=0, metavar="KBPS",
                        help="bitrate cap; 0 (default) asks for Original, 8000 is the app's own remote default")
    parser.add_argument("--skip-build", action="store_true", help="reuse the staged app")
    parser.add_argument("--check-seeks", action="store_true",
                        help="play Amber Coast and verify the clock and buffer after forward and backward chapter jumps, then make eight more in a row")
    parser.add_argument("--vm", action="store_true", help="run in a throwaway macOS VM on this Mac")
    parser.add_argument("--inside-vm", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.check_seeks:
        if args.film and args.film != ["Amber Coast"]:
            parser.error("--check-seeks only supports Amber Coast")
        args.film = ["Amber Coast"]
    if args.inside_vm:
        sessions, app_path = json.loads((REPO / "sessions.json").read_text()), REPO / "Labstream.app"
    else:
        if args.vm and not VM_RUNNER.exists():
            raise SystemExit(f"No test VM here: {VM_RUNNER} is missing. See docs/TESTING-STRATEGY.md.")
        if run("scripts/fixture-servers.py", "status").returncode:
            raise SystemExit("Run scripts/fixture-servers.py up first.")
        app_path = build("fixture-check", skip=args.skip_build, needs_screen=not args.vm)
        if args.vm:
            return run_in_vm(args, app_path)
        sessions = {backend: server_arguments(backend) for backend in args.backend or BACKENDS}
    OUTPUT.mkdir(parents=True, exist_ok=True)

    films = [film for film in media.MOVIES if not args.film or film.title in args.film]

    def check_backend(backend: str) -> int:
        arguments, failures, app = [*sessions[backend]], 0, None
        # Override saved settings, so earlier use of this build cannot change the result.
        arguments += [*quality_arguments(args.quality),
                      "-playback.stats.expandedSection", "network" if args.check_seeks else ""]
        for film in films:
            began = time.monotonic()
            try:
                if not app:
                    app = App(app_path, arguments)
                    app.wait_until_registered()
                    dismiss_library_chooser(app)
                outcome = "PASS  " + check_film(app, backend, film, args.check_seeks)
            except CheckFailed as error:
                app.quit()  # Start the next film from a clean launch.
                app = None
                failures += 1
                outcome = f"FAIL  {error}"
            print(f"{backend:<9} {film.title:<15} {outcome} ({time.monotonic() - began:.0f}s)", flush=True)
        if app:
            app.quit()
        return failures

    # One app process per backend at a time. The driver targets a process ID and never moves the pointer.
    with concurrent.futures.ThreadPoolExecutor(len(BACKENDS)) as pool:
        failures = sum(pool.map(check_backend, args.backend or BACKENDS))
    print(f"Screenshots: {OUTPUT}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
