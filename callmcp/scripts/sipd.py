"""A stand-in for a SIP provider and for the person called, on this machine.
It reaches no phone: it answers callmcp's INVITE itself and plays the other
side of the call from a script, as sound over RTP. The sound is the tone code
of tonecode.py, not a voice, so that a test knows what was said.

  python3 sipd.py [--port N] [--user U] [--password P] [--script FILE] [--say TEXT ...]

Binds 127.0.0.1 only (UDP) and prints "PORT N" first. Every INVITE is
challenged with digest (401) and the answer is checked with Python's own MD5.
Then one line for everything that happens, with its name for the call (k1,
k2, ...):

  CHALLENGE k1            an INVITE without credentials, answered 401
  AUTH k1 ok|bad          the credentials of the second INVITE
  SDP k1 ok|bad ...       the session it offers
  CALL k1 +38610000101    the number it asked for
  ACK k1 routed|unrouted  its ACK for the answer, with the Route it was told to use or without
  SAID k1 "text"          what callmcp said (SAID-PART when the sound stopped before its end)
  HEARD k1 "text"         what the script answered
  SILENCE k1, HUNGUP k1 (the script hung up), BYE k1 (callmcp did), CANCEL k1,
  BUSY k1, DECLINED k1, UNKNOWN k1, LOST k1, CHALLENGE-BYE k1, OPTIONS
  RTP k1 ok N             at the end of a call: N packets, all of them payload type 0 with
                          160 bytes, one source, numbered in order, 160 apart in time, from
                          the port the SDP named; or RTP k1 bad and why

A script is a text file. Lines in brackets at the start of a call say how
the call goes:

  (busy) (decline) (unknown) (no answer)    486, 603, 404, or ringing for ever
  (lost)                                    the first INVITE is not answered, as if lost
  (challenge bye)                           callmcp's BYE is asked for credentials too

After that, one line for each thing callmcp says:

  Bistro, good morning.     the other person answers this, 300 ms after callmcp finished
  (silence)                 they say nothing
  (hangup)                  they hang up
  (interrupt) Sorry?        they say this 400 ms into the next thing callmcp says
  (next call)               what follows is for the next call

--say gives the lines of the first call without a file.
"""
import argparse, hashlib, json, os, re, select, socket, struct, sys, time
import tonecode

ap = argparse.ArgumentParser(description="A stand-in SIP provider and callee for callmcp. Reaches no phone.")
ap.add_argument("--port", type=int, default=0)
ap.add_argument("--user", default="1000042")
ap.add_argument("--password", default="stand-in")
ap.add_argument("--script")
ap.add_argument("--say", action="append", default=[])
args = ap.parse_args()

REALM = "sipd"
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
HOW = ("(busy)", "(decline)", "(unknown)", "(no answer)", "(lost)", "(challenge bye)")

sip = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sip.bind(("127.0.0.1", args.port))
PORT = sip.getsockname()[1]
ROUTE = "sip:127.0.0.1:%d;lr" % PORT
CALLS = {}  # Call-ID -> Call
NONCES = set()


def say(*parts):
    print(*parts, flush=True)


def md5(text):
    return hashlib.md5(text.encode()).hexdigest()


def token():
    return os.urandom(8).hex()


class Msg:
    def __init__(self, data):
        head, _, self.body = data.partition(b"\r\n\r\n")
        rows = head.decode("utf-8", "replace").split("\r\n")
        self.start = rows[0]
        self.headers = [(n.strip(), v.strip()) for n, _, v in (r.partition(":") for r in rows[1:])]

    def get(self, name):
        return next((v for n, v in self.headers if n.lower() == name.lower()), None)

    def branch(self):
        m = re.search(r"branch=([^;,\s]+)", self.get("Via") or "")
        return m.group(1) if m else ""


def respond(msg, addr, code, reason, extra=(), body=b"", tag=None):
    out = ["SIP/2.0 %d %s" % (code, reason)]
    first = True
    for n, v in msg.headers:
        if n.lower() == "via":
            # RFC 3581: where the request really came from
            out.append("Via: " + (v.replace(";rport", ";rport=%d;received=%s" % (addr[1], addr[0])) if first else v))
            first = False
    to = msg.get("To") or ""
    if tag and "tag=" not in to:
        to += ";tag=" + tag
    out += ["From: " + (msg.get("From") or ""), "To: " + to, "Call-ID: " + (msg.get("Call-ID") or ""), "CSeq: " + (msg.get("CSeq") or "")]
    out += list(extra)
    if body:
        out.append("Content-Type: application/sdp")
    out.append("Content-Length: %d" % len(body))
    raw = ("\r\n".join(out) + "\r\n\r\n").encode() + body
    sip.sendto(raw, addr)
    return raw


def challenge():
    nonce = token()
    NONCES.add(nonce)
    return 'WWW-Authenticate: Digest realm="%s", nonce="%s", qop="auth", algorithm=MD5' % (REALM, nonce)


def signed(msg, method, uri):
    """Whether the request carries the right answer to a challenge of ours."""
    auth = msg.get("Authorization") or ""
    if not auth.startswith("Digest "):
        return False
    f = {k: q or t for k, q, t in re.findall(r'(\w+)=(?:"([^"]*)"|([^,\s]+))', auth)}
    # RFC 7616: algorithm, qop and nc are not in quotes; RFC 3261: the uri is
    if not re.search(r"\bnc=[0-9a-f]{8}\b", auth) or "qop=auth" not in auth or 'uri="' not in auth or "algorithm=MD5" not in auth:
        return False
    if f.get("username") != args.user or f.get("realm") != REALM or f.get("nonce") not in NONCES or f.get("uri") != uri:
        return False
    want = md5("%s:%s:%s:%s:auth:%s" % (md5("%s:%s:%s" % (args.user, REALM, args.password)), f["nonce"], f.get("nc"), f.get("cnonce"), md5("%s:%s" % (method, uri))))
    return f.get("response") == want


class Call:
    def __init__(self, msg, addr):
        self.name = "k%d" % (len(CALLS) + 1)
        self.script = list(SCRIPTS[len(CALLS)]) if len(CALLS) < len(SCRIPTS) else []
        self.how = set()
        while self.script and self.script[0] in HOW:
            self.how.add(self.script.pop(0))
        self.peer = addr
        self.tag = token()
        self.state = "new"  # ringing, answered, over
        self.invite = None
        self.answers = {}  # branch -> the last answer to that INVITE
        self.answer_at = None
        self.ok = None
        self.acked = False
        self.resend_at = 0
        self.bye_challenged = False
        self.rtp = None
        # the callee
        self.out = b""
        self.pending = None
        self.speak_at = None
        self.ticks = 0
        self.armed = None
        self.fired = False
        self.in_utt = False
        self.prev = []
        self.buf = []
        self.quiet = 0
        self.frames = 0
        # what arrived
        self.n = 0
        self.bad = None
        self.last = None

    def arm(self):
        if self.script and self.script[0].startswith("(interrupt)"):
            self.armed = self.script.pop(0)[len("(interrupt)"):].strip()

    def step(self):
        if self.script:
            line = self.script.pop(0)
            if line == "(silence)":
                say("SILENCE", self.name)
            elif line == "(hangup)":
                self.hangup()
                return
            else:
                self.pending, self.speak_at = line, self.ticks + 15
        self.arm()

    def speak(self, line):
        say("HEARD", self.name, json.dumps(line))
        self.out = tonecode.to_ulaw(tonecode.encode(line))

    def answer(self):
        self.answer_at = None
        self.rtp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.rtp.bind(("127.0.0.1", 0))
        self.rtp.setblocking(False)
        port = self.rtp.getsockname()[1]
        sdp = "v=0\r\no=sipd 1 1 IN IP4 127.0.0.1\r\ns=-\r\nc=IN IP4 127.0.0.1\r\nt=0 0\r\nm=audio %d RTP/AVP 0 101\r\na=rtpmap:0 PCMU/8000\r\na=rtpmap:101 telephone-event/8000\r\na=fmtp:101 0-15\r\na=ptime:20\r\n" % port
        self.ok = respond(self.invite, self.peer, 200, "OK", ["Record-Route: <%s>" % ROUTE, "Contact: <sip:callee@127.0.0.1:%d>" % PORT], sdp.encode(), self.tag)
        self.answers[self.invite.branch()] = self.ok
        self.state = "answered"
        self.resend_at = time.monotonic() + 0.5
        self.next_send = time.monotonic()
        self.seq, self.stamp, self.ssrc = struct.unpack(">HII", os.urandom(10))
        self.arm()

    def tick(self, now):
        while self.state == "answered" and now >= self.next_send:
            self.next_send += 0.02
            self.ticks += 1
            if self.speak_at is not None and self.ticks >= self.speak_at:
                self.speak_at = None
                self.speak(self.pending)
            frame, self.out = self.out[:160], self.out[160:]
            frame += b"\xff" * (160 - len(frame))
            self.rtp.sendto(struct.pack(">BBHII", 0x80, 0, self.seq, self.stamp, self.ssrc) + frame, self.remote)
            self.seq = (self.seq + 1) & 0xFFFF
            self.stamp = (self.stamp + 160) & 0xFFFFFFFF
        while self.state == "answered":
            try:
                data, addr = self.rtp.recvfrom(2048)
            except (BlockingIOError, ConnectionError):
                break
            self.packet(data, addr)

    def packet(self, data, addr):
        self.n += 1
        if len(data) != 172 or data[0] != 0x80:
            self.bad = self.bad or "a packet of %d bytes starting %02x" % (len(data), data[0] if data else 0)
            return
        kind, seq, stamp, ssrc = struct.unpack(">xBHII", data[:12])
        if kind != 0:
            self.bad = self.bad or "payload type %d" % (kind & 127)
        if addr != self.remote:
            self.bad = self.bad or "from %s:%d, and the SDP said %s:%d" % (addr + self.remote)
        if self.last is not None:
            if ssrc != self.last[2]:
                self.bad = self.bad or "a second source"
            if seq != (self.last[0] + 1) & 0xFFFF:
                self.bad = self.bad or "number %d after %d" % (seq, self.last[0])
            if stamp != (self.last[1] + 160) & 0xFFFFFFFF:
                self.bad = self.bad or "timestamps not 160 apart"
        self.last = (seq, stamp, ssrc)
        self.hear([tonecode.ULAW[b] for b in data[12:]])

    def hear(self, samples):
        loud = sum(abs(s) for s in samples) / len(samples) > 500
        if not self.in_utt:
            if loud:
                self.in_utt, self.buf, self.frames, self.quiet, self.fired = True, self.prev + samples, 1, 0, False
            self.prev = samples
            return
        self.buf += samples
        self.frames += 1
        self.quiet = 0 if loud else self.quiet + 1
        if self.armed is not None and self.frames == 20:
            # talk over them
            line, self.armed, self.fired = self.armed, None, True
            self.speak(line)
        if self.quiet >= 5:
            self.in_utt = False
            self.said()

    def said(self):
        # two sentences with no pause between them arrive as one stretch of
        # sound: each is answered, but not the one that was talked over
        for i, (text, whole) in enumerate(tonecode.decode_all(self.buf)):
            say("SAID" if whole else "SAID-PART", self.name, json.dumps(text))
            if self.state != "answered":
                return
            if i == 0 and self.fired:
                self.arm()
            else:
                self.step()

    def hangup(self):
        m = re.search(r"<([^>]*)>", self.invite.get("Contact") or "")
        raw = "\r\n".join([
            "BYE %s SIP/2.0" % (m.group(1) if m else "sip:callmcp"),
            "Via: SIP/2.0/UDP 127.0.0.1:%d;branch=z9hG4bK%s" % (PORT, token()),
            "Max-Forwards: 70",
            "From: %s;tag=%s" % (self.invite.get("To"), self.tag),
            "To: %s" % self.invite.get("From"),
            "Call-ID: %s" % self.invite.get("Call-ID"),
            "CSeq: 1 BYE",
            "Content-Length: 0", "", ""])
        sip.sendto(raw.encode(), self.peer)
        say("HUNGUP", self.name)
        self.finish()

    def finish(self):
        if self.state == "answered":
            self.state = "ending"
            if self.in_utt:
                # the call ended in the middle of something callmcp said
                self.in_utt = False
                self.said()
            say("RTP", self.name, "bad: " + self.bad if self.bad else "ok %d" % self.n)
            self.rtp.close()
        self.state = "over"


def offered(body):
    """(ip, port) of the audio an INVITE offers, and what is wrong with the offer."""
    text = body.decode("utf-8", "replace")
    m = re.search(r"^m=audio (\d+) RTP/AVP ([\d ]+)\r?$", text, re.M)
    c = re.search(r"^c=IN IP4 (\d+\.\d+\.\d+\.\d+)\r?$", text, re.M)
    if not m or not c:
        return None, "no audio line or no address"
    if "0" not in m.group(2).split():
        return None, "PCMU is not offered"
    for want in ("v=0", "a=rtpmap:0 PCMU/8000", "telephone-event/8000", "a=ptime:20"):
        if want not in text:
            return (c.group(1), int(m.group(1))), "no " + want
    return (c.group(1), int(m.group(1))), None


def on_invite(msg, addr, uri):
    call = CALLS.get(msg.get("Call-ID"))
    if call is None:
        call = Call(msg, addr)
        CALLS[msg.get("Call-ID")] = call
        if "(lost)" in call.how:
            return say("LOST", call.name)
    if msg.branch() in call.answers:
        # the same INVITE again: the same answer again
        return sip.sendto(call.answers[msg.branch()], addr)
    if call.state != "new":
        return respond(msg, addr, 200, "OK", ["Contact: <sip:callee@127.0.0.1:%d>" % PORT], tag=call.tag)
    if msg.get("Authorization") is None:
        say("CHALLENGE", call.name)
        call.answers[msg.branch()] = respond(msg, addr, 401, "Unauthorized", [challenge()], tag=call.tag)
        return
    good = signed(msg, "INVITE", uri)
    say("AUTH", call.name, "ok" if good else "bad")
    if not good:
        call.answers[msg.branch()] = respond(msg, addr, 401, "Unauthorized", [challenge()], tag=call.tag)
        return
    where, wrong = offered(msg.body)
    say("SDP", call.name, "bad: " + wrong if wrong else "ok")
    m = re.match(r"sips?:([^@;]+)@", uri)
    say("CALL", call.name, m.group(1) if m else uri)
    call.invite, call.remote = msg, where
    respond(msg, addr, 100, "Trying")
    for how, code, reason, word in (("(busy)", 486, "Busy Here", "BUSY"), ("(decline)", 603, "Decline", "DECLINED"), ("(unknown)", 404, "Not Found", "UNKNOWN")):
        if how in call.how:
            say(word, call.name)
            call.answers[msg.branch()] = respond(msg, addr, code, reason, tag=call.tag)
            call.state = "over"
            return
    if where is None:
        call.answers[msg.branch()] = respond(msg, addr, 488, "Not Acceptable Here", tag=call.tag)
        call.state = "over"
        return
    call.answers[msg.branch()] = respond(msg, addr, 180, "Ringing", tag=call.tag)
    call.state = "ringing"
    if "(no answer)" not in call.how:
        call.answer_at = time.monotonic() + 0.3


def on_sip(data, addr):
    if not data.strip():
        return  # an empty line: callmcp keeping the path open
    msg = Msg(data)
    call = CALLS.get(msg.get("Call-ID"))
    if msg.start.startswith("SIP/2.0"):
        if call and "BYE" in (msg.get("CSeq") or ""):
            say("BYE-OK", call.name)
        return
    method, uri = msg.start.split(" ")[:2]
    if method == "OPTIONS":
        say("OPTIONS")
        return respond(msg, addr, 200, "OK", tag=token())
    if method == "INVITE":
        return on_invite(msg, addr, uri)
    if call is None:
        return None if method == "ACK" else respond(msg, addr, 481, "Call/Transaction Does Not Exist")
    routed = "routed" if msg.get("Route") == "<%s>" % ROUTE else "unrouted"
    if method == "ACK":
        # the ACK for 401, 486 and the like has the INVITE's own branch; the one for 200 a new one
        if call.state == "answered" and msg.branch() not in call.answers and not call.acked:
            call.acked = True
            say("ACK", call.name, routed)
    elif method == "CANCEL":
        respond(msg, addr, 200, "OK", tag=call.tag)
        if call.state == "ringing":
            say("CANCEL", call.name)
            call.answer_at = None
            call.answers[call.invite.branch()] = respond(call.invite, addr, 487, "Request Terminated", tag=call.tag)
            call.state = "over"
    elif method == "BYE":
        if "(challenge bye)" in call.how and not call.bye_challenged:
            call.bye_challenged = True
            say("CHALLENGE-BYE", call.name)
            return respond(msg, addr, 401, "Unauthorized", [challenge()])
        if call.bye_challenged:
            say("AUTH-BYE", call.name, "ok" if signed(msg, "BYE", uri) else "bad")
        respond(msg, addr, 200, "OK")
        if call.state != "over":
            say("BYE", call.name, routed)
        call.finish()
    else:
        respond(msg, addr, 501, "Not Implemented")


say("PORT", PORT)
try:
    while True:
        now = time.monotonic()
        up = [c for c in CALLS.values() if c.state == "answered"]
        wait = 0.2
        for c in up:
            wait = min(wait, max(0.0, c.next_send - now))
        for c in CALLS.values():
            if c.answer_at is not None:
                wait = min(wait, max(0.0, c.answer_at - now))
        ready, _, _ = select.select([sip] + [c.rtp for c in up], [], [], wait)
        if sip in ready:
            try:
                data, addr = sip.recvfrom(65535)
                on_sip(data, addr)
            except ConnectionError:
                pass
        now = time.monotonic()
        for c in list(CALLS.values()):
            if c.answer_at is not None and now >= c.answer_at:
                c.answer()
            if c.state == "answered":
                if not c.acked and now >= c.resend_at:
                    # no ACK yet: the answer again
                    sip.sendto(c.ok, c.peer)
                    c.resend_at = now + 0.5
                c.tick(now)
except KeyboardInterrupt:
    sys.exit(0)
