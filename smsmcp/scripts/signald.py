"""A stand-in for signal-cli's daemon and its JSON-RPC interface: one JSON
object per line, on 127.0.0.1 (a free port, printed) or on a socket file.
Written from signal-cli's man pages and source, never compared with
signal-cli itself. It reaches nobody: no Signal account is involved.

    signald.py [--unix PATH] [--script FILE]

It answers `version` and `send`, and any other method with "not
implemented". It prints one line for each request (ASKED method) and for
each text it was asked to send (SENT number "text"), so a test can see
exactly what was asked of it.

After a send it pushes a receipt from that number, as Signal would: a
delivery receipt, and for numbers the script lists under "read" a read
receipt after it. A number under "unregistered" is answered as not on
Signal (signal-cli's error -1), one under "untrusted" as a changed safety
number (error -4).

The script file is JSON:

    {"read": ["+48604555666"], "unregistered": [], "untrusted": [],
     "events": [{"after_ms": 300, "envelope": {...}}]}

Each event is pushed to every connection, that long after it opened, as a
`receive` notification with the envelope as given.
"""
import json, os, socketserver, sys, threading, time

script = {}
args = sys.argv[1:]
unix_path = None
while args:
    flag = args.pop(0)
    if flag == "--unix":
        unix_path = args.pop(0)
    elif flag == "--script":
        with open(args.pop(0), encoding="utf-8") as f:
            script = json.load(f)
    else:
        sys.exit("usage: signald.py [--unix PATH] [--script FILE]")

stamp = 1796292130000  # 2026-12-03T10:02:10Z, counted up for each send
stamp_lock = threading.Lock()
print_lock = threading.Lock()


def say(line):
    with print_lock:
        print(line, flush=True)


def envelope_from(number, inner):
    env = {"source": number, "sourceNumber": number, "sourceUuid": "00000000-0000-4000-8000-000000000000",
           "sourceName": "", "sourceDevice": 1, "timestamp": stamp, "serverReceivedTimestamp": stamp,
           "serverDeliveredTimestamp": stamp, "isUnidentifiedSender": True}
    env.update(inner)
    return env


class Daemon(socketserver.StreamRequestHandler):
    def setup(self):
        super().setup()
        self.write_lock = threading.Lock()
        self.open = True

    def push(self, obj):
        raw = (json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8")
        with self.write_lock:
            if not self.open:
                return
            try:
                self.wfile.write(raw)
                self.wfile.flush()
            except OSError:
                self.open = False

    def notify(self, envelope):
        self.push({"jsonrpc": "2.0", "method": "receive", "params": {"envelope": envelope}})

    def later(self, after_ms, envelope):
        t = threading.Timer(after_ms / 1000.0, self.notify, [envelope])
        t.daemon = True
        t.start()

    def handle(self):
        for ev in script.get("events", []):
            self.later(ev.get("after_ms", 0), ev["envelope"])
        for raw in self.rfile:
            line = raw.decode("utf-8", "replace").strip()
            try:
                req = json.loads(line)
            except ValueError:
                self.push({"jsonrpc": "2.0", "error": {"code": -32700, "message": "parse error", "data": None}, "id": None})
                continue
            if not isinstance(req, dict) or not isinstance(req.get("method"), str):
                self.push({"jsonrpc": "2.0", "error": {"code": -32600, "message": "method field must be set", "data": None}, "id": None})
                continue
            method, rid, params = req["method"], req.get("id"), req.get("params") or {}
            say("ASKED %s" % method)
            if method == "version":
                self.push({"jsonrpc": "2.0", "result": {"version": "0.0.0-stand-in"}, "id": rid})
            elif method == "send":
                self.send(rid, params)
            else:
                self.push({"jsonrpc": "2.0", "error": {"code": -32601, "message": "Method not implemented", "data": None}, "id": rid})
        self.open = False

    def send(self, rid, params):
        global stamp
        to, text = params.get("recipient"), params.get("message")
        # smsmcp writes to one number at a time and never to a group
        if "groupId" in params or not isinstance(to, list) or len(to) != 1 or not isinstance(text, str):
            say("BAD %s" % json.dumps(params))
            self.push({"jsonrpc": "2.0", "error": {"code": -32602, "message": "bad params", "data": None}, "id": rid})
            return
        number = to[0]
        say("SENT %s %s" % (number, json.dumps(text)))
        if number in script.get("untrusted", []):
            self.push({"jsonrpc": "2.0", "error": {"code": -4, "message": "Failed to send message due to untrusted identities", "data": None}, "id": rid})
            return
        with stamp_lock:
            stamp += 1000
            mine = stamp
        if number in script.get("unregistered", []):
            # with no recipient reached, signal-cli's source throws a user error
            self.push({"jsonrpc": "2.0", "error": {"code": -1, "message": "Failed to send message", "data": None}, "id": rid})
            return
        self.push({"jsonrpc": "2.0", "result": {"timestamp": mine, "results": [
            {"recipientAddress": {"uuid": "00000000-0000-4000-8000-000000000000", "number": number}, "type": "SUCCESS"}]}, "id": rid})
        receipt = {"when": mine, "isDelivery": True, "isRead": False, "isViewed": False, "timestamps": [mine]}
        self.later(100, envelope_from(number, {"receiptMessage": receipt}))
        if number in script.get("read", []):
            self.later(200, envelope_from(number, {"receiptMessage": dict(receipt, isDelivery=False, isRead=True)}))


class Tcp(socketserver.ThreadingMixIn, socketserver.TCPServer):
    daemon_threads = True
    allow_reuse_address = True


if unix_path:
    class Unix(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
        daemon_threads = True
    if os.path.exists(unix_path):
        os.unlink(unix_path)
    srv = Unix(unix_path, Daemon)
    say("SOCKET %s" % unix_path)
else:
    srv = Tcp(("127.0.0.1", 0), Daemon)
    say("PORT %d" % srv.server_address[1])
srv.serve_forever()
