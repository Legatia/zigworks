#!/usr/bin/env python3
"""A stand-in model server for headrun's tests: serves the Anthropic path
(/v1/messages) and the OpenAI-compatible path (/v1/chat/completions) on
127.0.0.1, on a port the system picks.

Prints "PORT N" first. Each request gets the next line of the script file
(JSON lines):

  {"api_reply": <body>, "status": 200}

`api_reply` is sent as JSON (a string is sent as it is). Optional
"retry_after" is sent as a Retry-After header. A line {"hang": true}
accepts the request and never answers (until the client closes the
connection). When the script runs out the answer is 400. Every request body is appended to the log file, one line each.
A request whose key header (x-api-key, or Authorization: Bearer) is not
`--key` is answered 401 without taking a script line.

Run as: python3 -I standin_model.py --script FILE --log FILE --key KEY
"""
import argparse
import json
import socketserver
from http.server import BaseHTTPRequestHandler, HTTPServer
import sys

# "\n" only, also on Windows (a CR would end up in what scripts read)
sys.stdout.reconfigure(newline="\n")


class QuickHTTPServer(HTTPServer):
    """HTTPServer without its look-up of the host's name (socket.getfqdn in
    server_bind), which can take many seconds on a CI machine."""
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


ap = argparse.ArgumentParser()
ap.add_argument("--script", required=True)
ap.add_argument("--log", required=True)
ap.add_argument("--key", required=True)
args = ap.parse_args()

with open(args.script, encoding="utf-8") as f:
    SCRIPT = [json.loads(line) for line in f if line.strip()]
NEXT = [0]


class Model(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def answer(self, status, body, retry_after=None):
        data = body if isinstance(body, str) else json.dumps(body)
        data = data.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        if retry_after is not None:
            self.send_header("Retry-After", str(retry_after))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(n).decode("utf-8")
        with open(args.log, "a", encoding="utf-8") as f:
            f.write(raw.replace("\n", " ") + "\n")
        if self.path == "/v1/messages":
            ok = self.headers.get("x-api-key") == args.key and self.headers.get("anthropic-version") == "2023-06-01"
        elif self.path == "/v1/chat/completions":
            ok = self.headers.get("Authorization") == "Bearer " + args.key
        else:
            return self.answer(404, {"error": "no such path"})
        if not ok:
            return self.answer(401, {"error": "bad key"})
        if NEXT[0] >= len(SCRIPT):
            return self.answer(400, {"error": "script ran out"})
        step = SCRIPT[NEXT[0]]
        NEXT[0] += 1
        if step.get("hang"):
            try:
                while self.connection.recv(1):
                    pass
            except OSError:
                pass
            return
        self.answer(step.get("status", 200), step["api_reply"], step.get("retry_after"))


srv = QuickHTTPServer(("127.0.0.1", 0), Model)
print("PORT %d" % srv.server_address[1], flush=True)
srv.serve_forever()
