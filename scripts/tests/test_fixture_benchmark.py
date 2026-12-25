import http.client
import http.server
import os
import pathlib
import plistlib
import sys
import threading
import time
import unittest

from _script_loader import load_script

SCRIPTS = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
benchmark = load_script("fixture_benchmark", SCRIPTS / "fixture-benchmark.py")
import fixture_app  # noqa: E402


class Upstream(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        body = f"{self.path} {self.headers.get('Range')}".encode()
        self.send_response(206 if self.headers.get("Range") else 200)
        if self.path == "/chunked":
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            self.wfile.write(b"5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n")
            return
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_DELETE(self):
        self.send_response(204)
        self.end_headers()

    def log_message(self, *_):
        pass


class ProxyTests(unittest.TestCase):
    def setUp(self):
        self.upstream = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
        threading.Thread(target=self.upstream.serve_forever, daemon=True).start()
        self.proxy = benchmark.Proxy(self.upstream.server_address[1], latency=0.02)
        self.connection = http.client.HTTPConnection("127.0.0.1", self.proxy.port, timeout=5)

    def tearDown(self):
        self.connection.close()
        self.proxy.close()
        self.upstream.shutdown()
        self.upstream.server_close()

    def ask(self, method, path, body=None, headers=None):
        self.connection.request(method, path, body, headers or {})
        response = self.connection.getresponse()
        return response.status, response.read()

    def test_relays_every_body_shape_over_one_connection(self):
        self.assertEqual(self.ask("GET", "/a?b=1", headers={"Range": "bytes=0-1"}), (206, b"/a?b=1 bytes=0-1"))
        self.assertEqual(self.ask("GET", "/chunked"), (200, b"hello world"))
        self.assertEqual(self.ask("POST", "/post", b"payload"), (200, b"payload"))
        self.assertEqual(self.ask("DELETE", "/gone"), (204, b""))
        self.assertEqual(self.ask("GET", "/last"), (200, b"/last None"))
        self.proxy.settle(quiet=0.05, timeout=2)
        self.assertEqual([r["bytes"] for r in self.proxy.requests], [16, 11, 7, 0, 10])
        self.assertTrue(all(r["end"] - r["start"] >= 0.02 for r in self.proxy.requests))

    def test_a_speed_limit_is_shared_by_all_connections(self):
        self.proxy.seconds_per_byte = 8 / 20e6
        started = time.monotonic()
        threads = [threading.Thread(target=lambda: [self.proxy.limit(16384) for _ in range(50)]) for _ in range(3)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        ideal = 150 * 16384 * 8 / 20e6
        self.assertGreaterEqual(time.monotonic() - started, ideal - 0.06)
        self.assertLess(time.monotonic() - started, ideal * 1.2)

    def test_an_outage_holds_requests_until_it_ends(self):
        self.proxy.online.clear()
        threading.Timer(0.3, self.proxy.online.set).start()
        started = time.monotonic()
        self.assertEqual(self.ask("GET", "/a"), (200, b"/a None"))
        self.assertGreaterEqual(time.monotonic() - started, 0.29)

    def test_settle_gives_up_while_requests_keep_running(self):
        with self.proxy.lock:
            self.proxy.active = 1
        with self.assertRaises(fixture_app.CheckFailed):
            self.proxy.settle(quiet=0.01, timeout=0.1)


class SummaryTests(unittest.TestCase):
    def request(self, path, step="home", status=200):
        return {"step": step, "method": "GET", "path": path, "start": 1.0, "end": 1.5, "bytes": 2048, "status": status}

    @unittest.skipUnless(sys.platform == "darwin", "reads the macOS kernel's process usage")
    def test_usage_counts_this_process(self):
        before = benchmark.Usage(os.getpid())
        while time.process_time() < before.cpu_seconds + 0.2:
            pass
        after = benchmark.Usage(os.getpid())
        self.assertAlmostEqual(after.cpu_seconds, time.process_time(), delta=0.05)
        self.assertGreater(after.since(before)["cpu_percent"], 10)
        self.assertGreater(after.resident_mb, 5)
        self.assertGreater(after.footprint_mb, 1)

    def test_kinds(self):
        self.assertEqual(benchmark.kind("/Items/1/Images/Primary?tag=x"), "image")
        self.assertEqual(benchmark.kind("/photo/:/transcode?url=/library/metadata/1/thumb/2"), "image")
        self.assertEqual(benchmark.kind("/Videos/1/stream?static=true"), "media")
        self.assertEqual(benchmark.kind("/library/parts/1/2/file.mp4"), "media")
        self.assertEqual(benchmark.kind("/library/metadata/1"), "api")

    def test_repeats_ignore_per_launch_values_and_cross_steps(self):
        rows = [self.request("/Items?Limit=5&api_key=SECRET1"), self.request("/Items?api_key=SECRET2&Limit=5", "library"),
                self.request("/Items?Limit=6&api_key=SECRET1", status=500)]
        summary = benchmark.summarize_requests(rows)
        self.assertEqual((summary["home"]["repeated"], summary["library"]["repeated"], summary["home"]["failed"]), (0, 1, 1))
        self.assertEqual(summary["library"]["network_ms"], 500)
        self.assertEqual(summary["idle"]["network_ms"], 0)
        self.assertNotIn("SECRET", str(summary))

    def row(self, start, end, path="/a"):
        return {"step": "start", "method": "GET", "path": path, "start": start, "bytes": 2048} | ({"end": end} if end else {})

    def test_chain_counts_only_requests_that_waited_for_each_other(self):
        self.assertEqual(benchmark.chain([]), 0)
        self.assertEqual(benchmark.chain([self.row(0, 1), self.row(1, 2), self.row(2, 3)]), 3)
        self.assertEqual(benchmark.chain([self.row(0, 3), self.row(0, 1), self.row(0.5, 2)]), 1)
        # A stream still open at the end of the step counts once.
        self.assertEqual(benchmark.chain([self.row(0, 1), self.row(1, None), self.row(2, None)]), 2)

    def test_trace_hides_ids_and_queries(self):
        rows = [self.row(2, 2.5, "/video/:/transcode/universal/session/AB-12/base/00000.ts?X-Plex-Token=SECRET"), self.row(1, None, "/library/parts/42/170/file.mp4")]
        first, second = benchmark.trace(rows)
        self.assertEqual((first["request"], first["took_ms"]), ("GET /library/parts/*/*/file.mp4", None))
        self.assertEqual((second["at_ms"], second["took_ms"], second["request"]), (1000, 500, "GET /video/:/transcode/universal/session/*/base/*.ts"))

    def test_a_locked_screen_is_recognized(self):
        self.assertTrue(fixture_app.screen_is_locked(plistlib.dumps({"IOConsoleUsers": [{"CGSSessionScreenIsLocked": True}]})))
        self.assertFalse(fixture_app.screen_is_locked(plistlib.dumps({"IOConsoleUsers": [{"kCGSSessionUserNameKey": "a"}]})))

    def test_span_lines(self):
        match = benchmark.Spans.LINE.search("perf.span phase=home.load backend=Plex result=success duration_ms=41 hub_count=3")
        self.assertEqual(match.groups(), ("home.load", "success", "41"))

    def test_elapsed_time_is_the_smaller_clock(self):
        lines = ["AXStaticText AXValue=4:03", "AXStaticText AXValue=10:00", "AXStaticText AXValue=2020"]
        self.assertEqual(fixture_app.player_seconds(lines), 243)
        self.assertIsNone(fixture_app.player_seconds(["AXStaticText AXValue=Stats"]))


if __name__ == "__main__":
    unittest.main()
