import http.client
import http.server
import json
import pathlib
import socket
import sys
import threading
import time
import unittest
import urllib.error
import urllib.request

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from fault_proxy import CONTROL, REQUESTS, FaultProxy  # noqa: E402


class Echo(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def do_GET(self):
        self.server.reached.append(self.path)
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
        self.reached = self.upstream.reached = []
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

    def test_a_redirect_keeps_the_path_and_query(self):
        target = f"http://localhost:{self.upstream.server_port}"
        self.assertEqual(self.rules({"path": "^/a", "redirect": target}), 204)
        self.assertEqual(self.fetch("/a?b=1")[1], b"/a?b=1")
        self.assertEqual(self.reached, ["/a?b=1"])
        client = http.client.HTTPConnection("127.0.0.1", self.proxy.server_port)
        self.addCleanup(client.close)
        client.request("GET", "/a?b=1")
        response = client.getresponse()
        self.assertEqual((response.status, response.getheader("Location")), (302, target + "/a?b=1"))

    def test_a_speed_limit_is_shared_by_responses_that_run_together(self):
        self.assertEqual(self.rules({"path": "^/big", "mbps": 1}), 204)
        path = "/big?" + "x" * 30_000  # Echoed back: about 0.24 s each at 1 Mbps.
        began = time.monotonic()
        threads = [threading.Thread(target=self.fetch, args=(path,)) for _ in range(2)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.assertGreaterEqual(time.monotonic() - began, 0.35)
        self.assertEqual(json.loads(self.fetch(CONTROL)[1]), [{"path": "^/big", "mbps": 1}])
        self.assertEqual(self.rules({"path": "", "mbps": 0}), 400)

    def test_new_rules_replace_old_ones_and_bad_rules_change_nothing(self):
        self.rules({"path": "/hubs", "fail": 500})
        self.assertEqual(self.rules({"path": "/hubs", "status": 500}), 400)
        self.assertEqual(self.rules({"path": "("}), 400)
        self.assertEqual(self.fetch("/hubs")[0], 500)
        self.rules()
        self.assertEqual(self.fetch("/hubs")[0], 200)

    def log(self):
        return json.loads(self.fetch(REQUESTS)[1])

    def test_requests_are_listed_with_who_sent_them(self):
        self.fetch("/hubs")
        self.fetch("/1.ts", headers={"User-Agent": "AppleCoreMedia/1.0", "X-Playback-Session-Id": "a"})
        self.fetch("/2.ts", headers={"User-Agent": "AppleCoreMedia/1.0"})
        # The proxy marks a request closed just after its client has the whole answer.
        self.wait(lambda: not any(r["open"] for r in self.log()))
        self.assertEqual([(r["path"], r["client"], r["open"]) for r in self.log()],
                         [("/hubs", "app", False), ("/1.ts", "player", False), ("/2.ts", "proxy", False)])

    def test_playback_reports_list_their_session_method_and_position(self):
        self.fetch("/Sessions/Playing/Progress", json.dumps(
            {"PlaySessionId": "a", "PlayMethod": "Transcode", "PositionTicks": 125_000_000}).encode())
        self.fetch("/Sessions/Playing", b"not json")
        first, second = self.log()
        self.assertEqual((first["method"], first["session"], first["play_method"], first["position"]), ("POST", "a", "Transcode", 12))
        self.assertNotIn("session", second)

    def test_a_client_that_leaves_during_a_delay_never_reaches_the_server(self):
        self.rules({"path": "slow", "delay": 30})
        with socket.create_connection(("127.0.0.1", self.proxy.server_port)) as client:
            client.sendall(b"GET /slow HTTP/1.1\r\nHost: x\r\n\r\n")
            self.wait(lambda: [r["open"] for r in self.log()] == [True])
        self.wait(lambda: [r["open"] for r in self.log()] == [False])
        self.assertEqual(self.reached, [])
        self.assertIsNone(self.log()[0]["forwarded"])

    def test_a_delivered_request_arrives_after_its_client_left(self):
        self.rules({"path": "slow", "delay": 0.3, "deliver": True})
        with socket.create_connection(("127.0.0.1", self.proxy.server_port)) as client:
            client.sendall(b"GET /slow HTTP/1.1\r\nHost: x\r\n\r\n")
            self.wait(lambda: [r["open"] for r in self.log()] == [True])
        self.assertEqual(self.reached, [])
        self.assertIsNone(self.log()[0]["forwarded"])
        self.wait(lambda: self.reached == ["/slow"])
        self.wait(lambda: self.log()[0]["forwarded"])
        entry = self.log()[0]
        self.assertGreaterEqual(entry["forwarded"] - entry["at"], 0.29)

    def test_a_failed_request_is_not_listed_as_forwarded(self):
        self.rules({"path": "/hubs", "fail": 503, "times": 1})
        self.fetch("/hubs")
        self.fetch("/hubs")
        first, second = self.log()
        self.assertIsNone(first["forwarded"])
        self.assertGreaterEqual(second["forwarded"], second["at"])

    def wait(self, check):
        deadline = time.monotonic() + 30
        while not check():
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.01)


if __name__ == "__main__":
    unittest.main()
