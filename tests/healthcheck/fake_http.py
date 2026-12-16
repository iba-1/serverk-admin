#!/usr/bin/env python3
"""Fake HTTP endpoint for the k01-healthcheck bats tests.

Routes:
  /ok            200 "ok"
  /err           500
  /redir-ok      302 -> /ok;   /redir-err  302 -> /err
  (the query string is ignored for routing)
  /flaky         status code read from <dir of port-file>/flaky (default 200)
  /slow          sleeps 5 s, then 200 (used to trigger the probe timeout)
  /hc/<anything> Healthchecks.io stand-in: 200, appends "<METHOD> <path> <body>" to the log
Usage: fake_http.py <port-file> <hc-log-file>
Binds to 127.0.0.1 on a free port and writes the port to <port-file>.
"""
import os
import sys
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from socketserver import ThreadingMixIn


class ThreadingHTTPServer(ThreadingMixIn, HTTPServer):
    # http.server.ThreadingHTTPServer only exists from Python 3.7; EL8 ships 3.6.
    daemon_threads = True


class Handler(BaseHTTPRequestHandler):
    def _handle(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length).decode("utf-8", "replace") if length else ""
        if self.path.startswith("/hc/"):
            with open(HC_LOG, "a", encoding="utf-8") as fh:
                fh.write("%s %s %s\n" % (self.command, self.path, body.replace("\n", "\\n")))
            return self._reply(200, "OK")
        path = self.path.split("?", 1)[0]
        if path == "/redir-ok":
            return self._redirect("/ok")
        if path == "/redir-err":
            return self._redirect("/err")
        if path == "/ok":
            return self._reply(200, "ok")
        if path == "/err":
            return self._reply(500, "error")
        if path == "/flaky":
            try:
                with open(FLAKY_FILE) as fh:
                    code = int(fh.read().strip() or 200)
            except (OSError, ValueError):
                code = 200
            return self._reply(code, "flaky")
        if path == "/slow":
            time.sleep(5)
            return self._reply(200, "late")
        return self._reply(404, "not found")

    def _redirect(self, location):
        self.send_response(302)
        self.send_header("Location", location)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def _reply(self, code, text):
        data = text.encode()
        self.send_response(code)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        try:
            self.wfile.write(data)
        except BrokenPipeError:
            pass

    do_GET = _handle
    do_POST = _handle
    do_HEAD = _handle

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    port_file, HC_LOG = sys.argv[1], sys.argv[2]
    FLAKY_FILE = os.path.join(os.path.dirname(port_file), "flaky")
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    with open(port_file, "w") as fh:
        fh.write(str(server.server_address[1]))
    server.serve_forever()
