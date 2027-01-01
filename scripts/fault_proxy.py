"""A loopback proxy that fails, delays, slows or redirects chosen requests to one fixture server.

A healthy server cannot be asked to time out or return an error, so UI tests that need one point the
app at this proxy and post rules to /__faults first:

    [{"path": "^/hubs", "fail": 503, "times": 1}, {"path": "/decision", "delay": 6}]
    [{"path": "", "redirect": "http://localhost:18096"}]
    [{"path": "", "mbps": 5}]

`path` is a regular expression matched against the path and query. `times` limits how many requests a
rule applies to; without it the rule stays. Posting replaces the earlier rules. The first matching
rule with uses left applies. Every other request passes through unchanged. A delayed request whose
client leaves meanwhile never reaches the server, unless the rule also has `"deliver": true`: then it arrives
late anyway, as one already on its way would. A redirect keeps the path and query. With `mbps`, all
responses under that rule together get no more than that, like a slow connection. Responses already
under way keep the limit they started with. GET /__faults returns
the rules, with `times` counting the uses left.

GET /__requests lists what arrived, oldest first, so a test can check what was asked for and when it
stopped. `at` is when it arrived. `forwarded` is when the server began to answer it. It is null until
then, and stays null if the request was never passed on or got no answer. `open` is true until the response has ended. `client` is `app` for the app's own requests,
`player` for AVPlayer's, and `proxy` for AVPlayer's sent on by the app's local playback proxy, which
drops the X-Playback-Session-Id header. A Jellyfin or Emby playback report also lists its `session`,
`play_method` and `position` in seconds.
"""
from __future__ import annotations

import http.client
import http.server
import json
import re
import select
import socket
import threading
import time

CONTROL = "/__faults"
REQUESTS = "/__requests"
HOP_BY_HOP = {"connection", "keep-alive", "transfer-encoding", "upgrade"}


class SpeedLimit:
    """One connection's speed, shared by every response that uses it."""

    def __init__(self, mbps: float):
        if not mbps > 0:
            raise ValueError("mbps must be above zero")
        self.seconds_per_byte, self.free_at, self.lock = 8 / (mbps * 1e6), 0.0, threading.Lock()

    def wait(self, size: int) -> None:
        with self.lock:
            # A pause always lasts a little too long. Up to 50 ms of that is made up on the next one.
            self.free_at = max(self.free_at, time.monotonic() - 0.05) + size * self.seconds_per_byte
            pause = self.free_at - time.monotonic()
        time.sleep(max(0, pause))


class FaultProxy(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, upstream_port: int):
        self.upstream, self.lock, self.rules = upstream_port, threading.Lock(), []
        self.requests: list[dict] = []
        super().__init__(("127.0.0.1", 0), Relay)
        threading.Thread(target=self.serve_forever, daemon=True).start()

    def set_rules(self, rules: list[dict]) -> None:
        prepared = []
        for rule in rules:
            if unknown := set(rule) - {"path", "fail", "delay", "deliver", "redirect", "times", "mbps"}:
                raise ValueError(f"unknown keys {sorted(unknown)}")
            limit = {"limit": SpeedLimit(rule["mbps"])} if "mbps" in rule else {}
            prepared.append({**rule, "path": re.compile(rule["path"]), **limit})
        with self.lock:
            self.rules = prepared

    def remaining(self) -> list[dict]:
        with self.lock:
            return [{key: value.pattern if key == "path" else value for key, value in rule.items() if key != "limit"}
                    for rule in self.rules]

    def take(self, path: str) -> dict:
        """The rule for this request, using up one of its `times`."""
        with self.lock:
            for rule in self.rules:
                if rule.get("times", 1) > 0 and rule["path"].search(path):
                    if "times" in rule:
                        rule["times"] -= 1
                    return rule
        return {}


class Relay(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server: FaultProxy

    def log_message(self, format, *args) -> None:
        pass

    def answer(self, status: int, body: bytes = b"", location: str | None = None) -> None:
        self.send_response(status)
        if location:
            self.send_header("Location", location)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def relay(self) -> None:
        self.close_connection = True
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0)) or None
        if self.path == CONTROL and self.command == "GET":
            return self.answer(200, json.dumps(self.server.remaining()).encode())
        if self.path == CONTROL:
            try:
                self.server.set_rules(json.loads(body or b"[]"))
            except (ValueError, KeyError, TypeError, AttributeError, re.error) as error:
                return self.answer(400, str(error).encode())
            return self.answer(204)
        if self.path == REQUESTS:
            return self.answer(200, json.dumps(self.server.requests).encode())
        entry = {"at": round(time.time(), 3), "method": self.command, "path": self.path, "client": self.client(),
                 "forwarded": None, "open": True}
        entry |= self.report(body)
        self.server.requests.append(entry)
        try:
            self.forward(body, entry)
        finally:
            entry["open"] = False

    def report(self, body: bytes | None) -> dict:
        if "/Sessions/Playing" not in self.path:
            return {}
        try:
            values = json.loads(body or b"{}")
            return {"session": values.get("PlaySessionId"), "play_method": values.get("PlayMethod"),
                    "position": values.get("PositionTicks", 0) // 10_000_000}
        except (ValueError, AttributeError, TypeError):
            return {}  # Not one of the app's own reports.

    def client(self) -> str:
        if not self.headers.get("User-Agent", "").startswith("AppleCoreMedia"):
            return "app"
        return "player" if self.headers.get("X-Playback-Session-Id") else "proxy"

    def client_left(self, seconds: float) -> bool:
        """Wait, unless the client closes its connection first."""
        readable, _, _ = select.select([self.connection], [], [], seconds)
        return bool(readable) and not self.connection.recv(1, socket.MSG_PEEK)

    def forward(self, body: bytes | None, entry: dict) -> None:
        rule = self.server.take(self.path)
        if rule.get("delay") and rule.get("deliver"):
            time.sleep(rule["delay"])
        elif rule.get("delay") and self.client_left(rule["delay"]):
            return
        if "fail" in rule:
            return self.answer(rule["fail"])
        if "redirect" in rule:
            return self.answer(302, location=rule["redirect"] + self.path)
        headers = {key: value for key, value in self.headers.items() if key.lower() not in HOP_BY_HOP}
        upstream = http.client.HTTPConnection("127.0.0.1", self.server.upstream, timeout=120)
        try:
            upstream.request(self.command, self.path, body, headers)
            response = upstream.getresponse()
            entry["forwarded"] = round(time.time(), 3)
            self.send_response(response.status)
            for key, value in response.getheaders():
                if key.lower() not in HOP_BY_HOP:
                    self.send_header(key, value)
            self.send_header("Connection", "close")
            self.end_headers()
            limit = rule.get("limit")
            while chunk := response.read1(16384 if limit else 65536):
                if limit:
                    limit.wait(len(chunk))
                self.wfile.write(chunk)
        except (BrokenPipeError, ConnectionResetError):
            pass  # The app gave up on this request.
        finally:
            upstream.close()

    do_GET = do_POST = do_PUT = do_DELETE = do_HEAD = do_OPTIONS = relay
