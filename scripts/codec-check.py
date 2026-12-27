#!/usr/bin/env python3
"""Play every codec clip in the real Mac app from Plex, Jellyfin and Emby, and check what comes out.

    scripts/codec-check.py                          every clip on every server
    scripts/codec-check.py --backend emby --clip hevc-hev1 dv5
    scripts/codec-check.py --set audio --skip-build
    scripts/codec-check.py --update                 record the results as the expected ones
    scripts/codec-check.py --down                   delete the servers

It builds the clips (scripts/codec_media.py), starts its own three servers, separate from
scripts/fixture-servers.py, and compares each result with codec-check-expected.json:

  delivery   what Stats says the server did, and what the device receives
  stream     the codec, HDR type and channels in the bytes the server sent, read by a recording proxy
  picture    colour bars in two screenshots, and a time mark that agrees with the player's clock
  seek       the same again after skipping ten seconds
  sound      the tone or level of each channel in those bytes

Songs have no picture, and are not skipped through.

Runs take turns when several start at once with the same cache directory, and --down waits for them too.

A running clock is not proof of a picture, so it is never enough to pass. Sound is checked in what
the server sends, not at the speakers. HDR output, Atmos and other devices still need hardware.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import http.client
import http.server
import importlib.util
import json
import math
import os
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import threading
import time
import urllib.parse
from pathlib import Path

import cache_lock
import codec_media as media
from fixture_app import NOT_DELIVERED, App, CheckFailed, build, player_seconds, quality_arguments

REPO = Path(__file__).resolve().parents[1]
OUTPUT = REPO / "build/codec-check"
EXPECTED = Path(__file__).with_name("codec-check-expected.json")
STATE = media.CACHE / "servers.json"
BACKENDS = ["plex", "jellyfin", "emby"]
SETS = {"core": media.VIDEO + media.AUDIO, "video": media.VIDEO, "audio": media.AUDIO, "music": media.MUSIC, "all": media.CLIPS}
LABEL = "org.labstream.codec-server"
PLEX_DATA = "/config/Library/Application Support/Plex Media Server"
NOT_CHECKED = "not checked"  # The script could not drive the app.
LOCKED = f"{NOT_CHECKED}: the screen is locked"


def load_servers():
    """scripts/fixture-servers.py under other names and ports, so its own servers are never touched."""
    spec = importlib.util.spec_from_file_location("codec_fixture_servers", Path(__file__).with_name("fixture-servers.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    module.PORTS = {"jellyfin": (18196, 8096), "emby": (18197, 8096), "plex": (18198, 32400)}
    module.container = lambda backend: f"labstream-codecs-{backend}"
    return module


servers = load_servers()

# MARK: servers


def start(backend: str, root: Path) -> dict:
    """Create one server with the clips and return its session. Nothing in it is private."""
    host, inner = servers.PORTS[backend]
    servers.docker("rm", "-f", "-v", servers.container(backend), check=False)
    extra = []
    if backend == "plex":
        # Plex downloads each decoder when it first needs it, and refuses after too many downloads. Keep them.
        codecs = media.CACHE / "plex-codecs"
        codecs.mkdir(parents=True, exist_ok=True)
        extra = ["-e", "ALLOWED_NETWORKS=0.0.0.0/0.0.0.0", "-e", "TZ=UTC", "-v", f"{codecs}:{PLEX_DATA}/Codecs"]
    cpus = min(servers.SERVER_CPUS, int(servers.docker("info", "--format", "{{.NCPU}}")))
    servers.docker("run", "-d", "--name", servers.container(backend), "--label", f"{LABEL}={root.name}", "--cpus", str(cpus),
                   "-p", f"127.0.0.1:{host}:{inner}", "-v", f"{root}:/media:ro", *extra, servers.IMAGES[backend])
    films = sum(1 for _ in (root / "Movies").iterdir())
    return start_plex(films) if backend == "plex" else start_media_browser(backend, films)


def start_media_browser(backend: str, films: int) -> dict:
    call = servers.call
    servers.wait_for(f"{backend} startup", lambda: json.loads(call(backend, "/System/Info/Public")).get("Id"))
    servers.wait_for(f"{backend} setup", lambda: json.loads(call(backend, "/Startup/User")))
    call(backend, "/Startup/Configuration", "POST", {"UICulture": "en-US", "MetadataCountryCode": "US", "PreferredMetadataLanguage": "en"})
    call(backend, "/Startup/User", "POST", {"Name": servers.USER, "Password": servers.PASSWORD})
    call(backend, "/Startup/Complete", "POST")
    session = json.loads(call(backend, "/Users/AuthenticateByName", "POST", {"Username": servers.USER, "Pw": servers.PASSWORD},
                              servers.media_browser_headers(backend)))
    token, user = session["AccessToken"], session["User"]["Id"]
    headers = servers.media_browser_headers(backend, token)
    for name, kind in (("Movies", "movies"), ("Music", "music")):
        options = {"EnableRealtimeMonitor": False, "EnableInternetProviders": False, "PathInfos": [{"Path": f"/media/{name}"}],
                   "TypeOptions": [{"Type": item, "MetadataFetchers": [], "ImageFetchers": []} for item in ("Movie", "MusicAlbum", "MusicArtist", "Audio")]}
        query = {"name": name, "collectionType": kind, "paths": f"/media/{name}", "refreshLibrary": "false"}
        body: dict = {"LibraryOptions": options}
        if backend == "emby":
            query, body = None, {"Name": name, "CollectionType": kind, "Paths": [f"/media/{name}"], "RefreshLibrary": False} | body
        call(backend, "/Library/VirtualFolders", "POST", body, headers, query)
    call(backend, "/Library/Refresh", "POST", headers=headers)
    servers.wait_for(f"{backend} library scan", lambda: servers.expect(
        {"films": json.loads(call(backend, f"/Users/{user}/Items", headers=headers, query={
            "Recursive": "true", "IncludeItemTypes": "Movie", "Limit": 0}))["TotalRecordCount"]}, {"films": films}))
    return {"token": token, "user": user, "server": session["User"]["ServerId"]}


def start_plex(films: int) -> dict:
    machine = servers.wait_for("plex startup", lambda: servers.plex_xml("/identity").get("machineIdentifier"))
    servers.call("plex", "/:/prefs", "PUT", query={"sendCrashReports": 0, "PublishServerOnPlexOnlineKey": 0, "DlnaEnabled": 0,
                                                    "GdmEnabled": 0, "RelayEnabled": 0, "AcceptedEULA": 1})
    keys = {name: servers.plex_xml("/library/sections", "POST", name=name, type=kind, scanner=scanner, agent="tv.plex.agents.none",
                                   language="en-US", location=f"/media/{name}").find("Directory").get("key")
            for name, kind, scanner in (("Movies", "movie", "Plex Movie"), ("Music", "artist", "Plex Music"))}
    busy = lambda: any(d.get("refreshing") != "0" for d in servers.plex_xml("/library/sections").iter("Directory"))

    def scanned() -> bool:
        found = len(list(servers.plex_xml(f"/library/sections/{keys['Movies']}/all").iter("Video")))
        if found != films and not busy():  # On a busy machine the first scan can miss files.
            servers.call("plex", f"/library/sections/{keys['Movies']}/refresh")
            time.sleep(2)
        servers.expect({"films": found}, {"films": films})
        return not busy()

    servers.wait_for("plex library scan", scanned)
    return {"token": "codec-token", "server": machine}


def up(root: Path, backends: list[str]) -> dict:
    """Start the servers that are not already running with this library."""
    state = json.loads(STATE.read_text()) if STATE.exists() else {}
    rows = servers.docker("ps", "--filter", f"label={LABEL}", "--format", f'{{{{.Names}}}} {{{{.Label "{LABEL}"}}}}')
    live = dict(line.split() for line in rows.splitlines())
    needed = [b for b in backends if live.get(servers.container(b)) != root.name or b not in state]
    if needed:
        print(f"Starting {', '.join(needed)}", flush=True)
        # Forget the old logins first, so a failed start is not mistaken for a running server.
        state = {b: session for b, session in state.items() if b not in needed}
        servers.private_write(STATE, json.dumps(state))
        with concurrent.futures.ThreadPoolExecutor(len(needed)) as pool:
            state |= dict(zip(needed, pool.map(lambda b: start(b, root), needed)))
        servers.private_write(STATE, json.dumps(state))
    return state


def failed_downloads() -> int:
    """How often Plex could not download a decoder. That is not the codec's fault."""
    return int(servers.docker("exec", servers.container("plex"), "grep", "-c", "Decoder install failed", f"{PLEX_DATA}/Logs/Plex Media Server.log",
                              check=False).strip() or 0)


def down() -> None:
    media.remove_containers()
    names = servers.docker("ps", "-aq", "--filter", f"label={LABEL}").split()
    if names:
        servers.docker("rm", "-f", "-v", *names)
    STATE.unlink(missing_ok=True)


# MARK: recording proxy

class Recorder(http.server.ThreadingHTTPServer):
    """Sits between the app and one server, and keeps the video and audio the app was sent."""
    daemon_threads = True
    LIMIT = 60_000_000  # Bytes kept per clip.

    def __init__(self, port: int):
        self.upstream, self.lock = port, threading.Lock()
        self.clear()
        super().__init__(("127.0.0.1", 0), Relay)
        threading.Thread(target=self.serve_forever, daemon=True).start()

    def clear(self) -> None:
        with self.lock:
            self.playlists: dict[str, str] = {}
            self.media: dict[str, bytes] = {}
            self.direct: set[str] = set()  # Whole files, read with byte ranges.
            self.kept = 0

    def record(self, path: str, status: int, kind: str, body: bytes) -> None:
        with self.lock:
            clean = path.split("?")[0]
            if body.startswith(b"#EXTM3U"):
                self.playlists[path] = body.decode(errors="replace")
            elif kind.startswith("audio/") and status == 200 and "/universal" in clean:
                self.media[path] = body  # Converted on the fly, in one piece.
            elif status == 206 or re.search(r"/library/parts/|/Videos/[^/]+/stream|/Items/[^/]+/(File|Download)|/Audio/[^/]+/(stream|universal)", clean, re.I):
                if kind.startswith(("video/", "audio/", "application/octet-stream")):
                    self.direct.add(clean)
            elif re.search(r"\.(ts|m4s|mp4|aac)$|/base/header$", clean) or kind.startswith("video/"):
                if self.kept + len(body) <= self.LIMIT:
                    self.media[path] = body
                    self.kept += len(body)

    def stream(self) -> tuple[bytes, str]:
        """The delivered HLS stream in playlist order, and its file extension."""
        with self.lock:
            order: list[str] = []
            for base, text in self.playlists.items():
                if "#EXTINF" not in text:
                    continue
                for reference in re.findall(r'#EXT-X-MAP:URI="([^"]+)"', text) + [line for line in text.splitlines() if line and line[0] != "#"]:
                    path = urllib.parse.urljoin(base, reference)
                    if path in self.media and path not in order:
                        order.append(path)
            data = [self.media[path] for path in order or (() if self.playlists else self.media)]
        return b"".join(data), "mp4" if data and data[0][4:8] in (b"ftyp", b"styp") else "ts"


class Relay(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server: Recorder

    def log_message(self, format, *args) -> None:
        pass

    def relay(self) -> None:
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else None
        headers = {k: v for k, v in self.headers.items() if k.lower() not in ("connection", "accept-encoding", "upgrade")}
        upstream = http.client.HTTPConnection("127.0.0.1", self.server.upstream, timeout=120)
        self.close_connection = True
        try:
            upstream.request(self.command, self.path, body, headers)
            response = upstream.getresponse()
            self.send_response(response.status)
            for key, value in response.getheaders():
                if key.lower() not in ("connection", "transfer-encoding", "keep-alive"):
                    self.send_header(key, value)
            self.send_header("Connection", "close")
            self.end_headers()
            whole, kept = [], 0
            while chunk := response.read1(65536):
                self.wfile.write(chunk)
                if kept < Recorder.LIMIT and response.status == 200:
                    whole.append(chunk)
                    kept += len(chunk)
            self.server.record(self.path, response.status, response.getheader("Content-Type") or "", b"".join(whole))
        except (OSError, http.client.HTTPException):
            pass  # The app closes requests it no longer needs.
        finally:
            upstream.close()

    do_GET = do_POST = do_PUT = do_DELETE = do_HEAD = do_OPTIONS = relay


# MARK: judging

BARS = ["red", "green", "yellow", "blue", "magenta", "cyan"]
HIGH = {"red": (0,), "green": (1,), "yellow": (0, 1), "blue": (2,), "magenta": (0, 2), "cyan": (1, 2)}


def bitmap(screenshot: Path) -> tuple[int, int, list[tuple[int, int, int]]]:
    """A small copy of a screenshot as (width, height, RGB pixels)."""
    small = screenshot.with_suffix(".bmp")
    subprocess.run(["sips", "-s", "format", "bmp", "-Z", "900", str(screenshot), "--out", str(small)], capture_output=True, check=True)
    data = small.read_bytes()
    small.unlink()
    offset, width, height, depth = struct.unpack_from("<I", data, 10)[0], *struct.unpack_from("<ii", data, 18), struct.unpack_from("<H", data, 28)[0]
    step, stride = depth // 8, (width * depth // 8 + 3) & ~3
    rows = range(abs(height)) if height < 0 else range(height - 1, -1, -1)
    return width, abs(height), [(data[i + 2], data[i + 1], data[i]) for row in rows for i in range(offset + row * stride, offset + row * stride + width * step, step)]


def region(image, left: float, top: float, right: float, bottom: float) -> list[tuple[int, int, int]]:
    """Pixels in a part of the 16:9 picture, which the app centres in its window."""
    width, height, pixels = image
    w, h = (width, width * 9 / 16) if width * 9 <= height * 16 else (height * 16 / 9, height)
    x, y = (width - w) / 2, (height - h) / 2
    return [pixels[row * width + column] for row in range(int(y + top * h), int(y + bottom * h)) for column in range(int(x + left * w), int(x + right * w))]


def mark_seconds(image) -> float | None:
    """The time of the frame, from the white mark that crosses the black strip below the clock."""
    pixels = region(image, 0, 0.72, 1, 0.74)
    width = min(image[0], int(image[1] * 16 / 9))
    white = sorted({n % width for n, p in enumerate(pixels) if min(p) > 150})
    if not white or white[-1] - white[0] > width / 8:
        return None
    size = white[-1] - white[0] + 1
    return white[0] / (width - size) * media.SECONDS


def picture(first: Path, second: Path, pattern: bool = True, clocks: tuple[float, float] | None = None) -> str:
    """`ok`, or what is wrong with the picture. `clocks` is what the player showed at each screenshot."""
    images = [bitmap(first), bitmap(second)]
    for image in images:
        middle = region(image, 0.05, 0.05, 0.95, 0.65)
        if max(max(p) for p in middle) < 40 or sum(max(p) > 40 for p in middle) < len(middle) / 50:
            return "black"
    if not pattern:
        moved = sum(max(abs(a - b) for a, b in zip(p, q)) > 60 for p, q in zip(*(region(i, 0.05, 0.1, 0.95, 0.7) for i in images)))
        return "ok" if moved > image[0] * image[1] / 2000 else "frozen"
    for image in images:
        wrong = []
        for n, name in enumerate(BARS):
            # Medians ignore the thin moving line that crosses the bars.
            r, g, b = (sorted(p[c] for p in region(image, n / 6 + 0.04, 0.12, n / 6 + 0.12, 0.34)) for c in range(3))
            colour = [c[len(c) // 2] for c in (r, g, b)]
            if min(colour[c] for c in HIGH[name]) < max(colour[c] for c in range(3) if c not in HIGH[name]) + 40:
                wrong.append(name)
        if wrong:
            return "wrong colours: " + ", ".join(wrong)
    marks = [mark_seconds(image) for image in images]
    if None in marks:
        return "no time mark"
    if abs(marks[1] - marks[0]) < 0.3:
        return "frozen"
    if clocks and any(abs(mark - clock) > 1.5 for mark, clock in zip(marks, clocks)):
        return "out of step with the player clock"
    return "ok"


def level(samples: tuple[float, ...], hertz: float = 0) -> float:
    """Loudness in dBFS, of one frequency if given."""
    if not samples:
        return -120
    if not hertz:
        power = sum(x * x for x in samples) / len(samples)
    else:
        turn = 2 * math.pi * hertz / 48000
        re_, im = (sum(x * f(turn * n) for n, x in enumerate(samples)) for f in (math.cos, math.sin))
        power = 2 * (re_ * re_ + im * im) / len(samples) ** 2
    return 10 * math.log10(max(power, 1e-12))


def channels(raw: bytes, count: int) -> list[tuple[float, ...]]:
    values = struct.unpack(f"<{len(raw) // 2}h", raw[:len(raw) // 2 * 2])
    return [tuple(v / 32768 for v in values[n::count]) for n in range(count)]


def sound(delivered: list, source: list, layout: str | None) -> str:
    """`ok`, or what is wrong with the sound. `layout` is None for samples, which have no known tones."""
    if not delivered or not delivered[0]:
        return "no audio"
    wrong = []
    if layout:
        tones = media.TONES[:media.CHANNELS[layout]]
        if len(delivered) == len(tones):
            for n, hertz in enumerate(tones):
                loud = {other: level(delivered[n], other) for other in tones}
                if max(loud, key=loud.get) != hertz or loud[hertz] < -35:
                    wrong.append(f"channel {n + 1}")
        else:  # Mixed down: every tone except the subwoofer's must survive somewhere.
            wrong = [f"{hertz} Hz missing" for hertz in tones if hertz != 60 and max(level(c, hertz) for c in delivered) < -45]
    elif len(delivered) == len(source):
        wrong = [f"channel {n + 1} level" for n, (a, b) in enumerate(zip(delivered, source)) if level(b) > -60 and abs(level(a) - level(b)) > 6]
    elif max(map(level, source)) - max(map(level, delivered)) > 12:
        wrong = ["much quieter than the source"]
    return "wrong: " + ", ".join(wrong) if wrong else "ok"


def inspect(file: Path) -> tuple[dict, list]:
    """What a delivered file holds, and one second of its decoded audio per channel."""
    run = ["docker", "run", "--rm", "--cpus", "2", "-v", f"{file.parent}:/in:ro", "--entrypoint"]
    probe = subprocess.run([*run, "/usr/lib/jellyfin-ffmpeg/ffprobe", media.FFMPEG_IMAGE, "-v", "error", "-show_streams", "-show_format", "-show_frames",
                            "-read_intervals", "%+#40", "-of", "json", f"/in/{file.name}"], capture_output=True, text=True)
    found = media.facts(json.loads(probe.stdout or "{}"))
    if not found.get("channels"):
        return found, []
    raw = subprocess.run([*run, "/usr/lib/jellyfin-ffmpeg/ffmpeg", media.FFMPEG_IMAGE, "-v", "error", "-ss", "2", "-t", "1", "-i", f"/in/{file.name}",
                          "-map", "0:a:0", "-ar", "48000", "-f", "s16le", "-"], capture_output=True).stdout
    return found, channels(raw, found["channels"])


def describe(found: dict) -> str:
    return ", ".join(filter(None, [found.get("codec"), found.get("profile") if found.get("codec") else None, found.get("hdr") if found.get("codec") else None,
                                   f"{found['audio']} {found['channels']}ch" if found.get("audio") else None]))


# MARK: playing

def value(lines: list[str], identifier: str) -> str | None:
    found = [m.group(1) for line in lines if (m := re.search(rf"AXIdentifier={re.escape(identifier)} AXDescription=(.+?)(?: \[|$)", line))]
    return found[0] if found else None


def clock(lines: list[str]) -> int | None:
    """The elapsed time. When only the total time can be read, that is not the clock."""
    seconds = player_seconds(lines)
    return seconds if seconds is not None and seconds < media.SECONDS else None


def playing(lines: list[str]) -> bool:
    return any("playback.surface" in line for line in lines)


def ended_early(when: float, reading: int) -> bool:
    """Whether a player that has closed itself did so before the clip can have run out."""
    return reading + time.monotonic() - when < media.SECONDS - 3


def watched(seen: list[tuple[float, int]]) -> bool:
    """Whether the clock was in sight for long enough to say that it stood still. `seen` is (when, reading)."""
    return bool(seen) and seen[-1][0] - seen[0][0] >= 5


def stuck(seen: list[tuple[float, int]], folder: Path) -> str:
    (folder / "clock.txt").write_text("".join(f"{when - seen[0][0]:.1f}s {reading}\n" for when, reading in seen))
    if not watched(seen) or seen[-1][1] > seen[0][1]:
        raise CheckFailed("the player clock could not be read")
    return "stuck: the player clock did not move"


def screen_locked() -> bool:
    """A locked screen takes every window away from the accessibility tools."""
    root = plistlib.loads(subprocess.run(["ioreg", "-n", "Root", "-d1", "-a"], capture_output=True, check=True).stdout)
    return any(user.get("CGSSessionScreenIsLocked") for user in root.get("IOConsoleUsers", []))


def show_controls(app: App) -> None:
    """The player's controls and clock hide after five seconds. Opening and closing Stats brings them back."""
    app.ui("press", "--identifier", "playback.menu.stats", "--timeout", 2, required=False)
    app.ui("press", "--identifier", "playback.menu.close", "--timeout", 1, required=False)


def press_control(app: App, identifier: str) -> None:
    deadline = time.monotonic() + 15
    while app.ui("press", "--identifier", identifier, "--first", "--timeout", 1, required=False).get("status") != "passed":
        if time.monotonic() > deadline or not playing(app.lines()):
            raise CheckFailed(f"{identifier} never appeared")
        show_controls(app)


def open_library(app: App, name: str) -> None:
    """Go to Home, then the library. A narrow window hides its sidebar whenever another window takes focus."""
    deadline = time.monotonic() + 30
    steps = [["--identifier", "performance.mac.sidebar.home"], ["--identifier", "performance.mac.sidebar.library", "--label", name]]
    while steps:
        if app.ui("press", *steps[0], "--first", "--timeout", 2, required=False).get("status") == "passed":
            steps.pop(0)
        elif time.monotonic() > deadline:
            raise CheckFailed(f"the sidebar never offered {name}")
        else:
            app.ui("press", "--label", "Show Sidebar", "--role", "AXButton", "--first", "--timeout", 1, required=False)


def press_item(app: App, prefix: str, item: str) -> None:
    """Press "<item> NN" in a grid or list. Items out of view do not exist until they are scrolled to."""
    deadline = time.monotonic() + 25
    while app.ui("press", "--label-prefix", prefix, "--role", "AXButton", "--first", "--timeout", 2, required=False).get("status") != "passed":
        if time.monotonic() > deadline:
            raise CheckFailed(f"{prefix} never appeared")
        shown = sorted({m.group(1) for line in app.lines() if (m := re.search(rf"AXButton.* AXDescription=((?:\d+, )?{item} \d\d)", line))}, key=lambda t: t[-2:])
        if shown:
            edge = shown[-1] if shown[-1][-2:] < prefix[-2:] else shown[0]
            app.ui("action", "--label-prefix", edge, "--role", "AXButton", "--name", "AXScrollToVisible", "--timeout", 2, required=False)


def play(app: App, name: str, folder: Path) -> dict:
    """Play one film and return what the app says, with two screenshots taken a moment apart."""
    open_library(app, "Movies")
    press_item(app, name, "Clip")
    app.ui("wait", "--label", "Download", "--role", "AXButton", "--first", "--timeout", 15)
    if app.ui("press", "--label", "Resume", "--role", "AXButton", "--first", "--timeout", 1, required=False).get("status") != "passed":
        app.ui("press", "--label", "Play", "--role", "AXButton", "--first", "--timeout", 5)
    deadline, summary, seen, asked = time.monotonic() + 30, None, [], False
    while True:
        app.ui("press", "--identifier", "playback.menu.stats", "--timeout", 2, required=False)
        lines = app.lines()
        if any("Allow Video Transcoding" in line for line in lines):
            app.ui("press", "--label", "Allow Video Transcoding", "--role", "AXButton", "--first")
            asked, summary = True, None
            continue
        reading = value(lines, "playback.stats.summary")
        if reading and reading.split(". ")[0] not in NOT_DELIVERED:
            summary = reading
        app.ui("press", "--identifier", "playback.menu.close", "--timeout", 1, required=False)
        lines += app.lines()
        now = clock(lines)
        if now is not None:
            seen.append((time.monotonic(), now))
        if summary and now is not None and now >= seen[0][1] + 1:
            break
        failed = "refused: playback failed" if any("Playback failed" in line for line in lines) else \
            "blocked: the app says it cannot play this safely" if any("cannot be played safely" in line for line in lines) else None
        if failed or time.monotonic() > deadline:
            app.ui("capture", "--output", folder / "failed.png", required=False)
            (folder / "failed.txt").write_text("\n".join(lines))
            return {"delivery": failed or stuck(seen, folder)}
        time.sleep(0.3)
    shot = time.monotonic()  # The clock shows whole seconds, so half a second is the best guess for the rest.
    app.ui("capture", "--output", folder / "first.png")
    time.sleep(1.2)
    clocks = [now + 0.5, now + 0.5 + time.monotonic() - shot]
    app.ui("capture", "--output", folder / "second.png")
    seek, landed = skip_ahead(app, folder)
    skipped = time.monotonic()
    if seek != "ended early":
        try:
            press_control(app, "playback.close")
        except CheckFailed:
            if seek != "ok" or playing(app.lines()) or not ended_early(skipped, int(landed)):
                raise
            seek = "ended early"
    deadline = time.monotonic() + 10
    while playing(app.lines()):
        if time.monotonic() > deadline:
            raise CheckFailed("the player did not close")
        time.sleep(0.3)
    # "Direct play. <reason>. Server file: <source>. This device receives <what changed>."
    received = re.search(r"This device receives (.+?)\.?$", summary)
    return {"delivery": summary.split(". ")[0] + (" after asking" if asked else ""), "receives": received.group(1) if received else "", "seek": seek, "clocks": [*clocks, landed]}


def play_song(app: App, clip: media.Clip, folder: Path) -> dict:
    """Play one song from the album and wait for its clock to run."""
    name, number = media.title(clip), int(media.title(clip)[-2:])
    if app.ui("press", "--label-prefix", f"{number}, {name}", "--role", "AXButton", "--first", "--timeout", 1, required=False).get("status") != "passed":
        open_library(app, "Movies")  # Away from the album, if a sheet or another page is open.
        app.ui("press", "--label", "Albums", "--role", "AXButton", "--first", "--timeout", 10)
        app.ui("press", "--label-prefix", "Codec Formats", "--role", "AXButton", "--first", "--timeout", 15)
        press_item(app, f"{number}, {name}", "Song")
    app.ui("press", "--label", "Open Now Playing", "--role", "AXButton", "--first", "--timeout", 10, required=False)
    deadline, seen = time.monotonic() + 25, []
    while True:
        lines = app.lines()
        now = clock(lines) if any(f"nowPlaying.title AXValue={name}" in line for line in lines) else None
        # After a failure the app moves on to the next song, so a later title means ours was refused.
        current = [int(m.group(1)) for line in lines if (m := re.search(r"nowPlaying.title AXValue=Song (\d+)", line))]
        refused = any(f"Couldn't play “{name}”" in line for line in lines) or (current and current[0] > number)
        failed = "refused: the app could not play it" if refused else None
        if now is not None and not failed:
            seen.append((time.monotonic(), now))
            if now >= seen[0][1] + 3:
                break
        if failed or time.monotonic() > deadline:
            app.ui("capture", "--output", folder / "failed.png", required=False)
            (folder / "failed.txt").write_text("\n".join(lines))
            return {"delivery": failed or stuck(seen, folder)}
        time.sleep(0.5)
    app.ui("capture", "--output", folder / "first.png")
    app.ui("press", "--label", "Stop music", "--role", "AXButton", "--first", "--timeout", 5)
    return {"delivery": "Playing"}


def skip_ahead(app: App, folder: Path) -> tuple[str, float]:
    """Skip ten seconds, let the clock run on for three, and take the third screenshot."""
    before = clock(app.lines()) or 0
    press_control(app, "playback.skip.10")
    deadline, landed, seen = time.monotonic() + 15, None, []
    while time.monotonic() < deadline:
        now = clock(lines := app.lines())
        if any("Playback failed" in line for line in lines):
            app.ui("capture", "--output", folder / "seek.png", required=False)
            return "playback failed", 0
        if now is None:
            if not playing(lines):
                if seen and ended_early(*seen[-1]):
                    return "ended early", seen[-1][1]
                raise CheckFailed("the clip ended before the skip could be checked")
            show_controls(app)
            continue
        seen.append((time.monotonic(), now))
        if now >= before + 9:
            if landed is None:
                landed = now
                app.ui("capture", "--output", folder / "landed.png", required=False)  # Evidence, if the clip then ends early.
            if now >= landed + 3:
                app.ui("capture", "--output", folder / "seek.png")
                if any("Playback failed" in line for line in app.lines()):  # A busy Mac takes seconds over a screenshot.
                    return "playback failed", 0
                return "ok", now + 0.5
        time.sleep(0.2)
    if not watched(seen):
        raise CheckFailed("the player clock could not be read after the skip")
    app.ui("capture", "--output", folder / "seek.png", required=False)
    return "stuck", 0


def check(app: App, recorder: Recorder, clip: media.Clip, folder: Path, source: Path) -> dict:
    shutil.rmtree(folder, ignore_errors=True)
    folder.mkdir(parents=True)
    recorder.clear()
    plex = recorder.upstream == servers.PORTS["plex"][0]
    before = failed_downloads() if plex else 0
    result = play_song(app, clip, folder) if clip.group == "music" else play(app, media.title(clip), folder)
    data, extension = recorder.stream()
    delivered = folder / f"delivered.{extension}"
    if data:
        delivered.write_bytes(data)
    if result["delivery"].startswith("refused") and plex and failed_downloads() > before:
        raise CheckFailed("Plex could not download a decoder, try again later")
    if result["delivery"].startswith(("refused", "blocked", "stuck")):
        return result
    if clip.group != "music":
        pattern = clip.id != "vc1"  # The one sample whose picture is not our test pattern.
        first, second, landed = result.pop("clocks")
        shots = [folder / f"{name}.png" for name in ("first", "second", "seek")]
        times = {shot.stem: {"clock": round(clock, 1), "picture": round(mark, 1) if (mark := mark_seconds(bitmap(shot))) is not None else None}
                 for shot, clock in zip(shots, (first, second, landed)) if shot.exists()}
        if (folder / "landed.png").exists():  # Taken as soon as the skip landed.
            times["landed"] = {"picture": round(mark, 1) if (mark := mark_seconds(bitmap(folder / "landed.png"))) is not None else None}
        (folder / "times.json").write_text(json.dumps(times) + "\n")
        result["picture"] = picture(folder / "first.png", folder / "second.png", pattern, (first, second))
        if result["seek"] == "ok":
            result["seek"] = picture(folder / "second.png", folder / "seek.png", pattern, (second, landed))
    if not data and recorder.direct:
        result |= {"stream": "original file", "sound": "original file"}
        if clip.group == "music":
            result["delivery"] = "Direct play"
        return result
    found, audio = inspect(delivered) if data else ({}, [])
    result["stream"] = describe(found) or ("unreadable" if data else "nothing recorded")
    original = [] if clip.generated or clip.group != "audio" else inspect(source)[1]
    result["sound"] = sound(audio, original, clip.layout if clip.generated or clip.group == "video" else None)
    if clip.group == "music":
        result["delivery"] = "Converted"
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--backend", nargs="+", choices=BACKENDS, default=BACKENDS)
    parser.add_argument("--set", choices=list(SETS), default="all")
    parser.add_argument("--clip", nargs="+", metavar="ID", choices=[clip.id for clip in media.CLIPS])
    parser.add_argument("--skip-build", action="store_true", help="reuse the staged app")
    parser.add_argument("--update", action="store_true", help="record these results as the expected ones")
    parser.add_argument("--down", action="store_true", help="delete the servers and stop")
    args = parser.parse_args()
    turn = cache_lock.lock(media.CACHE, " ".join(["codec-check.py", *sys.argv[1:]]))
    if args.down:
        with turn:
            down()
        return 0
    if screen_locked():
        raise SystemExit("Unlock this Mac's screen first. The check drives the app's windows.")
    subprocess.Popen(["caffeinate", "-di", "-w", str(os.getpid())])  # Or an idle Mac locks its screen part-way. Ends with this script.
    # Before taking the lock, because a build waits for the Xcode lease. A run started inside that lease
    # would otherwise wait for this one while this one waits for the lease.
    app_path = build("codec-check", skip=args.skip_build)
    with turn:  # Until the last clip has played, so nobody replaces or deletes the servers under it.
        return run(args, app_path)


def run(args: argparse.Namespace, app_path: Path) -> int:
    """Make the clips, start the servers and play. The caller holds the cache's lock."""
    root, missing = media.ensure()
    for clip, reason in missing.items():
        print(f"NOT BUILT  {clip}: {reason}", flush=True)
    clips = [clip for clip in SETS["all" if args.clip else args.set] if (not args.clip or clip.id in args.clip) and clip.id not in missing]
    sessions = up(root, args.backend)
    stopped = threading.Event()

    def check_backend(backend: str) -> dict[str, dict]:
        recorder, session, app, results = Recorder(servers.PORTS[backend][0]), sessions[backend], None, {}
        # The app adds Emby's /emby path itself.
        arguments = ["--fixture-server-backend", backend, "--fixture-server-url", f"http://127.0.0.1:{recorder.server_port}",
                     "--fixture-server-token", session["token"], "--fixture-server-id", session["server"],
                     *quality_arguments(0), "-playback.stats.expandedSection", ""]
        if "user" in session:
            arguments += ["--fixture-server-user", session["user"]]
        for clip in clips:
            if stopped.is_set():
                break
            began, tries = time.monotonic(), 0
            if len(results) > 1 and all(r["delivery"].startswith(f"{NOT_CHECKED}: the app") for r in list(results.values())[-2:]):
                results[clip.id] = {"delivery": f"{NOT_CHECKED}: the app failed twice in a row, so gave up on {backend}"}
            if LOCKED in [r["delivery"] for r in results.values()]:
                results[clip.id] = {"delivery": LOCKED}
            while clip.id not in results:
                tries += 1
                try:
                    if not app:
                        app = App(app_path, arguments)
                        app.wait_until_registered()
                        app.ui("press", "--identifier", "performance.library-visibility.done", "--timeout", 6, required=False)
                    result = check(app, recorder, clip, OUTPUT / backend / clip.id, root / media.library_path(clip))
                except CheckFailed as error:
                    result = {"delivery": f"{NOT_CHECKED}: {'' if 'Plex' in str(error) else 'the app, '}{error}"}
                if screen_locked():  # Whatever was just seen may be the lock's doing.
                    result, tries = {"delivery": LOCKED}, 2
                if "stream" not in result and app:
                    app.quit()  # Go on from a clean launch.
                    app = None
                # Says nothing about the codec, so try once more. A codec failure is never retried.
                if not result["delivery"].startswith(NOT_CHECKED) or tries == 2:
                    results[clip.id] = result
                else:
                    print(f"{backend:<9} {clip.id:<16} trying again, {result['delivery']}", flush=True)
            again = ", second try" if tries == 2 else ""
            print(f"{backend:<9} {clip.id:<16} {' | '.join(v if k in ('delivery', 'receives', 'stream') else f'{k} {v}' for k, v in results[clip.id].items())}  ({time.monotonic() - began:.0f}s{again})", flush=True)
        if app:
            app.quit()
        recorder.shutdown()
        return results

    def check_or_stop(backend: str) -> dict[str, dict]:
        try:
            return check_backend(backend)
        except BaseException:  # The run fails anyway, so the other servers need not finish.
            stopped.set()
            raise

    busy = os.getloadavg()[1]
    with concurrent.futures.ThreadPoolExecutor(len(args.backend)) as pool:
        try:
            found = dict(zip(args.backend, pool.map(check_or_stop, args.backend)))
        except BaseException:  # Ctrl-C too. The other servers' checks would go on to the end and keep the lock.
            stopped.set()
            raise
    (OUTPUT / "results.json").write_text(json.dumps(found, indent=1, sort_keys=True) + "\n")
    expected = json.loads(EXPECTED.read_text()) if EXPECTED.exists() else {}
    busy = max(busy, os.getloadavg()[1])
    overloaded = busy > 2 * (os.cpu_count() or 1)
    if overloaded:
        print(f"OVERLOADED  This Mac's load reached {busy:.0f} on {os.cpu_count()} cores. Playback can fail from that alone, so repeat any changed result when it is quiet.")
    if args.update and overloaded:
        raise SystemExit("Nothing recorded, because the Mac was overloaded.")
    if args.update:
        for backend, results in found.items():
            for clip, result in results.items():
                if result["delivery"].startswith(NOT_CHECKED):
                    print(f"NOT RECORDED  {backend} {clip}: {result['delivery']}")
                    continue
                entry = expected.setdefault(backend, {}).get(clip, {})
                if differences(result, entry):  # A changed result needs a new note.
                    expected[backend][clip] = result
        EXPECTED.write_text(json.dumps(expected, indent=1, sort_keys=True) + "\n")
        print(f"Recorded in {EXPECTED.name}. Review the difference before committing it.")
        return 0
    return report(found, expected)


def differences(result: dict, entry: dict) -> list[str]:
    """What differs from a recorded entry. A known problem that varies lists each outcome seen."""
    allowed = {key: value if isinstance(value, list) else [value] for key, value in entry.items() if key != "problem"}
    return [f"{key}: {' or '.join(allowed.get(key, ['not recorded']))} -> {result.get(key, 'missing')}"
            for key in sorted(result.keys() | allowed.keys()) if result.get(key) not in allowed.get(key, [])]


def report(found: dict, expected: dict) -> int:
    """Any difference from the recorded result fails, including a known problem that went away."""
    different = known = 0
    for backend, results in found.items():
        for clip, result in results.items():
            entry = expected.get(backend, {}).get(clip, {})
            changes = differences(result, entry)
            if changes:
                different += 1
                print("\n".join(f"CHANGED  {backend} {clip} {change}" for change in changes))
            elif "problem" in entry:
                known += 1
                print(f"KNOWN    {backend} {clip}: {entry['problem']}")
    total = sum(map(len, found.values()))
    print(f"{total - different} of {total} as expected, including {known} known problems. {different} changed. Details: {OUTPUT}")
    return 1 if different else 0


if __name__ == "__main__":
    sys.exit(main())
