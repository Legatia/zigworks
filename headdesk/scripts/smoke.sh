#!/bin/sh
# End-to-end test: a desktop with the test client in it, driven through
# the command line. usage: smoke.sh [headdesk] [headdesk-testclient]
set -u
HD=${1:-zig-out/bin/headdesk}
TC=${2:-zig-out/bin/headdesk-testclient}
case $HD in /*) ;; *) HD=$PWD/$HD ;; esac
case $TC in /*) ;; *) TC=$PWD/$TC ;; esac

WORK=$(mktemp -d /tmp/hd-smoke.XXXXXX)
export HEADDESK_DIR=$WORK/d
D=smoke-$$
FAILS=0
SKIPS=0
SKIPPED=

export HEADDESK_BOXES=$WORK/boxes
BOX=box-$$

cleanup() {
    "$HD" kill "$D" >/dev/null 2>&1
    "$HD" kill "$D-2" >/dev/null 2>&1
    "$HD" kill "$D-b" >/dev/null 2>&1
    "$HD" kill "$D-r" >/dev/null 2>&1
    "$HD" kill "$D-f1" >/dev/null 2>&1
    "$HD" kill "$D-f2" >/dev/null 2>&1
    "$HD" kill "$D-x" >/dev/null 2>&1
    "$HD" kill "$D-xf" >/dev/null 2>&1
    "$HD" kill "$D-xb" >/dev/null 2>&1
    "$HD" kill "$D-dm" >/dev/null 2>&1
    "$HD" box delete "$BOX-x" >/dev/null 2>&1
    "$HD" kill "$D-k" >/dev/null 2>&1
    "$HD" kill "$D-d" >/dev/null 2>&1
    "$HD" box delete "$BOX" >/dev/null 2>&1
    rm -rf "$WORK"
}
trap cleanup EXIT

# One failed check: counted, printed, and on GitHub also shown as an
# annotation on the run (the first 600 characters, on one line).
failed() {
    FAILS=$((FAILS + 1))
    echo "FAIL: $*" >&2
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
        echo "::error::$(printf '%s' "$*" | xargs | cut -c1-600)"
    fi
}

# skip 'what did not run, and what is missing': printed, counted, and said
# again in the script's last line, so that a run that passed shows it.
skip() {
    SKIPS=$((SKIPS + 1))
    SKIPPED="$SKIPPED$SKIPS. $*; "
    echo "skip - $*"
}

# compiles FILE: libxkbcommon takes the keymap in FILE (xkbcli 1.6 exits 1
# even for keymaps it compiled, so its output is what counts)
compiles() {
    c=$(tr -d '\000' <"$1" | xkbcli compile-keymap --from-xkb 2>&1)
    case $c in *ERROR*) return 1 ;; *xkb_symbols*) return 0 ;; *) return 1 ;; esac
}

# expect CODE 'text the output must hold' -- headdesk arguments...
expect() {
    want=$1
    text=$2
    shift 3
    out=$("$HD" "$@" 2>&1)
    code=$?
    if [ "$code" != "$want" ]; then
        failed "headdesk $*: exit $code, expected $want: $out"
        return
    fi
    case $out in
    *"$text"*) echo "ok - headdesk $*" ;;
    *)
        failed "headdesk $*: output lacks '$text': $out"
        ;;
    esac
}

# await 'text' -- headdesk arguments...: runs the command again and again
# until its output holds the text, 20 s at most. For what a program in a
# box does in its own time: making a box takes a slow machine a second.
await() {
    text=$1
    shift 2
    tries=0
    while [ "$tries" -lt 200 ]; do
        case $("$HD" "$@" 2>&1) in *"$text"*) return 0 ;; esac
        tries=$((tries + 1))
        sleep 0.1
    done
    return 1
}

# lacks 'text the output must not hold' -- headdesk arguments...
lacks() {
    text=$1
    shift 2
    out=$("$HD" "$@" 2>&1)
    case $out in
    *"$text"*)
        failed "headdesk $*: output holds '$text': $out"
        ;;
    *) echo "ok - headdesk $* (without '$text')" ;;
    esac
}

expect 0 "usage: headdesk" -- help
# the version is build.zig.zon's (the build runs this script from the tool's directory)
VERSION=$(sed -n 's/^ *\.version = "\([^"]*\)".*/\1/p' build.zig.zon 2>/dev/null)
expect 0 "headdesk $VERSION" -- version
expect 2 "usage: headdesk" --
expect 2 "unknown command" -- frobnicate
expect 4 "no desktop named" -- windows nosuchdesk
expect 4 "no desktop named" -- output nosuchdesk
expect 2 "name is 1 to 32" -- windows 'bad/name'
expect 2 "needs a program" -- start "$D"
expect 2 "WIDTHxHEIGHT" -- start "$D" --size big -- "$TC"

# a desktop, and the window the test client opens
expect 0 "started $D pid=" -- start "$D" --size 640x400 -- "$TC" "first window" --keymap-out "$WORK/keymap-us.xkb"
expect 2 "already running" -- start "$D" -- "$TC"
expect 0 "settled" -- wait "$D" --windows 1
expect 0 'window 1 toplevel at=0,0 size=640x400 keyboard app=headdesk.testclient title="first window"' -- windows "$D"
expect 0 "$D size=640x400 windows=1 clients=1 running" -- status "$D"
expect 0 "$D size=640x400" -- list
expect 0 "configure 640x400" -- output "$D"
expect 0 "keymap format 1" -- output "$D"
lacks "unknown" -- status "$D"

# pictures
expect 0 "size=640x400" -- shot "$D" "$WORK/desk.png"
expect 0 "size=640x400" -- shot "$D" "$WORK/win.png" --window 1
expect 2 "no window 9" -- shot "$D" "$WORK/x.png" --window 9
if [ "$(head -c 4 "$WORK/desk.png" | tail -c 3)" = PNG ]; then echo "ok - the shot is a PNG file"; else
    failed "the shot is not a PNG file"
fi

# a click on the button opens a menu: a second window, placed under the button
expect 0 "at=50,40 window=1" -- click "$D" 50 40
expect 0 "windows=2 changed=20,60,120x80" -- wait "$D" --windows 2
expect 0 "window 2 popup at=20,60 size=120x80 parent=1 keyboard" -- windows "$D"
expect 0 "popup configure 20,60 120x80" -- output "$D"
expect 0 "size=120x80" -- shot "$D" "$WORK/menu.png" --window 2

# a click in the menu, by the menu's own coordinates: it closes and the button changes
expect 0 "at=60,100 window=2" -- click "$D" 40 40 --window 2
expect 0 "windows=1 changed=20,20,120x120" -- wait "$D"
lacks "window 2" -- windows "$D"
expect 0 "enter popup 40,40" -- output "$D"

# a click outside every window of the app that holds a menu open closes the menu
expect 0 "window=1" -- click "$D" 50 40
expect 0 "windows=2" -- wait "$D" --windows 2
expect 0 "window=1" -- click "$D" 400 300
expect 0 "windows=1" -- wait "$D"
expect 0 "popup closed" -- output "$D"

# keys and text
expect 0 "" -- key "$D" a
expect 0 "changed=0,0,10x6" -- wait "$D"
expect 0 "key 30 down" -- output "$D"
# (the app reads its keys in its own time: a key just sent is waited for,
# and what came before it is then there)
expect 0 "" -- key "$D" ctrl+s Return
await "key 28 down" -- output "$D" || failed "Return did not reach the app: $("$HD" output "$D" | tail -3)"
expect 0 "modifiers 4" -- output "$D"
expect 0 "" -- type "$D" 'Hi!'
await "key 35 down" -- output "$D" || failed "the typed H did not reach the app: $("$HD" output "$D" | tail -3)"
expect 0 "modifiers 1" -- output "$D"
expect 2 "no such key" -- key "$D" nosuchkey
expect 2 "not UTF-8" -- type "$D" "$(printf 'a\377')"
expect 2 "control character" -- type "$D" "$(printf 'a\007')"

# any text: characters the layout lacks go on spare keys, with a new keymap first
expect 0 "" -- key "$D" Escape
expect 0 "" -- type "$D" 'Grüße ✓ 😀 Привет'
await 'typed "Grüße ✓ 😀 Привет"' -- output "$D" || failed "the app did not see the text typed: $("$HD" output "$D" | grep typed | tail -1)"
expect 0 "keymap sent" -- log "$D"
expect 0 "layout=us" -- status "$D"
expect 0 "" -- key "$D" ctrl+é
await "key 193 down" -- output "$D" || failed "ctrl+é did not reach the app on a spare key"

# the clipboard: the app copies and headdesk pastes; headdesk copies and the app pastes
expect 0 "" -- key "$D" ctrl+c
await 'copied "Grüße ✓ 😀 Привет"' -- output "$D" || failed "the app did not copy"
expect 0 "Grüße ✓ 😀 Привет" -- paste "$D"
expect 0 "text/plain;charset=utf-8" -- paste "$D" --types
expect 0 "set by client 1" -- log "$D"
expect 0 "copied bytes=20" -- copy "$D" 'from headdesk ✓ é'
expect 0 "" -- key "$D" ctrl+v
await 'pasted "from headdesk ✓ é"' -- output "$D" || failed "the app did not paste: $("$HD" output "$D" | tail -3)"
expect 0 "from headdesk ✓ é" -- paste "$D"
expect 2 "not offered as" -- paste "$D" --mime image/png
expect 1 "primary selection is empty" -- paste "$D" --primary
expect 0 "copied" -- copy "$D" --primary 'middle'
expect 0 "middle" -- paste "$D" --primary
expect 0 "copied" -- copy "$D" --mime text/x-mine 'x'
expect 0 "text/x-mine" -- paste "$D" --types
# text that starts with -- goes after a lone --; before it, it is an option
expect 2 "unknown option --from" -- copy "$D" '--from headdesk'
expect 0 "copied bytes=15" -- copy "$D" -- '--from headdesk'
expect 0 "--from headdesk" -- paste "$D"
expect 0 "copied bytes=2" -- copy "$D" --mime text/x-mine -- --
expect 0 "copied" -- copy "$D" 'from headdesk ✓ é'
if command -v xkbcli >/dev/null 2>&1; then
    if compiles "$WORK/keymap-us.xkb"; then echo "ok - libxkbcommon compiles the keymap with spare keys"; else
        failed "libxkbcommon does not compile the keymap: $(tr -d '\000' <"$WORK/keymap-us.xkb" | xkbcli compile-keymap --from-xkb 2>&1 | head -5)"
    fi
else
    skip "no xkbcli (package libxkbcommon-tools): the keymaps headdesk writes were not compiled with libxkbcommon"
fi
expect 0 "" -- scroll "$D" 3
expect 0 "settled" -- wait "$D"
expect 0 "scroll axis 0 by 45" -- output "$D"

# nothing happens: the wait says so, and a wait for a window that never comes times out
expect 0 "changed=none" -- wait "$D" --idle 100
expect 1 "timeout" -- wait "$D" --windows 5 --idle 50 --timeout 300
expect 2 "off the desktop" -- click "$D" 5000 5
# a number that is not one is a wrong command, not the default
expect 2 "--timeout is not a number" -- wait "$D" --timeout 5s
expect 2 "--idle is not a number" -- wait "$D" --idle fast
expect 2 "--windows is not a number" -- wait "$D" --windows two
expect 2 "--since is not a number" -- log "$D" --since last

# the log holds input and drawing in order
expect 0 "button left down" -- log "$D"
expect 0 "window 2 opens: popup" -- log "$D"
expect 0 "draw window 1" -- log "$D"
expect 0 "key ctrl+s" -- log "$D"

# a second program on the same desktop: its window goes in front, a click on the first brings that back
expect 0 "pid=" -- exec "$D" -- "$TC" "second window"
expect 0 "windows=2" -- wait "$D" --windows 2
expect 0 'title="second window"' -- windows "$D"
expect 0 "clients=2" -- status "$D"
expect 0 "" -- focus "$D" 1
expect 0 'window 1 toplevel at=0,0 size=640x400 keyboard' -- windows "$D"
expect 0 "" -- close "$D" 1
expect 0 "settled" -- wait "$D" --idle 200
lacks 'title="first window"' -- windows "$D"
expect 0 "exited=0" -- status "$D"

# freezing: an app that draws on every frame stops, one step lets one frame through
expect 0 "started $D-2" -- start "$D-2" --size 320x200 -- "$TC" --frames
# (while it draws all the time, a wait never finds it settled)
expect 1 "timeout" -- wait "$D-2" --windows 1 --idle 100 --timeout 500
expect 0 "frozen" -- freeze "$D-2"
"$HD" wait "$D-2" --idle 150 >/dev/null
before=$("$HD" output "$D-2" | grep -c '^frame ')
expect 0 "changed=none" -- wait "$D-2" --idle 200
expect 0 "1 waiting=yes" -- step "$D-2"
"$HD" wait "$D-2" --idle 150 >/dev/null
after=$("$HD" output "$D-2" | grep -c '^frame ')
if [ "$after" = $((before + 1)) ]; then echo "ok - one step, one frame ($before to $after)"; else
    failed "a step let $((after - before)) frames through, expected 1"
fi
expect 2 "number of frames is not a number" -- step "$D-2" two
expect 2 "frozen desktop" -- step "$D"
expect 0 "running" -- thaw "$D-2"
sleep 0.3
later=$("$HD" output "$D-2" | grep -c '^frame ')
if [ "$later" -gt $((after + 3)) ]; then echo "ok - thawed, frames run again"; else
    failed "after thaw only $((later - after)) frames"
fi

# a recording: the log, the inputs, a picture per change, and a page; then the same inputs again
expect 0 "started $D-r" -- start "$D-r" --size 320x200 -- "$TC" recorded
expect 0 "settled" -- wait "$D-r" --windows 1
expect 2 "--fps is not a number" -- record "$D-r" "$WORK/rec" --fps fast
expect 2 "nothing is being recorded" -- record "$D-r" --stop
expect 0 "recording dir=$WORK/rec fps=20" -- record "$D-r" "$WORK/rec" --fps 20
expect 2 "already running" -- record "$D-r" "$WORK/rec2"
expect 0 "window=1" -- click "$D-r" 50 40
expect 0 "windows=2" -- wait "$D-r" --windows 2
expect 0 "window=2" -- click "$D-r" 40 40 --window 2
expect 0 "windows=1" -- wait "$D-r"
expect 0 "" -- key "$D-r" a ctrl+s
expect 0 "" -- type "$D-r" 'Hü✓'
expect 0 "copied" -- copy "$D-r" 'recorded ✓'
expect 0 "drag=dropped window=1" -- drag "$D-r" 30 90 100 150
expect 0 "settled" -- wait "$D-r"
expect 0 "inputs=6 dir=$WORK/rec" -- record "$D-r" --stop
if [ "$(wc -l <"$WORK/rec/inputs.txt")" = 6 ] && grep -q "layout us" "$WORK/rec/meta.txt" && [ -s "$WORK/rec/frames/000003.png" ] && grep -q "20,60,120x80" "$WORK/rec/frames.txt" && grep -q "button left down" "$WORK/rec/events.txt" && grep -q "frames/" "$WORK/rec/index.html"; then echo "ok - the recording has its inputs, pictures, log and page"; else
    failed "the recording is incomplete: $(ls "$WORK/rec" "$WORK/rec/frames" | xargs) $(cat "$WORK/rec/frames.txt" | xargs)"
fi
expect 0 "" -- kill "$D-r"
expect 0 "started $D-r" -- start "$D-r" --size 320x200 -- "$TC" again
expect 0 "settled" -- wait "$D-r" --windows 1
expect 0 "replayed inputs=6 picture=same" -- replay "$D-r" "$WORK/rec" --settle
await 'dropped "dragged from again"' -- output "$D-r" || failed "the replayed drag was not dropped"
expect 0 "recorded ✓" -- paste "$D-r"
expect 0 "" -- kill "$D-r"
# a desktop that is not as the recording's was ends up looking different
expect 0 "started $D-r" -- start "$D-r" --size 320x200 -- "$TC" other
expect 0 "settled" -- wait "$D-r" --windows 1
expect 0 "" -- key "$D-r" z
expect 1 "replayed inputs=6 picture=differs" -- replay "$D-r" "$WORK/rec" --settle
expect 0 "" -- kill "$D-r"
expect 2 "the recording is of a 320x200 desktop" -- replay "$D" "$WORK/rec"
expect 2 "no recording in" -- replay "$D" "$WORK/norec"

# frozen from the start: frames come only by steps, each 16 ms later on the apps' clock,
# so two runs of the same steps look the same whatever the real time between them
for run in 1 2; do
    expect 0 "started $D-f$run" -- start "$D-f$run" --frozen --size 320x200 -- "$TC" --frames
    expect 0 "settled" -- wait "$D-f$run" --windows 1 --idle 150
    expect 0 "frozen" -- status "$D-f$run"
    lacks "frame 1" -- output "$D-f$run"
    [ "$run" = 2 ] && sleep 0.4
    expect 0 "frames=5 quiet=no" -- step "$D-f$run" 5 --until-quiet
    "$HD" wait "$D-f$run" --idle 150 >/dev/null
    expect 0 "frame 5 +16" -- output "$D-f$run"
    lacks "frame 6" -- output "$D-f$run"
    expect 0 "clock=80ms" -- status "$D-f$run"
done
first=$("$HD" hash "$D-f1")
second=$("$HD" hash "$D-f2")
if [ -n "$first" ] && [ "$first" = "$second" ]; then echo "ok - two frozen runs of five frames look the same ($first)"; else
    failed "two frozen runs differ: $first and $second"
fi
expect 0 "frames=3 quiet=no" -- step "$D-f1" 3 --until-quiet
"$HD" wait "$D-f1" --idle 150 >/dev/null
third=$("$HD" hash "$D-f1")
if [ "$third" != "$first" ]; then echo "ok - three frames more look different"; else
    failed "the picture did not change after three more frames"
fi
expect 0 "" -- kill "$D-f1"
expect 0 "" -- kill "$D-f2"
# an app that asks for no frames is quiet at once, and the recording replays frozen
expect 0 "started $D-f1" -- start "$D-f1" --frozen --size 320x200 -- "$TC" frozen
expect 0 "settled" -- wait "$D-f1" --windows 1 --idle 150
expect 0 "frames=0 quiet=yes" -- step "$D-f1" --until-quiet
# output is this desktop's: not the frames the desktop of the same name printed before
lacks "frame 5 +16" -- output "$D-f1"
expect 0 "replayed inputs=6 picture=same" -- replay "$D-f1" "$WORK/rec" --frozen
expect 0 "frozen" -- status "$D-f1"
expect 2 "choose one" -- replay "$D-f1" "$WORK/rec" --frozen --settle
expect 0 "" -- kill "$D-f1"

# GPU buffers: the same picture handed over as a dma-buf looks the same as in shared memory
# (a memfd stands in for the dma-buf; a real one from /dev/udmabuf where this system lets us)
expect 0 "started $D-dm" -- start "$D-dm" --size 320x200 -- "$TC" same
expect 0 "settled" -- wait "$D-dm" --windows 1
shm_hash=$("$HD" hash "$D-dm")
expect 0 "" -- kill "$D-dm"
expect 0 "started $D-dm" -- start "$D-dm" --size 320x200 -- "$TC" --dmabuf same
expect 0 "settled" -- wait "$D-dm" --windows 1
expect 0 "dmabuf 320x200 sent" -- output "$D-dm"
expect 0 "binds zwp_linux_dmabuf_v1 v3" -- log "$D-dm"
expect 0 "dmabuf 320x200 format 34325258 taken" -- log "$D-dm"
if [ "$("$HD" hash "$D-dm")" = "$shm_hash" ]; then echo "ok - a dma-buf shows the same picture as shared memory"; else
    failed "the dma-buf picture differs from the shared-memory one"
fi
expect 0 "at=50,40 window=1" -- click "$D-dm" 50 40
expect 0 "windows=2 changed=20,60,120x80" -- wait "$D-dm" --windows 2
lacks "refused" -- status "$D-dm"
expect 0 "" -- kill "$D-dm"
# a layout that can't be read without a GPU is refused, and status says why
expect 0 "started $D-dm" -- start "$D-dm" --size 320x200 -- "$TC" --dmabuf-tiled same
await "dmabuf failed" -- output "$D-dm"
expect 0 "dmabuf failed" -- output "$D-dm"
expect 0 "refused dmabuf: a modifier other than LINEAR" -- status "$D-dm"
lacks "window 1" -- windows "$D-dm"
expect 0 "" -- kill "$D-dm"
expect 0 "started $D-dm" -- start "$D-dm" --size 320x200 -- "$TC" --udmabuf same
await "udmabuf" -- output "$D-dm"
if "$HD" output "$D-dm" | grep -q "no udmabuf"; then
    skip "no udmabuf here ($("$HD" output "$D-dm" | grep "no udmabuf" | head -1 | tr -d "\n"); the udmabuf module, and /dev/udmabuf open to this user): a real dma-buf was not read"
else
    expect 0 "settled" -- wait "$D-dm" --windows 1
    expect 0 "dmabuf 320x200 sent (udmabuf)" -- output "$D-dm"
    if [ "$("$HD" hash "$D-dm")" = "$shm_hash" ]; then echo "ok - a real dma-buf (udmabuf) shows the same picture"; else
        failed "the udmabuf picture differs from the shared-memory one"
    fi
fi
expect 0 "" -- kill "$D-dm"

# X11 apps through Xwayland, with headdesk's window manager: the test client's X mode
if command -v Xwayland >/dev/null 2>&1; then
    expect 0 "started $D-x pid=" -- start "$D-x" --x11 --size 640x400 -- "$TC" --x11 "x window"
    expect 0 "settled" -- wait "$D-x" --windows 1
    expect 0 'window 1 toplevel at=0,0 size=640x400 keyboard app=HeaddeskTest x11 title="x window"' -- windows "$D-x"
    expect 0 "x11 display=:" -- status "$D-x"
    expect 0 "x11 configure 640x400 at 0,0" -- output "$D-x"
    expect 0 "binds xwayland_shell_v1" -- log "$D-x"
    expect 0 "size=640x400" -- shot "$D-x" "$WORK/x.png" --window 1
    # the X window looks exactly as the Wayland one
    expect 0 "started $D-xf" -- start "$D-xf" --size 640x400 -- "$TC" "x window"
    expect 0 "settled" -- wait "$D-xf" --windows 1
    if [ "$("$HD" hash "$D-x")" = "$("$HD" hash "$D-xf")" ]; then echo "ok - the X window's picture is the Wayland one's"; else
        failed "the X window's picture differs from the Wayland window's"
    fi
    expect 0 "" -- kill "$D-xf"
    # a click on the button maps the menu: an override-redirect window, a popup here
    expect 0 "at=50,40 window=1" -- click "$D-x" 50 40
    expect 0 "windows=2 changed=20,60,120x80" -- wait "$D-x" --windows 2
    expect 0 "window 2 popup at=20,60 size=120x80 parent=1 x11" -- windows "$D-x"
    expect 0 "x11 button 1 down at 50,40 in window" -- output "$D-x"
    expect 0 "at=60,100 window=2" -- click "$D-x" 40 40 --window 2
    expect 0 "windows=1 changed=20,20,120x120" -- wait "$D-x"
    expect 0 "x11 button 1 down at 40,40 in menu" -- output "$D-x"
    lacks "window 2" -- windows "$D-x"
    # keys: X key codes are the Linux ones plus 8; in X a shift is a key press too
    expect 0 "" -- key "$D-x" a
    expect 0 "" -- type "$D-x" 'Hi'
    expect 0 "changed=0,0,40x6" -- wait "$D-x"
    expect 0 "x11 key 38 down" -- output "$D-x"
    expect 0 "x11 key 50 down" -- output "$D-x"
    expect 0 "x11 key 31 down" -- output "$D-x"
    # a second X app: on top with the keyboard; focus and close reach X
    expect 0 "x11=:" -- exec "$D-x" --x11 -- "$TC" --x11 second
    expect 0 "windows=2" -- wait "$D-x" --windows 2
    expect 0 'window 3 toplevel at=0,0 size=640x400 keyboard app=HeaddeskTest x11 title="second"' -- windows "$D-x"
    expect 0 "" -- focus "$D-x" 1
    expect 0 'window 1 toplevel at=0,0 size=640x400 keyboard' -- windows "$D-x"
    expect 0 "x11 window manager ready" -- log "$D-x"
    expect 0 "" -- close "$D-x" 1
    expect 0 "settled" -- wait "$D-x"
    lacks 'title="x window"' -- windows "$D-x"
    expect 0 "x11 closed by the window manager" -- output "$D-x"
    expect 0 "exited=0" -- status "$D-x"
    expect 0 "window 1 opens: toplevel" -- log "$D-x"
    # a Wayland app on the same desktop gets DISPLAY too, and keeps to Wayland
    expect 0 "pid=" -- exec "$D-x" -- "$TC" wayland
    expect 0 "windows=2" -- wait "$D-x" --windows 2
    expect 0 'title="wayland"' -- windows "$D-x"
    expect 0 "" -- kill "$D-x"
    # frozen: X windows' pictures stop with the rest, and a step lets one through
    expect 0 "started $D-x" -- start "$D-x" --x11 --size 320x200 -- "$TC" --x11 --frames anim
    expect 1 "timeout" -- wait "$D-x" --windows 1 --idle 100 --timeout 600
    expect 0 "frozen" -- freeze "$D-x"
    "$HD" wait "$D-x" --idle 150 >/dev/null
    h1=$("$HD" hash "$D-x")
    sleep 0.3
    h2=$("$HD" hash "$D-x")
    expect 0 "waiting=yes" -- step "$D-x"
    "$HD" wait "$D-x" --idle 150 >/dev/null
    h3=$("$HD" hash "$D-x")
    if [ "$h1" = "$h2" ] && [ "$h2" != "$h3" ]; then echo "ok - a frozen X window stands still and moves when stepped"; else
        failed "frozen X window: $h1 $h2 then $h3 after a step"
    fi
    expect 0 "" -- kill "$D-x"
    # recorded on X, replayed on X
    expect 0 "started $D-x" -- start "$D-x" --x11 --size 320x200 -- "$TC" --x11 rec
    expect 0 "settled" -- wait "$D-x" --windows 1
    expect 0 "recording" -- record "$D-x" "$WORK/xrec"
    expect 0 "window=1" -- click "$D-x" 50 40
    expect 0 "windows=2" -- wait "$D-x" --windows 2
    expect 0 "window=2" -- click "$D-x" 40 40 --window 2
    expect 0 "" -- key "$D-x" a
    expect 0 "settled" -- wait "$D-x"
    expect 0 "inputs=3" -- record "$D-x" --stop
    expect 0 "" -- kill "$D-x"
    expect 0 "started $D-x" -- start "$D-x" --x11 --size 320x200 -- "$TC" --x11 rec
    expect 0 "settled" -- wait "$D-x" --windows 1
    expect 0 "replayed inputs=3 picture=same" -- replay "$D-x" "$WORK/xrec" --settle
    expect 0 "" -- kill "$D-x"
    # X in a box: Xwayland runs inside, and the box ends with the desktop
    if "$HD" check >/dev/null 2>&1; then
        expect 0 "box=$BOX-x x11=:" -- start "$D-xb" --x11 --sandbox --box "$BOX-x" --size 320x200 --share-ro "$(dirname "$TC")" -- "$TC" --x11 boxed
        expect 0 "settled" -- wait "$D-xb" --windows 1
        expect 0 'title="boxed"' -- windows "$D-xb"
        expect 0 "" -- kill "$D-xb"
        expect 4 "no desktop named" -- status "$D-xb"
        expect 0 "" -- box delete "$BOX-x"
    else
        skip "no boxes on this system: X in a box did not run"
    fi
    # exec --x11 starts X on a desktop that had none
    expect 0 "started $D-x" -- start "$D-x" --size 320x200 -- "$TC" first
    lacks "x11 display" -- status "$D-x"
    expect 0 "x11=:" -- exec "$D-x" --x11 -- "$TC" --x11 late
    expect 0 "windows=2" -- wait "$D-x" --windows 2
    expect 0 'x11 title="late"' -- windows "$D-x"
    expect 0 "" -- kill "$D-x"
else
    skip "no Xwayland (package xwayland): the X11 checks did not run"
    expect 2 "X did not start" -- start "$D-x" --x11 -- "$TC" --x11
fi

# a layout read from the system: its own keys, the third level on right Alt
if [ -e /usr/share/X11/xkb/symbols/de ]; then
    expect 0 "layout=de" -- start "$D-k" --layout de --size 320x200 -- "$TC" keys --keymap-out "$WORK/keymap-de.xkb"
    expect 0 "settled" -- wait "$D-k" --windows 1
    expect 0 "layout=de" -- status "$D-k"
    expect 0 "" -- key "$D-k" ctrl+z
    await "key 21 down" -- output "$D-k" || failed "de: ctrl+z did not reach the app as key 21: $("$HD" output "$D-k" | tail -3)"
    expect 0 "" -- key "$D-k" Escape
    expect 0 "" -- type "$D-k" 'zy@ÄöÜß€<>|{}'
    await 'typed "zy@ÄöÜß€<>|{}"' -- output "$D-k" || failed "de: the app did not see the text: $("$HD" output "$D-k" | grep typed | tail -1)"
    expect 0 "modifiers 128" -- output "$D-k"
    # all of it is on the layout: no keymap after the first
    n=$("$HD" output "$D-k" | grep -c '^keymap format')
    if [ "$n" = 1 ]; then echo "ok - de typed without spare keys"; else failed "de: $n keymaps were sent"; fi
    expect 2 "made on layout us" -- replay "$D-k" "$WORK/rec"
    expect 0 "" -- kill "$D-k"
    if command -v xkbcli >/dev/null 2>&1; then
        for l in de fr si 'de(nodeadkeys)'; do
            expect 0 "layout=$l" -- start "$D-k" --layout "$l" --size 320x200 -- "$TC" keys --keymap-out "$WORK/keymap-x.xkb"
            expect 0 "settled" -- wait "$D-k" --windows 1
            if compiles "$WORK/keymap-x.xkb"; then echo "ok - libxkbcommon compiles the $l keymap"; else
                failed "libxkbcommon does not compile the $l keymap"
            fi
            expect 0 "" -- kill "$D-k"
        done
    else
        skip "no xkbcli (package libxkbcommon-tools): the de, fr and si keymaps were not compiled with libxkbcommon"
    fi
else
    skip "no XKB layouts in /usr/share/X11/xkb (package xkb-data): --layout was not tried"
fi
expect 2 "no keyboard layout" -- start "$D-x" --layout nosuchlayout -- "$TC"
expect 2 "XKB layout name" -- start "$D-x" --layout ../x -- "$TC"

# drag and drop between three windows: A refuses everything, B takes a uri-list, C is the source on top
expect 0 "started $D-d" -- start "$D-d" --size 640x400 -- "$TC" A --refuse
expect 0 "settled" -- wait "$D-d" --windows 1
expect 0 "pid=" -- exec "$D-d" -- "$TC" B --size 400x300 --accept-uris
expect 0 "settled" -- wait "$D-d" --windows 2
expect 0 "pid=" -- exec "$D-d" -- "$TC" source --size 200x150
expect 0 "settled" -- wait "$D-d" --windows 3
expect 0 "drag=dropped window=2 type=text/uri-list action=copy" -- drag "$D-d" 30 90 300 100
await 'dropped "file:///tmp/source.txt\r\n"' -- output "$D-d" || failed "B did not get the uri-list: $("$HD" output "$D-d" | grep -i drop)"
await "drag finished" -- output "$D-d" || failed "the source was not told the drop finished"
expect 0 "drag=cancelled" -- drag "$D-d" 30 90 500 350 --steps 5
await "drag cancelled" -- output "$D-d" || failed "the source was not told its drag was cancelled: $("$HD" output "$D-d" | tail -3)"
expect 0 "drag=dropped window=3 type=text/plain;charset=utf-8 action=copy" -- drag "$D-d" 30 90 150 130 --window 3 --steps 3
await 'dropped "dragged from source"' -- output "$D-d" || failed "the source did not get its own drop"
expect 0 "drag=none" -- drag "$D-d" 150 20 160 30
expect 0 "drag starts in window 3" -- log "$D-d"
expect 0 "drop on window 2" -- log "$D-d"
expect 2 "off the desktop" -- drag "$D-d" 0 0 900 10
expect 0 "" -- kill "$D-d"

# names instead of pixels need an app that describes itself; the test client does not
expect 2 "accessibility bus" -- tree "$D"
expect 2 "accessibility bus" -- click "$D" --name Save
expect 2 "accessibility bus" -- find "$D" Save
# after a lone --, a name that starts with -- is a name: the bus is what is missing, not an option
expect 2 "accessibility bus" -- find "$D" --role button -- --save
expect 2 "accessibility bus" -- press "$D" -- --save
expect 2 "accessibility bus" -- fill "$D" --nth 1 -- --field --text
expect 2 "unknown option --save" -- press "$D" --save

# boxes: apps that read the system but write only into a box
expect 2 "go with --sandbox" -- start "$D-b" --no-network -- "$TC"
expect 4 "no box named" -- box diff nosuchbox
expect 2 "needs list, diff" -- box
if why=$("$HD" check 2>&1); then
    marker=headdesk-smoke-$$
    echo secret >"$WORK/secret"
    mkdir "$WORK/shared"
    expect 0 "box=$BOX" -- start "$D-b" --sandbox --box "$BOX" --as-root --size 320x200 --share-ro "$(dirname "$TC")" --share "$WORK/shared" -- "$TC" boxed
    expect 0 "settled" -- wait "$D-b" --windows 1
    expect 0 'title="boxed"' -- windows "$D-b"
    expect 0 "sandbox box=$BOX network=yes user=root shared=2" -- status "$D-b"
    expect 2 "already open" -- start "$D-b2" --sandbox --box "$BOX" -- "$TC"
    expect 2 "is open in a desktop" -- box snapshot "$BOX" early
    expect 0 "$BOX snapshots=0 open" -- box list
    # a second program joins the box: it is root there, writes to the system and its home, and sees none of ours
    expect 0 "pid=" -- exec "$D-b" -- sh -c "echo \"id=\$(id -u) home=\$HOME procs=\$(ls /proc | grep -c '^[0-9]')\"; touch /etc/$marker; echo one >\$HOME/one; cat $WORK/secret 2>/dev/null || echo cannot-read-secret; echo out >$WORK/shared/from-box"
    await "cannot-read-secret" -- output "$D-b"
    expect 0 "id=0 home=/root procs=" -- output "$D-b"
    expect 0 "cannot-read-secret" -- output "$D-b"
    expect 0 "" -- kill "$D-b"
    sleep 0.3
    if [ ! -e "/etc/$marker" ] && [ "$(cat "$WORK/shared/from-box" 2>/dev/null)" = out ]; then echo "ok - the system is untouched and the shared directory was written"; else
        failed "/etc/$marker exists on the system, or the shared directory was not written"
    fi
    expect 0 "added   /etc/$marker" -- box diff "$BOX"
    expect 0 "added   /root/one" -- box diff "$BOX"

    # snapshots: keep, go on, go back
    expect 0 "" -- box snapshot "$BOX" first
    expect 2 "already has a snapshot" -- box snapshot "$BOX" first
    expect 0 "0 changed" -- box diff "$BOX"
    expect 0 "snapshot first" -- box snapshots "$BOX"
    expect 0 "box=$BOX" -- start "$D-b" --sandbox --box "$BOX" --as-root --no-network --size 320x200 -- sh -c "ls \$HOME; ls /etc/$marker; rm \$HOME/one; echo two >\$HOME/two; echo links: \$(ls /sys/class/net | xargs); sleep 0.3"
    await "exited=0" -- status "$D-b"
    expect 0 "/etc/$marker" -- output "$D-b"
    expect 0 "links: lo" -- output "$D-b"
    expect 0 "network=no" -- status "$D-b"
    expect 0 "exited=0" -- status "$D-b"
    expect 0 "" -- kill "$D-b"
    sleep 0.3
    expect 0 "deleted /root/one" -- box diff "$BOX"
    expect 0 "added   /root/two" -- box diff "$BOX"
    expect 2 "no snapshot with that label" -- box restore "$BOX" nosuch
    expect 0 "" -- box restore "$BOX" first
    expect 0 "0 changed" -- box diff "$BOX"
    expect 0 "$BOX snapshots=1 closed" -- box list
    expect 0 "" -- box reset "$BOX"
    lacks "snapshot" -- box snapshots "$BOX"
    expect 0 "" -- box delete "$BOX"
    lacks "$BOX" -- box list
else
    skip "no boxes on this system ($(printf "%s" "$why" | tr "\n" " ")): the sandbox checks did not run"
fi

# the end
expect 0 "" -- kill "$D-2"
expect 0 "" -- kill "$D"
sleep 0.3
expect 4 "no desktop named" -- status "$D"
# what it printed is still on disk, but there is no such desktop any more
expect 4 "no desktop named" -- output "$D"
lacks "$D" -- list

if [ "$FAILS" != 0 ]; then
    echo "$FAILS smoke test(s) failed" >&2
    exit 1
fi
# one line that says what a run that passed did not check
if [ "$SKIPS" = 0 ]; then
    echo "all smoke tests passed; nothing was skipped"
else
    echo "all smoke tests passed; $SKIPS group(s) of checks skipped: $SKIPPED"
fi
