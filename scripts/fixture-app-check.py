#!/usr/bin/env python3
"""Play the synthetic films in the real Mac app against the local fixture servers.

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
from fixture_app import App, CheckFailed, build, player_seconds, run

REPO = Path(__file__).resolve().parents[1]
OUTPUT = REPO / "build/fixture-app-check"
BACKENDS = ["plex", "jellyfin", "emby"]


def delivery(lines: list[str]) -> str | None:
    """How the server delivers the film, from the Stats panel."""
    found = [m.group(1) for line in lines
             if (m := re.search(r"AXIdentifier=playback\.stats\.summary AXDescription=(.+?)(?: \[|$)", line))]
    return found[0].split(". ")[0] if found else None


def check_film(app: App, backend: str, film: media.Movie) -> str:
    """Leaves the app on the film's page with the player closed."""
    # The sidebar collapses when the window is narrow.
    app.ui("press", "--label", "Show Sidebar", "--role", "AXButton", "--first", "--timeout", 1, required=False)
    # Home first: Movies does nothing while one of its films is still open.
    app.ui("press", "--identifier", "performance.mac.sidebar.home", "--first", "--timeout", 20)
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
    # Closing also ends the server's transcode, which would otherwise keep running.
    app.ui("press", "--identifier", "playback.close")
    deadline = time.monotonic() + 10
    while any("playback.surface" in line for line in app.lines()):
        if time.monotonic() > deadline:
            raise CheckFailed("the player did not close")
        time.sleep(0.3)
    return f"{how}{asked}, {first}s to {now}s"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--backend", action="append", choices=BACKENDS)
    parser.add_argument("--film", action="append", choices=[movie.title for movie in media.MOVIES])
    parser.add_argument("--quality", type=int, default=0, metavar="KBPS",
                        help="bitrate cap; 0 (default) asks for Original, 8000 is the app's own remote default")
    parser.add_argument("--skip-build", action="store_true", help="reuse the staged app")
    args = parser.parse_args()
    if run("scripts/fixture-servers.py", "status").returncode:
        raise SystemExit("Run scripts/fixture-servers.py up first.")
    app_path = build("fixture-check", skip=args.skip_build)
    OUTPUT.mkdir(parents=True, exist_ok=True)

    films = [film for film in media.MOVIES if not args.film or film.title in args.film]

    def check_backend(backend: str) -> int:
        arguments, failures, app = run("scripts/fixture-servers.py", "launch-args", backend).stdout.split(), 0, None
        # Override saved settings, so earlier use of this build cannot change the result.
        arguments += ["-remoteMaxVideoBitrateKbps", str(args.quality), "-playback.stats.expandedSection", ""]
        for film in films:
            began = time.monotonic()
            try:
                if not app:
                    app = App(app_path, arguments)
                    app.wait_until_registered()
                    # The first-run library chooser appears shortly after Home, on top of everything.
                    app.ui("press", "--identifier", "performance.library-visibility.done", "--timeout", 6, required=False)
                outcome = "PASS  " + check_film(app, backend, film)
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
