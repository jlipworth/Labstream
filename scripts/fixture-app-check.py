#!/usr/bin/env python3
"""Play the synthetic films in the real Mac app against the local fixture servers.

    scripts/fixture-app-check.py --check-seeks
    scripts/fixture-app-check.py [--backend plex] [--film "Fen Light"] [--quality 8000] [--skip-build]

Uses scripts/fixture-servers.py (run `up` first; `reset` for clean watch history) and an isolated
dev build. For each film: open it from the Movies library, press Play or Resume, require the player
clock to advance, then close the player. Screenshots land in build/fixture-app-check/. Each frame
burns in the film title and a clock, so compare that clock with the scrubber. An advancing clock
alone does not prove the picture is right.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import re
import sys
import time
from pathlib import Path

import fixture_media as media
from fixture_app import App, CheckFailed, build, player_seconds, quality_arguments, run

REPO = Path(__file__).resolve().parents[1]
OUTPUT = REPO / "build/fixture-app-check"
BACKENDS = ["plex", "jellyfin", "emby"]


def delivery(lines: list[str]) -> str | None:
    """How the server delivers the film, from the Stats panel."""
    found = [m.group(1) for line in lines
             if (m := re.search(r"AXIdentifier=playback\.stats\.summary AXDescription=(.+?)(?: \[|$)", line))]
    if found:
        return found[0].split(". ")[0]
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


def check_seek(app: App, picture: Path, chapter: int, duration: int) -> str:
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
    first = None
    while True:
        lines = app.lines()
        now = player_seconds(lines)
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
                        help="play Amber Coast and verify the clock and buffer after forward and backward chapter jumps")
    args = parser.parse_args()
    if args.check_seeks:
        if args.film and args.film != ["Amber Coast"]:
            parser.error("--check-seeks only supports Amber Coast")
        args.film = ["Amber Coast"]
    if run("scripts/fixture-servers.py", "status").returncode:
        raise SystemExit("Run scripts/fixture-servers.py up first.")
    app_path = build("fixture-check", skip=args.skip_build)
    OUTPUT.mkdir(parents=True, exist_ok=True)

    films = [film for film in media.MOVIES if not args.film or film.title in args.film]

    def check_backend(backend: str) -> int:
        arguments, failures, app = run("scripts/fixture-servers.py", "launch-args", backend).stdout.split(), 0, None
        # Override saved settings, so earlier use of this build cannot change the result.
        arguments += [*quality_arguments(args.quality),
                      "-playback.stats.expandedSection", "network" if args.check_seeks else ""]
        for film in films:
            began = time.monotonic()
            try:
                if not app:
                    app = App(app_path, arguments)
                    app.wait_until_registered()
                    # The first-run library chooser appears shortly after Home, on top of everything.
                    app.ui("press", "--identifier", "performance.library-visibility.done", "--timeout", 6, required=False)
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
