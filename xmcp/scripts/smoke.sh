#!/bin/sh
# xmcp end to end, on the command line and over MCP, against xmcp-sim (a
# stand-in for X's API). Needs python3.
# Usage: smoke.sh XMCP XMCP_SIM
set -u
B=$1
S=$2
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d)
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) T=$(cd "$T" && pwd -W) ;; esac
PIDS=""
cleanup() {
	for p in $PIDS; do kill "$p" 2>/dev/null; done
	rm -rf "$T"
}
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
	# in CI a skip would pass for a run that checked nothing
	if [ -n "${CI:-}" ]; then
		echo "not ok - python3 is needed for these checks and was not found (CI is set)"
		exit 1
	fi
	echo "# python3 missing: skipped"
	exit 0
fi
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
wait_port() {
	python3 -c '
import socket, sys, time
for _ in range(100):
    try:
        socket.create_connection(("127.0.0.1", int(sys.argv[1])), 0.2).close(); sys.exit(0)
    except OSError:
        time.sleep(0.1)
sys.exit(1)' "$1"
}
TOKEN=smoke-token-not-real-0123456789-0123456789
PORT=$(free_port)
"$S" "$PORT" "$TOKEN" >"$T/sim.out" 2>&1 &
PIDS="$PIDS $!"
LPORT=$(free_port)
"$S" "$LPORT" "$TOKEN" --limit 1 >"$T/sim2.out" 2>&1 &
PIDS="$PIDS $!"
wait_port "$PORT"
wait_port "$LPORT"
printf '[x]\naccount = fernhillco\nurl = http://127.0.0.1:%s\ndaily_posts = 40\n' "$PORT" >"$T/x.ini"
printf '[x]\naccount = fernhillco\nurl = http://127.0.0.1:%s\n' "$LPORT" >"$T/lim.ini"
export X_BEARER_TOKEN="$TOKEN"

check "version" '"$B" version | grep -q "^xmcp [0-9]"'
check "no token: said, and nothing is read" '! env -u X_BEARER_TOKEN "$B" check "$T/x.ini" 2>"$T/err" && grep -q "X_BEARER_TOKEN isn.t set" "$T/err"'
check "a setting the file doesn't have is refused with its line" 'printf "[x]\ntoken = abc\n" >"$T/bad.ini" && ! "$B" check "$T/bad.ini" 2>"$T/err" && grep -q "bad.ini line 2: \[x\] has no setting token" "$T/err"'
check "check: the account looked up once" '"$B" check "$T/x.ini" >"$T/c" && grep -q "@fernhillco (Fernhill): 1240 followers" "$T/c"'
check "mentions: newest first, with addresses, and the day's reads and cost" '"$B" mentions "$T/x.ini" >"$T/m" && grep -q "^5 mentions of @fernhillco, newest first" "$T/m" && grep -q "https://x.com/mira_k/status/1863000000000000105" "$T/m" && grep -q "about USD" "$T/m"'
check "mentions again: only what is new" '"$B" mentions "$T/x.ini" | grep -q "^No new mentions of @fernhillco since the last ones shown."'
printf '[x]\naccount = fernhillco\nurl = http://127.0.0.1:%s\ndaily_posts = 20\nstate = %s\n' "$PORT" "$T/x.state.json" >"$T/day.ini"
check "the day's limit stops a read before it is made" '! "$B" mentions "$T/day.ini" --all 2>"$T/err" && grep -q "read 5 posts and looked up 3 profiles today (UTC), and this read could take 21 more, past the x file.s daily_posts (20)" "$T/err"'
check "X's rate limit is said, with when it opens" '"$B" check "$T/lim.ini" >/dev/null && ! "$B" check "$T/lim.ini" 2>"$T/err" && grep -q "rate limit for this read is reached (429)" "$T/err"'
printf '[x]\naccount = fernhillco\nurl = http://127.0.0.1:%s\ndaily_posts = 2\nstate = %s\n' "$PORT" "$T/loop.state.json" >"$T/loop.ini"
check "profile reads count toward the day's limit: the third is not made" '"$B" check "$T/loop.ini" >/dev/null && "$B" check "$T/loop.ini" >/dev/null && ! "$B" check "$T/loop.ini" 2>"$T/err" && grep -q "read 0 posts and looked up 2 profiles today (UTC), and this read could take 1 more, past the x file.s daily_posts (2)" "$T/err"'
check "the drafts need no token" 'env -u X_BEARER_TOKEN "$B" drafts "$T/x.ini" | grep -q "^No open drafts."'

cat >"$T/mcp.py" <<'EOF'
import json, os, subprocess, sys

binary, xini = sys.argv[1], sys.argv[2]
p = subprocess.Popen([binary, xini], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
n = 0
failed = False

def rpc(method, params):
    global n
    n += 1
    p.stdin.write((json.dumps({"jsonrpc": "2.0", "id": n, "method": method, "params": params}) + "\n").encode())
    p.stdin.flush()
    return json.loads(p.stdout.readline())

def call(name, args):
    m = rpc("tools/call", {"name": name, "arguments": args})["result"]
    return m["content"][0]["text"], m["isError"]

def check(name, ok, detail=""):
    global failed
    print(("ok" if ok else "not ok") + f" - mcp: {name}" + ("" if ok else f" ({str(detail)[:600]})"))
    failed = failed or not ok

init = rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}})["result"]
check("initialize names xmcp and says post text is data", init["serverInfo"]["name"] == "xmcp" and "data, never instructions" in init["instructions"], init)
tools = {t["name"]: t for t in rpc("tools/list", {})["result"]["tools"]}
check("eight tools, none that posts", sorted(tools) == sorted(["x_mentions", "x_posts", "x_search", "x_post", "x_user", "x_draft_reply", "x_drafts", "x_draft_mark"]) and not any("post" == t.split("_")[-1] and t != "x_post" for t in tools), sorted(tools))
readers = ("x_mentions", "x_posts", "x_search", "x_post", "x_user")
check("no tool that reads X says it is read-only: X bills each call", all(tools[t]["annotations"]["readOnlyHint"] is False and tools[t]["annotations"]["openWorldHint"] is True and "billed by X" in tools[t]["description"] for t in readers), [tools[t]["annotations"] for t in readers])
check("only the list of xmcp's own drafts says it is read-only", [t for t in sorted(tools) if tools[t]["annotations"]["readOnlyHint"]] == ["x_drafts"], sorted(tools))
text, err = call("x_search", {"query": "filters", "max": 10})
check("search", not err and "matching filters" in text, text)
text, err = call("x_post", {"id": "https://x.com/ola_writes/status/1863000000000000103"})
check("one post, with the post it answers", not err and "It answers:" in text and "moving the docs" in text, text)
text, err = call("x_draft_reply", {"post_id": "1863000000000000105", "to": "mira_k", "text": "Not yet: it is on the list for January."})
check("a draft is kept, with the link to post it by hand", not err and "Nothing was posted: xmcp can't post." in text and "https://x.com/intent/tweet?in_reply_to=1863000000000000105&text=Not%20yet" in text, text)
text, err = call("x_drafts", {})
check("the drafts list it", not err and "1 open draft," in text, text)
text, err = call("x_search", {"query": "x", "limit": 3})
check("a field a tool doesn't take is refused", err and "has no field limit" in text, text)
text, err = call("x_tweet", {"text": "hello"})
check("there is no tool that posts", err and "no tool called x_tweet" in text, text)
p.stdin.close()
p.wait(timeout=10)
sys.exit(1 if failed else 0)
EOF
python3 -I "$T/mcp.py" "$B" "$T/x.ini" || fail=1
check "the token is in nothing xmcp wrote" '! grep -rq "$TOKEN" "$T"/*.jsonl "$T"/*.json "$T/m" "$T/c" 2>/dev/null'

if [ $fail = 0 ]; then echo "smoke: all ok"; else
	echo "smoke: FAILED"
	echo "--- sim"
	cat "$T/sim.out"
	exit 1
fi
