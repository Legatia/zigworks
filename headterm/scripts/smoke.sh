#!/bin/sh
# End-to-end test: drives real sessions through the CLI.
# usage: scripts/smoke.sh [path/to/headterm]
set -eu

HT=${1:-zig-out/bin/headterm}
case $HT in /*) ;; *) HT=$(pwd)/$HT ;; esac

# Private session directory so the test never touches real sessions.
STATE=$(mktemp -d /tmp/headterm-smoke.XXXXXX)
unset XDG_RUNTIME_DIR
export TMPDIR=$STATE

# The shell that the test programs are written for.
SH=/bin/sh
WINDOWS=
case $(uname -s) in
MINGW* | MSYS*)
    # Windows, run by the sh of Git for Windows. headterm is a Windows
    # program: it gets Windows paths, finds sh on PATH, and keeps its
    # sessions under XDG_RUNTIME_DIR. sh must not rewrite arguments that
    # look like paths (/c, /bin/sh) on the way to it.
    WINDOWS=1
    SH=sh
    HT=$(cygpath -a -m "${1:-zig-out/bin/headterm}")
    STATE=$(cygpath -m "$STATE")
    export XDG_RUNTIME_DIR=$STATE
    export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'
    ;;
esac
S=smoke$$

cleanup() {
    "$HT" kill "$S" >/dev/null 2>&1 || true
    "$HT" kill "$S-x" >/dev/null 2>&1 || true
    "$HT" kill "$S-m" >/dev/null 2>&1 || true
    "$HT" kill "$S-w" >/dev/null 2>&1 || true
    "$HT" kill "$S-t" >/dev/null 2>&1 || true
    "$HT" kill "$S-r" >/dev/null 2>&1 || true
    "$HT" kill "$S-run" >/dev/null 2>&1 || true
    "$HT" kill "$S-h" >/dev/null 2>&1 || true
    "$HT" kill "$S-p" >/dev/null 2>&1 || true
    "$HT" kill "$S-b" >/dev/null 2>&1 || true
    "$HT" kill "$S-c" >/dev/null 2>&1 || true
    "$HT" kill "$S-l" >/dev/null 2>&1 || true
    rm -rf "$STATE"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $*" >&2
    # on GitHub the failure also goes onto the run, where it can be read
    # without the log
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
        echo "::error::headterm smoke: $(printf '%s' "$*" | tr '\n' ' ' | cut -c1-600)"
    fi
    exit 1
}

quiet() { "$@" >/dev/null; }

check() { # check <description> <command...>
    desc=$1
    shift
    if "$@"; then echo "ok - $desc"; else fail "$desc"; fi
}

"$HT" start "$S" --cols 40 --rows 6 -- "$SH" -c 'printf "ready\n"; read x; echo got:$x; read y; echo second:$y; exit 3' >/dev/null
check "wait for initial text" quiet "$HT" wait "$S" --text ready --timeout 5000

"$HT" send "$S" hello '<Enter>'
out=$("$HT" wait "$S" --text got:hello --timeout 5000)
check "screen shows echoed input" sh -c 'printf "%s\n" "$1" | grep -qx "got:hello"' _ "$out"

json=$("$HT" screen "$S" --json)
check "json reports running" sh -c 'printf "%s" "$1" | grep -q "\"exited\":false"' _ "$json"
check "json has lines" sh -c 'printf "%s" "$1" | grep -q "\"lines\":\[\"ready\",\"hello\",\"got:hello\""' _ "$json"

diff=$("$HT" screen "$S" --diff)
check "diff with no changes is empty" sh -c 'printf "%s\n" "$1" | grep -q "changed=0"' _ "$diff"

"$HT" send "$S" world '<Enter>'
diff=$("$HT" wait "$S" --exit --diff --timeout 5000) || fail "wait --exit"
check "diff shows changed rows" sh -c 'printf "%s\n" "$1" | grep -q "^4|second:world$"' _ "$diff"
check "exit status reported" sh -c 'printf "%s\n" "$1" | grep -q "exited=3"' _ "$diff"
check "screen after wait has no new changes" sh -c '"$1" screen "$2" --diff | grep -q "changed=0"' _ "$HT" "$S"

set +e
"$HT" wait "$S" --text never-appears --timeout 300 >/dev/null
rc=$?
set -e
check "wait for missing text on exited session fails" test "$rc" -eq 1

check "list shows session" sh -c '"$1" list | grep -q "^$2 "' _ "$HT" "$S"
"$HT" kill "$S"
check "kill removes session" sh -c '! "$1" list | grep -q "^$2 "' _ "$HT" "$S"

# Idle wait, resize and cursor-key mode on a second session.
"$HT" start "$S-x" --cols 30 --rows 5 -- "$SH" -c 'printf "\033[?1hready"; stty -echo raw; dd bs=1 count=3 2>/dev/null | od -An -c; sleep 30' >/dev/null
# The mode switch shows nothing, so the program says when it has made it:
# on a busy machine it can take longer to start than any idle time.
"$HT" wait "$S-x" --text ready --timeout 20000 >/dev/null || fail "the program did not start"
"$HT" wait "$S-x" --idle 300 --timeout 5000 >/dev/null || fail "wait --idle"
check "DECCKM tracked" sh -c '"$1" screen "$2" --json | grep -q "\"app_cursor_keys\":true"' _ "$HT" "$S-x"
"$HT" send "$S-x" '<Up>'
out=$("$HT" wait "$S-x" --text O --timeout 5000)
check "arrow sent in application mode" sh -c 'printf "%s\n" "$1" | grep -q "033   O   A"' _ "$out"
"$HT" resize "$S-x" 50 7
check "resize" sh -c '"$1" screen "$2" | grep -q " 50x7 "' _ "$HT" "$S-x"
"$HT" kill "$S-x"

# Styles: a menu whose selection (inverse) moves when a key is pressed.
"$HT" start "$S-m" --cols 20 --rows 4 -- "$SH" -c 'printf "  Open\r\n\033[7m  Save  \033[m\r\n"; read x; printf "\033[1;1H\033[7m  Open  \033[m\033[2;1H  Save  "; sleep 30' >/dev/null
out=$("$HT" wait "$S-m" --text Save --styles --timeout 5000)
check "styled run reported" sh -c 'printf "%s\n" "$1" | grep -qF "row 1: [0-8 inverse \"  Save\"]"' _ "$out"
check "styles in json" sh -c '"$1" screen "$2" --json --styles | grep -qF "\"attrs\":[\"inverse\"]"' _ "$HT" "$S-m"
"$HT" send "$S-m" '<Enter>'
out=$("$HT" wait "$S-m" --idle 300 --diff --styles --timeout 5000)
check "style-only change shows in diff" sh -c 'printf "%s\n" "$1" | grep -qx "0|  Open" && printf "%s\n" "$1" | grep -qF "row 0: [0-8 inverse \"  Open\"]"' _ "$out"
"$HT" kill "$S-m"

# Waits on wrapped text, regex and disappearing text.
"$HT" start "$S-w" --cols 20 --rows 5 -- "$SH" -c 'printf "Downloading package-name-that-is-long 42%%\n"; read x; printf "Loading..."; sleep 1; printf "\r\033[KDone\n"; sleep 30' >/dev/null
check "text across a wrapped row" quiet "$HT" wait "$S-w" --text package-name-that-is-long --timeout 5000
check "regex across a wrapped row" quiet "$HT" wait "$S-w" --regex '^Down.*long \d+%$' --timeout 5000
set +e
err=$("$HT" wait "$S-w" --regex '(abc' 2>&1)
rc=$?
set -e
check "bad regex is rejected" sh -c '[ "$1" -eq 2 ] && printf "%s" "$2" | grep -q "missing .). at offset 4"' _ "$rc" "$err"
"$HT" send "$S-w" '<Enter>'
"$HT" wait "$S-w" --text Loading --timeout 5000 >/dev/null
out=$("$HT" wait "$S-w" --text-gone Loading --timeout 5000)
# The Windows console host may pass on the erase and the new text one after
# the other, so "Done" can come a moment after "Loading" has gone.
[ -z "$WINDOWS" ] || out="$out
$("$HT" wait "$S-w" --text Done --timeout 5000)"
check "text-gone waits for the text to go" sh -c 'printf "%s\n" "$1" | grep -q "wait=ok(gone)" && printf "%s\n" "$1" | grep -qx Done' _ "$out"

# Diff markers per --client.
"$HT" screen "$S-w" --diff --client one >/dev/null
check "client one has seen everything" sh -c '"$1" screen "$2" --diff --client one | grep -q "changed=0"' _ "$HT" "$S-w"
# A client that has seen nothing yet gets every row.
check "client two has its own marker" sh -c '"$1" screen "$2" --diff --client two | grep -q "changed=5"' _ "$HT" "$S-w"
"$HT" kill "$S-w"

# Mouse input is refused unless the program asked for it.
"$HT" start "$S-x" -- sleep 30 >/dev/null
set +e
err=$("$HT" send "$S-x" '<Click 1,2>' 2>&1)
rc=$?
set -e
check "mouse refused without mouse reporting" sh -c '[ "$1" -eq 2 ] && printf "%s" "$2" | grep -q "has not enabled mouse reporting"' _ "$rc" "$err"
"$HT" kill "$S-x"

# Mouse: a drag in SGR mode with button-event tracking (1002) sends press,
# motion and release.
"$HT" start "$S-x" --cols 40 --rows 4 -- "$SH" -c 'printf "\033[?1002h\033[?1006hready"; stty raw -echo; dd bs=1 count=38 2>/dev/null | tr "\033" E; sleep 30' >/dev/null
"$HT" wait "$S-x" --text ready --timeout 20000 >/dev/null || fail "the program did not start"
"$HT" wait "$S-x" --idle 300 --timeout 5000 >/dev/null
"$HT" send "$S-x" '<Drag 0,0 0,2>'
check "drag sends press, motion and release" quiet "$HT" wait "$S-x" --text 'E[<0;1;1ME[<32;2;1ME[<32;3;1ME[<0;3;1m' --timeout 5000
"$HT" kill "$S-x"

# Recording.
"$HT" start "$S-r" --record "$STATE/s.cast" --cols 30 --rows 4 -- "$SH" -c 'read x; echo got:$x' >/dev/null
"$HT" send "$S-r" hi '<Enter>'
"$HT" wait "$S-r" --exit --timeout 5000 >/dev/null
"$HT" kill "$S-r"
check "recording header" sh -c 'head -1 "$1" | grep -q "^{\"version\":2,\"width\":30,\"height\":4,"' _ "$STATE/s.cast"
check "recording has input and output events" sh -c 'grep -q "\"i\", \"hi\\\\r\"" "$1" && grep -q "\"o\", .*got:hi" "$1"' _ "$STATE/s.cast"

# Paste: the arguments as one block of text, in bracketed-paste markers when
# the program asked for them (mode 2004).
"$HT" start "$S-p" --cols 40 --rows 6 -- "$SH" -c 'echo ready; read x; echo got:$x; sleep 30' >/dev/null
"$HT" wait "$S-p" --text ready --timeout 20000 >/dev/null || fail "the program did not start"
"$HT" send "$S-p" --paste 'a b' c
"$HT" send "$S-p" '<Enter>'
check "paste without mode 2004 is plain text" quiet "$HT" wait "$S-p" --text 'got:a bc' --timeout 5000
check "wait --settle, and its condition and reason in json" sh -c '"$1" wait "$2" --settle 100 --timeout 5000 --json | grep -q "\"wait\":{\"condition\":\"settle\",\"satisfied\":true,\"reason\":\"settle\","' _ "$HT" "$S-p"
"$HT" kill "$S-p"
# On Windows the console host stands between the keys and the program, and
# between the program and the scrollback: these three are not run there.
if [ -z "$WINDOWS" ]; then
    "$HT" start "$S-p" --cols 80 --rows 4 -- "$SH" -c 'stty -echo raw; printf "\033[?2004hready"; dd bs=1 count=14 2>/dev/null | od -An -c; sleep 30' >/dev/null
    "$HT" wait "$S-p" --text ready --timeout 20000 >/dev/null || fail "the program did not start"
    "$HT" send "$S-p" --paste ab
    check "paste in mode 2004 is wrapped in markers" quiet "$HT" wait "$S-p" --text '033   [   2   0   0   ~   a   b 033   [   2   0   1   ~' --timeout 5000
    "$HT" kill "$S-p"

    # Scrollback: lines that left the top of a 4-row screen.
    "$HT" start "$S-b" --cols 20 --rows 4 -- "$SH" -c 'for i in 1 2 3 4 5 6 7 8 9; do echo line$i; done; printf end; sleep 30' >/dev/null
    "$HT" wait "$S-b" --text end --timeout 20000 >/dev/null || fail "the program did not start"
    out=$("$HT" screen "$S-b" --scrollback 2) || fail "screen --scrollback"
    check "scrollback lines come first, oldest first" sh -c '[ "$(printf "%s\n" "$1" | head -4 | tr "\n" ,)" = "line5,line6,[headterm] end of scrollback (2 lines),line7," ]' _ "$out"
    check "scrollback in json" sh -c '"$1" screen "$2" --json --scrollback 2 | grep -q "\"scrollback\":\[\"line5\",\"line6\"\]"' _ "$HT" "$S-b"
    check "scrollback gives what there is when asked for more" sh -c '"$1" wait "$2" --text end --scrollback 100 | grep -qx "\[headterm\] end of scrollback (6 lines)"' _ "$HT" "$S-b"
    "$HT" kill "$S-b"

    # --cwd: the program starts in that directory.
    mkdir "$STATE/work"
    echo cwd-ok >"$STATE/work/marker.txt"
    "$HT" start "$S-c" --cwd "$STATE/work" -- "$SH" -c 'cat marker.txt; sleep 30' >/dev/null
    check "--cwd is the program's working directory" quiet "$HT" wait "$S-c" --text cwd-ok --timeout 20000
    "$HT" kill "$S-c"
    set +e
    err=$("$HT" start "$S-c" --cwd "$STATE/no-such-dir" -- sleep 30 2>&1)
    rc=$?
    set -e
    check "a --cwd that does not exist fails the start" sh -c '[ "$1" -eq 2 ] && printf "%s" "$2" | grep -q "chdir .*no-such-dir"' _ "$rc" "$err"
fi

# --log: the raw output, appended to a file.
"$HT" start "$S-l" --log "$STATE/raw.log" --cols 30 --rows 4 -- "$SH" -c 'printf "\033[1mlogged\033[m\n"; read x' >/dev/null
"$HT" wait "$S-l" --text logged --timeout 20000 >/dev/null || fail "the program did not start"
"$HT" kill "$S-l"
check "--log holds the program's output" grep -q logged "$STATE/raw.log"
[ -n "$WINDOWS" ] || check "--log keeps the escape sequences" sh -c 'grep -q "$(printf "\033")\[1mlogged" "$1"' _ "$STATE/raw.log"
set +e
err=$("$HT" start "$S-l" --log "$STATE/no-such-dir/raw.log" -- sleep 30 2>&1)
rc=$?
set -e
check "a --log that cannot be opened fails the start" sh -c '[ "$1" -eq 2 ] && printf "%s" "$2" | grep -q "cannot write log"' _ "$rc" "$err"

# Help and version.
check "version" sh -c '"$1" --version | grep -q "^headterm [0-9]"' _ "$HT"
# The version is written once, in build.zig.zon (here when run by the build).
if [ -f build.zig.zon ]; then
    check "version is the one in build.zig.zon" sh -c 'grep -q "\.version = \"$("$1" --version | cut -d" " -f2)\"" build.zig.zon' _ "$HT"
fi
check "help for a command" sh -c '"$1" help wait | grep -q -- "--text-gone" && "$1" send --help | grep -q "<Drag r1,c1 r2,c2>"' _ "$HT"

# run: start, script, report and end in one command.
out=$("$HT" run --cols 40 --rows 5 --send hello --send '<Enter>' --wait-text got:hello --screen --send bye --send '<Enter>' --wait-exit -- "$SH" -c 'read x; echo got:$x; read y; echo bye:$y')
check "run succeeds" sh -c 'printf "%s\n" "$1" | grep -q "^2 wait ok(text)" && printf "%s\n" "$1" | grep -qx "bye:bye" && printf "%s\n" "$1" | grep -qx "session ended"' _ "$out"
check "run screen step" sh -c 'printf "%s\n" "$1" | grep -q "^3 screen:"' _ "$out"
set +e
out=$("$HT" run --name "$S-run" --cols 40 --rows 5 --send one --send '<Enter>' --wait-text never --timeout 300 --send two -- "$SH" -c 'read x; echo got:$x; read y; echo second:$y')
rc=$?
set -e
check "run stops at the failed step" sh -c '[ "$1" -eq 1 ] && printf "%s\n" "$2" | grep -q "^2 wait FAILED: failed(timeout)" && printf "%s\n" "$2" | grep -q "stopped at step 2 of 3; session $3 kept"' _ "$rc" "$out" "$S-run"
out=$("$HT" run --session "$S-run" --send two --send '<Enter>' --wait-exit)
check "run continues a kept session" sh -c 'printf "%s\n" "$1" | grep -qx "second:two" && ! "$2" list | grep -q "^$3 "' _ "$out" "$HT" "$S-run"
# Step by step: --keep, then --session leaves the session running until its
# program exits. Key names in lower case are keys when no argument is
# spelled as one.
"$HT" run --name "$S-step" --keep --cols 40 --rows 5 --wait-text name: -- "$SH" -c 'printf "name: "; read x; echo got:$x; read y; echo second:$y' >/dev/null
out=$("$HT" run --session "$S-step" --send one enter --wait-text got:one)
check "run --session keeps a running session" sh -c 'printf "%s\n" "$1" | grep -qx "1 send ok, sent as keys: Enter (--literal sends such words as text)" && printf "%s\n" "$1" | grep -q "^session $3 kept" && "$2" list | grep -q "^$3 "' _ "$out" "$HT" "$S-step"
out=$("$HT" run --session "$S-step" --send up Enter --wait-exit)
check "run --session ends the session when the program exits" sh -c 'printf "%s\n" "$1" | grep -qx "second:up" && printf "%s\n" "$1" | grep -qx "the program exited, session ended" && ! "$2" list | grep -q "^$3 "' _ "$out" "$HT" "$S-step"
# run: steps as JSON, and the settle wait in both spellings.
out=$("$HT" run --cols 40 --rows 5 --steps '[{"wait":{"text":"ready"}},{"send":["hi","<Enter>"]},{"wait":{"text":"got:hi","timeout_ms":5000}},{"screen":true}]' -- "$SH" -c 'echo ready; read x; echo got:$x; sleep 30') || fail "run --steps: $out"
check "run --steps plays steps given as JSON" sh -c 'printf "%s\n" "$1" | grep -q "^1 wait ok(text)" && printf "%s\n" "$1" | grep -qx "2 send ok" && printf "%s\n" "$1" | grep -q "^3 wait ok(text)" && printf "%s\n" "$1" | grep -qx "4 screen:" && printf "%s\n" "$1" | grep -qx "got:hi" && printf "%s\n" "$1" | grep -qx "session ended"' _ "$out"
set +e
err=$("$HT" run --steps '[{"screen":true},{"wait":{"txt":"a"}}]' -- true 2>&1)
rc=$?
set -e
check "run --steps names the bad step" sh -c '[ "$1" -eq 2 ] && printf "%s" "$2" | grep -q "step 2: unknown wait field .txt."' _ "$rc" "$err"
set +e
err=$("$HT" run --steps '[{"screen":true}' -- true 2>&1)
rc=$?
set -e
check "run --steps refuses what is not JSON" sh -c '[ "$1" -eq 2 ] && printf "%s" "$2" | grep -q "steps is not valid JSON"' _ "$rc" "$err"
out=$("$HT" run --cols 40 --rows 5 --wait-text ready --send hi Enter --wait-settle 200 --timeout 5000 --steps '[{"wait":{"settle_ms":100}}]' -- "$SH" -c 'echo ready; read x; echo got:$x; sleep 30' 2>&1) || fail "run --wait-settle: $out"
check "run --wait-settle and settle_ms in steps" sh -c 'printf "%s\n" "$1" | grep -q "^3 wait ok(settle)" && printf "%s\n" "$1" | grep -q "^4 wait ok(settle)"' _ "$out"

set +e
err=$("$HT" run -- true 2>&1)
rc=$?
set -e
check "run without steps is an error" sh -c '[ "$1" -eq 2 ] && printf "%s" "$2" | grep -q "give at least one step"' _ "$rc" "$err"

# Keys sent right after start are held until the program's first output has
# settled. This program drops typeahead (tcflush) before its prompt. The
# hold has an end (about 4 s): on a machine so busy that python needs
# longer than that to start, the keys go out unseen, run says so, and the
# check has nothing to judge.
held() {
    case $2 in
    *"sent before the program printed anything"*)
        echo "skip - run waits for first output before sending (the program took longer to start than the hold lasts)"
        "$HT" kill "$(printf '%s\n' "$2" | sed -n 's/^started \([^ ]*\) .*/\1/p')" >/dev/null 2>&1
        ;;
    *)
        [ "$1" = 0 ] || fail "run with keys sent before the first output: exit $1: $2"
        check "run waits for first output before sending" sh -c 'printf "%s\n" "$1" | grep -qx "got early"' _ "$2"
        ;;
    esac
}
# The program is written in Python. Without it the check is skipped when
# the script is run by hand, and fails in CI, where it must not go missing.
no_python() {
    [ -z "${CI:-}" ] || fail "run waits for first output before sending: $1 is needed for this check and is not installed"
    echo "skip - run waits for first output before sending (no $1)"
}
if [ -n "$WINDOWS" ]; then
    # No termios on Windows: the keys typed ahead are read and dropped.
    if command -v python >/dev/null 2>&1; then
        out=$("$HT" run --send early --send '<Enter>' --wait-exit -- python -c 'import msvcrt,time; time.sleep(0.4); [msvcrt.getwch() for _ in iter(msvcrt.kbhit, False)]; print("ready"); print("got", input())' 2>&1) && rc=0 || rc=$?
        held "$rc" "$out"
    else
        no_python python
    fi
elif command -v python3 >/dev/null 2>&1; then
    out=$("$HT" run --send early --send '<Enter>' --wait-exit -- python3 -c 'import sys,termios,time; time.sleep(0.4); termios.tcflush(0, termios.TCIFLUSH); print("ready"); print("got", input())' 2>&1) && rc=0 || rc=$?
    held "$rc" "$out"
else
    no_python python3
fi

# Highlighted rows are named in the default screen output.
"$HT" start "$S-h" --cols 20 --rows 4 -- "$SH" -c 'printf "  Open\r\n\033[7m  Save  \033[m\r\n"; sleep 30' >/dev/null
check "highlighted row in default output" sh -c '"$1" wait "$2" --text Save | grep -qx "\[headterm\] highlighted: row 1 \"Save\""' _ "$HT" "$S-h"
"$HT" kill "$S-h"

# A session with --ttl ends by itself once idle.
"$HT" start "$S-t" --ttl 1 -- sleep 30 >/dev/null
check "ttl is reported" sh -c '"$1" list --json | grep -q "\"ttl_s\":1"' _ "$HT"
sleep 2.5
check "session expired after its ttl" sh -c '! "$1" list | grep -q "^$2 "' _ "$HT" "$S-t"

set +e
err=$("$HT" start "$S" -- /nonexistent/program 2>&1)
rc=$?
set -e
check "exec failure reported by start" sh -c '[ "$1" -ne 0 ] && printf "%s" "$2" | grep -q "FileNotFound"' _ "$rc" "$err"

echo "smoke: all passed"
