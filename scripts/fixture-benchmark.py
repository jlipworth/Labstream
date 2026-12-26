#!/usr/bin/env python3
"""Measure the optimized Mac app against the local fixture servers.

    scripts/fixture-benchmark.py [--backend plex] [--runs 3] [--skip-build]
    scripts/fixture-benchmark.py --part playback [--quality 8000] [--trace]
    scripts/fixture-benchmark.py --compare build/fixture-benchmark/before.json

Each run launches a PerformanceAudit build and does the same things in the same order. The browse
part opens the 1,500-title Catalog, opens a title and goes back, then searches. The playback part
opens a film and times five waits: the start, a 30-second skip, a jump to 8:00, a change to 4 Mbps,
and a jump back to 2:00 while the server converts. In between it plays and then stays paused for ten
seconds each, to measure what that costs. The resume part continues a partly watched episode. On Plex
it then skips to the end and starts the next one, which the app offers only there. The films part
starts an HDR, an AV1 and an MPEG-2 film and skips ahead in each, because the servers copy or convert
those in other ways. It resumes the MPEG-2 film. The long part starts a two-hour converted film and
jumps to 40:00, because servers list every segment of a converted film. The dropout part is separate and runs on its own: see
--part dropout below. Home comes first and idle comes last in all of them. Backends run one after another, so they do not compete.

The app reaches each server through a small proxy that adds --latency to every request and counts
requests. Read the two kinds of result differently:

  requests   How much the app asks for. Nearly the same on every run and every machine, so a change
             here is a real change. "repeated" counts identical requests made again in the same run.
  chain      The most requests in a step that ran strictly one after another. Each one costs a full
             round trip, so this shows what a step costs on a distant server.
  times      Medians from the app's own performance spans. "wait" is the app's own span. "whole" runs
             from the press, or from the launch, to the end of the last span the viewer waits for.
             "moving" runs from the press until the film really plays at the right place: the player's
             clock has passed the position by a second, less that second. The app can report a start
             while the picture is still frozen, so trust this one for long waits. The clock
             updates twice a second, so it can read up to 0.5 s high.
             "ask" ends when the app asks whether it may convert the video, and the start after it is
             timed from the answer. The question is looked for about ten times a second.
             Compare times only with runs on the same machine under similar load. The load average is
             recorded with each result, and the JSON keeps every run's value.
  usage      The app's own CPU, wakeups and disk writes per second of playing and of being paused.
             Decoding in macOS's helper processes is not included. "seconds stalled" is how far the
             player's clock fell behind while playing. It is read in whole seconds, so 1 can be noise.

Each launch starts without saved posters. With --warm, one launch per backend saves them first and is
not counted, so the result shows a second launch. Compare the image requests with a run without it.

--part dropout plays a film converted at 8 Mbps and blocks the connection for --outage seconds, first
after a normal start and again after a jump. It reports how much was buffered, how long the film froze,
and whether it went on by itself, and saves a picture. Backends run side by side, because nothing in it is timed closely.

Results are saved as JSON in build/fixture-benchmark/. Nothing here fails on a slow result.
"""
from __future__ import annotations

import argparse
import collections
import concurrent.futures
import ctypes
import datetime
import http.client
import http.server
import json
import os
import re
import statistics
import subprocess
import sys
import threading
import time
import urllib.parse
from pathlib import Path

from fixture_app import App, CheckFailed, build, player_seconds, quality_arguments, run

REPO = Path(__file__).resolve().parents[1]
OUTPUT = REPO / "build/fixture-benchmark"
BACKENDS = ["plex", "jellyfin", "emby"]
# The playback waits, in order, with the app's span that times each one.
WAITS = {"start": "playback.startup", "skip": "playback.seek", "jump": "playback.seek",
         "quality": "playback.quality_change", "jump_converted": "playback.seek",
         "resume": "playback.startup", "next_episode": "playback.startup",
         "hdr_start": "playback.startup", "hdr_skip": "playback.seek",
         "av1_start": "playback.startup", "av1_skip": "playback.seek",
         "mpeg2_start": "playback.startup", "mpeg2_skip": "playback.seek",
         "long_start": "playback.startup", "long_jump": "playback.seek"}
# Where the film is when these waits end, in seconds.
LANDS = {"start": 0, "jump": 480, "jump_converted": 120, "resume": 240, "next_episode": 0,
         "hdr_start": 0, "av1_start": 0, "mpeg2_start": 240,
         "long_start": 0, "long_jump": 2400}
FILMS = {"hdr": "Basalt Ridge", "av1": "Echo Valley", "mpeg2": "Drift Harbor", "long": "Dusk Meridian"}
STEADY = {"playing": 10, "paused": 10, "idle": 5}  # Seconds to measure each one for.
PARTS = {"browse": ["library", "open", "back", "search"],
         "playback": ["detail", "start", "playing", "paused", "skip", "jump", "quality", "jump_converted"],
         "resume": ["resume", "next_episode"],
         "films": ["hdr_ask", "hdr_start", "hdr_skip", "av1_ask", "av1_start", "av1_skip",
                   "mpeg2_ask", "mpeg2_start", "mpeg2_skip"],
         "long": ["long_ask", "long_start", "long_jump"]}
STEPS = ["home", *(step for steps in PARTS.values() for step in steps), "idle"]
COUNTS = ("api", "image", "media", "chain", "repeated", "failed", "kilobytes", "network_ms")
LOWER_QUALITY = 4000
# Query values that differ between runs, or that must not be written to disk.
VOLATILE = re.compile(r"token|api_key|session|device|client|identifier|time|date|state|position|ticks", re.I)
HOP_BY_HOP = {"connection", "keep-alive", "transfer-encoding", "te", "trailer", "upgrade"}


class Proxy:
    """Forwards to one server, adding a delay to each request and recording it.

    With `mbps`, all responses together get no more than that, like a slow connection."""

    def __init__(self, port: int, latency: float, mbps: float = 0):
        self.free_at, self.seconds_per_byte = 0.0, 8 / (mbps * 1e6) if mbps else 0
        self.lock, self.active, self.last_activity = threading.Lock(), 0, time.monotonic()
        self.requests: list[dict] = []
        self.step = "home"
        self.online = threading.Event()
        self.online.set()
        proxy = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def forward(self) -> None:
                body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                record = {"step": proxy.step, "method": self.command, "path": self.path, "start": time.monotonic(), "bytes": 0}
                with proxy.lock:
                    proxy.active += 1
                    proxy.requests.append(record)
                try:
                    time.sleep(latency)
                    proxy.online.wait()
                    upstream = http.client.HTTPConnection("127.0.0.1", port, timeout=60)
                    headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP_BY_HOP}
                    upstream.request(self.command, self.path, body or None, headers)
                    self.relay(upstream.getresponse(), record)
                    upstream.close()
                except (OSError, http.client.HTTPException):
                    self.close_connection = True  # The app cancelled, or the server went away.
                finally:
                    with proxy.lock:
                        proxy.active -= 1
                        proxy.last_activity = record["end"] = time.monotonic()

            def relay(self, response: http.client.HTTPResponse, record: dict) -> None:
                record["status"] = response.status
                self.send_response_only(response.status, response.reason)
                for key, value in response.getheaders():
                    if key.lower() not in HOP_BY_HOP:
                        self.send_header(key, value)
                empty = self.command == "HEAD" or response.status in (204, 304)
                chunked = not empty and response.getheader("Content-Length") is None
                if chunked:
                    self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                while not empty and (data := response.read1(16384 if mbps else 65536)):
                    record["bytes"] += len(data)
                    proxy.limit(len(data))
                    proxy.online.wait()
                    self.wfile.write(b"%x\r\n%s\r\n" % (len(data), data) if chunked else data)
                if chunked:
                    self.wfile.write(b"0\r\n\r\n")

            do_GET = do_POST = do_PUT = do_DELETE = do_HEAD = do_OPTIONS = forward

            def log_message(self, *_: object) -> None:
                pass

        class Server(http.server.ThreadingHTTPServer):
            daemon_threads = True
            request_queue_size = 128

            def handle_error(self, *_: object) -> None:
                pass  # Dropped connections are normal when the app cancels work.

        self.server = Server(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def limit(self, size: int) -> None:
        """Wait until the shared connection would have carried this many bytes."""
        if self.seconds_per_byte:
            with self.lock:
                # A pause always lasts a little too long. Up to 50 ms of that is made up on the next one.
                self.free_at = max(self.free_at, time.monotonic() - 0.05) + size * self.seconds_per_byte
                pause = self.free_at - time.monotonic()
            time.sleep(max(0, pause))

    def settle(self, quiet: float = 1.0, timeout: float = 30) -> None:
        """Wait until nothing has been in flight for `quiet` seconds."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            with self.lock:
                if not self.active and time.monotonic() - self.last_activity > quiet:
                    return
            time.sleep(0.05)
        raise CheckFailed(f"requests did not settle during {self.step}")

    def close(self) -> None:
        self.online.set()
        self.server.shutdown()
        self.server.server_close()


def kind(path: str) -> str:
    path = urllib.parse.urlsplit(path).path.lower()
    if re.search(r"/images/|/photo/|/thumb/|/art/|/composite/", path):
        return "image"
    if re.search(r"\.(m3u8|ts|m4s|mp4|mkv|mpd)$|/videos/[^/]+/(stream|hls)|/library/parts/", path):
        return "media"
    return "api"


def identity(request: dict) -> str:
    """The request without per-launch values, so repeats show up and nothing private is saved."""
    parts = urllib.parse.urlsplit(request["path"])
    query = sorted((k, "*" if VOLATILE.search(k) else v) for k, v in urllib.parse.parse_qsl(parts.query, keep_blank_values=True))
    return f"{request['method']} {parts.path}?{urllib.parse.urlencode(query, safe='*,:/')}"


def chain(rows: list[dict]) -> int:
    """The most requests that can be picked so that each starts after the one before it ended."""
    count, free_at = 0, 0.0
    for row in sorted(rows, key=lambda r: r.get("end", float("inf"))):
        if row["start"] >= free_at:
            count, free_at = count + 1, row.get("end", float("inf"))
    return count


def trace(rows: list[dict]) -> list[dict]:
    """The step's requests in order. Paths lose their query, IDs and session names."""
    rows = sorted(rows, key=lambda r: r["start"])
    return [{"at_ms": round((r["start"] - rows[0]["start"]) * 1000),
             "took_ms": round((r["end"] - r["start"]) * 1000) if "end" in r else None, "kilobytes": r["bytes"] // 1024,
             "request": f"{r['method']} " + re.sub(r"(?<=/)(?=[^/.]*\d)[^/.]{2,}(?=[/.]|$)", "*", urllib.parse.urlsplit(r["path"]).path)}
            for r in rows]


def summarize_requests(requests: list[dict]) -> dict:
    summary, seen = {}, collections.Counter()
    for step in STEPS:
        rows = [r for r in requests if r["step"] == step]
        repeated = []
        for name in map(identity, (r for r in rows if kind(r["path"]) != "media")):
            seen[name] += 1
            if seen[name] > 1:
                repeated.append(name)
        ended = [r["end"] for r in rows if "end" in r]
        summary[step] = {
            **{k: sum(kind(r["path"]) == k for r in rows) for k in ("api", "image", "media")},
            "chain": chain(rows), "repeated": len(repeated), "kilobytes": sum(r["bytes"] for r in rows) // 1024,
            "network_ms": round((max(ended) - min(r["start"] for r in rows)) * 1000) if ended else 0,
            "failed": sum(r.get("status", 0) >= 400 for r in rows), "repeated_requests": repeated,
            "trace": trace(rows) if step in WAITS else [],
        }
    return summary


class Usage:
    """What a process has used so far, from the kernel's rusage_info_v4."""
    SYSTEM = ctypes.CDLL(None)

    def __init__(self, pid: int):
        self.at, values, timebase = time.monotonic(), (ctypes.c_uint64 * 64)(), (ctypes.c_uint32 * 2)()
        if self.SYSTEM.proc_pid_rusage(pid, 4, ctypes.byref(values)):
            raise CheckFailed("the app exited")
        self.SYSTEM.mach_timebase_info(ctypes.byref(timebase))
        # A 16-byte UUID comes first. CPU time is in clock ticks.
        user, system, _, wakeups, _, _, resident, footprint = values[2:10]
        self.cpu_seconds = (user + system) * timebase[0] / timebase[1] / 1e9
        self.wakeups = wakeups
        # Resident memory includes freed pages macOS can take back. System limits use the footprint.
        self.resident_mb, self.footprint_mb = resident // 2 ** 20, footprint // 2 ** 20
        self.written_kb = values[19] / 1024

    def since(self, before: "Usage") -> dict[str, float]:
        seconds = self.at - before.at
        return {"cpu_percent": round((self.cpu_seconds - before.cpu_seconds) / seconds * 100, 1),
                "wakeups_per_second": round((self.wakeups - before.wakeups) / seconds, 1),
                "written_kb_per_second": round((self.written_kb - before.written_kb) / seconds, 1)}


class Spans:
    """The app's perf.span log lines, streamed because info-level lines are not kept on disk."""
    LINE = re.compile(r"perf\.span phase=(\S+) backend=\S+ result=(\S+) duration_ms=(\d+)")

    def __init__(self) -> None:
        self.path = OUTPUT / "spans.log"
        self.process = subprocess.Popen(
            ["/usr/bin/log", "stream", "--level", "info", "--style", "ndjson", "--predicate",
             'subsystem == "org.labstream.Labstream" AND category == "Performance"'],
            stdout=self.path.open("w"), stderr=subprocess.DEVNULL)
        time.sleep(1.5)  # Lines logged before the stream attaches are lost.

    def ended(self, pid: int) -> list[tuple[str, str, int, float]]:
        """Every finished span as (phase, result, milliseconds, time it ended)."""
        found = []
        for line in self.path.read_text().splitlines(keepends=True):
            # The last line can be half written.
            if line.startswith("{") and line.endswith("\n") and (event := json.loads(line)).get("processID") == pid:
                if match := self.LINE.search(event["eventMessage"]):
                    ended = datetime.datetime.strptime(event["timestamp"], "%Y-%m-%d %H:%M:%S.%f%z").timestamp()
                    found.append((match[1], match[2], int(match[3]), ended))
        return found

    def of(self, pid: int) -> dict[str, list[int]]:
        found = collections.defaultdict(list)
        for phase, result, milliseconds, _ in self.ended(pid):
            if result == "success" and phase not in WAITS.values():  # Waits are reported by name.
                found[phase].append(milliseconds)
        return found

    def close(self) -> None:
        self.process.terminate()


def journey(app: App, backend: str, proxy: Proxy, spans: Spans, parts: list[str]) -> dict:
    """Returns the waits in milliseconds, and what the app used while it was in a steady state."""
    pid, waits, usage = app.process.pid, {}, {}

    def whole(name: str, phase: str, since: float) -> None:
        """Record the time from `since` to the end of the last such span after it."""
        time.sleep(0.3)  # Let the span reach the log stream.
        if ends := [end for found, result, _, end in spans.ended(pid) if (found, result) == (phase, "success") and end > since]:
            waits[f"whole: {name}"] = round((max(ends) - since) * 1000)

    def steady(step: str) -> None:
        """Measure what the app costs while nothing changes."""
        proxy.step = step
        before = Usage(pid)
        time.sleep(STEADY[step])
        usage[step] = Usage(pid).since(before)
        proxy.step = "navigation"

    def sidebar(name: str) -> float:
        return app.ui("press", "--identifier", "performance.mac.sidebar.library", "--label", name, "--first", "--timeout", 20)["pressedAt"]

    def back() -> float:
        return app.ui("press", "--label", "Back", "--role", "AXButton", "--first")["pressedAt"]

    def home() -> None:
        app.ui("press", "--identifier", "performance.mac.sidebar.home", "--first", "--timeout", 20)

    def show_controls() -> None:
        app.ui("action", "--identifier", "playback.surface", "--name", "Show playback controls")

    def clock() -> tuple[float, int]:
        show_controls()
        seconds = player_seconds(app.lines())
        if seconds is None:
            raise CheckFailed("the player shows no elapsed time")
        return time.monotonic(), seconds

    def toggle_playback(expected: str) -> None:
        show_controls()
        app.ui("press", "--identifier", "playback.playPause")
        app.ui("wait", "--identifier", "playback.playPause", "--label", expected, "--timeout", 5)
        time.sleep(1)

    def moving(step: str, pressed: float) -> None:
        """Wait until the clock passes where the step lands. It stands still there while the picture does."""
        deadline = time.monotonic() + 60
        while (seconds := clock()[1]) <= LANDS[step] or seconds > LANDS[step] + 30:
            if time.monotonic() > deadline:
                raise CheckFailed(f"{step}: the clock stayed at {seconds} seconds")
            time.sleep(0.05)
        waits[f"moving: {step}"] = round((time.time() - pressed - (seconds - LANDS[step])) * 1000)

    def wait(step: str, *button: object) -> None:
        """Press the button and count the requests until the app reports that the wait is over.

        A start can stop to ask whether to convert the video. That becomes its own step, and the
        answer starts the wait again."""
        phase = WAITS[step]
        before = sum(span[0] == phase for span in spans.ended(pid))
        proxy.step = step
        pressed = app.ui("press", *button)["pressedAt"]
        deadline, asked = time.monotonic() + 45, False
        while len(done := [span for span in spans.ended(pid) if span[0] == phase]) <= before:
            if time.monotonic() > deadline:
                raise CheckFailed(f"{step}: the app never reported {phase}")
            if step.split("_")[0] in FILMS and phase == "playback.startup" and not asked:
                if app.ui("count", "--identifier", "playback.allowVideoTranscoding").get("matches"):
                    asked, ask = True, step.replace("_start", "_ask")
                    waits[f"whole: {ask}"] = round((time.time() - pressed) * 1000)
                    for request in proxy.requests:
                        if request["step"] == step:
                            request["step"] = ask
                    proxy.settle()
                    pressed = app.ui("press", "--identifier", "playback.allowVideoTranscoding")["pressedAt"]
            time.sleep(0.05)
        proxy.step = "navigation"
        if done[before][1] != "success":
            raise CheckFailed(f"{step}: {phase} ended with {done[before][1]}")
        if not asked:  # The app's own time would include the time the question was on screen.
            waits[f"wait: {step}"] = done[before][2]
        if step in LANDS:
            moving(step, pressed)
        if phase == "playback.startup":  # The others start at the press itself.
            waits[f"whole: {step}"] = round((done[before][3] - pressed) * 1000)
        time.sleep(1)  # Let playback run a little before the next request.

    def chapter(step: str, number: int, starts: str) -> None:
        show_controls()
        app.ui("press", "--identifier", "playback.menu.chapters")
        wait(step, "--label", f"Part {number}, {starts}", "--role", "AXButton")

    app.wait_until_registered()
    app.ui("wait", "--label-prefix", "Drift Harbor", "--first", "--timeout", 30)  # In Continue Watching.
    app.ui("press", "--identifier", "performance.library-visibility.done", "--timeout", 2, required=False)
    proxy.settle()
    whole("launch", "home.first_content", app.started_at)
    whole("launch posters", "artwork.load", app.started_at)
    if "browse" in parts:
        proxy.step = "library"
        pressed = sidebar("Catalog")
        app.ui("wait", "--label-prefix", "Arbor 0000", "--first", "--timeout", 30)
        proxy.settle()
        whole("library posters", "artwork.load", pressed)
        proxy.step = "open"
        pressed = app.ui("press", "--label-prefix", "Arbor 0000", "--role", "AXButton", "--first")["pressedAt"]
        app.ui("wait", "--label", "Play", "--role", "AXButton", "--first", "--timeout", 20)
        proxy.settle()
        whole("open", "detail.metadata", pressed)
        proxy.step = "back"
        pressed = back()
        app.ui("wait", "--label-prefix", "Arbor 0000", "--first", "--timeout", 30)
        proxy.settle()
        whole("back posters", "artwork.load", pressed)
        proxy.step = "search"
        app.ui("set-value", "--role", "AXTextField", "--env", "LABSTREAM_BENCHMARK_SEARCH", "--timeout", 10)
        app.ui("press", "--label", "Search", "--role", "AXButton", "--first")
        app.ui("wait", "--label-prefix", "Quarry 0016", "--first", "--timeout", 30)
        proxy.settle()
        proxy.step = "navigation"  # Not reported: only gets back to Home.
        home()
    if "playback" in parts:
        proxy.step = "navigation"
        sidebar("Movies")
        app.ui("wait", "--label-prefix", "Amber Coast", "--role", "AXButton", "--first", "--timeout", 20)
        proxy.settle()
        proxy.step = "detail"
        app.ui("press", "--label-prefix", "Amber Coast", "--role", "AXButton", "--first")
        app.ui("wait", "--label", "Play", "--role", "AXButton", "--first", "--timeout", 20)
        proxy.settle()
        wait("start", "--label", "Play", "--role", "AXButton", "--first")
        started, deadline = clock(), time.monotonic() + 15
        while app.ui("count", "--identifier", "playback.close").get("matches") and time.monotonic() < deadline:
            time.sleep(0.5)  # Measure the picture alone, without the controls over it.
        steady("playing")
        now = clock()
        usage["playing"]["seconds_stalled"] = max(0, round(now[0] - started[0] - (now[1] - started[1])))
        toggle_playback("Play")
        steady("paused")
        toggle_playback("Pause")
        show_controls()
        wait("skip", "--identifier", "playback.skip.30")
        chapter("jump", 5, "8:00")
        show_controls()
        app.ui("press", "--identifier", "playback.menu.quality")
        wait("quality", "--identifier", f"playback.quality.{LOWER_QUALITY}")
        chapter("jump_converted", 2, "2:00")
        show_controls()
        seconds = player_seconds(app.lines())
        if seconds is None or not 120 <= seconds < 150:
            raise CheckFailed(f"the player should be just after 2:00, not at {seconds} seconds")
        app.ui("press", "--identifier", "playback.close", "--timeout", 5)
        home()
    if "resume" in parts:
        proxy.step = "navigation"
        app.ui("press", "--label-prefix", "Atlas Station, S1E3", "--role", "AXButton", "--first", "--timeout", 20)
        app.ui("wait", "--label", "Resume", "--role", "AXButton", "--first", "--timeout", 20)
        proxy.settle()
        wait("resume", "--label", "Resume", "--role", "AXButton", "--first")
        if backend == "plex":
            # The app offers the next episode only on Plex, in the last 30 seconds of this 10-minute one.
            while clock()[1] < 560 and not app.ui("count", "--label", "Play Now").get("matches"):
                app.ui("press", "--identifier", "playback.skip.30")
                time.sleep(0.7)
            app.ui("wait", "--label", "Play Now", "--role", "AXButton", "--timeout", 60)  # Slow connections need long.
            proxy.settle()
            wait("next_episode", "--label", "Play Now", "--role", "AXButton")
            show_controls()
            seconds = player_seconds(app.lines())
            if seconds is None or seconds >= 30:
                raise CheckFailed(f"the next episode should be just starting, not at {seconds} seconds")
        show_controls()
        app.ui("press", "--identifier", "playback.close", "--timeout", 5)
        home()
    for name, title in FILMS.items():
        if ("long" if name == "long" else "films") not in parts:
            continue
        proxy.step = "navigation"
        sidebar("Movies")
        app.ui("press", "--label-prefix", title, "--role", "AXButton", "--first", "--timeout", 20)
        button = "Resume" if LANDS[f"{name}_start"] else "Play"
        app.ui("wait", "--label", button, "--role", "AXButton", "--first", "--timeout", 20)
        proxy.settle()
        wait(f"{name}_start", "--label", button, "--role", "AXButton", "--first")
        if name == "long":
            chapter("long_jump", 5, "40:00")
        else:
            show_controls()
            wait(f"{name}_skip", "--identifier", "playback.skip.30")
        show_controls()
        app.ui("press", "--identifier", "playback.close", "--timeout", 5)
        home()
    proxy.settle(quiet=2)
    steady("idle")
    last = Usage(pid)
    return {"waits": waits, "usage": usage | {"memory": {"footprint_mb": last.footprint_mb, "resident_mb": last.resident_mb}}}


def dropout(app: App, proxy: Proxy, outage: int, picture: Path) -> dict:
    """What happens to a converted film when the connection drops, before and after a jump."""
    def controls() -> None:
        app.ui("action", "--identifier", "playback.surface", "--name", "Show playback controls")

    def clock() -> int:
        controls()
        seconds = player_seconds(app.lines())
        if seconds is None:
            raise CheckFailed("the player shows no elapsed time")
        return seconds

    def buffered() -> float | None:
        controls()
        app.ui("press", "--identifier", "playback.menu.stats")
        deadline, seconds = time.monotonic() + 5, None
        while seconds is None and time.monotonic() < deadline:
            time.sleep(1.2)  # Stats samples once a second.
            found = [re.search(r"AXValue=Buffer ahead, (\d+(?:\.\d+)?) s\b", line) for line in app.lines()]
            seconds = next((float(match[1]) for match in found if match), None)
        app.ui("press", "--identifier", "playback.menu.close")
        return seconds

    def drop() -> dict:
        time.sleep(15)  # Let it buffer.
        ahead, start, began = buffered(), clock(), time.monotonic()
        proxy.online.clear()
        time.sleep(outage)
        proxy.online.set()
        time.sleep(10)  # Time to go on by itself.
        frozen = time.monotonic() - began - (clock() - start)
        before = clock()
        time.sleep(3)
        after = clock()
        app.ui("capture", "--output", picture.with_name(f"{picture.name}-{before}s.png"))
        return {"buffered_seconds": ahead, "frozen_seconds": max(0, round(frozen)), "went_on_by_itself": after > before,
                "failed": any("Playback failed" in line for line in app.lines())}

    app.wait_until_registered()
    app.ui("wait", "--label-prefix", "Drift Harbor", "--first", "--timeout", 30)
    app.ui("press", "--identifier", "performance.library-visibility.done", "--timeout", 2, required=False)
    app.ui("press", "--identifier", "performance.mac.sidebar.library", "--label", "Movies", "--first", "--timeout", 20)
    app.ui("press", "--label-prefix", "Amber Coast", "--role", "AXButton", "--first", "--timeout", 20)
    app.ui("wait", "--label-prefix", "Synthetic fixture", "--timeout", 20)
    time.sleep(1)  # A press while the page still loads can be lost.
    app.ui("press", "--label", "Play", "--role", "AXButton", "--first", "--timeout", 20)
    app.ui("wait", "--identifier", "playback.playPause", "--label", "Pause", "--timeout", 20)
    results = {"after a start": drop()}
    controls()
    app.ui("press", "--identifier", "playback.menu.chapters")
    app.ui("press", "--label", "Part 5, 8:00", "--role", "AXButton")
    deadline = time.monotonic() + 30
    while not 480 < clock() < 510:
        if time.monotonic() > deadline:
            raise CheckFailed("the jump to 8:00 never landed")
        time.sleep(0.3)
    results["after a jump"] = drop()
    controls()
    app.ui("press", "--identifier", "playback.close", "--timeout", 5)
    return results


def check_dropouts(app_path: Path, backends: list[str], quality: int, outage: int) -> dict:
    def check(backend: str) -> dict:
        app, proxy = launch(app_path, backend, 0.04, 0, quality, "-playback.stats.expandedSection", "network")
        try:
            return dropout(app, proxy, outage, OUTPUT / f"dropout-{backend}")
        except CheckFailed as error:
            return {"error": str(error)}
        finally:
            app.quit()
            proxy.close()

    rewind()
    with concurrent.futures.ThreadPoolExecutor(len(backends)) as pool:
        return dict(zip(backends, pool.map(check, backends)))


def rewind() -> None:
    """Put the watch state back, so every run starts the same."""
    if (rewound := run("scripts/fixture-servers.py", "rewind", timeout=120)).returncode:
        raise CheckFailed(f"rewind: {rewound.stderr[-300:]}")


def launch(app_path: Path, backend: str, latency: float, mbps: float, quality: int, *extra: str) -> tuple[App, Proxy]:
    arguments = run("scripts/fixture-servers.py", "launch-args", backend).stdout.split()
    position = arguments.index("--fixture-server-url") + 1
    url = urllib.parse.urlsplit(arguments[position])
    proxy = Proxy(url.port, latency, mbps)
    arguments[position] = f"http://127.0.0.1:{proxy.port}{url.path}"
    # Override saved settings, so every launch starts on Home and plays at --quality.
    return App(app_path, [*arguments, *quality_arguments(quality), "-macSidebarSelection.v1", "", *extra]), proxy


def measure(app_path: Path, backend: str, latency: float, mbps: float, spans: Spans, parts: list[str], quality: int, warm: bool = False) -> dict:
    rewind()
    app, proxy = launch(app_path, backend, latency, mbps, quality, *([] if warm else ["--fixture-server-fresh-posters"]))
    try:
        result = journey(app, backend, proxy, spans, parts)
        time.sleep(0.5)  # Let the last spans reach the log stream.
    finally:
        app.quit()
        proxy.close()
    waits = {name: [milliseconds] for name, milliseconds in result["waits"].items()}
    return {"spans": waits | spans.of(app.process.pid), "requests": summarize_requests(proxy.requests), "usage": result["usage"]}


def combine(runs: list[dict]) -> dict:
    """Medians over the runs. A span that repeats within a run counts as its median there."""
    phases = sorted({phase for r in runs for phase in r["spans"]})
    times = {phase: [statistics.median(r["spans"][phase]) for r in runs if r["spans"].get(phase)] for phase in phases}
    return {
        "times": {phase: {"median": statistics.median(v), "min": min(v), "max": max(v), "values": v} for phase, v in times.items()},
        "requests": {step: {key: statistics.median_high([r["requests"][step][key] for r in runs])
                            for key in COUNTS} for step in STEPS},
        "traces": {step: runs[0]["requests"][step]["trace"] for step in WAITS if runs[0]["requests"][step]["trace"]},
        "repeated_requests": sorted({name for r in runs for step in STEPS for name in r["requests"][step]["repeated_requests"]}),
        "usage": {state: {key: statistics.median([r["usage"][state][key] for r in runs]) for key in values}
                  for state, values in runs[0]["usage"].items()},
    }


def report(results: dict, before: dict | None, traces: bool = False) -> None:
    def cell(value: float, *path: str) -> str:
        old = (before or {}).get("backends", {})
        for key in path:
            old = old.get(key, {}) if isinstance(old, dict) else {}
        text = f"{value:g}"
        return f"{text} ({value - old:+g})" if isinstance(old, (int, float)) and old != value else text

    for backend, result in results["backends"].items():
        print(f"\n{backend}")
        widths = (10, 10, 10, 10, 11, 9, 16, 16)
        print(f"  {'step':<15}" + "".join(f"{name:>{width}}" for name, width in zip((*COUNTS[:-2], "KB", "network ms"), widths)))
        skipped = [step for part, steps in PARTS.items() if part not in results["parts"] for step in steps]
        timed = {name.split(": ")[-1] for name in result["times"]}
        skipped += [step for step in (*WAITS, *(f"{name}_ask" for name in FILMS)) if step not in timed]
        for step, row in result["requests"].items():
            if step not in skipped:
                cells = [cell(row[key], backend, "requests", step, key) for key in COUNTS]
                print(f"  {step:<15}" + "".join(f"{text:>{width}}" for text, width in zip(cells, widths)))
        for phase, row in result["times"].items():
            print(f"  {phase:<34}{cell(row['median'], backend, 'times', phase, 'median'):>16} ms   ({row['min']:g} to {row['max']:g})")
        for state, values in result["usage"].items():
            print(f"  {state:<10}" + ", ".join(f"{key.replace('_', ' ')} {cell(value, backend, 'usage', state, key)}"
                                              for key, value in values.items()))
        for step, rows in result["traces"].items() if traces else ():
            print(f"\n  {step}, first run")
            for row in rows:
                took = "open" if row["took_ms"] is None else row["took_ms"]
                print(f"  {row['at_ms']:>7} ms {took:>6} ms {row['kilobytes']:>8} KB  {row['request']}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--backend", action="append", choices=BACKENDS)
    parser.add_argument("--part", choices=[*PARTS, "dropout"], help="measure only this part (default all but dropout)")
    parser.add_argument("--outage", type=int, default=20, metavar="SECONDS", help="how long --part dropout blocks the connection (default 20)")
    parser.add_argument("--quality", type=int, default=0, metavar="KBPS",
                        help="bitrate cap when playback starts; 0 (default) asks for the original file")
    parser.add_argument("--trace", action="store_true", help="also list each playback wait's requests in order")
    parser.add_argument("--runs", type=int, default=2, help="launches per backend (default 2)")
    parser.add_argument("--warm", action="store_true", help="measure launches that find the posters of an earlier launch")
    parser.add_argument("--latency", type=int, default=40, metavar="MS", help="added to every request (default 40)")
    parser.add_argument("--mbps", type=float, default=0, help="limit the connection to this speed (default no limit)")
    parser.add_argument("--compare", type=Path, help="an earlier result to show differences from")
    parser.add_argument("--name", default=time.strftime("%Y%m%d-%H%M%S"), help="name of the saved result")
    parser.add_argument("--skip-build", action="store_true", help="reuse the staged app; only while sources are unchanged")
    args = parser.parse_args()
    if args.quality == LOWER_QUALITY:
        parser.error(f"--quality {LOWER_QUALITY} is what the quality step changes to; pick another")
    before = json.loads(args.compare.read_text()) if args.compare else None
    if run("scripts/fixture-servers.py", "status").returncode:
        raise SystemExit("Run scripts/fixture-servers.py up first.")
    app_path = build("fixture-benchmark", "PerformanceAudit", skip=args.skip_build)
    OUTPUT.mkdir(parents=True, exist_ok=True)
    os.environ["LABSTREAM_BENCHMARK_SEARCH"] = "Quarry 00"  # The driver reads text to type from the environment.
    if args.part == "dropout":
        found = check_dropouts(app_path, args.backend or BACKENDS, args.quality or 8000, args.outage)
        (OUTPUT / f"{args.name}.json").write_text(json.dumps({"outage_seconds": args.outage, "backends": found}, indent=1))
        for backend, results in found.items():
            for when, result in results.items():
                print(f"{backend:<9} {when:<14} {result}")
        return 1 if any("error" in results for results in found.values()) else 0
    parts = [args.part] if args.part else list(PARTS)
    results = {"latency_ms": args.latency, "mbps": args.mbps, "quality_kbps": args.quality, "parts": parts, "runs": args.runs, "warm": args.warm, "commit": run("git", "rev-parse", "--short", "HEAD").stdout.strip(),
               "load_average": round(os.getloadavg()[0], 1), "cpus": os.cpu_count(), "backends": {}}
    if before and (before["latency_ms"], before.get("mbps", 0), before.get("quality_kbps")) != (args.latency, args.mbps, args.quality):
        raise SystemExit(f"The earlier result used --latency {before['latency_ms']} --mbps {before.get('mbps', 0)} "
                         f"--quality {before.get('quality_kbps', 'unknown')}.")
    spans, failed = Spans(), False
    try:
        for backend in args.backend or BACKENDS:
            runs = []
            for number in range(0 if args.warm else 1, args.runs + 1):  # Run 0 only saves the posters.
                try:
                    found = measure(app_path, backend, args.latency / 1000, args.mbps, spans, parts, args.quality, warm=number > 0 and args.warm)
                    if number:
                        runs.append(found)
                except CheckFailed as error:
                    failed = True
                    print(f"{backend} run {number} failed: {error}", file=sys.stderr)
            if runs:
                results["backends"][backend] = combine(runs)
    finally:
        spans.close()
    path = OUTPUT / f"{args.name}.json"
    path.write_text(json.dumps(results, indent=1))
    report(results, before, args.trace)
    if results["load_average"] > results["cpus"]:
        print(f"\nThis Mac was busy (load {results['load_average']} on {results['cpus']} cores). Trust the request counts, not the times.")
    print(f"\nSaved {path}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
