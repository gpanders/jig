#!/usr/bin/env python3
"""Serves the web UI of jig on localhost, either spawning a core over stdio,
attaching to a running core's Unix socket, or running in multi-session hub mode.

Usage:
  serve.py [--port PORT] [--jig PATH] [--token-file PATH] [-- CORE ARGS...]
  serve.py [--port PORT] [--background] (--socket PATH | --session ID)
  serve.py --hub [--port PORT] [--background] [--jig PATH] [--token-file PATH] [-- CORE ARGS...]

Core messages go to the browser as server-sent events on /events. Requests come
back as POSTs to /rpc. A POST to /open opens a session, starting a core for it
when no core runs it. A POST to /reload or SIGHUP reloads the proxy in-place
with the same port and token.
"""

import argparse
import fcntl
import json
import os
import queue
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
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
MAX_IMAGE_BYTES = 5 * 1024 * 1024
MAX_UPLOAD_BYTES = 15 * 1024 * 1024


class UploadError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status
        self.message = message


def _image_ext(data):
    if data.startswith(b"\x89PNG\r\n\x1a\n"):
        return ".png"
    if data.startswith(b"\xff\xd8\xff"):
        return ".jpg"
    if data.startswith((b"GIF87a", b"GIF89a")):
        return ".gif"
    if len(data) >= 12 and data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return ".webp"
    return None


def _convertible_image_ext(data):
    if data.startswith((b"II*\x00", b"MM\x00*")):
        return ".tiff"
    if data.startswith(b"BM"):
        return ".bmp"
    if len(data) >= 12 and data[4:8] == b"ftyp" and data[8:12] in (
        b"heic", b"heix", b"hevc", b"hevx", b"mif1", b"msf1", b"avif", b"avis",
    ):
        return ".heic"
    return None


def _upload_dir():
    directory = os.path.join(tempfile.gettempdir(), f"jig-web-{os.getuid()}")
    os.makedirs(directory, mode=0o700, exist_ok=True)
    try:
        os.chmod(directory, 0o700)
    except OSError:
        pass
    return directory


def _write_private_file(directory, ext, data):
    stamp = time.strftime("%Y%m%dT%H%M%S")
    name = f"image-{stamp}-{secrets.token_hex(4)}{ext}"
    path = os.path.join(directory, name)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
    except BaseException:
        try:
            os.unlink(path)
        except OSError:
            pass
        raise
    return path


def _save_uploaded_image(data):
    if not data:
        raise UploadError(400, "empty upload")
    ext = _image_ext(data)
    if ext is not None:
        if len(data) > MAX_IMAGE_BYTES:
            raise UploadError(413, "image exceeds 5 MB limit")
        directory = _upload_dir()
        path = _write_private_file(directory, ext, data)
        return path, len(data)

    raw_ext = _convertible_image_ext(data)
    if raw_ext is None or sys.platform != "darwin" or not shutil.which("sips"):
        raise UploadError(415, "unsupported image type")

    directory = _upload_dir()
    src_path = _write_private_file(directory, raw_ext, data)
    try:
        for fmt, out_ext, extra in (
            ("png", ".png", ()),
            ("jpeg", ".jpg", ("-s", "formatOptions", "85")),
        ):
            stamp = time.strftime("%Y%m%dT%H%M%S")
            out_path = os.path.join(directory, f"image-{stamp}-{secrets.token_hex(4)}{out_ext}")
            proc = subprocess.run(
                ["sips", "-s", "format", fmt, *extra, src_path, "--out", out_path],
                capture_output=True,
                timeout=15,
            )
            if proc.returncode != 0 or not os.path.isfile(out_path):
                if os.path.exists(out_path):
                    os.unlink(out_path)
                continue
            os.chmod(out_path, 0o600)
            size = os.path.getsize(out_path)
            if size <= MAX_IMAGE_BYTES:
                return out_path, size
            os.unlink(out_path)
        raise UploadError(413, "image exceeds 5 MB limit")
    finally:
        try:
            os.unlink(src_path)
        except OSError:
            pass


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


class SpawnedCore:
    """A core that the proxy starts. The proxy keeps its standard input open,
    so the core runs while the proxy runs or a UI is connected."""

    def __init__(self, argv, cwd=None):
        self.process = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, cwd=cwd)
        self.id = None
        self.lock = threading.Lock()
        self.next_id = 1
        self.waiting = {}
        self.ended = threading.Event()
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for raw in self.process.stdout:
            try:
                message = json.loads(raw)
            except ValueError:
                continue
            if not isinstance(message, dict) or "method" in message:
                continue
            with self.lock:
                slot = self.waiting.pop(message.get("id"), None)
            if slot:
                slot[1] = message
                slot[0].set()
        self.ended.set()
        with self.lock:
            slots, self.waiting = list(self.waiting.values()), {}
        for slot in slots:
            slot[0].set()

    def status(self, timeout):
        slot = [threading.Event(), None]
        with self.lock:
            id = self.next_id
            self.next_id += 1
            self.waiting[id] = slot
        try:
            self.process.stdin.write((json.dumps({"id": id, "method": "status"}) + "\n").encode())
            self.process.stdin.flush()
        except (BrokenPipeError, ValueError):
            return None
        slot[0].wait(timeout)
        with self.lock:
            self.waiting.pop(id, None)
        result = (slot[1] or {}).get("result")
        return result if isinstance(result, dict) else None

    def socket_path(self, timeout=10.0):
        """The path of the core's socket once it accepts connections."""
        deadline = time.monotonic() + timeout
        while not self.ended.is_set() and time.monotonic() < deadline:
            info = self.status(timeout=1.0)
            if info and info.get("id"):
                path = os.path.join(_runtime_parent(), info["id"], "sock")
                if _socket_accepts(path):
                    self.id = info["id"]
                    return path
            self.ended.wait(0.05)
        raise OSError("the core's socket is not available")

    def settle(self):
        """After a socket closes: "end" once the core ended, or "restart"
        once a new core accepts connections."""
        try:
            self.socket_path()
            return "restart"
        except OSError:
            return "end"

    def close(self):
        if self.process.poll() is None:
            self.process.stdin.close()
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.terminate()
        return self.process.wait()


class LiveCore:
    """A core that another process started, found by its socket's path."""

    def __init__(self, path):
        self.path = path

    def socket_path(self):
        return self.path

    def settle(self, timeout=2.0):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if _socket_accepts(self.path):
                return "restart"
            time.sleep(0.1)
        return "end"

    def alive(self):
        if not os.path.exists(self.path):
            return False
        pid_path = os.path.join(os.path.dirname(self.path), "pid")
        try:
            with open(pid_path, "r", encoding="utf-8") as f:
                pid = int(f.read().strip())
            if pid > 0:
                os.kill(pid, 0)
                return True
        except (OSError, ValueError):
            pass
        return _socket_accepts(self.path)


class Cores:
    """The cores that browser tabs use: the first core, the cores the proxy
    starts, and live cores of other processes."""

    def __init__(self, jig, core_args):
        self.jig = jig
        self.base_args = _without_session(core_args)
        self.lock = threading.Lock()
        self.open_lock = threading.Lock()
        self.started = []
        self.first = None
        self.changed = threading.Event()

    def start(self, args, cwd=None):
        core = SpawnedCore([self.jig, "serve", "--stdio", *args], cwd)
        try:
            core.socket_path()
        except OSError:
            core.close()
            raise
        with self.lock:
            self.started.append(core)
        threading.Thread(target=self._watch, args=(core,), daemon=True).start()
        return core

    def _watch(self, core):
        core.ended.wait()
        self.changed.set()

    def running(self):
        with self.lock:
            return any(not core.ended.is_set() for core in self.started)

    def find(self, sid):
        with self.lock:
            for core in self.started:
                if core.id == sid and not core.ended.is_set():
                    return core
        return None

    def target(self, sid):
        """The core for a session id, or the first core without one."""
        if not sid:
            return self.first
        return self.find(sid) or LiveCore(os.path.join(_runtime_parent(), sid, "sock"))

    def open(self, sid):
        """Makes sure a core runs the session and returns its id. "new" starts
        a new session. Returns None in hub mode when no live session exists.
        Raises LookupError for an unknown session."""
        with self.open_lock:
            if not sid:
                if self.first is None:
                    live = next((e for e in list_sessions(show_all=True) if e["live"] is not None), None)
                    return live["id"] if live else None
                if isinstance(self.first, SpawnedCore):
                    self.first.socket_path()
                    return self.first.id
                info = _probe_socket(self.first.path)
                if not info or not info.get("id"):
                    raise OSError("the core's socket is not available")
                return info["id"]
            if sid == "new":
                return self.start(self.base_args).id
            if not _valid_session_id(sid):
                raise LookupError(sid)
            if self.find(sid) or _socket_accepts(os.path.join(_runtime_parent(), sid, "sock")):
                return sid
            entry = next((e for e in list_sessions(show_all=True) if e["id"] == sid), None)
            if entry is None or entry["older_core"]:
                raise LookupError(sid)
            return self.start([*self.base_args, "--session", sid], entry["cwd"] or None).id

    def close(self):
        with self.lock:
            started = list(self.started)
        codes = [core.close() for core in started]
        return codes[0] if codes else 0


def _without_session(args):
    out = []
    skip = False
    for arg in args:
        if skip:
            skip = False
        elif arg == "--session":
            skip = True
        elif arg not in ("--continue", "-c"):
            out.append(arg)
    return out


def _valid_session_id(sid):
    return bool(sid) and "/" not in sid and sid not in (".", "..")


class SocketClient:
    def __init__(self, sock, core):
        self.token = secrets.token_hex(8)
        self.sock = sock
        self.core = core
        self.queue = queue.Queue()
        self.write_lock = threading.Lock()
        self.closed = False
        self.close_timer = None

    def put(self, event, data):
        self.queue.put((event, data))

    def send(self, request):
        line = (json.dumps(request) + "\n").encode()
        with self.write_lock:
            self.sock.sendall(line)

    def close_socket(self):
        try:
            self.sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        try:
            self.sock.close()
        except OSError:
            pass


class SocketBridge:
    """Serves each browser connection as a separate UI on a core's socket."""

    def __init__(self, disconnect_grace=2.0):
        self.disconnect_grace = disconnect_grace
        self.lock = threading.Lock()
        self.clients = {}
        self.pending_close = set()
        self.stopping = threading.Event()

    def connect(self, core):
        """Connects a new UI to `core`, which has `socket_path()` and
        `settle()`. `settle` says what a closed socket means: "end" when the
        core ended, "restart" when a new core listens."""
        path = core.socket_path()
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            sock.connect(path)
        except OSError:
            sock.close()
            raise
        client = SocketClient(sock, core)
        with self.lock:
            if self.stopping.is_set():
                client.closed = True
                client.close_socket()
                raise OSError("bridge is stopping")
            self.clients[client.token] = client
        threading.Thread(target=self._read, args=(client,), daemon=True).start()
        return client

    def disconnect(self, client):
        with self.lock:
            self.clients.pop(client.token, None)
            if client.closed:
                return
            client.closed = True
            if self.stopping.is_set() or self.disconnect_grace <= 0:
                immediate = True
            else:
                immediate = False
                self.pending_close.add(client)
                timer = threading.Timer(self.disconnect_grace, self._finish_close, args=(client,))
                timer.daemon = True
                client.close_timer = timer
                timer.start()
        if immediate:
            client.close_socket()

    def _finish_close(self, client):
        with self.lock:
            self.pending_close.discard(client)
        client.close_socket()

    def send(self, token, request):
        with self.lock:
            client = self.clients.get(token)
        if client is None:
            return False
        try:
            client.send(request)
            return True
        except OSError:
            return False

    def _read(self, client):
        try:
            with client.sock.makefile("rb") as stream:
                for raw in stream:
                    line = raw.decode("utf-8", errors="replace").rstrip("\n")
                    if line:
                        client.put("message", line)
        except OSError:
            pass
        with self.lock:
            expected = client.closed or self.stopping.is_set()
        if not expected:
            # After a restart the browser reconnects and attaches to the new core.
            if client.core.settle() == "end":
                client.put("end", "{}")
            client.put("close", None)

    def has_clients(self):
        with self.lock:
            return bool(self.clients)

    def notify_reload(self, timeout=0.25):
        self.stopping.set()
        with self.lock:
            active = list(self.clients.values())
        for client in active:
            client.put("reload", "{}")
            client.put("close", None)
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline and self.has_clients():
            time.sleep(0.01)

    def close_all(self):
        self.stopping.set()
        with self.lock:
            to_close = list(self.clients.values()) + list(self.pending_close)
            self.clients.clear()
            self.pending_close.clear()
            for client in to_close:
                client.closed = True
        for client in to_close:
            if client.close_timer is not None:
                client.close_timer.cancel()
            client.put("close", None)
            client.close_socket()


def handler(bridge, cores, token, port, on_reload=None):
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
                return self.events(query)
            if path == "/sessions":
                show_all = query.get("all", ["0"])[0] in ("1", "true")
                cwd = query.get("cwd", [""])[0]
                body = json.dumps(list_sessions(show_all=show_all, cwd=cwd)).encode()
                return self.reply(200, body, "application/json; charset=utf-8")
            if path == "/status":
                body = json.dumps(live_status()).encode()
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
            if path == "/upload":
                return self.upload()
            if path == "/reload":
                if on_reload is not None:
                    on_reload()
                return self.reply(204, b"")
            if path not in ("/rpc", "/open"):
                return self.reply(404, b"not found\n")
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            try:
                request = json.loads(body)
            except ValueError:
                return self.reply(400, b"invalid JSON\n")
            if path == "/open":
                return self.open(request)
            if not isinstance(request, dict) or "method" not in request:
                return self.reply(400, b"not a request\n")
            if not bridge.send(query.get("client", [""])[0], request):
                return self.reply(409, b"unknown client\n")
            self.reply(204, b"")

        def upload(self):
            try:
                length = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                return self.reply(400, b"invalid content length\n")
            if length <= 0:
                return self.reply(400, b"empty upload\n")
            if length > MAX_UPLOAD_BYTES:
                return self.reply(413, b"upload too large\n")
            data = self.rfile.read(length)
            try:
                saved_path, size = _save_uploaded_image(data)
            except UploadError as err:
                return self.reply(err.status, f"{err.message}\n".encode())
            except (OSError, subprocess.SubprocessError):
                return self.reply(500, b"failed to save image\n")
            body = json.dumps({"path": saved_path, "bytes": size}).encode()
            self.reply(200, body, "application/json; charset=utf-8")

        def open(self, request):
            sid = request.get("session") if isinstance(request, dict) else None
            if sid is not None and not isinstance(sid, str):
                return self.reply(400, b"invalid session\n")
            try:
                sid = cores.open(sid)
            except LookupError:
                return self.reply(404, b"unknown session\n")
            except OSError:
                return self.reply(503, b"core unavailable\n")
            self.reply(200, json.dumps({"session": sid}).encode(), "application/json; charset=utf-8")

        def events(self, query):
            sid = query.get("session", [""])[0]
            if sid and not _valid_session_id(sid):
                return self.reply(404, b"unknown session\n")
            target = cores.target(sid)
            if target is None:
                return self.reply(404, b"no active session\n")
            try:
                client = bridge.connect(target)
            except OSError:
                return self.reply(503, b"core unavailable\n")
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.close_connection = True
            self.wfile.write(b"retry: 500\n\n")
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


def _daemonize():
    pid = os.fork()
    if pid > 0:
        os._exit(0)
    os.setsid()
    devnull = os.open(os.devnull, os.O_RDWR)
    try:
        for fd in (0, 1, 2):
            os.dup2(devnull, fd)
    finally:
        if devnull > 2:
            os.close(devnull)


def _socket_accepts(sock_path):
    if not os.path.exists(sock_path):
        return False
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(0.5)
    try:
        s.connect(sock_path)
        return True
    except OSError:
        return False
    finally:
        s.close()


def _resolve_socket_arg(sock_arg, session_arg):
    if sock_arg and session_arg:
        sys.exit("serve.py: pass at most one of --socket and --session")
    if session_arg:
        if not session_arg or "/" in session_arg or session_arg in (".", ".."):
            sys.exit(f"serve.py: invalid session id: {session_arg}")
        return os.path.join(_runtime_parent(), session_arg, "sock")
    return sock_arg


def _load_token(token_file):
    if token_file:
        try:
            with open(token_file, "r", encoding="utf-8") as f:
                existing = f.read().strip()
            if existing:
                return existing
        except FileNotFoundError:
            pass
        token = secrets.token_urlsafe(16)
        parent = os.path.dirname(os.path.abspath(token_file))
        if parent:
            os.makedirs(parent, mode=0o700, exist_ok=True)
        try:
            fd = os.open(token_file, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write(token + "\n")
            return token
        except FileExistsError:
            with open(token_file, "r", encoding="utf-8") as f:
                existing = f.read().strip()
            if existing:
                return existing
        return token
    env_token = os.environ.get("JIG_WEB_TOKEN", "").strip()
    if env_token:
        return env_token
    return secrets.token_urlsafe(16)


def _reload_argv(argv, port):
    out = [argv[0]]
    i = 1
    saw_port = False
    while i < len(argv):
        arg = argv[i]
        if arg == "--":
            if not saw_port:
                out.extend(["--port", str(port)])
                saw_port = True
            out.extend(argv[i:])
            return out
        if arg == "--background":
            i += 1
            continue
        if arg == "--port":
            out.extend(["--port", str(port)])
            saw_port = True
            i += 2
            continue
        if arg.startswith("--port="):
            out.extend(["--port", str(port)])
            saw_port = True
            i += 1
            continue
        out.append(arg)
        i += 1
    if not saw_port:
        out.extend(["--port", str(port)])
    return out


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--port", type=int, default=7419)
    parser.add_argument("--jig", default=os.environ.get("JIG") or default_jig())
    parser.add_argument("--socket", help="Attach to an existing core Unix socket instead of starting a core.")
    parser.add_argument("--session", help="Attach to the live core for this session id.")
    parser.add_argument("--hub", action="store_true", help="Stay running across all sessions without starting an initial core.")
    parser.add_argument("--token-file", help="Read or create the auth token in this private file.")
    parser.add_argument("--background", action="store_true", help="Print the URL and fork the proxy into the background.")
    parser.add_argument("core_args", nargs="*")
    args = parser.parse_args()

    sock_path = _resolve_socket_arg(args.socket, args.session)
    if args.hub and sock_path:
        sys.exit("serve.py: --hub cannot be used with --socket or --session")
    if sock_path and args.core_args:
        sys.exit("serve.py: core arguments cannot be used with --socket or --session")
    if args.background and not (sock_path or args.hub):
        sys.exit("serve.py: --background requires --socket, --session, or --hub")
    if sock_path and not _socket_accepts(sock_path):
        sys.exit(f"serve.py: cannot connect to core socket {sock_path}")

    token = _load_token(args.token_file)
    server = ThreadingHTTPServer(("127.0.0.1", args.port), None)
    port = server.server_address[1]
    server.daemon_threads = True

    if args.background:
        print(f"http://127.0.0.1:{port}/?token={token}", flush=True)
        _daemonize()

    cores = Cores(args.jig, args.core_args)
    if sock_path:
        cores.first = LiveCore(sock_path)
    elif not args.hub:
        try:
            cores.first = cores.start(args.core_args)
        except OSError as err:
            sys.exit(f"serve.py: {err}")
    bridge = SocketBridge()
    stop = threading.Event()
    reload_requested = threading.Event()

    def on_term(*_):
        stop.set()
        cores.changed.set()

    def on_reload(*_):
        reload_requested.set()
        stop.set()
        cores.changed.set()

    server.RequestHandlerClass = handler(bridge, cores, token, port, on_reload=on_reload)
    if not args.background:
        print(f"http://127.0.0.1:{port}/?token={token}", flush=True)

    signal.signal(signal.SIGTERM, on_term)
    if hasattr(signal, "SIGHUP"):
        signal.signal(signal.SIGHUP, on_reload)
    threading.Thread(target=watch, args=(cores, bridge, stop, server.shutdown), daemon=True).start()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        if reload_requested.is_set():
            bridge.notify_reload()
        bridge.close_all()
        server.server_close()
    code = cores.close()
    if reload_requested.is_set():
        os.environ["JIG_WEB_TOKEN"] = token
        exec_argv = _reload_argv(sys.argv, port)
        os.execv(sys.executable, [sys.executable, *exec_argv])
    if not (sock_path or args.hub):
        sys.exit(code)


def watch(cores, bridge, stop, shutdown):
    """Shuts the server down on SIGTERM/reload, or when no core that the proxy
    started runs and no tab uses the first core of another process."""
    while not bridge.stopping.is_set():
        cores.changed.wait(timeout=0.5)
        cores.changed.clear()
        if stop.is_set():
            break
        if cores.first is None or cores.running():
            continue
        first = cores.first
        if isinstance(first, SpawnedCore) or (not bridge.has_clients() and not first.alive()):
            break
    shutdown()


def default_jig():
    built = os.path.join(HERE, "..", "..", "zig-out", "bin", "jig")
    return built if os.path.exists(built) else "jig"


def _sessions_root():
    state = os.environ.get("XDG_STATE_HOME")
    if state:
        return os.path.join(state, "jig", "sessions")
    home = os.environ.get("HOME")
    return os.path.join(home, ".local", "state", "jig", "sessions") if home else None


def _runtime_parent_for(env):
    if sys.platform == "darwin":
        base = env.get("TMPDIR") or "/tmp"
        real = os.path.realpath(base)
        name = f"jig-{os.getuid()}" if real in ("/tmp", "/private/tmp") else "jig"
        return os.path.join(real, name)
    xdg = env.get("XDG_RUNTIME_DIR")
    if xdg:
        return os.path.join(xdg.rstrip("/") or "/", "jig")
    return os.path.join("/tmp", f"jig-{os.getuid()}")


def _runtime_parent():
    return _runtime_parent_for(os.environ)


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
        "activity": None,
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


def _live_state(status):
    """The state of a live session and its activity text, from its status."""
    if not isinstance(status, dict):
        return "idle", None
    activity = (status.get("activity") or {}).get("text")
    if status.get("blocked"):
        return "blocked", activity
    if status.get("run"):
        return "working", activity
    if status.get("failure"):
        return "error", status["failure"]
    return "idle", None


def _live_cores():
    """Yields the session info of each live core in the runtime directory."""
    parent = _runtime_parent()
    if not os.path.isdir(parent):
        return
    try:
        subs = list(os.scandir(parent))
    except OSError:
        return
    for sub in subs:
        if not sub.is_dir():
            continue
        sock_path = os.path.join(sub.path, "sock")
        if not os.path.exists(sock_path):
            continue
        info = _probe_socket(sock_path)
        if info and info.get("id"):
            yield info


def live_status():
    """The state and activity of each live session, by session id."""
    result = {}
    for info in _live_cores():
        state, activity = _live_state(info.get("status"))
        result[info["id"]] = {"state": state, "activity": activity}
    return result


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

    now_ms = int(time.time() * 1000)
    for info in _live_cores():
        sid = info["id"]
        live, activity = _live_state(info.get("status"))
        if sid in entries:
            entries[sid]["live"] = live
            entries[sid]["activity"] = activity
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
                "activity": activity,
                "older_core": False,
            }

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
