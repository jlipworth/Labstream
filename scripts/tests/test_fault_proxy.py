import http.server
import json
import pathlib
import sys
import threading
import time
import unittest
import urllib.error
import urllib.request

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from fault_proxy import CONTROL, FaultProxy  # noqa: E402


class Echo(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def do_GET(self):
        self.reply(self.path.encode())

    def do_POST(self):
        self.reply(self.rfile.read(int(self.headers["Content-Length"])))

    def reply(self, body):
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Token", self.headers.get("X-Token", ""))
        self.end_headers()
        self.wfile.write(body)


class FaultProxyTests(unittest.TestCase):
    def setUp(self):
        self.upstream = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Echo)
        threading.Thread(target=self.upstream.serve_forever, daemon=True).start()
        self.proxy = FaultProxy(self.upstream.server_port)
        for server in (self.upstream, self.proxy):
            self.addCleanup(server.server_close)
            self.addCleanup(server.shutdown)

    def fetch(self, path, body=None, headers=None):
        request = urllib.request.Request(f"http://127.0.0.1:{self.proxy.server_port}{path}", data=body, headers=headers or {})
        try:
            with urllib.request.urlopen(request, timeout=10) as response:
                return response.status, response.read(), response.headers
        except urllib.error.HTTPError as error:
            with error:
                return error.code, error.read(), error.headers

    def rules(self, *rules):
        return self.fetch(CONTROL, json.dumps(rules).encode())[0]

    def test_requests_pass_through_with_headers_and_bodies(self):
        status, body, headers = self.fetch("/hubs?count=2", headers={"X-Token": "t"})
        self.assertEqual((status, body, headers["X-Token"]), (200, b"/hubs?count=2", "t"))
        self.assertEqual(self.fetch("/decision", b"payload")[1], b"payload")

    def test_a_rule_fails_only_matching_requests_and_only_so_many_times(self):
        self.assertEqual(self.rules({"path": "^/hubs", "fail": 503, "times": 1}), 204)
        self.assertEqual(self.fetch("/library/hubs")[0], 200)
        self.assertEqual(json.loads(self.fetch(CONTROL)[1])[0]["times"], 1)
        self.assertEqual([self.fetch("/hubs")[0] for _ in range(2)], [503, 200])
        self.assertEqual(json.loads(self.fetch(CONTROL)[1]), [{"path": "^/hubs", "fail": 503, "times": 0}])

    def test_a_delayed_request_still_gets_the_real_answer(self):
        self.rules({"path": "start=60", "delay": 0.3})
        began = time.monotonic()
        self.assertEqual(self.fetch("/all?start=60")[1], b"/all?start=60")
        self.assertGreaterEqual(time.monotonic() - began, 0.3)

    def test_new_rules_replace_old_ones_and_bad_rules_change_nothing(self):
        self.rules({"path": "/hubs", "fail": 500})
        self.assertEqual(self.rules({"path": "/hubs", "status": 500}), 400)
        self.assertEqual(self.rules({"path": "("}), 400)
        self.assertEqual(self.fetch("/hubs")[0], 500)
        self.rules()
        self.assertEqual(self.fetch("/hubs")[0], 200)


if __name__ == "__main__":
    unittest.main()
