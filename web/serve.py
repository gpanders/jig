#!/usr/bin/env python3
"""Serves the web UI of jig on localhost and connects it to a core over stdio.

Usage: serve.py [--port PORT] [--jig PATH] [-- CORE ARGS...]

The core runs as `jig serve --stdio CORE ARGS...`. Core messages go to the browser
as server-sent events on /events. Requests come back as POSTs to /rpc. One
browser connection is the UI at a time. A new one takes the place of the old
one, and the proxy detaches a UI whose connection closes.
"""

import argparse
import fcntl
import json
import os
import queue
import secrets
import socket
import subprocess
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
VENDOR = os.path.realpath(os.path.join(HERE, "vendor"))
FILES = {
    "/": ("index.html", "text/html; charset=utf-8"),
    "/app.js": ("app.js", "text/javascript; charset=utf-8"),
}
VENDOR_TYPES = {
    ".js": "text/javascript; charset=utf-8",
    ".css": "text/css; charset=utf-8",
}
HEARTBEAT_SECONDS = 15


def vendor_file(path):
    if not path.startswith("/vendor/"):
        return None
    rel = urllib.parse.unquote(path[len("/vendor/"):])
    if not rel or os.path.isabs(rel):
        return None
    full = os.path.realpath(os.path.join(VENDOR, rel))
    if os.path.commonpath([VENDOR, full]) != VENDOR or not os.path.isfile(full):
        return None
    _, ext = os.path.splitext(full)
    kind = VENDOR_TYPES.get(ext)
    if kind is None:
        return None
    return full, kind


class Client:
    def __init__(self, token):
        self.token = token
        self.queue = queue.Queue()
        self.attached = False
        # Core messages reach a client only after its first attach result,
        # so a client never gets messages meant for the UI before it.
        self.live = False

    def put(self, event, data):
        self.queue.put((event, data))


class Bridge:
    def __init__(self, argv):
        self.core = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.lock = threading.Lock()
        self.client = None
        self.next_id = 1
        # Core request ID to (client, the client's ID, method).
        self.routes = {}
        self.ended = threading.Event()

    def connect(self):
        client = Client(secrets.token_hex(8))
        with self.lock:
            old, self.client = self.client, client
        if old:
            self.drop(old)
        return client

    def disconnect(self, client):
        with self.lock:
            if self.client is not client:
                return
            self.client = None
        self.drop(client)

    def drop(self, client):
        client.put("close", None)
        if client.attached:
            self.write({"method": "detach"}, None, None)

    def send(self, token, request):
        with self.lock:
            client = self.client
        if client is None or client.token != token:
            return False
        self.write(request, client, request.get("id"))
        return True

    def write(self, request, client, client_id):
        with self.lock:
            core_id = self.next_id
            self.next_id += 1
            self.routes[core_id] = (client, client_id, request.get("method"))
            line = json.dumps({**request, "id": core_id}) + "\n"
            try:
                self.core.stdin.write(line.encode())
                self.core.stdin.flush()
            except (BrokenPipeError, ValueError):
                pass

    def read(self):
        for raw in self.core.stdout:
            line = raw.decode().rstrip("\n")
            message = json.loads(line)
            if "method" in message:
                with self.lock:
                    client = self.client
                if client and client.live:
                    client.put("message", line)
                continue
            with self.lock:
                client, client_id, method = self.routes.pop(message["id"], (None, None, None))
            if client is None:
                continue
            if "result" in message:
                if method == "attach":
                    client.attached = client.live = True
                elif method in ("detach", "restart", "stop"):
                    client.attached = False
            message["id"] = client_id
            client.put("message", json.dumps(message))
        with self.lock:
            client = self.client
        if client:
            client.put("end", "{}")
            client.put("close", None)
        self.ended.set()


def handler(bridge, token, port):
    hosts = {f"127.0.0.1:{port}", f"localhost:{port}"}

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format, *args):
            pass

        def allowed(self):
            url = urllib.parse.urlsplit(self.path)
            query = urllib.parse.parse_qs(url.query)
            # The Host check stops DNS rebinding. The token stops other
            # sites and other local programs from driving the core.
            static = self.command == "GET" and (url.path in FILES or url.path.startswith("/vendor/"))
            if self.headers.get("Host") not in hosts or not static and query.get("token") != [token]:
                self.reply(403, b"forbidden\n")
                return None
            return url.path, query

        def reply(self, status, body, kind="text/plain; charset=utf-8"):
            self.send_response(status)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            checked = self.allowed()
            if checked is None:
                return
            path, query = checked
            if path == "/events":
                return self.events()
            if path == "/sessions":
                show_all = query.get("all", ["0"])[0] in ("1", "true")
                cwd = query.get("cwd", [""])[0]
                body = json.dumps(list_sessions(show_all=show_all, cwd=cwd)).encode()
                return self.reply(200, body, "application/json; charset=utf-8")
            if path in FILES:
                name, kind = FILES[path]
                with open(os.path.join(HERE, name), "rb") as file:
                    return self.reply(200, file.read(), kind)
            vendored = vendor_file(path)
            if vendored is not None:
                full, kind = vendored
                with open(full, "rb") as file:
                    return self.reply(200, file.read(), kind)
            return self.reply(404, b"not found\n")

        def do_POST(self):
            checked = self.allowed()
            if checked is None:
                return
            path, query = checked
            if path != "/rpc":
                return self.reply(404, b"not found\n")
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            try:
                request = json.loads(body)
            except ValueError:
                return self.reply(400, b"invalid JSON\n")
            if not isinstance(request, dict) or "method" not in request:
                return self.reply(400, b"not a request\n")
            if not bridge.send(query.get("client", [""])[0], request):
                return self.reply(409, b"another client is connected\n")
            self.reply(204, b"")

        def events(self):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.close_connection = True
            client = bridge.connect()
            client.put("hello", json.dumps({"client": client.token}))
            try:
                while True:
                    try:
                        event, data = client.queue.get(timeout=HEARTBEAT_SECONDS)
                    except queue.Empty:
                        self.wfile.write(b": \n\n")
                        self.wfile.flush()
                        continue
                    if event == "close":
                        return
                    prefix = "" if event == "message" else f"event: {event}\n"
                    self.wfile.write(f"{prefix}data: {data}\n\n".encode())
                    self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                pass
            finally:
                bridge.disconnect(client)

    return Handler


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--port", type=int, default=7419)
    parser.add_argument("--jig", default=os.environ.get("JIG") or default_jig())
    parser.add_argument("core_args", nargs="*")
    args = parser.parse_args()

    bridge = Bridge([args.jig, "serve", "--stdio", *args.core_args])
    token = secrets.token_urlsafe(16)
    server = ThreadingHTTPServer(("127.0.0.1", args.port), None)
    port = server.server_address[1]
    server.RequestHandlerClass = handler(bridge, token, port)
    server.daemon_threads = True

    def read():
        bridge.read()
        server.shutdown()

    threading.Thread(target=read, daemon=True).start()
    print(f"http://127.0.0.1:{port}/?token={token}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        if bridge.core.poll() is None:
            bridge.core.stdin.close()
            bridge.core.terminate()
        sys.exit(bridge.core.wait())


def default_jig():
    built = os.path.join(HERE, "..", "zig-out", "bin", "jig")
    return built if os.path.exists(built) else "jig"


def _sessions_root():
    state = os.environ.get("XDG_STATE_HOME")
    if state:
        return os.path.join(state, "jig", "sessions")
    home = os.environ.get("HOME")
    return os.path.join(home, ".local", "state", "jig", "sessions") if home else None


def _runtime_parent():
    if sys.platform == "darwin":
        base = os.environ.get("TMPDIR") or "/tmp"
        real = os.path.realpath(base)
        name = f"jig-{os.getuid()}" if real in ("/tmp", "/private/tmp") else "jig"
        return os.path.join(real, name)
    xdg = os.environ.get("XDG_RUNTIME_DIR")
    if xdg:
        return os.path.join(xdg.rstrip("/") or "/", "jig")
    return os.path.join("/tmp", f"jig-{os.getuid()}")


def _format_preview(text):
    collapsed = " ".join(text.split())
    return collapsed[:80]


def _read_journal_summary(path, sid):
    locked = False
    cwd = ""
    preview = ""
    title = ""
    try:
        st = os.stat(path)
        mtime_ms = int(st.st_mtime * 1000)
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            try:
                fcntl.flock(f.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                fcntl.flock(f.fileno(), fcntl.LOCK_UN)
            except BlockingIOError:
                locked = True
            for i, line in enumerate(f):
                try:
                    obj = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(obj, dict):
                    continue
                kind = obj.get("type")
                if i == 0 and kind == "session":
                    cwd = obj.get("cwd") or ""
                elif kind == "user" and not preview:
                    preview = _format_preview(obj.get("text") or "")
                elif kind == "title":
                    title = obj.get("title") or ""
    except OSError:
        return None
    return {
        "id": sid,
        "cwd": cwd,
        "mtime_ms": mtime_ms,
        "preview": preview,
        "title": title,
        "locked": locked,
        "live": None,
        "older_core": False,
    }


def _probe_socket(sock_path):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(0.5)
    try:
        s.connect(sock_path)
        s.sendall(b'{"id":0,"method":"status"}\n')
        buf = b""
        while b"\n" not in buf and len(buf) < 65536:
            chunk = s.recv(4096)
            if not chunk:
                return None
            buf += chunk
        line = buf.split(b"\n", 1)[0]
        msg = json.loads(line.decode("utf-8", errors="replace"))
        result = msg.get("result")
        if not isinstance(result, dict):
            return None
        return result
    except (OSError, ValueError):
        return None
    finally:
        s.close()


def _live_label(status):
    if not isinstance(status, dict):
        return "idle"
    if status.get("blocked"):
        return "waiting on a dialog"
    if status.get("running"):
        return "running"
    return "idle"


def list_sessions(show_all=False, cwd=""):
    entries = {}
    root = _sessions_root()
    if root and os.path.isdir(root):
        try:
            for sub in os.scandir(root):
                if not sub.is_dir():
                    continue
                for f in os.scandir(sub.path):
                    if not f.name.endswith(".jsonl") or not f.is_file():
                        continue
                    sid = f.name[:-6]
                    entry = _read_journal_summary(f.path, sid)
                    if entry:
                        entries[sid] = entry
        except OSError:
            pass

    parent = _runtime_parent()
    now_ms = int(time.time() * 1000)
    if os.path.isdir(parent):
        try:
            for sub in os.scandir(parent):
                if not sub.is_dir():
                    continue
                sock_path = os.path.join(sub.path, "sock")
                if not os.path.exists(sock_path):
                    continue
                info = _probe_socket(sock_path)
                if not info or not info.get("id"):
                    continue
                sid = info["id"]
                live = _live_label(info.get("status"))
                if sid in entries:
                    entries[sid]["live"] = live
                    if not entries[sid]["preview"] and info.get("preview"):
                        entries[sid]["preview"] = info["preview"]
                    if "title" in info:
                        entries[sid]["title"] = info.get("title") or ""
                    if not entries[sid]["cwd"] and info.get("cwd"):
                        entries[sid]["cwd"] = info["cwd"]
                else:
                    entries[sid] = {
                        "id": sid,
                        "cwd": info.get("cwd") or "",
                        "mtime_ms": now_ms,
                        "preview": info.get("preview") or "",
                        "title": info.get("title") or "",
                        "locked": False,
                        "live": live,
                        "older_core": False,
                    }
        except OSError:
            pass

    result = []
    for entry in entries.values():
        if not show_all and cwd and entry["cwd"] != cwd:
            continue
        entry["older_core"] = bool(entry["locked"] and entry["live"] is None)
        result.append(entry)
    result.sort(key=lambda e: e["mtime_ms"], reverse=True)
    return result


if __name__ == "__main__":
    main()
