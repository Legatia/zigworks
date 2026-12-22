#!/bin/sh
# End-to-end test of `headterm mcp`: pipes JSON-RPC requests through stdio
# and checks the replies.
# usage: scripts/mcp_smoke.sh [path/to/headterm]
set -eu

HT=${1:-zig-out/bin/headterm}
case $HT in /*) ;; *) HT=$(pwd)/$HT ;; esac

STATE=$(mktemp -d /tmp/headterm-mcp.XXXXXX)
unset XDG_RUNTIME_DIR
export TMPDIR=$STATE

# The shell that the test programs are written for.
SH=/bin/sh
case $(uname -s) in
MINGW* | MSYS*)
    # Windows, run by the sh of Git for Windows. headterm is a Windows
    # program: it gets Windows paths, finds sh on PATH, and keeps its
    # sessions under XDG_RUNTIME_DIR. sh must not rewrite arguments that
    # look like paths (/c, /bin/sh) on the way to it.
    SH=sh
    HT=$(cygpath -a -m "${1:-zig-out/bin/headterm}")
    STATE=$(cygpath -m "$STATE")
    export XDG_RUNTIME_DIR=$STATE
    export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'
    ;;
esac

trap '"$HT" kill mcpsmoke >/dev/null 2>&1 || true; "$HT" kill mcpsty >/dev/null 2>&1 || true; "$HT" kill mcprun >/dev/null 2>&1 || true; rm -rf "$STATE"' EXIT

fail() {
    echo "FAIL: $*" >&2
    echo "--- replies:" >&2
    cat "$STATE/out" >&2
    # on GitHub the failure also goes onto the run, where it can be read
    # without the log
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
        echo "::error::headterm mcp smoke: $(printf '%s' "$*" | tr '\n' ' ' | cut -c1-300) replies: $(tr '\n' ' ' <"$STATE/out" | tail -c 500)"
    fi
    exit 1
}

# All requests go in at once; the server handles them in order.
cat >"$STATE/in" <<'REQUESTS'
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"smoke","version":"0"}}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/list"}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"headterm_start","arguments":{"name":"mcpsmoke","command":["/bin/sh","-c","echo ready; read x; echo got:$x; read y; echo bye:$y"],"cols":40,"rows":8}}}
{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"headterm_send","arguments":{"name":"mcpsmoke","keys":["--literal","<Enter>"],"then_wait":{"regex":"^got:-+literal$","timeout_ms":5000}}}}
{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"headterm_screen","arguments":{"name":"mcpsmoke","diff":true}}}
{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"headterm_send","arguments":{"name":"mcpsmoke","keys":["w<o>rld"],"literal":true}}}
{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"headterm_send","arguments":{"name":"mcpsmoke","keys":["<Enter>"],"then_wait":{"exit":true,"timeout_ms":5000}}}}
{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"headterm_wait","arguments":{"name":"mcpsmoke","text":"never-appears","timeout_ms":200}}}
{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"headterm_list","arguments":{}}}
{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"headterm_kill","arguments":{"name":"mcpsmoke"}}}
{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"headterm_screen","arguments":{"name":"mcpsmoke"}}}
{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"headterm_start","arguments":{"name":"mcpsty","command":["/bin/sh","-c","printf '  Open\\r\\n\\033[7m  Save  \\033[m\\r\\n\\033[1;31mError\\033[m'; sleep 30"],"cols":20,"rows":4,"styles":true}}}
{"jsonrpc":"2.0","id":16,"method":"tools/call","params":{"name":"headterm_wait","arguments":{"name":"mcpsty","gone":"Loading","timeout_ms":2000}}}
{"jsonrpc":"2.0","id":17,"method":"tools/call","params":{"name":"headterm_wait","arguments":{"name":"mcpsty","regex":"(unclosed"}}}
{"jsonrpc":"2.0","id":13,"method":"tools/call","params":{"name":"headterm_kill","arguments":{"name":"mcpsty"}}}
{"jsonrpc":"2.0","id":14,"method":"resources/list"}
{"jsonrpc":"2.0","id":15,"method":"ping"}
this is not json
REQUESTS
[ "$SH" = /bin/sh ] || sed -i "s|/bin/sh|$SH|g" "$STATE/in"

"$HT" mcp <"$STATE/in" >"$STATE/out" 2>"$STATE/err" || fail "mcp exited with $?"

reply() { grep "\"id\":$1," "$STATE/out" || fail "no reply for id $1"; }

check() { # check <description> <id> <pattern>...
    desc=$1
    r=$(reply "$2")
    shift 2
    for pat in "$@"; do
        printf '%s' "$r" | grep -qF -- "$pat" || fail "$desc: missing $pat"
    done
    echo "ok - $desc"
}

lines=$(wc -l <"$STATE/out" | tr -d ' ')
[ "$lines" -eq 18 ] || fail "expected 18 replies (17 requests + parse error), got $lines"
grep -qv '^{"jsonrpc":"2.0",' "$STATE/out" && fail "stdout has a line that is not a JSON-RPC message"
echo "ok - 18 replies, one JSON-RPC message per line, nothing else on stdout"

check "initialize" 1 '"protocolVersion":"2025-06-18"' '"serverInfo":{"name":"headterm"'
check "tools/list" 2 '"headterm_run"' '"headterm_start"' '"headterm_send"' '"headterm_screen"' '"headterm_wait"' '"headterm_kill"' '"headterm_list"' '"headterm_resize"'
check "start returns first screen" 3 'started mcpsmoke pid=' 'ready' '"isError":false'
check "keys are never options; regex then_wait" 4 'got:--literal' 'wait=ok(regex)' '"isError":false'
check "screen diff after wait is empty" 5 'changed=0' '"isError":false'
check "send literal" 6 '"text":"sent"' '"isError":false'
check "send then wait for exit" 7 'bye:w<o>rld' 'exited=0' '"isError":false'
check "wait timeout is a tool error" 8 'wait=failed(exited)' '"isError":true'
check "list" 9 'mcpsmoke' "$SH -c" '"isError":false'
check "kill" 10 'killed mcpsmoke' '"isError":false'
check "screen after kill" 11 "no session named 'mcpsmoke'" '"isError":true'
check "start with styles" 12 '[0-8 inverse \"  Save\"]' '[0-5 bold fg=red \"Error\"]' '"isError":false'
check "wait for text to be gone" 16 'wait=ok(gone)' '"isError":false'
check "bad regex is invalid params" 17 '"code":-32602' 'missing'
check "kill styled session" 13 'killed mcpsty'
check "unknown method" 14 '"code":-32601'
check "ping" 15 '"result":{}'
grep -q '"id":null,"error":{"code":-32700' "$STATE/out" || fail "parse error reply"
echo "ok - parse error"

# Cancellation: a 30 s wait is cancelled after about 1 s. The cancelled
# request gets no reply; requests sent meanwhile are answered afterwards.
start=$(date +%s)
{
    echo '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"headterm_start","arguments":{"name":"mcpsmoke","command":["sleep","60"]}}}'
    echo '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"headterm_wait","arguments":{"name":"mcpsmoke","text":"never","timeout_ms":30000}}}'
    sleep 1
    echo '{"jsonrpc":"2.0","id":3,"method":"ping"}'
    echo '{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":2,"reason":"test"}}'
    echo '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"headterm_kill","arguments":{"name":"mcpsmoke"}}}'
    sleep 1
} | "$HT" mcp >"$STATE/out" 2>"$STATE/err" || fail "mcp exited with $?"
elapsed=$(($(date +%s) - start))
[ "$elapsed" -lt 10 ] || fail "cancelled wait still blocked for ${elapsed}s"
grep -q '"id":2,' "$STATE/out" && fail "cancelled request got a reply"
check "ping sent during the wait is answered" 3 '"result":{}'
check "kill after the cancelled wait" 4 'killed mcpsmoke' '"isError":false'
echo "ok - cancelled wait returned in ${elapsed}s with no reply"

# MCP sessions get a one-hour TTL by default, and the MCP server's diff
# marker is its own: a CLI client still sees every row as new.
printf '%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"headterm_start","arguments":{"name":"mcpsmoke","command":["sleep","60"],"rows":6,"record":"'"$STATE"'/mcp.cast"}}}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"headterm_screen","arguments":{"name":"mcpsmoke"}}}' |
    "$HT" mcp >"$STATE/out" 2>"$STATE/err" || fail "mcp exited with $?"
"$HT" list --json | grep -q '"name":"mcpsmoke".*"ttl_s":3600' || fail "default ttl_s 3600 not reported"
echo "ok - MCP sessions default to ttl_s 3600"
"$HT" screen mcpsmoke --diff | grep -q 'changed=6' || fail "CLI diff marker was consumed by the MCP server"
echo "ok - MCP and CLI diff markers are separate"
head -1 "$STATE/mcp.cast" | grep -q '^{"version":2,"width":120,"height":6,' || fail "record option did not write an asciicast header"
echo "ok - record option writes an asciicast file"
"$HT" kill mcpsmoke

# headterm_run: a whole interaction in one call, and a failure mid-script.
printf '%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"headterm_run","arguments":{"command":["'"$SH"'","-c","read x; echo got:$x"],"cols":30,"rows":4,"steps":[{"send":["hi","<Enter>"]},{"wait":{"exit":true}}]}}}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"headterm_run","arguments":{"name":"mcprun","command":["'"$SH"'","-c","read x; read y"],"cols":30,"rows":4,"steps":[{"send":["a<b>","<Enter>"],"literal":true},{"wait":{"text":"never","timeout_ms":2000}},{"send":["x"]}]}}}' \
    '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"headterm_run","arguments":{"session":"mcprun","steps":[{"screen":true}]}}}' \
    '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"headterm_run","arguments":{"session":"mcprun","steps":[{"send":["enter"]},{"send":["<Enter>"]},{"wait":{"exit":true}}]}}}' |
    "$HT" mcp >"$STATE/out" 2>"$STATE/err" || fail "mcp exited with $?"
check "run in one call" 1 'got:hi' '1 send ok' '2 wait ok(exit)' 'session ended' '"isError":false'
check "run failure keeps the session" 2 '2 wait FAILED: failed(timeout)' 'stopped at step 2 of 3; session mcprun kept' 'a<b><Enter>' '"isError":true'
check "run on an existing session keeps it" 3 '1 screen:' 'session mcprun kept' '"isError":false'
check "run on an existing session ends it once the program exits" 4 '1 send ok, sent as keys: Enter' '3 wait ok(exit)' 'the program exited, session ended' '"isError":false'
"$HT" screen mcprun >/dev/null 2>&1 && fail "session mcprun still exists after its program exited"
echo "ok - the ended session is gone"

# A resize, a settle wait, a paste, the Esc pause, and headterm_run's
# ttl_s, record and settle step.
printf '%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"headterm_start","arguments":{"name":"mcpsmoke","command":["'"$SH"'","-c","echo ready; x=; while [ -z \"$x\" ]; do read x; done; echo got:$x; sleep 30"],"cols":40,"rows":8}}}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"headterm_resize","arguments":{"name":"mcpsmoke","cols":50,"rows":7}}}' \
    '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"headterm_screen","arguments":{"name":"mcpsmoke"}}}' \
    '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"headterm_resize","arguments":{"name":"mcpsmoke","cols":1,"rows":7}}}' \
    '{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"headterm_wait","arguments":{"name":"mcpsmoke","text":"ready","settle_ms":1000,"timeout_ms":10000}}}' \
    '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"headterm_send","arguments":{"name":"mcpsmoke","keys":["a b","c"],"paste":true,"esc_delay_ms":0}}}' \
    '{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"headterm_send","arguments":{"name":"mcpsmoke","keys":["<Enter>"]}}}' \
    '{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"headterm_wait","arguments":{"name":"mcpsmoke","settle_ms":200,"timeout_ms":5000}}}' \
    '{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"headterm_wait","arguments":{"name":"mcpsmoke","text":"got:a bc","timeout_ms":5000}}}' \
    '{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"headterm_kill","arguments":{"name":"mcpsmoke"}}}' \
    '{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"headterm_run","arguments":{"name":"mcprun","command":["'"$SH"'","-c","echo ready; read x; echo got:$x; sleep 30"],"cols":30,"rows":4,"keep":true,"ttl_s":77,"record":"'"$STATE"'/run.cast","steps":[{"wait":{"text":"ready"}},{"send":["hi","<Enter>"]},{"wait":{"settle_ms":200,"timeout_ms":5000}}]}}}' |
    "$HT" mcp >"$STATE/out" 2>"$STATE/err" || fail "mcp exited with $?"
check "resize" 2 'resized mcpsmoke to 50x7' '"isError":false'
check "the screen after a resize has the new size" 3 ' 50x7 ' '"isError":false'
check "resize out of range is invalid params" 4 '"code":-32602'
check "the program has started and the resize is through" 11 'wait=ok(' '"isError":false'
check "paste, with esc_delay_ms" 5 '"text":"sent"' '"isError":false'
check "wait for settle_ms" 7 'wait=ok(settle)' '"isError":false'
# The program reads until a line has something in it: in the sh of Git for
# Windows a resize ends a waiting `read` with an empty line, and the text
# typed after it goes to the next `read` (found on Windows 11, 2026-12-17;
# Python's input() and an interactive bash are not ended by a resize). It
# ends the read a moment after the resize, and a letter that comes in just
# then is lost with it: the paste waits a second (request 11).
check "the pasted text arrived as one line" 8 'got:a bc' '"isError":false'
check "run with a settle step" 10 '3 wait ok(settle)' 'session mcprun kept' '"isError":false'
"$HT" list --json | grep -q '"name":"mcprun".*"ttl_s":77' || fail "headterm_run did not give the session its ttl_s"
echo "ok - headterm_run takes ttl_s"
head -1 "$STATE/run.cast" | grep -q '^{"version":2,"width":30,"height":4,' || fail "headterm_run's record did not write an asciicast header"
echo "ok - headterm_run takes record"
"$HT" kill mcprun

echo "mcp smoke: all passed"
