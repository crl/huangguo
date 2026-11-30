#!/usr/bin/env python3
"""Loopback-only deterministic HTTP fixtures for the independent Swift tests."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DATA = b"abcdefghijklmnopqrstuvwxyz"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def do_GET(self):
        path = self.path
        status, body, headers = 200, DATA, {"Content-Length": str(len(DATA)), "ETag": '"v1"'}
        if path.startswith("/manager/"):
            scenario = path.split("/")[2]
            requested = self.headers.get("Range")
            if scenario == "network":
                status, body, headers = 503, b"", {"Content-Length": "0"}
            elif scenario.startswith("short200") and requested is None:
                status, body, headers = 200, DATA[:10], {"Content-Length": "10", "ETag": '"v1"'}
            elif scenario == "alternate":
                status, body, headers = 200, b"transcoded-content", {"Content-Length": "18"}
            elif scenario == "alternate-fail":
                status, body, headers = 503, b"", {"Content-Length": "0"}
            elif requested is None:
                status, body = 206, DATA[:10]
                headers = {"Content-Range": "bytes 0-9/26", "Content-Length": "10", "ETag": '"v1"'}
                if scenario == "no-validator":
                    del headers["ETag"]
            elif requested in ("bytes=10-", "bytes=10-10") and (self.headers.get("If-Range") == '"v1"' or scenario == "no-validator"):
                status, body, headers = 416, b"", {"Content-Length": "0"}
                if scenario in ("boundary", "short200-boundary"):
                    headers["Content-Range"] = "bytes */10"
                elif scenario in ("total", "short200-total"):
                    headers["Content-Range"] = "bytes */26"
            else:
                self.send_error(400)
                return
        elif path == "/redirect":
            status, body, headers = 302, b"", {"Location": "/validator", "Content-Length": "0"}
        elif path in ("/resume", "/short", "/wrong-start", "/missing-range", "/bad-length", "/validator", "/changed-validator"):
            if self.headers.get("Range") != "bytes=5-":
                self.send_error(400)
                return
            if path == "/validator" and self.headers.get("If-Range") != '"v1"':
                self.send_error(400)
                return
            status, body = 206, DATA[5:]
            headers = {"Content-Range": "bytes 5-25/26", "Content-Length": "21", "ETag": '"v1"'}
            if path == "/short":
                body = DATA[5:10]
                headers.update({"Content-Range": "bytes 5-9/26", "Content-Length": "5"})
            elif path == "/wrong-start":
                headers["Content-Range"] = "bytes 4-24/26"
            elif path == "/missing-range":
                del headers["Content-Range"]
            elif path == "/bad-length":
                headers["Content-Range"] = "bytes 5-24/26"
            elif path == "/changed-validator":
                headers["ETag"] = '"v2"'
        elif path == "/416":
            status, body, headers = 416, b"", {"Content-Range": "bytes */26", "Content-Length": "0"}
        elif path == "/unknown":
            body, headers = DATA, {"Connection": "close"}
            self.close_connection = True
        self.send_response(status)
        for key, value in headers.items():
            self.send_header(key, value)
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
print(server.server_address[1], flush=True)
server.serve_forever()
