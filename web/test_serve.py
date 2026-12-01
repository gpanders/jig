import json
import os
import subprocess
import sys
import unittest
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
JIG = os.environ.get("JIG", os.path.join(HERE, "..", "zig-out", "bin", "jig"))


class Proxy:
    def __init__(self, *core_args):
        self.process = subprocess.Popen(
            [sys.executable, os.path.join(HERE, "serve.py"), "--port", "0", "--jig", JIG, "--", *core_args],
            stdout=subprocess.PIPE,
            text=True,
        )
        self.url = self.process.stdout.readline().strip()
        base, _, query = self.url.partition("/?")
        self.base = base
        self.token = query.removeprefix("token=")

    def close(self):
        if self.process.poll() is None:
            self.process.terminate()
        self.process.wait(timeout=10)
        self.process.stdout.close()

    def get(self, path, token=None, host=None):
        request = urllib.request.Request(f"{self.base}{path}?token={token or self.token}")
        if host:
            request.add_header("Host", host)
        return urllib.request.urlopen(request, timeout=10)

    def connect(self):
        return Client(self, self.get("/events"))


class Client:
    def __init__(self, proxy, stream):
        self.proxy = proxy
        self.stream = stream
        self.next_id = 1
        event, data = self.event()
        assert event == "hello", event
        self.client = data["client"]

    def event(self):
        name = "message"
        while True:
            line = self.stream.readline().decode()
            if line == "":
                return "eof", None
            line = line.rstrip("\n")
            if line.startswith(":"):
                continue
            if line.startswith("event: "):
                name = line[len("event: "):]
            elif line.startswith("data: "):
                data = json.loads(line[len("data: "):])
                self.stream.readline()
                return name, data

    def send(self, method, params=None):
        request = {"id": self.next_id, "method": method}
        if params is not None:
            request["params"] = params
        self.next_id += 1
        body = json.dumps(request).encode()
        url = f"{self.proxy.base}/rpc?token={self.proxy.token}&client={self.client}"
        urllib.request.urlopen(urllib.request.Request(url, data=body, method="POST"), timeout=10)
        return request["id"]

    def until(self, test):
        while True:
            event, data = self.event()
            if event == "eof":
                raise AssertionError("the stream ended")
            if test(data):
                return data

    def call(self, method, params=None):
        id = self.send(method, params)
        return self.until(lambda message: message.get("id") == id)

    def attach(self):
        attached = self.call("attach", {"version": 1, "name": "web"})
        if "result" in attached:
            self.call("subscribe", attached["result"]["session"].get("id", ""))
        return attached

    def close(self):
        self.stream.close()


@unittest.skipUnless(os.path.exists(JIG), "jig is not built")
class ServeTest(unittest.TestCase):
    def setUp(self):
        self.proxy = Proxy("--no-session", "--no-init", "--model", "fake")
        self.addCleanup(self.proxy.close)

    def test_events_need_the_token(self):
        with self.proxy.get("/", token="wrong") as page:
            self.assertIn(b"<script", page.read())
        with self.assertRaises(urllib.error.HTTPError) as caught:
            self.proxy.get("/events", token="wrong")
        self.assertEqual(403, caught.exception.code)

    def test_page_needs_a_local_host_name(self):
        with self.assertRaises(urllib.error.HTTPError) as caught:
            self.proxy.get("/", host="attacker.example")
        self.assertEqual(403, caught.exception.code)

    def test_vendor_serves_only_js_inside_vendor(self):
        with self.proxy.get("/vendor/highlight.min.js") as asset:
            self.assertEqual("text/javascript; charset=utf-8", asset.headers.get("Content-Type"))
            self.assertIn(b"hljs", asset.read())
        with self.proxy.get("/vendor/zig.min.js") as asset:
            self.assertIn(b"zig", asset.read())
        with self.assertRaises(urllib.error.HTTPError) as caught:
            self.proxy.get("/vendor/highlight.min.js", host="attacker.example")
        self.assertEqual(403, caught.exception.code)
        for bad in ("/vendor/../serve.py", "/vendor/..%2fserve.py", "/vendor/highlight.js.LICENSE", "/serve.py"):
            with self.assertRaises(urllib.error.HTTPError) as caught:
                self.proxy.get(bad)
            self.assertIn(caught.exception.code, (403, 404))

    def test_a_prompt_streams_its_reply(self):
        client = self.proxy.connect()
        self.addCleanup(client.close)
        attached = client.attach()
        root = attached["result"]["session"].get("id", "")
        self.assertIsNone(client.call("submit", {"agent": root, "text": "ping"})["result"])
        reply = client.until(lambda message: message.get("method") == "text_delta")
        self.assertEqual("pong", reply["params"])

    def test_responses_keep_the_ids_of_the_client(self):
        client = self.proxy.connect()
        self.addCleanup(client.close)
        client.next_id = 40
        self.assertEqual(40, client.attach()["id"])

    def test_a_new_client_takes_the_place_of_the_old_one(self):
        first = self.proxy.connect()
        self.addCleanup(first.close)
        self.assertIn("result", first.attach())
        second = self.proxy.connect()
        self.addCleanup(second.close)
        self.assertIn("result", second.attach())
        while first.event()[0] != "eof":
            pass

    def test_a_stale_client_cannot_send(self):
        first = self.proxy.connect()
        self.addCleanup(first.close)
        second = self.proxy.connect()
        self.addCleanup(second.close)
        with self.assertRaises(urllib.error.HTTPError) as caught:
            first.send("submit", {"agent": "", "text": "ping"})
        self.assertEqual(409, caught.exception.code)

    def test_the_proxy_ends_with_the_core(self):
        client = self.proxy.connect()
        self.addCleanup(client.close)
        client.attach()
        client.call("stop")
        event = None
        while event not in ("end", "eof"):
            event, _ = client.event()
        self.assertEqual("end", event)
        self.assertEqual(0, self.proxy.process.wait(timeout=10))

    def test_sessions_lists_the_live_core(self):
        client = self.proxy.connect()
        self.addCleanup(client.close)
        attached = client.attach()["result"]
        sid = attached["session"]["id"]
        url = f"{self.proxy.base}/sessions?token={self.proxy.token}&all=1"
        with urllib.request.urlopen(url, timeout=5) as response:
            self.assertEqual(200, response.status)
            sessions = json.loads(response.read().decode())
        matching = [s for s in sessions if s["id"] == sid]
        self.assertEqual(1, len(matching))
        self.assertEqual("idle", matching[0]["live"])
        self.assertFalse(matching[0]["older_core"])


if __name__ == "__main__":
    unittest.main()
