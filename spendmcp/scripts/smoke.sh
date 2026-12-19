#!/bin/sh
# spendmcp end to end, on the command line and over MCP, against
# spendmcp-standin-keygate (a stand-in for `keygate checkout`: no window, no
# card; it records its standard input to a file and answers "paid" after
# 200 ms). Everything is in a temporary state folder. Needs python3.
# Usage: smoke.sh SPENDMCP STANDIN_KEYGATE
set -u
B=$1
KG=$2
cd "$(dirname "$0")/.." || exit 1
# the stand-in keygate is run by spendmcp from wherever it was started:
# make a relative path (what zig build passes) absolute first
case "$KG" in /* | [A-Za-z]:*) ;; *) KG="$PWD/$KG" ;; esac
T=$(mktemp -d)
# native Windows binaries need C:/... paths, not MSYS's /tmp/...
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*)
	T=$(cd "$T" && pwd -W)
	KG=$(cygpath -m "$KG")
	;;
esac
cleanup() { rm -rf "$T"; }
trap cleanup EXIT
n=0
fail=0
check() {
	n=$((n + 1))
	if eval "$2"; then echo "ok $n - $1"; else
		echo "not ok $n - $1"
		fail=1
	fi
}
if ! command -v python3 >/dev/null; then
	# on a CI machine a skipped script would read as a passed one
	if [ -n "${CI:-}" ]; then
		echo "not ok - python3 is needed for these checks and was not found (CI is set)"
		exit 1
	fi
	echo "# python3 missing: skipped"
	exit 0
fi

mkdir -p "$T/state"
printf 'card = shop\nkeygate = %s\npayees = shop.example\nbudget_per_payment = 40 EUR\nbudget_per_month = 200 EUR\n' "$KG" >"$T/state/spend.ini"
export SPENDMCP_STATE="$T/state"
export STANDIN_KEYGATE_STDIN="$T/keygate-stdin.txt"

check "version" '"$B" version | grep -q "^spendmcp [0-9]"'
check "usage: exit 2" '"$B" >/dev/null 2>&1; [ $? = 2 ]'
check "a request the record doesn't have: exit 1" '! "$B" status r00000000 >/dev/null 2>"$T/none.err" && grep -q "no request r00000000" "$T/none.err"'
check "the list of an empty record" '"$B" list | grep -qx "No requests."'

cat >"$T/mcp.py" <<'EOF'
import json, os, select, stat, subprocess, sys, time

binary, root = sys.argv[1], sys.argv[2]
state = os.path.join(root, "state")
failed = False

def check(name, ok, detail=""):
    global failed
    print(("ok" if ok else "not ok") + f" - mcp: {name}" + ("" if ok else f" ({str(detail)[:600]})"))
    failed = failed or not ok

class Server:
    def __init__(self, env=None, args=()):
        e = dict(os.environ)
        e.update(env or {})
        Server.count = getattr(Server, "count", 0) + 1
        self.err = os.path.join(root, "mcp-%d.err" % Server.count)
        self.p = subprocess.Popen([binary, *args, "serve"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=open(self.err, "w"), env=e)
        self.n = 0
        self.log = open(os.path.join(root, "answers.txt"), "a")

    def rpc(self, method, params):
        self.n += 1
        self.p.stdin.write((json.dumps({"jsonrpc": "2.0", "id": self.n, "method": method, "params": params}) + "\n").encode())
        self.p.stdin.flush()
        line = self.p.stdout.readline().decode()
        self.log.write(line)
        return json.loads(line)

    def tool(self, name, args):
        r = self.rpc("tools/call", {"name": name, "arguments": args})["result"]
        text = r["content"][0]["text"]
        try:
            v = json.loads(text)
        except ValueError:
            v = None
        return r["isError"], text, v

    def answers_within(self, secs):
        return bool(select.select([self.p.stdout], [], [], secs)[0]) if os.name != "nt" else True

    def close(self, why="", secs=10):
        """Ends the server by closing its input: exit 0 within secs, nothing on stderr."""
        self.p.stdin.close()
        try:
            rc = self.p.wait(timeout=secs)
        except subprocess.TimeoutExpired:
            self.p.kill()
            rc = "still running"
        err = open(self.err).read()
        check("server %d ends cleanly%s: exit 0, nothing on stderr" % (Server.count, why), rc == 0 and err == "", (rc, err[:400]))

def cli(*args):
    r = subprocess.run([binary, *args], capture_output=True)
    open(os.path.join(root, "answers.txt"), "ab").write(r.stdout + r.stderr)
    return r.returncode, r.stdout.decode()

def wait_status(s, rid, want, secs=10):
    end = time.time() + secs
    while time.time() < end:
        st = s.tool("spend_status", {"id": rid})[2]["status"]
        if st == want:
            return st
        time.sleep(0.05)
    return st

def handover(rid, body, mode=0o600):
    d = os.path.join(state, "handover")
    os.makedirs(d, exist_ok=True)
    path = os.path.join(d, rid + ".json")
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    os.write(fd, body.encode())
    os.close(fd)
    if os.name != "nt":
        os.chmod(path, mode)
    return path

s = Server()
init = s.rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}})["result"]
check("initialize names spendmcp", init["serverInfo"]["name"] == "spendmcp", init)
s.p.stdin.write(b'{"jsonrpc":"2.0","method":"notifications/initialized"}\n')
tools = {t["name"]: t for t in s.rpc("tools/list", {})["result"]["tools"]}
check("the four tools", sorted(tools) == sorted(["spend_request", "spend_checkout", "spend_status", "spend_list"]), sorted(tools))
check("only spend_checkout asks the owner every time", [t for t in sorted(tools) if tools[t].get("_meta", {}).get("anthropic/requiresUserInteraction")] == ["spend_checkout"])
check("the handover folder is made, only the owner's", os.path.isdir(os.path.join(state, "handover")) and (os.name == "nt" or stat.S_IMODE(os.stat(os.path.join(state, "handover")).st_mode) == 0o700))

req = {"payee": "Shop", "domain": "shop.example", "amount": "42.5", "currency": "EUR", "reason": "socks", "items": ["socks, wool"]}
err, text, _ = s.tool("spend_request", dict(req, amount="0"))
check("amount 0 refused", err and "not a positive decimal" in text, text)
err, text, _ = s.tool("spend_request", dict(req, currency="XXX"))
check("currency XXX refused", err and "currency XXX" in text, text)
err, text, _ = s.tool("spend_request", dict(req, amount="12.345"))
check("12.345 EUR refused", err and "at most 2 decimals" in text, text)
err, text, _ = s.tool("spend_request", dict(req, card="4242424242424242"))
check("a card number is no field, and isn't said back", err and "no field card" in text and "4242" not in text, text)
err, text, v = s.tool("spend_request", req)
check("a request: its id and the rules it is outside", not err and v["outside"] == ["over your budget per payment"] and len(v["id"]) == 9, text)
rid = v["id"]
check("its status: waiting", s.tool("spend_status", {"id": rid})[2]["status"] == "waiting")

cookie = "smoke-cookie-value-5f1e"
hpath = handover(rid, json.dumps({"cookies": [{"name": "sid", "value": cookie, "domain": ".shop.example", "path": "/", "secure": True, "httpOnly": True, "expires": -1, "session": True, "size": 26, "priority": "Medium", "sameParty": False, "sourceScheme": "Secure", "sourcePort": 443}]}))
err, text, v = s.tool("spend_checkout", {"id": rid, "url": "https://shop.example/checkout"})
check("checkout: opened at once, one cookie handed over", not err and v == {"id": rid, "status": "opened", "cookies": 1, "outside": ["over your budget per payment"]}, text)
st = s.tool("spend_status", {"id": rid})[2]
check("status: open", st["status"] == "open" and st["card"] == "shop", st)
check("the hand-over file is deleted", not os.path.exists(hpath))
err, text, _ = s.tool("spend_checkout", {"id": rid, "url": "https://shop.example/checkout"})
check("a second checkout while one is open: refused", err and "is open" in text, text)
check("status: paid", wait_status(s, rid, "paid") == "paid")
sent = open(os.path.join(root, "keygate-stdin.txt")).read().strip().splitlines()
k = json.loads(sent[-1])
check("keygate got the request and the cookie", k["card"] == "shop" and k["payee_domain"] == "shop.example" and k["amount"] == "42.50" and k["currency"] == "EUR" and k["url"] == "https://shop.example/checkout" and k["cookies"][0]["value"] == cookie, k)
err, text, _ = s.tool("spend_checkout", {"id": rid, "url": "https://shop.example/checkout"})
check("paid: no second checkout", err and "was paid" in text, text)

# keygate refusing: recorded with its reason, and the request may be tried again
err, text, v = s.tool("spend_request", dict(req, amount="10"))
rid2 = v["id"]
check("within the rules: outside nothing", v["outside"] == [], text)
s.close()
s = Server({"STANDIN_KEYGATE_ANSWER": '{"ok":false,"why":"no [card:shop] section in keygate\'s rules"}', "STANDIN_KEYGATE_MS": "0"})
err, text, v = s.tool("spend_checkout", {"id": rid2, "url": "https://shop.example/checkout"})
check("checkout opened", not err, text)
st = s.tool("spend_status", {"id": rid2})[2]
for _ in range(100):
    if st["status"] != "open": break
    time.sleep(0.05)
    st = s.tool("spend_status", {"id": rid2})[2]
check("keygate's refusal is the status, with its reason", st["status"] == "refused" and st["why"] == "no [card:shop] section in keygate's rules", st)
s.close()

# a checkout whose spendmcp stopped before keygate answered
s = Server({"STANDIN_KEYGATE_MS": "4000"})
err, text, v = s.tool("spend_request", dict(req, amount="5"))
rid3 = v["id"]
s.tool("spend_checkout", {"id": rid3, "url": "https://shop.example/checkout"})
code, out = cli("status", rid3, "--json")
j = json.loads(out)
check("status --json from another process while it is open: the seven fields", code == 0 and j == {"id": rid3, "status": "open", "payee": "Shop", "domain": "shop.example", "amount": "5.00", "currency": "EUR", "outside": []}, out)
s.p.kill()
s.p.wait()
code, out = cli("status", rid3, "--json")
check("its spendmcp gone: unknown (see keygate's log)", code == 0 and json.loads(out)["status"] == "unknown (see keygate's log)", out)
code, out = cli("status", rid)
check("status on the command line", code == 0 and out.strip() == "paid: 42.50 EUR to Shop (shop.example)", out)
code, out = cli("status", rid, "--json")
check("status --json names the rules it is outside", code == 0 and json.loads(out)["outside"] == ["over your budget per payment"], out)
code, out = cli("checkout-status")
check("checkout-status: keygate says none: none, exit 1", code == 1 and out == "none\n", (code, out))
r = subprocess.run([binary, "checkout-status"], capture_output=True, env=dict(os.environ, STANDIN_KEYGATE_STATUS="open"))
check("checkout-status: keygate says open: open, exit 0", r.returncode == 0 and r.stdout == b"open\n", r)
r = subprocess.run([binary, "checkout-status"], capture_output=True, env=dict(os.environ, STANDIN_KEYGATE_STATUS="broken"))
check("checkout-status: keygate can't tell: exit 3, why on stderr", r.returncode == 3 and r.stdout == b"" and b"keygate checkout status" in r.stderr, r)
code, out = cli("list")
check("list on the command line: the three requests", code == 0 and len(out.strip().splitlines()) == 3 and rid in out and "refused" in out, out)

# a hand-over file others can read is refused and deleted
s = Server()
err, text, v = s.tool("spend_request", dict(req, amount="6"))
rid4 = v["id"]
if os.name != "nt":
    hpath = handover(rid4, json.dumps([{"name": "a", "value": cookie}]), 0o644)
    err, text, _ = s.tool("spend_checkout", {"id": rid4, "url": "https://shop.example/checkout"})
    check("a hand-over file others can read: refused, deleted", err and "other users" in text and not os.path.exists(hpath), text)
s.close()

# a hand-over that is a link to another file, or a pipe: refused, and the server keeps answering
if os.name != "nt":
    s = Server()
    err, text, v = s.tool("spend_request", dict(req, amount="7"))
    rid5 = v["id"]
    target = os.path.join(root, "elsewhere.json")
    fd = os.open(target, os.O_WRONLY | os.O_CREAT, 0o600)
    os.write(fd, json.dumps([{"name": "n", "value": cookie}]).encode())
    os.close(fd)
    link = os.path.join(state, "handover", rid5 + ".json")
    os.symlink(target, link)
    err, text, _ = s.tool("spend_checkout", {"id": rid5, "url": "https://shop.example/checkout"})
    check("a hand-over that is a link: refused, the link deleted, its target left", err and "isn't a plain file" in text and not os.path.lexists(link) and os.path.exists(target), text)
    os.unlink(target)
    fifo = os.path.join(state, "handover", rid5 + ".json")
    os.mkfifo(fifo, 0o600)
    s.n += 1
    s.p.stdin.write((json.dumps({"jsonrpc": "2.0", "id": s.n, "method": "tools/call", "params": {"name": "spend_checkout", "arguments": {"id": rid5, "url": "https://shop.example/checkout"}}}) + "\n").encode())
    s.p.stdin.flush()
    if s.answers_within(5):
        r = json.loads(s.p.stdout.readline())["result"]
        check("a hand-over that is a pipe: refused at once, deleted", r["isError"] and "isn't a plain file" in r["content"][0]["text"] and not os.path.lexists(fifo), r)
        check("and the server keeps answering", s.tool("spend_status", {"id": rid5})[2]["status"] == "waiting")
        s.close()
    else:
        check("a hand-over that is a pipe: refused at once", False, "no answer within 5 s")
        s.p.kill()

# input closed while a window is open: the server ends at once, cleanly; the outcome is unknown
s = Server({"STANDIN_KEYGATE_MS": "3000"})
err, text, v = s.tool("spend_request", dict(req, amount="8"))
rid6 = v["id"]
err, text, v = s.tool("spend_checkout", {"id": rid6, "url": "https://shop.example/checkout"})
check("a checkout opened", not err, text)
t0 = time.time()
s.close(" with a window open", secs=2)
check("it ended without waiting for keygate", time.time() - t0 < 2)
code, out = cli("status", rid6, "--json")
check("that checkout's status: unknown (see keygate's log)", code == 0 and json.loads(out)["status"] == "unknown (see keygate's log)", out)
time.sleep(3.2)  # the stand-in finishes; nothing is listening

# the example rules file is read
s = Server(args=("--rules", os.path.join(os.getcwd(), "examples", "spend.ini")))
err, text, v = s.tool("spend_request", dict(req, domain="other.example"))
check("examples/spend.ini is read", not err and "not on your payees list" in v["outside"], text)
r = subprocess.run([binary, "serve"], input=b"", capture_output=True, timeout=30)
check("a second server on the same state folder: refused, exit 1", r.returncode == 1 and b"another spendmcp serves" in r.stderr, (r.returncode, r.stderr[:300]))
s.close()

# nothing spendmcp wrote or said holds the cookie's value or a card number
bad = []
for d, _, files in os.walk(root):
    for f in files:
        path = os.path.join(d, f)
        if os.path.islink(path) or not stat.S_ISREG(os.lstat(path).st_mode):
            continue
        if f in ("keygate-stdin.txt", "mcp.py") or os.path.dirname(path) == os.path.join(state, "handover"):
            continue
        data = open(path, "rb").read()
        if cookie.encode() in data or b"4242424242424242" in data:
            bad.append(os.path.relpath(path, root))
check("no cookie value or card number in the record or any answer", not bad and os.path.getsize(os.path.join(state, "record.jsonl")) > 0, bad)
sys.exit(1 if failed else 0)
EOF
python3 -I "$T/mcp.py" "$B" "$T" || fail=1

if [ $fail = 0 ]; then echo "smoke: all ok ($n checks and the mcp ones)"; else
	echo "smoke: FAILED"
	cat "$T"/mcp-*.err 2>/dev/null
	exit 1
fi
