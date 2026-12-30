#!/usr/bin/env python3
"""TLS reverse proxy for a stock Hermes home.

Terminates HTTPS on the public agent port and forwards:
  /hooks*  -> IDENTYCLAW_HOOKS_PORT (default 9911)
  otherwise -> IDENTYCLAW_A2A_PORT (default 9901)

Hermes Passport A2A and signed hooks bind loopback HTTP. This process must
run as the Hermes user so it can read $HERMES_HOME/certs/privkey.pem and
reach 127.0.0.1 backends. Root is not required to listen on 8443.
"""

from __future__ import annotations

import http.client
import os
import ssl
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERMES_HOME = Path(os.environ.get("HERMES_HOME", Path.home() / ".hermes"))
CERT = Path(os.environ.get("HERMES_TLS_CERT", HERMES_HOME / "certs" / "fullchain.pem"))
KEY = Path(os.environ.get("HERMES_TLS_KEY", HERMES_HOME / "certs" / "privkey.pem"))
LISTEN_HOST = os.environ.get("HERMES_TLS_HOST", "0.0.0.0")
LISTEN_PORT = int(os.environ.get("HERMES_TLS_PORT", "8443"))
A2A_HOST = os.environ.get("HERMES_TLS_A2A_HOST", "127.0.0.1")
A2A_PORT = int(os.environ.get("IDENTYCLAW_A2A_PORT") or os.environ.get("A2A_PORT") or "9901")
HOOKS_HOST = os.environ.get("IDENTYCLAW_HOOKS_HOST", "127.0.0.1")
HOOKS_PORT = int(os.environ.get("IDENTYCLAW_HOOKS_PORT", "9911"))
HOP_BY_HOP = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
    "host",
}


def _backend(path: str) -> tuple[str, int]:
    if path.startswith("/hooks/") or path == "/hooks" or path.startswith("/hooks?"):
        return HOOKS_HOST, HOOKS_PORT
    return A2A_HOST, A2A_PORT


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args) -> None:
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

    def do_GET(self) -> None:  # noqa: N802
        self._proxy()

    def do_POST(self) -> None:  # noqa: N802
        self._proxy()

    def do_HEAD(self) -> None:  # noqa: N802
        self._proxy()

    def do_OPTIONS(self) -> None:  # noqa: N802
        self._proxy()

    def do_PUT(self) -> None:  # noqa: N802
        self._proxy()

    def do_PATCH(self) -> None:  # noqa: N802
        self._proxy()

    def do_DELETE(self) -> None:  # noqa: N802
        self._proxy()

    def _proxy(self) -> None:
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else None
        host, port = _backend(self.path)
        conn = http.client.HTTPConnection(host, port, timeout=120)
        headers = {
            k: v
            for k, v in self.headers.items()
            if k.lower() not in HOP_BY_HOP
        }
        headers["Host"] = f"{host}:{port}"
        headers["X-Forwarded-Proto"] = "https"
        headers["X-Forwarded-Host"] = self.headers.get("Host", "")
        try:
            conn.request(self.command, self.path, body=body, headers=headers)
            resp = conn.getresponse()
            payload = resp.read()
        except Exception as exc:
            self.send_error(502, f"upstream unavailable: {exc}")
            return
        finally:
            conn.close()
        self.send_response(resp.status, resp.reason)
        for key, value in resp.getheaders():
            if key.lower() in HOP_BY_HOP or key.lower() == "content-length":
                continue
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(payload)


def _load_context() -> ssl.SSLContext:
    if not CERT.is_file() or not KEY.is_file():
        raise SystemExit(f"missing TLS files: {CERT} {KEY}")
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(str(CERT), str(KEY))
    return ctx


def main() -> None:
    httpd = ThreadingHTTPServer((LISTEN_HOST, LISTEN_PORT), Handler)
    httpd.socket = _load_context().wrap_socket(httpd.socket, server_side=True)
    print(
        f"listening https://{LISTEN_HOST}:{LISTEN_PORT} "
        f"-> a2a {A2A_HOST}:{A2A_PORT} hooks {HOOKS_HOST}:{HOOKS_PORT}",
        flush=True,
    )
    httpd.serve_forever()


if __name__ == "__main__":
    main()
