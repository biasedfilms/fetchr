"""Serve original synthetic fixtures through loopback HTTP."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from email.utils import formatdate
import re
import socket
import sys
import time

root = Path(sys.argv[1])


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def do_HEAD(self):
        self.serve(head=True)

    def do_GET(self):
        self.serve(head=False)

    def serve(self, head):
        mode, _, name = self.path.split("?", 1)[0].lstrip("/").partition("/")
        if not name:
            name, mode = mode, ""
        if not re.fullmatch(r"[a-zA-Z0-9._-]+", name) or name in {".", ".."}:
            self.send_error(404)
            return
        if mode == "denied":
            self.send_error(403)
            return
        if mode == "unavailable":
            self.send_error(503)
            return
        source = root / name
        if not source.is_file():
            self.send_error(404)
            return

        total = source.stat().st_size
        supplied = self.headers.get("Range")
        match = re.fullmatch(r"bytes=(\d+)-(\d*)", supplied or "")
        if mode != "no-range" and match:
            start = int(match[1])
            end = min(total - 1, int(match[2])) if match[2] else total - 1
            if start > end or start >= total:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{total}")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
        else:
            start, end = 0, total - 1
            self.send_response(200)
        types = {".mp4": "video/mp4", ".m4a": "audio/mp4", ".mkv": "video/x-matroska", ".wav": "audio/wav",
                 ".webm": "video/webm", ".jpg": "image/jpeg", ".vtt": "text/vtt", ".m3u8": "application/vnd.apple.mpegurl"}
        self.send_header("Content-Type", types.get(source.suffix, "application/octet-stream"))
        self.send_header("Content-Length", str(end - start + 1))
        self.send_header("Last-Modified", formatdate(source.stat().st_mtime, usegmt=True))
        if mode != "no-range":
            self.send_header("Accept-Ranges", "bytes")
        self.end_headers()
        if head:
            return
        try:
            with source.open("rb") as media:
                media.seek(start)
                remaining = end - start + 1
                while remaining > 0:
                    chunk = media.read(min(4096 if mode == "slow" else 65536, remaining))
                    self.wfile.write(chunk)
                    remaining -= len(chunk)
                    if mode == "slow":
                        time.sleep(0.025)
                    if mode == "disconnect" and remaining > 0:
                        self.connection.shutdown(socket.SHUT_RDWR)
                        self.close_connection = True
                        return
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass


with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
    Path(sys.argv[2]).write_text(str(server.server_port), encoding="ascii")
    server.serve_forever()
