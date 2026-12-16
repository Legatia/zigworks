#!/bin/sh
# CLI checks that need no screen or camera access (they run in CI).
# usage: scripts/smoke.sh [path/to/headsight]
set -u

HS=${1:-zig-out/bin/headsight}
case $HS in /*) ;; *) HS=$(pwd)/$HS ;; esac

STATE=$(mktemp -d /tmp/headsight-smoke.XXXXXX)
export TMPDIR=$STATE
trap 'rm -rf "$STATE"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

# expect <exit code> <text that must appear in stdout+stderr> -- <args...>
expect() {
    want=$1
    text=$2
    shift 3
    out=$("$HS" "$@" 2>&1)
    got=$?
    [ "$got" = "$want" ] || fail "headsight $*: exit $got, want $want; output: $out"
    case $out in *"$text"*) ;; *) fail "headsight $*: output lacks '$text': $out" ;; esac
    echo "ok - headsight $*"
}

expect 0 "snap" -- help
for c in wait diff drop text windows; do
    expect 0 "$c" -- help
done
expect 0 "usage: headsight wait" -- help wait
expect 0 "headsight 0.2.0" -- version
expect 2 "--change" -- wait
expect 2 "--change, --still" -- wait --change --still
expect 2 "X,Y,W,H" -- snap --region 1,2,3
expect 2 "unknown command" -- frobnicate
expect 2 "--since" -- diff
expect 2 'no reference named "missing"' -- drop missing
expect 2 "bad name" -- snap --name ../x

# Output appends when stdout is a file shared by several runs.
OUT=$STATE/out.txt
{ "$HS" version; "$HS" version; "$HS" drop missing; } > "$OUT" 2>&1
[ "$(grep -c 'headsight 0.2.0' "$OUT")" = 2 ] || fail "two runs into one file: $(cat "$OUT")"
grep -q 'no reference named "missing"' "$OUT" || fail "stderr into the same file: $(cat "$OUT")"
echo "ok - output appends to a shared file"

# Hands: every case below is refused while the arguments are read, before
# any permission check, so nothing is ever clicked or typed here.
for c in shot tree find act hash check guard; do
    expect 0 "usage: headsight $c" -- help $c
done
expect 0 "act      click, move" -- help
expect 2 "the file to write" -- shot
expect 2 "headsight windows" -- shot a.png --window Safari
expect 2 "--max is a number" -- tree --max 0
expect 2 "needs --role" -- find ""
expect 2 "click, move, scroll" -- act
expect 2 "unknown act 'drag'" -- act drag
expect 2 "Y is missing" -- act click 1
expect 2 "left, right or middle" -- act click 1 2 --button side
expect 2 "not both" -- act click --name Save 1 2
expect 2 "logs the owner out" -- act key cmd+shift+q
expect 2 "logs the owner out" -- act key Return ctrl+cmd+shift+q
expect 2 "locks the screen" -- act key ctrl+cmd+q
expect 2 "Force Quit" -- act key cmd+option+esc
expect 2 "no such key: hyper+x" -- act key hyper+x
expect 2 "a Mac has no Insert key" -- act key Insert
expect 2 "nothing was typed" -- act type "$(printf 'a\033b')"
expect 2 "one text" -- act type a b
expect 2 "at most 100" -- act scroll 101
expect 2 "headsight windows" -- act focus Safari
expect 2 "the text to put in" -- act fill Name
expect 2 "unexpected argument" -- check now
expect 2 "unexpected argument" -- guard now
expect 0 "Esc was pressed twice within one second" -- help guard

if [ "$(uname)" = Darwin ]; then
    # check never asks macOS for a prompt; 0 when both permissions are on, 1 when not
    chk=$("$HS" check 2>&1)
    got=$?
    case $got in 0 | 1) ;; *) fail "headsight check: exit $got; output: $chk" ;; esac
    for line in "host " "accessibility " "screen-recording " "input-monitoring " "screen "; do
        case $chk in *"$line"*) ;; *) fail "headsight check lacks '$line': $chk" ;; esac
    done
    echo "ok - headsight check (exit $got)"
    # with a permission off, the commands that need it stop before doing anything
    case $chk in *"accessibility no"*)
        expect 3 "permission: Accessibility is off" -- tree
        expect 3 "Accessibility" -- find Save ;;
    esac
    case $chk in *"screen-recording no"*)
        expect 3 "Screen Recording" -- shot "$STATE/s.png"
        expect 3 "Screen Recording" -- hash ;;
    esac
    # guard: without Input Monitoring it stops before it opens anything (so
    # macOS shows no prompt); with it, it says ready and ends with its input
    case $chk in
    *"input-monitoring no"*) expect 3 "Input Monitoring is off" -- guard ;;
    *)
        g=$("$HS" guard < /dev/null 2>&1)
        got=$?
        [ "$got" = 0 ] || fail "headsight guard with its input at an end: exit $got; output: $g"
        case $g in ready*) ;; *) fail "headsight guard did not say ready: $g" ;; esac
        echo "ok - headsight guard says ready and ends with its input"
        ;;
    esac
    # On a CI machine nobody sits at the keyboard, so keys can be sent there:
    # what headsight sends is not heard as the owner's, and what is sent
    # without the mark is. Never on a person's own Mac.
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
        echo "::notice title=headsight check on this machine::$(printf '%s' "$chk" | tr '\n' ';' | head -c 600)"
        case $chk in
        *"input-monitoring no"* | *"accessibility no"* | *"screen locked"*) echo "skip - guard against real keys: a permission is off here, or the screen is locked" ;;
        *)
            mkfifo "$STATE/in"
            "$HS" guard < "$STATE/in" > "$STATE/guard.txt" 2>&1 &
            gp=$!
            exec 9> "$STATE/in"
            heard() { # heard TEXT: within 5 s the guard has said it
                n=0
                until grep -q "$1" "$STATE/guard.txt"; do
                    n=$((n + 1))
                    [ $n -gt 50 ] && return 1
                    sleep 0.1
                done
            }
            heard ready || fail "guard did not say ready: $(cat "$STATE/guard.txt")"
            "$HS" act scroll 1 || fail "act scroll"
            "$HS" act key Escape Escape || fail "act key"
            sleep 1
            [ "$(cat "$STATE/guard.txt")" = ready ] || fail "the guard took headsight's own input for the owner's: $(cat "$STATE/guard.txt")"
            HEADSIGHT_TEST_UNMARKED=1 "$HS" act scroll 1 || fail "act scroll, unmarked"
            heard "touched mouse" || fail "the guard did not hear the wheel: $(cat "$STATE/guard.txt")"
            HEADSIGHT_TEST_UNMARKED=1 "$HS" act key Escape Escape || fail "act key, unmarked"
            heard "touched key" || fail "the guard did not hear a key: $(cat "$STATE/guard.txt")"
            heard stop || fail "the guard did not hear Esc twice: $(cat "$STATE/guard.txt")"
            exec 9>&-
            wait $gp || fail "guard ended with $? when its input ended"
            echo "ok - guard hears keys and the wheel, and not headsight's own"
            echo "::notice title=headsight guard::heard real keys on this machine"
            ;;
        esac
    fi
fi

if [ "$(uname)" = Darwin ]; then
    minos=$(otool -l "$HS" | awk '/LC_BUILD_VERSION/ {f=1} f && /minos/ {print $2; exit}')
    [ "$minos" = 14.0 ] || fail "binary needs macOS $minos; the README promises 14.0"
    echo "ok - binary runs on macOS 14"
fi

if [ "$(uname)" = Linux ]; then
    # Linux without a display: the screen says which variables it needs, before
    # touching anything; without tesseract, text says to install it.
    unset DISPLAY WAYLAND_DISPLAY HEADSIGHT_DESK
    expect 4 "no display to capture: set DISPLAY" -- snap
    expect 4 "no display to capture" -- wait --change --window Terminal
    expect 4 "no display to capture" -- windows
    export HEADSIGHT_TESSERACT=/nonexistent
    expect 4 "tesseract, which is not installed" -- text --source camera
    unset HEADSIGHT_TESSERACT
    expect 4 "no camera matches" -- snap --camera /dev/headsight-no-such-device
    expect 4 "macOS only" -- tree
    expect 4 "macOS only" -- act key Return
    expect 4 "macOS only" -- check
    # without TMPDIR the folder is per user and private
    unset TMPDIR
    "$HS" drop missing >/dev/null 2>&1
    d=/tmp/headsight-$(id -u)
    [ "$(stat -c %a "$d")" = 700 ] || fail "$d is not private: $(stat -c %a "$d")"
    echo "ok - private folder without TMPDIR"
fi
echo "smoke: all ok"
