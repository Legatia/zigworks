#!/bin/sh
# CLI checks that need no screen or camera access (they run in CI). On a CI
# Mac (CI set) with the permissions on, also shot, hash, windows, snap, text,
# tree and find against the real screen; never on a person's own Mac.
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
expect 0 "headsight 0.3.0" -- version
expect 2 "--change" -- wait
expect 2 "--change, --still" -- wait --change --still
expect 2 "X,Y,W,H" -- snap --region 1,2,3
expect 2 "unknown command" -- frobnicate
expect 2 "--since" -- diff
expect 2 'no reference named "missing"' -- drop missing
expect 2 "bad name" -- snap --name ../x
# --no-prompt goes with the commands that look at the screen, and takes no value
expect 2 "--no-prompt does not apply to 'drop'" -- drop missing --no-prompt
expect 2 "--no-prompt takes no value" -- windows --no-prompt=1
expect 0 "--no-prompt" -- help windows
# a lone -- ends the options: "--json" after it is the name
expect 2 'no reference named "--json"' -- drop -- --json
expect 2 "unexpected argument '--json' for 'snap'" -- snap -- --json

# Output appends when stdout is a file shared by several runs.
OUT=$STATE/out.txt
{ "$HS" version; "$HS" version; "$HS" drop missing; } > "$OUT" 2>&1
[ "$(grep -c 'headsight 0.3.0' "$OUT")" = 2 ] || fail "two runs into one file: $(cat "$OUT")"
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
# a lone -- ends the options here too: after it --role is a word, one too many
expect 2 "unexpected argument '--role' for 'find'" -- find -- Save --role
expect 2 "unknown option --force for 'find'" -- find --force
expect 2 "unexpected argument '--nth' for 'act press'" -- act press -- OK --nth
expect 2 "unexpected argument '--x' for 'act fill'" -- act fill -- --name --text --x
expect 2 "one text" -- act type -- x
expect 2 "no such key: --" -- act key -- Return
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
        expect 3 "Screen Recording" -- hash
        # with --no-prompt macOS is not asked to show its prompt
        expect 3 "Screen Recording" -- windows --no-prompt ;;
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
    # On a CI machine with the permissions on (GitHub's Macs have them) the
    # commands that look at the screen and at the apps run for real. Never on
    # a person's own Mac: they would capture what is on it. What is stable is
    # checked (the exit code, a PNG file, the shape of a line); the rest is
    # said, not checked, as in smoke-windows.sh.
    if [ -n "${CI:-}" ]; then
        say() { # say COMMAND EXIT OUTPUT
            echo "mac: headsight $1: exit $2"
            printf '%s\n' "$3" | head -14 | cut -c1-300 | sed 's/^/mac:     /'
        }
        is_png() { [ "$(head -c 8 "$1" | od -An -tx1 | tr -d ' \n')" = 89504e470d0a1a0a ]; }
        E=$STATE/err.txt
        case $chk in
        *"screen-recording no"*) echo "skip - shot, hash, windows, snap and text on the real screen: Screen Recording is off here" ;;
        *)
            out=$("$HS" shot "$STATE/shot.png" 2> "$E")
            got=$?
            [ "$got" = 0 ] || fail "headsight shot: exit $got; output: $out $(cat "$E")"
            case $out in "shot file=$STATE/shot.png size="[1-9]*x[1-9]*" bytes="[1-9]*) ;; *) fail "headsight shot: its line: $out" ;; esac
            is_png "$STATE/shot.png" || fail "headsight shot: $STATE/shot.png is not a PNG file"
            echo "ok - headsight shot writes the display as a PNG file"
            say "shot" $got "$out"

            out=$("$HS" hash 2> "$E")
            got=$?
            [ "$got" = 0 ] || fail "headsight hash: exit $got; output: $out $(cat "$E")"
            case $out in *[!0-9a-f]*) fail "headsight hash: not hex digits: $out" ;; esac
            [ ${#out} = 16 ] || fail "headsight hash: not 16 digits: $out"
            echo "ok - headsight hash prints 16 hex digits"

            "$HS" windows > "$STATE/w.txt" 2> "$E"
            got=$?
            [ "$got" = 0 ] || fail "headsight windows: exit $got; output: $(cat "$STATE/w.txt" "$E")"
            [ -s "$STATE/w.txt" ] || fail "headsight windows printed nothing"
            if [ "$(cat "$STATE/w.txt")" != "(no windows)" ]; then
                odd=$(grep -v -E '^id=[0-9]+ app=".*" title=".*" size=[0-9]+x[0-9]+ at=-?[0-9]+,-?[0-9]+$' "$STATE/w.txt")
                [ -z "$odd" ] || fail "headsight windows: a line of another shape: $odd"
            fi
            echo "ok - headsight windows lists the windows, or says there are none"
            say "windows" $got "$(cat "$STATE/w.txt")"
            out=$("$HS" windows --no-prompt --json 2> "$E")
            got=$?
            [ "$got" = 0 ] || fail "headsight windows --no-prompt --json: exit $got; output: $out $(cat "$E")"
            case $out in '{"windows":['*']}') ;; *) fail "headsight windows --no-prompt --json: $out" ;; esac
            echo "ok - headsight windows --no-prompt --json"
            # one window alone, when there is one
            id=$(sed -n 's/^id=\([0-9][0-9]*\) .*/\1/p' "$STATE/w.txt" | head -1)
            if [ -n "$id" ]; then
                out=$("$HS" shot "$STATE/win.png" --window "$id" 2>&1)
                say "shot --window $id" $? "$out"
                out=$("$HS" hash --window "$id" 2>&1)
                say "hash --window $id" $? "$out"
            fi

            out=$("$HS" snap 2> "$E")
            got=$?
            [ "$got" = 0 ] || fail "headsight snap: exit $got; output: $out $(cat "$E")"
            case $out in "snap source=screen size="[1-9]*x[1-9]*" pixel_scale="*" region=0,0,"*" crop="*".png origin=0,0 scale="*) ;; *) fail "headsight snap: its line: $out" ;; esac
            crop=$(printf '%s\n' "$out" | sed -n 's/.* crop=\([^ ]*\) origin=.*/\1/p')
            is_png "$crop" || fail "headsight snap: the crop $crop is not a PNG file"
            echo "ok - headsight snap saves a crop of the display"
            say "snap" $got "$out"

            out=$("$HS" text 2> "$E")
            got=$?
            [ "$got" = 0 ] || fail "headsight text: exit $got; output: $out $(cat "$E")"
            [ -n "$out" ] || fail "headsight text printed nothing"
            if [ "$out" != "(no text)" ]; then
                odd=$(printf '%s\n' "$out" | grep -v -E '^  ".*" box=[0-9]+,[0-9]+,[0-9]+,[0-9]+$')
                [ -z "$odd" ] || fail "headsight text: a line of another shape: $odd"
            fi
            echo "ok - headsight text reads the display, or says there is no text"
            say "text (the screen)" $got "$out"

            out=$("$HS" snap --name ci 2>&1)
            say "snap --name ci" $? "$out"
            out=$("$HS" diff --since ci 2>&1)
            say "diff --since ci" $? "$out"
            "$HS" drop ci > /dev/null 2>&1
            ;;
        esac
        case $chk in
        *"accessibility no"*) echo "skip - tree and find against real apps: Accessibility is off here" ;;
        *)
            # 1 is an answer too: no app on screen describes itself
            out=$("$HS" tree --max 200 2> "$E")
            got=$?
            case $got in
            0) case $out in 'app "'*) ;; *) fail "headsight tree: it does not start with an app line: $out" ;; esac ;;
            1) case $out$(cat "$E") in *"no app on screen describes itself"*) ;; *) fail "headsight tree: exit 1; output: $out $(cat "$E")" ;; esac ;;
            *) fail "headsight tree: exit $got; output: $out $(cat "$E")" ;;
            esac
            echo "ok - headsight tree reads what the apps say (exit $got)"
            say "tree --max 200" $got "$out"

            out=$("$HS" find "" --role "menu bar item" 2> "$E")
            got=$?
            case $got in
            0)
                odd=$(printf '%s\n' "$out" | grep -v -E '^(click=-?[0-9]+,-?[0-9]+ )?[a-z ]*menu bar item[a-z ]* ".*"')
                [ -z "$odd" ] || fail "headsight find: a line of another shape: $odd"
                ;;
            1) [ "$out" = "nothing is called that" ] || fail "headsight find: exit 1; output: $out $(cat "$E")" ;;
            *) fail "headsight find: exit $got; output: $out $(cat "$E")" ;;
            esac
            echo "ok - headsight find lists things with the point to click (exit $got)"
            say "find \"\" --role \"menu bar item\"" $got "$out"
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
