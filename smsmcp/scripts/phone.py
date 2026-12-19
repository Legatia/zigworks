"""A stand-in for the app "SMS Gateway for Android" in its local-server mode:
POST /message, GET /message/ID and GET /inbox with basic auth, as its documentation describes
them. Prints its port, then every text it was asked to send."""
import base64, json, socketserver, sys
from http.server import BaseHTTPRequestHandler, HTTPServer


class QuickHTTPServer(HTTPServer):
    """HTTPServer without its look-up of the host's name (socket.getfqdn in
    server_bind), which can take many seconds on a CI machine."""
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


AUTH = "Basic " + base64.b64encode(b"sms:not-a-real-password").decode()
INBOX = [
    {"id": "b2", "type": "SMS", "sender": "+48600100200", "recipient": None, "simNumber": 1,
     "contentPreview": "See you at 5", "createdAt": "2026-12-01T10:02:00.000+01:00"},
    {"id": "b1", "type": "SMS", "sender": "+48999000111", "recipient": None, "simNumber": 1,
     "contentPreview": "You have won", "createdAt": "2026-12-01T09:15:00.000+01:00"},
]

SENT = {}

class Phone(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def answer(self, code, body):
        raw = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)
    def allowed(self):
        if self.headers.get("Authorization") == AUTH: return True
        self.answer(401, {"message": "unauthorized"})
        return False
    def do_GET(self):
        if not self.allowed(): return
        if self.path.startswith("/inbox"): return self.answer(200, INBOX)
        # one spelling of the path only, as a phone would have
        if self.path.startswith("/message/") and self.path[len("/message/"):] in SENT:
            mid = self.path[len("/message/"):]
            return self.answer(200, {"id": mid, "state": "Delivered", "recipients": [{"phoneNumber": SENT[mid], "state": "Delivered"}]})
        self.answer(404, {"message": "not found"})
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))) or b"{}")
        if not self.allowed(): return
        if self.path != "/message": return self.answer(404, {"message": "not found"})
        numbers, text = body.get("phoneNumbers"), (body.get("textMessage") or {}).get("text")
        if not isinstance(numbers, list) or len(numbers) != 1 or not isinstance(text, str):
            return self.answer(400, {"message": "bad request"})
        print("SENT %s %s" % (numbers[0], json.dumps(text)), flush=True)
        if not isinstance(body.get("id"), str) or body.get("withDeliveryReport") is not True:
            return self.answer(400, {"message": "no id or no delivery report asked for"})
        SENT[body["id"]] = numbers[0]
        self.answer(202, {"id": body["id"], "state": "Pending", "recipients": [{"phoneNumber": numbers[0], "state": "Pending"}]})

srv = QuickHTTPServer(("127.0.0.1", 0), Phone)
print("PORT %d" % srv.server_address[1], flush=True)
srv.serve_forever()
