"""Loopback-only smart HTTP transport for the Git sync self-test."""

import os
import subprocess
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit


class GitHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.serve_git()

    def do_POST(self):
        self.serve_git()

    def serve_git(self):
        if self.headers.get("Transfer-Encoding") == "chunked":
            chunks = []
            while size := int(self.rfile.readline(), 16):
                chunks.append(self.rfile.read(size))
                self.rfile.readline()
            self.rfile.readline()
            body = b"".join(chunks)
        else:
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))

        target = urlsplit(self.path)
        env = dict(
            os.environ,
            GIT_PROJECT_ROOT=sys.argv[1],
            GIT_HTTP_EXPORT_ALL="1",
            REQUEST_METHOD=self.command,
            PATH_INFO=target.path,
            QUERY_STRING=target.query,
            CONTENT_TYPE=self.headers.get("Content-Type", ""),
            CONTENT_LENGTH=str(len(body)),
        )
        result = subprocess.run(
            ["/usr/bin/git", "http-backend"], input=body, stdout=subprocess.PIPE, env=env
        )
        headers, _, payload = result.stdout.partition(b"\r\n\r\n")
        status = 200
        fields = []
        for line in headers.decode("ascii").splitlines():
            key, _, value = line.partition(": ")
            if key.lower() == "status":
                status = int(value.split()[0])
            else:
                fields.append((key, value))
        self.send_response(status if result.returncode == 0 else 500)
        for key, value in fields:
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(payload)


with ThreadingHTTPServer(("127.0.0.1", 0), GitHandler) as server:
    print(server.server_port, flush=True)
    server.serve_forever()
