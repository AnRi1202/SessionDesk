"""Serve the Session Desk viewer on this Mac's loopback interface."""
import json
import mimetypes
import os
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

PORT = int(os.environ.get("SESSION_DESK_WEB_PORT", "8764"))
# Seconds without any request before the server exits. 0 keeps it running.
IDLE_EXIT = int(os.environ.get("SESSION_DESK_WEB_IDLE_EXIT", "0"))
ROOT = Path(__file__).resolve().parent
ASSETS = {"/": "index.html", "/app.js": "app.js", "/handoff.js": "handoff.js", "/style.css": "style.css",
          "/icon.png": "../SessionDesk.png"}
ACTIONS = frozenset({
    "refresh", "reset", "refreshMonitor", "question", "newThread", "selectThread",
    "openSession", "openApp", "openAlternative", "pin", "acknowledge", "addLink", "removeLink",
    "handoffChoices", "prepareHandoff", "saveHandoff", "openHandoff",
    "settings", "renameAccount", "openAccount", "grokPermission", "registerRaycast",
})


class DeskBridge:
    def __init__(self, binary):
        self.binary = binary
        self.child = None
        self.lock = threading.Lock()

    def call_raw(self, request):
        payload = json.dumps(request).encode() + b"\n"
        with self.lock:
            if self.child is None or self.child.poll() is not None:
                self.child = subprocess.Popen([self.binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
            try:
                self.child.stdin.write(payload)
                self.child.stdin.flush()
                reply = self.child.stdout.readline()
                if not reply:
                    raise OSError("Session Desk collector closed")
                return reply.rstrip(b"\r\n")
            except OSError:
                self.close()
                raise

    def call(self, request):
        raw = self.call_raw(request)
        try:
            return json.loads(raw)
        except ValueError:
            self.close()
            raise

    def close(self):
        if self.child is None:
            return
        child, self.child = self.child, None
        for handle in (child.stdin, child.stdout):
            handle.close()
        if child.poll() is None:
            child.terminate()
        try:
            child.wait(timeout=3)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def parse_request(self):
        self.server.last_request = time.monotonic()
        return super().parse_request()

    @property
    def expected_host(self):
        return f"127.0.0.1:{self.server.server_port}"

    def allowed(self):
        return self.headers.get("Host") == self.expected_host

    def api_allowed(self):
        return self.allowed() and self.headers.get("X-Session-Desk") == "1"

    def do_POST(self):
        if not self.api_allowed() or self.headers.get("Origin") != f"http://{self.expected_host}":
            self.send_error(403)
            return
        if self.path != "/api/action":
            self.send_error(404)
            return
        try:
            length = int(self.headers.get("Content-Length", 0))
            if not 0 < length <= 300000 or self.headers.get_content_type() != "application/json":
                raise ValueError()
            form = json.loads(self.rfile.read(length))
            if not isinstance(form, dict) or form.get("action") not in ACTIONS:
                raise ValueError()
            if length > 12000 and form["action"] != "saveHandoff":
                raise ValueError()
        except (OSError, TypeError, ValueError):
            self.send_error(400)
            return
        self.api(form)

    def do_GET(self):
        if not self.allowed():
            self.send_error(403)
            return
        url = urlsplit(self.path)
        if url.path.startswith("/api/"):
            if not self.api_allowed():
                self.send_error(403)
                return
            params = parse_qs(url.query)
            if url.path == "/api/sessions":
                value = params.get("query", [""])[0]
                if len(value) > 500:
                    self.send_error(400)
                    return
                hidden = params.get("hidden", [""])[0] == "1"
                self.api({"action": "state", "value": value, "hidden": hidden}, raw=True)
            elif url.path == "/api/session":
                self.api({"action": "detail", "id": params.get("id", [""])[0]})
            else:
                self.send_error(404)
        elif url.path in ASSETS:
            path = ROOT / ASSETS[url.path]
            mime = mimetypes.guess_type(path.name)[0] or "application/octet-stream"
            self.reply(path.read_bytes(), mime)
        else:
            self.send_error(404)

    def api(self, data, raw=False):
        try:
            if raw:
                body = self.server.bridge.call_raw(data)
                status = 409 if body.startswith(b'{"ok":false') else 200
                self.reply(body, "application/json", status=status)
                return
            value = self.server.bridge.call(data)
        except (OSError, ValueError):
            self.send_error(503)
            return
        status = 200
        if value.get("ok") is False:
            status = 404 if data["action"] == "detail" else 409
        self.reply(json.dumps(value, ensure_ascii=False).encode(), "application/json", status=status)

    def reply(self, body, mime, status=200):
        self.send_response(status)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy", "default-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'")
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass


if __name__ == "__main__":
    with ThreadingHTTPServer(("127.0.0.1", PORT), Handler) as server:
        server.bridge = DeskBridge(sys.argv[1])
        server.last_request = time.monotonic()
        if IDLE_EXIT > 0:
            def watch_idle():
                while time.monotonic() - server.last_request < IDLE_EXIT:
                    time.sleep(min(30, IDLE_EXIT))
                print(f"Session Desk   idle for {IDLE_EXIT}s, stopping", flush=True)
                server.shutdown()
            threading.Thread(target=watch_idle, daemon=True).start()
        print(f"Session Desk   http://127.0.0.1:{PORT}/", flush=True)
        try:
            server.serve_forever()
        finally:
            server.bridge.close()
