#!/usr/bin/env python3
"""
Lightweight HTTP server that serves the dashboard and the raw log
files as JSON for the auto-refresh AJAX calls.
"""

import http.server
import json
import os
import socketserver
import threading

PORT = 8080
DATA_DIR = "/app/data"
TEMPLATE_DIR = "/app/templates"

INSERT_LOG = os.path.join(DATA_DIR, "inserts.log")
STREAM_LOG = os.path.join(DATA_DIR, "stream.log")
STATUS_LOG = os.path.join(DATA_DIR, "inserter_status.log")


def read_tail(filepath, max_lines=200):
    """Read the last `max_lines` lines of a file, return (total, lines)."""
    try:
        with open(filepath, "r") as f:
            all_lines = f.readlines()
        total = max(len(all_lines) - 1, 0)   # exclude header
        tail = all_lines[-max_lines:] if len(all_lines) > max_lines else all_lines
        return total, tail
    except FileNotFoundError:
        return 0, ["(waiting for data …)\n"]


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass  # suppress per-request stdout noise

    def do_GET(self):
        if self.path == "/" or self.path == "/index.html":
            self._serve_template()
        elif self.path == "/api/data":
            self._serve_data()
        else:
            self.send_error(404)

    def _serve_template(self):
        tpl = os.path.join(TEMPLATE_DIR, "index.html")
        with open(tpl, "r") as f:
            body = f.read().encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _serve_data(self):
        ins_total, ins_lines = read_tail(INSERT_LOG, 300)
        str_total, str_lines = read_tail(STREAM_LOG, 300)
        _, status_lines = read_tail(STATUS_LOG, 50)
        payload = json.dumps({
            "inserts_total": ins_total,
            "inserts": "".join(ins_lines),
            "stream_total": str_total,
            "stream": "".join(str_lines),
            "status": "".join(status_lines),
        })
        body = payload.encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def main():
    # Create empty placeholders so the dashboard doesn't 404 initially
    os.makedirs(DATA_DIR, exist_ok=True)
    for f in [INSERT_LOG, STREAM_LOG]:
        if not os.path.exists(f):
            open(f, "w").close()

    with socketserver.TCPServer(("0.0.0.0", PORT), Handler) as httpd:
        print(f"[webserver] Dashboard → http://0.0.0.0:{PORT}", flush=True)
        httpd.serve_forever()


if __name__ == "__main__":
    main()
