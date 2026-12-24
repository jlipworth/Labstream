#!/usr/bin/env python3
"""Measure the optimized Mac app against the local fixture servers.

    scripts/fixture-benchmark.py [--backend plex] [--runs 3] [--skip-build]
    scripts/fixture-benchmark.py --compare build/fixture-benchmark/before.json

Each run launches a PerformanceAudit build and does the same things in the same order: open Home,
open the 1,500-title Catalog, search, open a film, play it, then sit idle on Home. Backends run one
after another, so they do not compete.

The app reaches each server through a small proxy that adds --latency to every request and counts
requests. Read the two kinds of result differently:

  requests   How much the app asks for. Nearly the same on every run and every machine, so a change
             here is a real change. "repeated" counts identical requests made again in the same run.
  times      Medians from the app's own performance spans. Compare them only with runs on the same
             machine under similar load. The load average is recorded with each result.

Results are saved as JSON in build/fixture-benchmark/. Nothing here fails on a slow result.
"""
from __future__ import annotations

import argparse
import collections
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

from fixture_app import App, CheckFailed, build, player_seconds, run

REPO = Path(__file__).resolve().parents[1]
OUTPUT = REPO / "build/fixture-benchmark"
BACKENDS = ["plex", "jellyfin", "emby"]
STEPS = ["home", "library", "search", "detail", "playback", "idle"]
# Query values that differ between runs, or that must not be written to disk.
VOLATILE = re.compile(r"token|api_key|session|device|client|identifier|time|date|state|position|ticks", re.I)
HOP_BY_HOP = {"connection", "keep-alive", "transfer-encoding", "te", "trailer", "upgrade"}


class Proxy:
    """Forwards to one server, adding a delay to each request and recording it."""

    def __init__(self, port: int, latency: float):
        self.lock, self.active, self.last_activity = threading.Lock(), 0, time.monotonic()
        self.requests: list[dict] = []
        self.step = "home"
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
                while not empty and (data := response.read1(65536)):
                    record["bytes"] += len(data)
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
            "repeated": len(repeated), "kilobytes": sum(r["bytes"] for r in rows) // 1024,
            "network_ms": round((max(ended) - min(r["start"] for r in rows)) * 1000) if ended else 0,
            "failed": sum(r.get("status", 0) >= 400 for r in rows), "repeated_requests": repeated,
        }
    return summary


def process_usage(pid: int) -> tuple[float, int]:
    """CPU seconds used so far, and resident megabytes."""
    clock, resident = run("/bin/ps", "-o", "time=,rss=", "-p", pid).stdout.split()
    seconds = sum(float(part) * 60 ** n for n, part in enumerate(reversed(clock.split(":"))))
    return seconds, int(resident) // 1024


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

    def of(self, pid: int) -> dict[str, list[int]]:
        found = collections.defaultdict(list)
        for line in self.path.read_text().splitlines():
            if line.startswith("{") and (event := json.loads(line)).get("processID") == pid:
                if (match := self.LINE.search(event["eventMessage"])) and match[2] == "success":
                    found[match[1]].append(int(match[3]))
        return found

    def close(self) -> None:
        self.process.terminate()


def journey(app: App, proxy: Proxy) -> dict:
    def sidebar(name: str) -> None:
        app.ui("press", "--identifier", "performance.mac.sidebar.library", "--label", name, "--first", "--timeout", 20)

    def home() -> None:
        app.ui("press", "--identifier", "performance.mac.sidebar.home", "--first", "--timeout", 20)

    app.wait_until_registered()
    app.ui("wait", "--label-prefix", "Amber Coast", "--first", "--timeout", 30)
    app.ui("press", "--identifier", "performance.library-visibility.done", "--timeout", 2, required=False)
    proxy.settle()
    proxy.step = "library"
    sidebar("Catalog")
    app.ui("wait", "--label-prefix", "Arbor 0000", "--first", "--timeout", 30)
    proxy.settle()
    proxy.step = "search"
    app.ui("set-value", "--role", "AXTextField", "--env", "LABSTREAM_BENCHMARK_SEARCH", "--timeout", 10)
    app.ui("press", "--label", "Search", "--role", "AXButton", "--first")
    app.ui("wait", "--label-prefix", "Quarry 0016", "--first", "--timeout", 30)
    proxy.settle()
    proxy.step = "navigation"  # Not reported: only gets back to the film.
    home()
    sidebar("Movies")
    app.ui("wait", "--label-prefix", "Amber Coast", "--role", "AXButton", "--first", "--timeout", 20)
    proxy.settle()
    proxy.step = "detail"
    app.ui("press", "--label-prefix", "Amber Coast", "--role", "AXButton", "--first")
    app.ui("wait", "--label", "Play", "--role", "AXButton", "--first", "--timeout", 20)
    proxy.settle()
    proxy.step = "playback"
    app.ui("press", "--label", "Play", "--role", "AXButton", "--first")
    deadline = time.monotonic() + 30
    while (player_seconds(app.lines()) or 0) < 1:
        if time.monotonic() > deadline:
            raise CheckFailed("playback did not start")
        time.sleep(0.1)
    proxy.step = "navigation"
    app.ui("press", "--identifier", "playback.close", "--timeout", 5)
    home()
    proxy.settle(quiet=2)
    proxy.step = "idle"
    before, _ = process_usage(app.process.pid)
    time.sleep(5)
    after, resident = process_usage(app.process.pid)
    return {"idle_cpu_percent": round((after - before) / 5 * 100, 1), "resident_mb": resident}


def measure(app_path: Path, backend: str, latency: float, spans: Spans) -> dict:
    arguments = run("scripts/fixture-servers.py", "launch-args", backend).stdout.split()
    position = arguments.index("--fixture-server-url") + 1
    url = urllib.parse.urlsplit(arguments[position])
    proxy = Proxy(url.port, latency)
    arguments[position] = f"http://127.0.0.1:{proxy.port}{url.path}"
    # Override saved settings, so every launch starts on Home and plays the original file. The proxy's
    # port is new each time, so the app's HTTP cache never holds this launch's images.
    app = App(app_path, [*arguments, "-remoteMaxVideoBitrateKbps", "0", "-macSidebarSelection.v1", ""])
    try:
        usage = journey(app, proxy)
        time.sleep(0.5)  # Let the last spans reach the log stream.
    finally:
        app.quit()
        proxy.close()
    return {"spans": spans.of(app.process.pid), "requests": summarize_requests(proxy.requests), "usage": usage}


def combine(runs: list[dict]) -> dict:
    """Medians over the runs. A span that repeats within a run counts as its median there."""
    phases = sorted({phase for r in runs for phase in r["spans"]})
    times = {phase: [statistics.median(r["spans"][phase]) for r in runs if r["spans"].get(phase)] for phase in phases}
    return {
        "times": {phase: {"median": statistics.median(v), "min": min(v), "max": max(v)} for phase, v in times.items()},
        "requests": {step: {key: statistics.median_high([r["requests"][step][key] for r in runs])
                            for key in ("api", "image", "media", "repeated", "failed", "kilobytes", "network_ms")} for step in STEPS},
        "repeated_requests": sorted({name for r in runs for step in STEPS for name in r["requests"][step]["repeated_requests"]}),
        "usage": {key: statistics.median([r["usage"][key] for r in runs]) for key in runs[0]["usage"]},
    }


def report(results: dict, before: dict | None) -> None:
    def cell(value: float, *path: str) -> str:
        old = (before or {}).get("backends", {})
        for key in path:
            old = old.get(key, {}) if isinstance(old, dict) else {}
        text = f"{value:g}"
        return f"{text} ({value - old:+g})" if isinstance(old, (int, float)) and old != value else text

    for backend, result in results["backends"].items():
        print(f"\n{backend}")
        print(f"  {'step':<10}{'api':>12}{'image':>12}{'media':>12}{'repeated':>12}{'failed':>10}{'KB':>16}{'network ms':>16}")
        for step, row in result["requests"].items():
            cells = [cell(row[key], backend, "requests", step, key) for key in ("api", "image", "media", "repeated", "failed", "kilobytes", "network_ms")]
            print(f"  {step:<10}" + "".join(f"{text:>{width}}" for text, width in zip(cells, (12, 12, 12, 12, 10, 16, 16))))
        for phase, row in result["times"].items():
            print(f"  {phase:<34}{cell(row['median'], backend, 'times', phase, 'median'):>16} ms   ({row['min']:g} to {row['max']:g})")
        usage = result["usage"]
        print(f"  idle CPU {cell(usage['idle_cpu_percent'], backend, 'usage', 'idle_cpu_percent')}%, "
              f"memory {cell(usage['resident_mb'], backend, 'usage', 'resident_mb')} MB")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--backend", action="append", choices=BACKENDS)
    parser.add_argument("--runs", type=int, default=2, help="launches per backend (default 2)")
    parser.add_argument("--latency", type=int, default=40, metavar="MS", help="added to every request (default 40)")
    parser.add_argument("--compare", type=Path, help="an earlier result to show differences from")
    parser.add_argument("--name", default=time.strftime("%Y%m%d-%H%M%S"), help="name of the saved result")
    parser.add_argument("--skip-build", action="store_true", help="reuse the staged app; only while sources are unchanged")
    args = parser.parse_args()
    before = json.loads(args.compare.read_text()) if args.compare else None
    if run("scripts/fixture-servers.py", "status").returncode:
        raise SystemExit("Run scripts/fixture-servers.py up first.")
    app_path = build("fixture-benchmark", "PerformanceAudit", skip=args.skip_build)
    OUTPUT.mkdir(parents=True, exist_ok=True)
    os.environ["LABSTREAM_BENCHMARK_SEARCH"] = "Quarry 00"  # The driver reads text to type from the environment.
    results = {"latency_ms": args.latency, "runs": args.runs, "commit": run("git", "rev-parse", "--short", "HEAD").stdout.strip(),
               "load_average": round(os.getloadavg()[0], 1), "cpus": os.cpu_count(), "backends": {}}
    if before and before["latency_ms"] != args.latency:
        raise SystemExit(f"The earlier result used --latency {before['latency_ms']}.")
    spans, failed = Spans(), False
    try:
        for backend in args.backend or BACKENDS:
            runs = []
            for number in range(1, args.runs + 1):
                try:
                    runs.append(measure(app_path, backend, args.latency / 1000, spans))
                except CheckFailed as error:
                    failed = True
                    print(f"{backend} run {number} failed: {error}", file=sys.stderr)
            if runs:
                results["backends"][backend] = combine(runs)
    finally:
        spans.close()
    path = OUTPUT / f"{args.name}.json"
    path.write_text(json.dumps(results, indent=1))
    report(results, before)
    if results["load_average"] > results["cpus"]:
        print(f"\nThis Mac was busy (load {results['load_average']} on {results['cpus']} cores). Trust the request counts, not the times.")
    print(f"\nSaved {path}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
