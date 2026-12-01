#!/usr/bin/env python3
"""Serves the web UI of jig on localhost and connects it to a core over stdio.

Usage: serve.py [--port PORT] [--jig PATH] [-- CORE ARGS...]

The core runs as `jig serve --stdio CORE ARGS...`. Core messages go to the browser
as server-sent events on /events. Requests come back as POSTs to /rpc. One
browser connection is the UI at a time. A new one takes the place of the old
one, and the proxy detaches a UI whose connection closes.
"""

import argparse
import json
import os
import queue
import secrets
import subprocess
import sys
import threading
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
            path, _ = checked
            if path == "/events":
                return self.events()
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


if __name__ == "__main__":
    main()
