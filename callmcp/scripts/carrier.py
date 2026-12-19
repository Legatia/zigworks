"""A stand-in for whatever will carry a call. It places no call: it plays the
other side from a script, as turns of text, and prints what it was told so
that a test can check it. The HTTP interface is its own (see src/carrier.zig);
no telephony provider speaks it.

  python3 carrier.py [--port N] [--script FILE] [--say TEXT ...]

Binds 127.0.0.1 only and prints "PORT N" first. Then one line for everything
that happens: CALL id number, SAID id "text" (what callmcp had said), HEARD id
"text" (what the script answered), SILENCE id, HUNGUP id, FAIL id, END id.

A script is a text file, one line for each time callmcp listens:

  Bistro, good morning.     the other person says this
  (silence)                 they say nothing
  (hangup)                  they hang up
  (fail)                    the carrier answers 500, once
  (next call)               what follows is for the next call

--say gives the lines of the first call without a file. When a call's lines
are used up, the other person says nothing more.
"""
import argparse, json, socketserver, sys, time
from http.server import BaseHTTPRequestHandler, HTTPServer


class QuickHTTPServer(HTTPServer):
    """HTTPServer without its look-up of the host's name (socket.getfqdn in
    server_bind), which can take many seconds on a CI machine."""
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


ap = argparse.ArgumentParser(description="A stand-in carrier for callmcp. Places no call.")
ap.add_argument("--port", type=int, default=0)
ap.add_argument("--script")
ap.add_argument("--say", action="append", default=[])
args = ap.parse_args()

SCRIPTS = [[]]
lines = list(args.say)
if args.script:
    with open(args.script, encoding="utf-8") as f:
        lines += [l.strip() for l in f]
for l in lines:
    if not l or l.startswith("#"):
        continue
    if l == "(next call)":
        SCRIPTS.append([])
    else:
        SCRIPTS[-1].append(l)

CALLS = {}  # id -> {"lines": [...], "open": bool}

def say(*parts):
    print(*parts, flush=True)

class Carrier(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def answer(self, code, body):
        raw = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)
    def do_GET(self):
        if self.path == "/":
            return self.answer(200, {"carrier": "a stand-in (scripts/carrier.py): no call is placed"})
        self.answer(404, {"message": "not found"})
    def do_POST(self):
        try:
            body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))) or b"{}")
        except ValueError:
            return self.answer(400, {"message": "not JSON"})
        parts = self.path.strip("/").split("/")
        if parts == ["calls"]:
            to, first = body.get("to"), body.get("say")
            if not isinstance(to, str) or not isinstance(first, str) or not first:
                return self.answer(400, {"message": "a call needs a number and an opening"})
            cid = "k%d" % (len(CALLS) + 1)
            CALLS[cid] = {"lines": list(SCRIPTS[len(CALLS)]) if len(CALLS) < len(SCRIPTS) else [], "open": True}
            say("CALL", cid, to)
            say("SAID", cid, json.dumps(first))
            return self.answer(201, {"id": cid})
        if len(parts) != 3 or parts[0] != "calls" or parts[1] not in CALLS:
            return self.answer(404, {"message": "not found"})
        cid, what, call = parts[1], parts[2], CALLS[parts[1]]
        if what == "end":
            if call["open"]:
                call["open"] = False
                say("END", cid)
            return self.answer(200, {"ok": True})
        if not call["open"]:
            return self.answer(410, {"ended": True})
        if what == "say":
            if not isinstance(body.get("say"), str):
                return self.answer(400, {"message": "nothing to say"})
            say("SAID", cid, json.dumps(body["say"]))
            return self.answer(200, {"ok": True})
        if what == "hear":
            if not call["lines"]:
                # the script is used up: a short pause, never the whole wait
                time.sleep(min(float(body.get("wait_ms") or 0) / 1000.0, 0.2))
                say("SILENCE", cid)
                return self.answer(200, {"heard": None})
            line = call["lines"].pop(0)
            if line == "(silence)":
                say("SILENCE", cid)
                return self.answer(200, {"heard": None})
            if line == "(hangup)":
                call["open"] = False
                say("HUNGUP", cid)
                return self.answer(410, {"ended": True})
            if line == "(fail)":
                say("FAIL", cid)
                return self.answer(500, {"message": "the stand-in was told to fail here"})
            say("HEARD", cid, json.dumps(line))
            return self.answer(200, {"heard": line})
        self.answer(404, {"message": "not found"})

srv = QuickHTTPServer(("127.0.0.1", args.port), Carrier)
say("PORT", srv.server_address[1])
try:
    srv.serve_forever()
except KeyboardInterrupt:
    sys.exit(0)
