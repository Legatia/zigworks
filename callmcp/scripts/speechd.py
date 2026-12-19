"""A stand-in for the two speech services callmcp talks to, in the shapes of
the OpenAI API reference. It has no voice and recognises no speech: text
becomes the tone code of tonecode.py and the tone code becomes text again, so
that a test of a whole call knows what was said.

  python3 speechd.py [--port N] [--key KEY]

  POST /v1/audio/speech          {"model", "input", "voice", "response_format": "wav"}
                                 answers a WAV file, 24000 samples a second
  POST /v1/audio/transcriptions  multipart/form-data with "file" (a WAV file) and "model"
                                 answers {"text": "..."}

Binds 127.0.0.1 only and prints "PORT N" first, then TTS "text" for every
sentence it made into sound and STT "text" for every one it read back; with
"(cut)" after it when the sound stopped before its end. With --key, a request
without "Authorization: Bearer KEY" is answered 401 and printed as NOKEY.
"""
import argparse, json, socketserver, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import tonecode


class QuickThreadingHTTPServer(ThreadingHTTPServer):
    """ThreadingHTTPServer without its look-up of the host's name (socket.getfqdn in
    server_bind), which can take many seconds on a CI machine."""
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


ap = argparse.ArgumentParser(description="Stand-in speech services for callmcp.")
ap.add_argument("--port", type=int, default=0)
ap.add_argument("--key")
args = ap.parse_args()

TTS_RATE = 24000


def say(*parts):
    print(*parts, flush=True)


def form(content_type, raw):
    """The parts of a multipart form: name -> bytes."""
    if "boundary=" not in content_type:
        return {}
    mark = b"--" + content_type.split("boundary=", 1)[1].strip().strip('"').encode()
    parts = {}
    for piece in raw.split(mark)[1:]:
        if piece.startswith(b"--"):
            break
        head, _, body = piece.partition(b"\r\n\r\n")
        name = head.split(b'name="', 1)[1].split(b'"', 1)[0].decode() if b'name="' in head else ""
        parts[name] = body[:-2] if body.endswith(b"\r\n") else body
    return parts


class Speech(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a): pass

    def answer(self, code, raw, kind="application/json"):
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def no(self, code, why):
        self.answer(code, json.dumps({"error": {"message": why}}).encode())

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if args.key and self.headers.get("Authorization") != "Bearer " + args.key:
            say("NOKEY", self.path)
            return self.no(401, "no key, or not the right one")
        if self.path == "/v1/audio/speech":
            try:
                body = json.loads(raw)
            except ValueError:
                return self.no(400, "not JSON")
            if not all(isinstance(body.get(k), str) and body[k] for k in ("model", "input", "voice")):
                return self.no(400, "model, input and voice are needed")
            if body.get("response_format") != "wav":
                return self.no(400, "this stand-in only makes wav")
            say("TTS", json.dumps(body["input"]))
            return self.answer(200, tonecode.wav(tonecode.encode(body["input"], TTS_RATE), TTS_RATE), "application/octet-stream")
        if self.path == "/v1/audio/transcriptions":
            parts = form(self.headers.get("Content-Type", ""), raw)
            if not parts.get("model") or "file" not in parts:
                return self.no(400, "file and model are needed")
            audio = tonecode.unwav(parts["file"])
            if audio is None or audio[0] != tonecode.RATE:
                return self.no(400, "not a one-channel 16-bit WAV file of 8000 samples a second")
            text, whole = tonecode.decode(audio[1])
            say("STT", json.dumps(text), "" if whole else "(cut)")
            return self.answer(200, json.dumps({"text": text}).encode())
        self.no(404, "not found")


# callmcp keeps one connection open to each of the two services: both are served at once
srv = QuickThreadingHTTPServer(("127.0.0.1", args.port), Speech)
srv.daemon_threads = True
say("PORT", srv.server_address[1])
try:
    srv.serve_forever()
except KeyboardInterrupt:
    sys.exit(0)
