"""Loopback-only smart HTTP transport for the Git sync self-test."""

import base64
import json
import os
import ssl
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit


# Repositories named "private-*" require Basic auth jet:secret. "/old/<repo>" redirects to "/<repo>" on the
# same host; "/away/<repo>" redirects to the other server (127.0.0.1 vs localhost, a different host).
# "/__log" returns one JSON line per request so a test can see which server received an Authorization header.
# With a certificate and key as argv[2] and argv[3] the same two servers also run over TLS on other ports.
USER_PASS = "jet:secret"
log = []
log_lock = threading.Lock()
ports = {}


class GitHandler(BaseHTTPRequestHandler):
    name = ""
    scheme = "http"

    def do_GET(self):
        self.serve_git()

    def do_POST(self):
        self.serve_git()

    def reply(self, status, headers=()):
        self.send_response(status)
        for key, value in headers:
            self.send_header(key, value)
        self.send_header("Content-Length", "0")
        self.end_headers()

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
        auth = self.headers.get("Authorization")
        if target.path == "/__log":
            with log_lock:
                payload = "\n".join(json.dumps(entry) for entry in log).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        with log_lock:
            log.append({"server": self.name, "method": self.command, "path": target.path, "auth": auth is not None, "scheme": self.scheme})
        query = "?" + target.query if target.query else ""
        for prefix, base in (("/old/", ""), ("/away/", "%s://localhost:%d" % (self.scheme, ports[self.scheme + "-other"]))):
            if target.path.startswith(prefix):
                self.reply(308, [("Location", base + "/" + target.path[len(prefix):] + query)])
                return
        if os.path.basename(target.path.split(".git")[0]).startswith("private-"):
            expected = "Basic " + base64.b64encode(USER_PASS.encode()).decode()
            if auth != expected:
                self.reply(401, [("WWW-Authenticate", 'Basic realm="jet"')])
                return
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


def handlers(scheme):
    class Numeric(GitHandler):
        name = "numeric"

    class Localhost(GitHandler):
        name = "localhost"

    Numeric.scheme = Localhost.scheme = scheme
    return Numeric, Localhost


def serve(scheme, tls):
    numeric_handler, localhost_handler = handlers(scheme)
    servers = [ThreadingHTTPServer(("127.0.0.1", 0), handler) for handler in (numeric_handler, localhost_handler)]
    if tls:
        for server in servers:
            server.socket = tls.wrap_socket(server.socket, server_side=True)
    ports[scheme + "-numeric"] = servers[0].server_port
    ports[scheme + "-other"] = servers[1].server_port
    return servers


context = None
if len(sys.argv) > 3:
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(sys.argv[2], sys.argv[3])
groups = [serve("http", None)] + ([serve("https", context)] if context else [])
print(*[server.server_port for group in groups for server in group], flush=True)
for group in groups:
    for server in group:
        threading.Thread(target=server.serve_forever, daemon=True).start()
threading.Event().wait()
