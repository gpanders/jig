import json
import os
import select
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import serve
JIG = os.environ.get("JIG", os.path.join(HERE, "..", "..", "zig-out", "bin", "jig"))


def temp_dir():
    """A temporary directory with a short path under /tmp, like testing.TempDir
    in src/testing.zig, so Unix sockets inside it fit in macOS's 104-byte
    sun_path."""
    return tempfile.TemporaryDirectory(prefix="j-", dir="/tmp")


class Proxy:
    def __init__(self, *core_args):
        self._tmp = temp_dir()
        root = self._tmp.name
        env = os.environ.copy()
        env["HOME"] = root
        env["XDG_STATE_HOME"] = os.path.join(root, "state")
        env["XDG_CONFIG_HOME"] = os.path.join(root, "config")
        env["XDG_RUNTIME_DIR"] = os.path.join(root, "rt")
        env["TMPDIR"] = env["XDG_RUNTIME_DIR"]
        os.makedirs(env["XDG_RUNTIME_DIR"], mode=0o700, exist_ok=True)
        self.env = env
        self.process = subprocess.Popen(
            [sys.executable, os.path.join(HERE, "serve.py"), "--port", "0", "--jig", JIG, "--", *core_args],
            stdout=subprocess.PIPE,
            text=True,
            env=env,
        )
        ready, _, _ = select.select([self.process.stdout], [], [], 10.0)
        if not ready:
            self.close()
            raise TimeoutError("serve.py did not print its URL within 10s")
        self.url = self.process.stdout.readline().strip()
        if not self.url:
            self.close()
            raise RuntimeError("serve.py exited before printing its URL")
        base, _, query = self.url.partition("/?")
        self.base = base
        self.token = query.removeprefix("token=")

    def close(self):
        if self.process.poll() is None:
            self.process.terminate()
        try:
            self.process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait(timeout=5)
        if self.process.stdout:
            self.process.stdout.close()
        self._tmp.cleanup()

    def get(self, path, token=None, host=None, session=None):
        query = f"?token={token or self.token}"
        if session:
            query += f"&session={session}"
        request = urllib.request.Request(f"{self.base}{path}{query}")
        if host:
            request.add_header("Host", host)
        return urllib.request.urlopen(request, timeout=10)

    def upload(self, data, token=None, host=None, content_type="application/octet-stream"):
        query = f"?token={token or self.token}"
        request = urllib.request.Request(f"{self.base}/upload{query}", data=data, method="POST")
        request.add_header("Content-Type", content_type)
        if host:
            request.add_header("Host", host)
        return urllib.request.urlopen(request, timeout=10)

    def connect(self, session=None):
        return Client(self, self.get("/events", session=session))

    def open(self, session=None):
        body = json.dumps({} if session is None else {"session": session}).encode()
        url = f"{self.base}/open?token={self.token}"
        request = urllib.request.Request(url, data=body, method="POST")
        with urllib.request.urlopen(request, timeout=20) as response:
            return json.loads(response.read())["session"]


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
        with self.proxy.get("/vendor/markdown-it.min.js") as asset:
            self.assertIn(b"markdownit", asset.read())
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

    def test_a_subscriber_follows_a_child_agent(self):
        client = self.proxy.connect()
        self.addCleanup(client.close)
        root = client.attach()["result"]["session"]["id"]
        self.assertIsNone(client.call("submit", {"agent": root, "text": "agent"})["result"])
        started = client.until(lambda message: message.get("method") == "agent_start")["params"]
        self.assertTrue(started["parent"])
        viewer = self.proxy.connect()
        self.addCleanup(viewer.close)
        viewer.call("attach", {"version": 1, "name": "web"})
        self.assertIsNone(viewer.call("subscribe", started["id"])["result"])
        reply = viewer.until(lambda message: message.get("method") == "text_delta")
        self.assertEqual(".", reply["params"])

    def test_responses_keep_the_ids_of_the_client(self):
        client = self.proxy.connect()
        self.addCleanup(client.close)
        client.next_id = 40
        self.assertEqual(40, client.attach()["id"])

    def test_two_clients_are_two_uis_on_the_core(self):
        first = self.proxy.connect()
        self.addCleanup(first.close)
        root = first.attach()["result"]["session"].get("id", "")
        second = self.proxy.connect()
        self.addCleanup(second.close)
        self.assertEqual(root, second.attach()["result"]["session"].get("id", ""))
        self.assertIsNone(first.call("submit", {"agent": root, "text": "ping"})["result"])
        for client in (first, second):
            reply = client.until(lambda message: message.get("method") == "text_delta")
            self.assertEqual("pong", reply["params"])

    def test_clients_reconnect_after_a_restart(self):
        client = self.proxy.connect()
        self.addCleanup(client.close)
        client.attach()
        client.send("restart")
        event = None
        while event not in ("end", "eof"):
            event, _ = client.event()
        self.assertEqual("eof", event)
        again = self.proxy.connect()
        self.addCleanup(again.close)
        root = again.attach()["result"]["session"].get("id", "")
        self.assertIsNone(again.call("submit", {"agent": root, "text": "ping"})["result"])
        reply = again.until(lambda message: message.get("method") == "text_delta")
        self.assertEqual("pong", reply["params"])

    def test_an_unknown_client_cannot_send(self):
        client = self.proxy.connect()
        self.addCleanup(client.close)
        client.client = "unknown"
        with self.assertRaises(urllib.error.HTTPError) as caught:
            client.send("submit", {"agent": "", "text": "ping"})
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
        self.assertEqual("", matching[0]["title"])

    def test_status_shows_whether_each_live_session_works(self):
        client = self.proxy.connect()
        self.addCleanup(client.close)
        sid = client.attach()["result"]["session"]["id"]
        url = f"{self.proxy.base}/status?token={self.proxy.token}"

        def state():
            with urllib.request.urlopen(url, timeout=5) as response:
                return json.loads(response.read().decode()).get(sid, {})

        self.assertEqual("idle", state().get("state"))
        self.assertIsNone(client.call("submit", {"agent": sid, "text": "slow"})["result"])
        client.until(lambda message: message.get("method") == "text_delta")
        self.assertEqual("working", state().get("state"))

    def test_set_title_broadcasts_agent_update_and_updates_sessions(self):
        client = self.proxy.connect()
        self.addCleanup(client.close)
        attached = client.attach()["result"]
        sid = attached["session"]["id"]
        self.assertEqual(1, len(attached["agents"]))
        self.assertEqual("", attached["agents"][0]["parent"])
        self.assertEqual("", attached["agents"][0]["title"])

        def set_and_wait(title):
            req_id = client.send("set_title", {"agent": sid, "title": title})
            response = None
            updated = None
            while response is None or updated is None:
                _, msg = client.event()
                if msg.get("id") == req_id:
                    response = msg
                elif msg.get("method") == "agent_update":
                    updated = msg
            self.assertIsNone(response["result"])
            return updated

        updated = set_and_wait("Ship web titles")
        self.assertEqual("Ship web titles", updated["params"]["title"])

        url = f"{self.proxy.base}/sessions?token={self.proxy.token}&all=1"
        with urllib.request.urlopen(url, timeout=5) as response:
            sessions = json.loads(response.read().decode())
        matching = [s for s in sessions if s["id"] == sid]
        self.assertEqual("Ship web titles", matching[0]["title"])

        cleared = set_and_wait("")
        self.assertEqual("", cleared["params"]["title"])

    def test_attach_reports_jobs_and_stop_job_rejects_unknown_id(self):
        client = self.proxy.connect()
        self.addCleanup(client.close)
        attached = client.attach()["result"]
        sid = attached["session"]["id"]
        self.assertEqual([], attached["jobs"])
        self.assertEqual("invalid", client.call("stop_job", {"id": "bad"})["error"]["code"])
        self.assertEqual("unknown_job", client.call("stop_job", {"id": f"{sid}/99"})["error"]["code"])

    def test_upload_saves_valid_image_and_checks_auth_type_and_size(self):
        png = (
            b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01"
            b"\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\nIDATx\x9cc\x00\x01"
            b"\x00\x00\x05\x00\x01\r\n-\xb4\x00\x00\x00\x00IEND\xaeB`\x82"
        )
        with self.assertRaises(urllib.error.HTTPError) as caught:
            self.proxy.upload(png, token="wrong")
        self.assertEqual(403, caught.exception.code)

        with self.assertRaises(urllib.error.HTTPError) as caught:
            self.proxy.upload(png, host="attacker.example")
        self.assertEqual(403, caught.exception.code)

        with self.assertRaises(urllib.error.HTTPError) as caught:
            self.proxy.upload(b"not an image")
        self.assertEqual(415, caught.exception.code)

        with self.assertRaises(urllib.error.HTTPError) as caught:
            self.proxy.upload(b"\x89PNG\r\n\x1a\n" + b"\x00" * (5 * 1024 * 1024))
        self.assertEqual(413, caught.exception.code)

        with self.proxy.upload(png, content_type="image/png") as response:
            self.assertEqual(200, response.status)
            info = json.loads(response.read().decode())
        self.assertTrue(info["path"].endswith(".png"), info)
        self.assertEqual(len(png), info["bytes"])
        self.assertTrue(os.path.isfile(info["path"]))
        with open(info["path"], "rb") as f:
            self.assertEqual(png, f.read())
        self.addCleanup(lambda: os.path.exists(info["path"]) and os.unlink(info["path"]))

        if sys.platform == "darwin" and shutil.which("sips"):
            with tempfile.TemporaryDirectory() as tmp:
                src_png = os.path.join(tmp, "in.png")
                src_tiff = os.path.join(tmp, "in.tiff")
                with open(src_png, "wb") as f:
                    f.write(png)
                subprocess.run(
                    ["sips", "-s", "format", "tiff", src_png, "--out", src_tiff],
                    check=True,
                    capture_output=True,
                )
                with open(src_tiff, "rb") as f:
                    tiff = f.read()
            with self.proxy.upload(tiff, content_type="image/tiff") as response:
                self.assertEqual(200, response.status)
                converted = json.loads(response.read().decode())
            self.assertTrue(converted["path"].endswith(".png"), converted)
            with open(converted["path"], "rb") as f:
                self.assertTrue(f.read(8).startswith(b"\x89PNG\r\n\x1a\n"))
            self.addCleanup(lambda: os.path.exists(converted["path"]) and os.unlink(converted["path"]))


def session_of(client):
    return client.attach()["result"]["session"]["id"]


@unittest.skipUnless(os.path.exists(JIG), "jig is not built")
class SwitchTest(unittest.TestCase):
    def setUp(self):
        self.proxy = Proxy("--no-init", "--model", "fake")
        self.addCleanup(self.proxy.close)

    def saved_session(self):
        core = subprocess.Popen(
            [JIG, "serve", "--stdio", "--no-init", "--model", "fake"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            env=self.proxy.env,
        )

        def send(request):
            core.stdin.write((json.dumps(request) + "\n").encode())
            core.stdin.flush()

        def until(test):
            while True:
                ready, _, _ = select.select([core.stdout], [], [], 10.0)
                self.assertTrue(ready, "the core did not answer")
                message = json.loads(core.stdout.readline())
                if test(message):
                    return message

        send({"id": 1, "method": "attach", "params": {"version": 1, "name": "test"}})
        sid = until(lambda m: m.get("id") == 1)["result"]["session"]["id"]
        send({"id": 2, "method": "subscribe", "params": sid})
        send({"id": 3, "method": "submit", "params": {"agent": sid, "text": "ping"}})
        until(lambda m: m.get("method") == "text_delta")
        until(lambda m: m.get("method") == "status" and not m["params"].get("run"))
        core.stdin.close()
        core.wait(timeout=10)
        core.stdout.close()
        return sid

    def test_open_without_a_session_returns_the_first_core(self):
        client = self.proxy.connect()
        self.addCleanup(client.close)
        self.assertEqual(session_of(client), self.proxy.open())

    def test_a_tab_opens_a_new_session(self):
        first = self.proxy.open()
        fresh = self.proxy.open("new")
        self.assertNotEqual(first, fresh)
        client = self.proxy.connect(fresh)
        self.addCleanup(client.close)
        self.assertEqual(fresh, session_of(client))
        self.assertIsNone(client.call("submit", {"agent": fresh, "text": "ping"})["result"])
        reply = client.until(lambda message: message.get("method") == "text_delta")
        self.assertEqual("pong", reply["params"])

    def test_a_tab_opens_a_live_session_on_its_core(self):
        first = self.proxy.open()
        fresh = self.proxy.open("new")
        self.assertEqual(first, self.proxy.open(first))
        back = self.proxy.connect(first)
        self.addCleanup(back.close)
        self.assertEqual(first, session_of(back))
        other = self.proxy.connect(fresh)
        self.addCleanup(other.close)
        self.assertEqual(fresh, session_of(other))

    def test_a_tab_opens_a_saved_session_in_a_new_core(self):
        saved = self.saved_session()
        self.assertEqual(saved, self.proxy.open(saved))
        client = self.proxy.connect(saved)
        self.addCleanup(client.close)
        self.assertEqual(saved, session_of(client))

    def test_open_rejects_an_unknown_session(self):
        with self.assertRaises(urllib.error.HTTPError) as caught:
            self.proxy.open("nope")
        self.assertEqual(404, caught.exception.code)

    def test_the_proxy_runs_while_a_core_it_started_runs(self):
        first = self.proxy.connect()
        self.addCleanup(first.close)
        session_of(first)
        fresh = self.proxy.open("new")
        first.call("stop")
        event = None
        while event not in ("end", "eof"):
            event, _ = first.event()
        self.assertEqual("end", event)
        client = self.proxy.connect(fresh)
        self.addCleanup(client.close)
        self.assertEqual(fresh, session_of(client))
        client.call("stop")
        self.assertEqual(0, self.proxy.process.wait(timeout=10))


class JournalSummaryTest(unittest.TestCase):
    def test_reads_latest_title_and_clearing(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "s1.jsonl")
            lines = [
                {"type": "session", "version": 1, "id": "s1", "cwd": "/work/app"},
                {"type": "user", "id": "u1", "parent": None, "time": 1, "text": "hello world"},
                {"type": "title", "id": "t1", "parent": "u1", "time": 2, "title": "First"},
                {"type": "title", "id": "t2", "parent": "t1", "time": 3, "title": "Latest"},
            ]
            with open(path, "w", encoding="utf-8") as f:
                for line in lines:
                    f.write(json.dumps(line) + "\n")
            summary = serve._read_journal_summary(path, "s1")
            self.assertEqual("hello world", summary["preview"])
            self.assertEqual("Latest", summary["title"])

            with open(path, "a", encoding="utf-8") as f:
                f.write(json.dumps({"type": "title", "id": "t3", "parent": "t2", "time": 4, "title": ""}) + "\n")
            cleared = serve._read_journal_summary(path, "s1")
            self.assertEqual("", cleared["title"])


class RuntimeParentTest(unittest.TestCase):
    def test_runtime_parent_matches_platform_rules(self):
        with tempfile.TemporaryDirectory() as tmp:
            if sys.platform == "darwin":
                self.assertEqual(os.path.join(os.path.realpath(tmp), "jig"), serve._runtime_parent_for({"TMPDIR": tmp}))
                self.assertEqual(f"/private/tmp/jig-{os.getuid()}", serve._runtime_parent_for({"TMPDIR": "/tmp"}))
            else:
                self.assertEqual(os.path.join(tmp, "jig"), serve._runtime_parent_for({"XDG_RUNTIME_DIR": tmp}))
                self.assertEqual(f"/tmp/jig-{os.getuid()}", serve._runtime_parent_for({}))


@unittest.skipUnless(os.path.exists(JIG), "jig is not built")
class SocketAttachTest(unittest.TestCase):
    def _isolated_env(self, tmp, extra=None):
        env = {
            **os.environ,
            "HOME": tmp,
            "TMPDIR": tmp,
            "XDG_RUNTIME_DIR": tmp,
            "XDG_STATE_HOME": os.path.join(tmp, "state"),
            "XDG_CONFIG_HOME": os.path.join(tmp, "config"),
        }
        if extra:
            env.update(extra)
        return env

    def _readline_timeout(self, stream, timeout=10.0):
        ready, _, _ = select.select([stream], [], [], timeout)
        if not ready:
            self.fail(f"timed out waiting for line after {timeout}s")
        return stream.readline()

    def _start_core(self, env):
        core = subprocess.Popen(
            [JIG, "serve", "--no-session", "--no-init", "--model", "fake"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            env=env,
        )
        self.addCleanup(self._stop_core, core)
        parent = serve._runtime_parent_for(env)
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            if os.path.isdir(parent):
                with os.scandir(parent) as entries:
                    for entry in entries:
                        sock_path = os.path.join(entry.path, "sock")
                        if entry.is_dir() and serve._probe_socket(sock_path) is not None:
                            return core, entry.name, sock_path
            time.sleep(0.05)
        self._stop_core(core)
        self.fail("core socket did not appear")

    def _stop_core(self, core):
        if core.poll() is None:
            core.terminate()
            try:
                core.wait(timeout=10)
            except subprocess.TimeoutExpired:
                core.kill()
                core.wait(timeout=5)
        for stream in (core.stdin, core.stdout, core.stderr):
            if stream is not None and not stream.closed:
                stream.close()

    def test_socket_mode_attaches_streams_and_leaves_core_running_on_proxy_exit(self):
        with temp_dir() as tmp:
            env = self._isolated_env(tmp)
            core, sid, sock_path = self._start_core(env)

            proc = subprocess.Popen(
                [sys.executable, os.path.join(HERE, "serve.py"), "--port", "0", "--socket", sock_path],
                stdout=subprocess.PIPE,
                text=True,
                env=env,
            )
            self.addCleanup(self._stop_core, proc)
            url = self._readline_timeout(proc.stdout).strip()
            base, _, query = url.partition("/?")
            token = query.removeprefix("token=")

            class Handle:
                def __init__(self):
                    self.base = base
                    self.token = token

                def get(self, path):
                    return urllib.request.urlopen(f"{self.base}{path}?token={self.token}", timeout=10)

            handle = Handle()
            client = Client(handle, handle.get("/events"))
            self.addCleanup(client.close)
            attached = client.attach()
            self.assertEqual(sid, attached["result"]["session"]["id"])
            self.assertIsNone(client.call("submit", {"agent": sid, "text": "ping"})["result"])
            reply = client.until(lambda msg: msg.get("method") == "text_delta")
            self.assertEqual("pong", reply["params"])
            client.close()

            self._stop_core(proc)
            # Terminating the proxy does not kill the core it attached to.
            self.assertIsNone(core.poll())
            self.assertIsNotNone(serve._probe_socket(sock_path))

    def test_session_background_mode_returns_url_and_exits_when_core_stops(self):
        with temp_dir() as tmp:
            env = self._isolated_env(tmp)
            core, sid, _ = self._start_core(env)

            result = subprocess.run(
                [sys.executable, os.path.join(HERE, "serve.py"), "--port", "0", "--session", sid, "--background"],
                capture_output=True,
                text=True,
                env=env,
                timeout=10,
            )
            self.assertEqual(0, result.returncode, result.stderr)
            url = result.stdout.strip()
            base, _, query = url.partition("/?")
            token = query.removeprefix("token=")

            class Handle:
                def __init__(self):
                    self.base = base
                    self.token = token

                def get(self, path):
                    return urllib.request.urlopen(f"{self.base}{path}?token={self.token}", timeout=10)

            handle = Handle()
            client = Client(handle, handle.get("/events"))
            self.addCleanup(client.close)
            attached = client.attach()
            self.assertEqual(sid, attached["result"]["session"]["id"])
            client.call("stop")
            event = None
            while event not in ("end", "eof"):
                event, _ = client.event()
            self.assertEqual("end", event)
            core.wait(timeout=10)

            # Background proxy shuts down once the core socket disappears.
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline:
                try:
                    urllib.request.urlopen(f"{base}/", timeout=1)
                except OSError:
                    break
                time.sleep(0.05)
            else:
                self.fail("background proxy did not shut down after core stopped")

    def test_missing_socket_fails_fast(self):
        result = subprocess.run(
            [sys.executable, os.path.join(HERE, "serve.py"), "--port", "0", "--socket", "/nonexistent/jig/sock"],
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertNotEqual(0, result.returncode)

    def test_hub_mode_serves_all_sessions_persists_token_and_reloads_in_place(self):
        with temp_dir() as tmp:
            env = self._isolated_env(tmp)
            token_file = os.path.join(tmp, "web-token")
            proc = subprocess.Popen(
                [
                    sys.executable,
                    os.path.join(HERE, "serve.py"),
                    "--hub",
                    "--port",
                    "0",
                    "--token-file",
                    token_file,
                    "--jig",
                    JIG,
                    "--",
                    "--no-init",
                    "--model",
                    "fake",
                ],
                stdout=subprocess.PIPE,
                text=True,
                env=env,
            )
            self.addCleanup(self._stop_core, proc)
            url = self._readline_timeout(proc.stdout).strip()
            base, _, query = url.partition("/?")
            token = query.removeprefix("token=")

            # Token file was created privately and holds the same token.
            self.assertEqual(0o600, os.stat(token_file).st_mode & 0o777)
            with open(token_file, "r", encoding="utf-8") as f:
                self.assertEqual(token, f.read().strip())

            # Without any live session, POST /open {} returns {"session": null} and hub stays alive.
            req = urllib.request.Request(f"{base}/open?token={token}", data=b"{}", method="POST")
            with urllib.request.urlopen(req, timeout=10) as resp:
                self.assertEqual({"session": None}, json.loads(resp.read().decode()))
            self.assertIsNone(proc.poll())

            # Once a live core starts elsewhere, POST /open {} picks it up automatically.
            core, sid, _ = self._start_core(env)
            req = urllib.request.Request(f"{base}/open?token={token}", data=b"{}", method="POST")
            with urllib.request.urlopen(req, timeout=10) as resp:
                self.assertEqual({"session": sid}, json.loads(resp.read().decode()))

            # POST /reload requires the token and local Host.
            with self.assertRaises(urllib.error.HTTPError) as caught:
                urllib.request.urlopen(urllib.request.Request(f"{base}/reload?token=wrong", data=b"", method="POST"), timeout=5)
            self.assertEqual(403, caught.exception.code)

            # Connect an SSE client, trigger POST /reload, verify reload event and same PID/port/token.
            class Handle:
                def __init__(self):
                    self.base = base
                    self.token = token

                def get(self, path):
                    return urllib.request.urlopen(f"{self.base}{path}?token={self.token}&session={sid}", timeout=10)

            handle = Handle()
            client = Client(handle, handle.get("/events"))
            self.addCleanup(client.close)
            client.attach()

            orig_pid = proc.pid
            urllib.request.urlopen(urllib.request.Request(f"{base}/reload?token={token}", data=b"", method="POST"), timeout=5)
            seen_reload = False
            while True:
                ev, _ = client.event()
                if ev == "reload":
                    seen_reload = True
                if ev == "eof":
                    break
            self.assertTrue(seen_reload, "expected SSE reload event before EOF")
            client.close()

            # Wait for reloaded proxy on the exact same port & token, with the same PID.
            deadline = time.monotonic() + 10.0
            while time.monotonic() < deadline:
                try:
                    with urllib.request.urlopen(f"{base}/status?token={token}", timeout=2) as resp:
                        if resp.status == 200 and sid in json.loads(resp.read().decode()):
                            break
                except OSError:
                    time.sleep(0.05)
            else:
                self.fail("reloaded proxy did not come back on the same port and token")

            self.assertEqual(orig_pid, proc.pid)
            self.assertIsNone(proc.poll())
            # Reloading the proxy left the attached live core untouched.
            self.assertIsNone(core.poll())

            # SIGHUP also reloads in-place with the same PID, port, and token.
            os.kill(proc.pid, signal.SIGHUP)
            time.sleep(0.2)
            deadline = time.monotonic() + 10.0
            while time.monotonic() < deadline:
                try:
                    with urllib.request.urlopen(f"{base}/status?token={token}", timeout=2) as resp:
                        if resp.status == 200 and sid in json.loads(resp.read().decode()):
                            break
                except OSError:
                    time.sleep(0.05)
            else:
                self.fail("SIGHUP-reloaded proxy did not come back")
            self.assertEqual(orig_pid, proc.pid)
            self.assertIsNone(core.poll())

    def test_example_web_action_launches_bundled_proxy_and_opens_url(self):
        with temp_dir() as tmp:
            config_dir = os.path.join(tmp, "config")
            bin_dir = os.path.join(tmp, "bin")
            url_file = os.path.join(tmp, "opened.url")
            url_tmp = os.path.join(tmp, "opened.url.tmp")
            os.makedirs(os.path.join(config_dir, "jig"))
            os.makedirs(bin_dir)
            with open(os.path.join(config_dir, "jig", "init.lua"), "w", encoding="utf-8") as f:
                f.write('require("web")\n')
            example_src = os.path.join(HERE, "init.lua")
            with open(example_src, "r", encoding="utf-8") as src, open(
                os.path.join(config_dir, "jig", "web.lua"), "w", encoding="utf-8"
            ) as dst:
                dst.write(src.read())
            for opener in ("open", "xdg-open"):
                path = os.path.join(bin_dir, opener)
                with open(path, "w", encoding="utf-8") as f:
                    f.write(
                        f"#!/bin/sh\n"
                        f"printf '%s\\n' \"$1\" > {shlex.quote(url_tmp)} && "
                        f"mv {shlex.quote(url_tmp)} {shlex.quote(url_file)}\n"
                    )
                os.chmod(path, 0o755)

            env = self._isolated_env(tmp, {
                "XDG_CONFIG_HOME": config_dir,
                "PATH": f"{bin_dir}:{os.environ.get('PATH', '')}",
            })
            core = subprocess.Popen(
                [JIG, "serve", "--stdio", "--no-session", "--model", "fake"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=env,
            )
            self.addCleanup(self._stop_core, core)

            def rpc(req):
                core.stdin.write((json.dumps(req) + "\n").encode())
                core.stdin.flush()

            rpc({"id": 1, "method": "attach", "params": {"version": 1, "name": "test"}})
            sid = None
            while sid is None:
                raw = self._readline_timeout(core.stdout)
                msg = json.loads(raw.decode())
                if msg.get("id") == 1:
                    sid = msg["result"]["session"]["id"]

            rpc({"id": 2, "method": "run_action", "params": {"agent": sid, "name": "web"}})
            deadline = time.monotonic() + 10.0
            while time.monotonic() < deadline and not os.path.exists(url_file):
                time.sleep(0.05)
            self.assertTrue(os.path.exists(url_file), "web action did not open browser URL")
            with open(url_file, "r", encoding="utf-8") as f:
                url = f.read().strip()

            base, _, query = url.partition("/?")
            token = query.removeprefix("token=")

            class Handle:
                def __init__(self):
                    self.base = base
                    self.token = token

                def get(self, path):
                    return urllib.request.urlopen(f"{self.base}{path}?token={self.token}", timeout=10)

            handle = Handle()
            client = Client(handle, handle.get("/events"))
            self.addCleanup(client.close)
            attached = client.attach()
            self.assertEqual(sid, attached["result"]["session"]["id"])

            # Closing stdin + stopping via web UI ends both the core and the background proxy.
            core.stdin.close()
            client.call("stop")
            core.wait(timeout=10)
            core.stdout.close()
            core.stderr.close()

            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline:
                try:
                    urllib.request.urlopen(f"{base}/", timeout=1)
                except OSError:
                    break
                time.sleep(0.05)
            else:
                self.fail("background proxy launched by web action did not exit after core stopped")


@unittest.skipUnless(shutil.which("node"), "node is not installed")
class AppTranscriptTest(unittest.TestCase):
    def _run_js(self, script):
        runner = r"""
const fs = require("fs");
const vm = require("vm");
const path = require("path");

function makeEl(tag) {
  const classes = new Set();
  const attrs = new Map();
  const el = {
    tagName: tag.toUpperCase(),
    children: [],
    parentNode: null,
    style: { setProperty() {} },
    dataset: {},
    hidden: false,
    open: false,
    value: "",
    scrollTop: 0,
    scrollHeight: 0,
    clientHeight: 0,
    selectedOptions: [],
    className: "",
    _text: "",
    _html: "",
    get textContent() {
      return this._text || this.children.map((c) => typeof c === "string" ? c : c.textContent).join("");
    },
    set textContent(v) { this._text = String(v); this.children = []; },
    get innerHTML() { return this._html; },
    set innerHTML(v) { this._html = String(v); },
    classList: {
      add(...names) { for (const n of names) classes.add(n); },
      remove(...names) { for (const n of names) classes.delete(n); },
      toggle(n, force) {
        if (force === undefined) force = !classes.has(n);
        if (force) classes.add(n); else classes.delete(n);
        return force;
      },
      contains(n) { return classes.has(n); },
    },
    append(...nodes) {
      for (const n of nodes) {
        if (typeof n === "object" && n) n.parentNode = this;
        this.children.push(n);
      }
    },
    replaceChildren(...nodes) { this.children = []; this.append(...nodes); },
    insertBefore(n, before) {
      if (typeof n === "object" && n) n.parentNode = this;
      const idx = before ? this.children.indexOf(before) : -1;
      if (idx >= 0) this.children.splice(idx, 0, n); else this.children.push(n);
    },
    insertAdjacentHTML() {},
    addEventListener() {},
    removeEventListener() {},
    setAttribute(k, v) { attrs.set(k, v); },
    toggleAttribute(k, v) { if (v === false) attrs.delete(k); else attrs.set(k, ""); },
    querySelector(sel) {
      if (sel === "input") return makeEl("input");
      return null;
    },
    querySelectorAll() { return []; },
    contains() { return false; },
    focus() {},
    getBoundingClientRect() { return { left: 0 }; },
  };
  return el;
}

const byId = new Map();
function getEl(id) {
  if (!byId.has(id)) byId.set(id, makeEl("div"));
  return byId.get(id);
}

const context = {
  console,
  TextEncoder,
  TextDecoder,
  URLSearchParams,
  Map,
  Set,
  Date,
  Math,
  JSON,
  Promise,
  setTimeout: () => 0,
  clearTimeout: () => {},
  setInterval: () => 0,
  clearInterval: () => {},
  addEventListener: () => {},
  location: { search: "?token=test", pathname: "/", hash: "" },
  history: { replaceState() {} },
  localStorage: { getItem: () => null, setItem: () => {} },
  matchMedia: () => ({ matches: false, addEventListener() {} }),
  getComputedStyle: () => ({ fontWeight: "400", fontSize: "14px", fontFamily: "sans-serif", paddingLeft: "0", paddingRight: "0" }),
  fetch: (url) => Promise.resolve({
    ok: true,
    json: () => Promise.resolve(String(url).startsWith("/sessions") ? [] : { session: "s1" }),
    text: () => Promise.resolve(""),
  }),
  EventSource: class { constructor() {} addEventListener() {} close() {} },
  markdownit: () => ({
    disable() { return this; },
    renderer: { rules: {} },
    render: (t) => `<p>${t}</p>`,
  }),
  hljs: { getLanguage: () => false, highlight: (s) => ({ value: s }) },
  document: {
    body: makeEl("body"),
    getElementById: getEl,
    createElement: (tag) => {
      const node = makeEl(tag);
      if (tag === "canvas") node.getContext = () => ({ font: "", measureText: () => ({ width: 20 }) });
      return node;
    },
    querySelector: () => makeEl("div"),
    querySelectorAll: () => [],
    addEventListener: () => {},
  },
};
context.window = context;
context.globalThis = context;
vm.createContext(context);
const src = fs.readFileSync(path.join(process.argv[1], "app.js"), "utf8");
vm.runInContext(src, context, { filename: "app.js" });
vm.runInContext(process.argv[2], context);
"""
        result = subprocess.run(
            ["node", "-e", runner, HERE, script],
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual(0, result.returncode, result.stderr + result.stdout)
        return json.loads(result.stdout)

    def test_event_and_notice_during_reply_wait_until_reply_ends(self):
        out = self._run_js("""
handle({ method: "status", params: { run: { started_ms: 1 } } });
handle({ method: "text_delta", params: "The build " });
handle({ method: "event", params: { source: "bash", text: "job 1 ended" } });
handle({ method: "notice", params: { kind: "info", text: "retrying" } });
handle({ method: "text_delta", params: "is running." });
const during = items.map((i) => ({ kind: i.kind, text: i.text ?? i.node.textContent }));
handle({ method: "status", params: { run: null } });
const after = items.map((i) => ({ kind: i.kind, text: i.text ?? i.node.textContent }));
console.log(JSON.stringify({ during, after }));
""")
        self.assertEqual([{"kind": "assistant", "text": "The build is running."}], out["during"])
        self.assertEqual(
            [
                {"kind": "assistant", "text": "The build is running."},
                {"kind": "event", "text": "bash: job 1 ended"},
                {"kind": "notice", "text": "retrying"},
            ],
            out["after"],
        )

    def test_event_during_reply_flushes_before_next_tool_call(self):
        out = self._run_js("""
handle({ method: "status", params: { run: { started_ms: 1 } } });
handle({ method: "text_delta", params: "Checking " });
handle({ method: "event", params: { source: "bash", text: "job 1 ended" } });
handle({ method: "text_delta", params: "now." });
handle({ method: "tool_call", params: { id: "c1", name: "bash", summary: { text: "ls", runs: [] }, body: [] } });
const kinds = items.map((i) => i.kind);
console.log(JSON.stringify({ kinds, text: items[0].text }));
""")
        self.assertEqual(["assistant", "event", "tool"], out["kinds"])
        self.assertEqual("Checking now.", out["text"])

    def test_pasted_image_uploads_and_prepends_path_on_send(self):
        out = self._run_js("""
(async () => {
  const sent = [];
  const origFetch = fetch;
  fetch = (url, opts) => {
    if (String(url).startsWith("/upload")) {
      const kind = opts?.headers?.["Content-Type"] || "unknown";
      return Promise.resolve({
        ok: true,
        json: () => Promise.resolve({ path: `/tmp/jig-web/${kind.replace("/", "-")}.png`, bytes: 42 }),
        text: () => Promise.resolve(""),
      });
    }
    if (String(url).startsWith("/rpc")) {
      sent.push(JSON.parse(opts.body));
      return Promise.resolve({ ok: true, json: () => Promise.resolve({}), text: () => Promise.resolve("") });
    }
    return origFetch(url, opts);
  };
  session = { id: "s1" };
  await attachImages([
    { name: "clipboard.tiff", type: "image/tiff", size: 42 },
    { name: "drop.png", type: "image/png", size: 42 },
  ]);
  removeAttachment(attachments[1].id);
  $("prompt").value = "look at this";
  await send(false);
  await attachImages([{ name: "only.png", type: "image/png", size: 42 }]);
  await send(false);
  console.log(JSON.stringify({ sent, remaining: attachments.length }));
})();
""")
        self.assertEqual(0, out["remaining"])
        submits = [m["params"]["text"] for m in out["sent"] if m.get("method") == "submit"]
        self.assertEqual(["/tmp/jig-web/image-tiff.png\n\nlook at this", "/tmp/jig-web/image-png.png"], submits)


if __name__ == "__main__":
    unittest.main()
