#!/bin/sh
# Live checks of the Linux screen and windows: X11 under Xvfb (xterm, xlogo),
# Wayland under sway headless (foot), a headdesk desktop, and text through
# tesseract. Each part is skipped, with a line saying so, when its programs
# are missing. Run by `zig build test` on Linux.
# usage: scripts/screen-linux.sh [path/to/headsight]
#   HEADDESK=path/to/headdesk   the headdesk binary (default ../headdesk/zig-out/bin/headdesk)
set -u
cd "$(dirname "$0")/.."
HS=${1:-zig-out/bin/headsight}
case $HS in /*) ;; *) HS=$(pwd)/$HS ;; esac
HD=${HEADDESK:-$(pwd)/../headdesk/zig-out/bin/headdesk}

WORK=$(mktemp -d /tmp/hs-screen.XXXXXX)
export TMPDIR=$WORK
unset DISPLAY WAYLAND_DISPLAY SWAYSOCK HEADSIGHT_DESK HEADSIGHT_TESSERACT
PIDS=
DESK=
FAILS=0
cleanup() {
    for p in $PIDS; do kill "$p" 2>/dev/null; done
    [ -n "$DESK" ] && HEADDESK_DIR=$WORK/hd "$HD" kill "$DESK" >/dev/null 2>&1
    wait 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

pause() { perl -e "select(undef,undef,undef,$1)"; }
failed() {
    FAILS=$((FAILS + 1))
    echo "FAIL: $*" >&2
    [ -n "${GITHUB_ACTIONS:-}" ] && echo "::error::headsight screen-linux: $(printf '%s' "$*" | head -c 500 | tr '\n' ' ')"
}
# run <want exit> <text> -- args: the output must hold the text
run() {
    want=$1; text=$2; shift 3
    out=$("$HS" "$@" 2>&1); got=$?
    if [ "$got" != "$want" ]; then failed "headsight $*: exit $got, want $want; output: $out"; return; fi
    case $out in *"$text"*) echo "ok - headsight $*" ;; *) failed "headsight $*: output lacks '$text': $out" ;; esac
}
# until <seconds> <command...>: waits until the command succeeds
until_ok() {
    n=$(($1 * 10)); shift
    while [ "$n" -gt 0 ]; do "$@" >/dev/null 2>&1 && return 0; pause 0.1; n=$((n - 1)); done
    return 1
}
have() { command -v "$1" >/dev/null 2>&1; }
TESS=no
have tesseract && TESS=yes

# ---- no display ----
run 4 "no display to capture" -- snap
run 4 "no display to capture" -- windows

# ---- X11 ----
x11() {
    D=:$((90 + $$ % 100))
    xargs=""
    if have xauth; then
        export XAUTHORITY=$WORK/xauth
        xauth -f "$XAUTHORITY" add "$D" MIT-MAGIC-COOKIE-1 "$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')" >/dev/null 2>&1
        xargs="-auth $XAUTHORITY"
    fi
    # shellcheck disable=SC2086
    Xvfb "$D" -screen 0 1024x768x24 -nolisten tcp $xargs >/dev/null 2>&1 &
    PIDS="$PIDS $!"
    export DISPLAY=$D
    until_ok 10 test -e "/tmp/.X11-unix/X${D#:}" || { failed "Xvfb did not start"; return; }
    pause 0.3
    xterm -geometry 40x6+40+40 -fa "DejaVu Sans Mono" -fs 16 -bg white -fg black -T "hs fixture" \
        -e sh -c "echo Ready; while [ ! -e $WORK/go ]; do sleep 0.1; done; echo 'Export Done 42'; sleep 120" &
    PIDS="$PIDS $!"
    until_ok 10 sh -c "'$HS' windows | grep -q 'hs fixture'" || { failed "xterm did not show"; return; }
    pause 0.5

    run 0 'app="XTerm" title="hs fixture"' -- windows
    run 0 '"windows":[{"id":' -- windows --json
    XID=$("$HS" windows | sed -n 's/^id=\([0-9]*\) app="XTerm".*/\1/p' | head -1)
    run 0 "snap source=window" -- snap --window "$XID"
    run 0 "snap source=screen size=1024x768 pixel_scale=1" -- snap
    run 0 "region=100,100,200,50" -- snap --region 100,100,200,50
    run 0 "snap source=window" -- snap --window "hs fixture" --name xbase
    run 0 "still after=" -- wait --still --window "hs fixture" --timeout 10
    run 1 "timeout after=" -- wait --change --window "hs fixture" --timeout 1
    (pause 1; touch "$WORK/go") &
    run 0 "changed after=" -- wait --change --window "hs fixture" --timeout 10
    run 0 "changed after=0" -- wait --change --since xbase --timeout 5
    run 0 "boxes=" -- diff --since xbase
    out=$("$HS" diff --since xbase 2>&1)
    case $out in *"boxes=0"*) failed "diff found nothing: $out" ;; *) echo "ok - diff found the new line" ;; esac
    if [ $TESS = yes ]; then
        run 0 "Export Done 42" -- text --window "hs fixture"
        run 0 'found="Export Done 42"' -- wait --text "export done" --window "hs fixture" --timeout 20
    fi
    # the whole screen, frames at the default rate, while nothing changes
    run 0 "still after=" -- wait --still --timeout 10
    # a window that closes while watched
    xlogo -geometry 100x100+600+400 &
    LOGO=$!
    PIDS="$PIDS $LOGO"
    until_ok 10 sh -c "'$HS' windows | grep -q xlogo" || failed "xlogo did not show"
    (pause 1; kill $LOGO) &
    run 4 "window gone after=" -- wait --change --window xlogo --timeout 10
    # a display that isn't there, and one over TCP
    DISPLAY=:7999 run 4 "can't connect to the X server" -- snap
    DISPLAY=example.org:0 run 4 "not a local display" -- snap
    # with a wrong cookie the server refuses, and headsight says so
    if [ -n "$xargs" ]; then
        printf 'not an authority file' > "$WORK/badauth"
        XAUTHORITY=$WORK/badauth run 4 "refused the connection" -- snap
    fi
    unset DISPLAY XAUTHORITY
}
if have Xvfb && have xterm && have xlogo; then x11; else echo "skip - X11: Xvfb, xterm or xlogo missing"; fi

# ---- Wayland: sway headless ----
wl() {
    export XDG_RUNTIME_DIR=$WORK/rt
    mkdir -m 700 "$XDG_RUNTIME_DIR"
    printf 'output HEADLESS-1 resolution 1280x720\ndefault_border none\nxwayland disable\n' > "$WORK/sway.cfg"
    WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1 sway -c "$WORK/sway.cfg" >"$WORK/sway.log" 2>&1 &
    PIDS="$PIDS $!"
    until_ok 10 sh -c "ls $XDG_RUNTIME_DIR/sway-ipc.* && ls $XDG_RUNTIME_DIR/wayland-?" || { failed "sway did not start: $(tail -3 "$WORK/sway.log")"; return; }
    export WAYLAND_DISPLAY
    WAYLAND_DISPLAY=$(basename "$(ls "$XDG_RUNTIME_DIR"/wayland-? | head -1)")
    export SWAYSOCK
    SWAYSOCK=$(ls "$XDG_RUNTIME_DIR"/sway-ipc.* | head -1)
    foot -o colors.background=ffffff -o colors.foreground=000000 -f "DejaVu Sans Mono:size=16" -T "hs wfixture" \
        sh -c "echo Ready; while [ ! -e $WORK/wgo ]; do sleep 0.1; done; echo 'Saved 7 files'; sleep 120" >/dev/null 2>&1 &
    PIDS="$PIDS $!"
    until_ok 10 sh -c "'$HS' windows | grep -q 'hs wfixture'" || { failed "foot did not show"; return; }
    pause 0.5

    run 0 'app="foot" title="hs wfixture"' -- windows
    run 0 "snap source=screen size=1280x720 pixel_scale=1" -- snap
    run 0 "snap source=window size=1280x720" -- snap --window wfixture --name wbase
    run 0 "still after=" -- wait --still --timeout 10
    run 1 "timeout after=" -- wait --change --timeout 1
    (pause 1; touch "$WORK/wgo") &
    run 0 "changed after=" -- wait --change --window wfixture --timeout 10
    run 0 "boxes=" -- diff --since wbase
    if [ $TESS = yes ]; then
        run 0 "Saved 7 files" -- text --window wfixture --region 0,0,600,200
        run 0 'found="Saved 7 files"' -- wait --text "saved 7" --timeout 20
    fi
    # without sway's IPC there is the screen, not windows
    SWAYSOCK= run 0 "snap source=screen" -- snap
    env -u SWAYSOCK "$HS" windows >"$WORK/o" 2>&1
    grep -q "need sway's IPC" "$WORK/o" && echo "ok - windows without sway's IPC says why" || failed "windows without SWAYSOCK: $(cat "$WORK/o")"
    unset WAYLAND_DISPLAY SWAYSOCK XDG_RUNTIME_DIR
}
if have sway && have foot; then wl; else echo "skip - Wayland: sway or foot missing"; fi

# ---- headdesk ----
hd() {
    export HEADDESK_DIR=$WORK/hd
    DESK=hs$$
    "$HD" start "$DESK" -- "$(dirname "$HD")/headdesk-testclient" >"$WORK/hd.log" 2>&1 || { failed "headdesk start: $(cat "$WORK/hd.log")"; return; }
    "$HD" wait "$DESK" --windows 1 >/dev/null 2>&1
    export HEADSIGHT_DESK=$DESK
    run 0 "id=" -- windows
    run 0 "snap source=screen size=1280x800" -- snap --name dbase
    run 0 "snap source=window" -- snap --window ""
    run 0 "still after=" -- wait --still --timeout 10
    run 0 "boxes=0" -- diff --since dbase
    HEADSIGHT_DESK=nosuchdesk run 4 "no headdesk desktop named nosuchdesk" -- snap
    unset HEADSIGHT_DESK
    # headdesk is a Wayland server without screencopy: what GNOME and KDE look like to headsight
    WAYLAND_DISPLAY=$HEADDESK_DIR/$DESK/rt/wayland-0 run 4 "xdg-desktop-portal" -- snap
    unset HEADDESK_DIR
}
if [ -x "$HD" ] && [ -x "$(dirname "$HD")/headdesk-testclient" ]; then hd; else echo "skip - headdesk: $HD not built"; fi

# ---- text without tesseract ----
HEADSIGHT_TESSERACT=/nonexistent DISPLAY=:1 run 4 "tesseract, which is not installed" -- text
[ $TESS = yes ] || echo "skip - text recognition: tesseract missing"

if [ "$FAILS" -gt 0 ]; then echo "screen-linux: $FAILS failed"; exit 1; fi
echo "screen-linux: all ok"
