#!/bin/sh
# The Windows and the Linux desk app against a stand-in harness
# (test/fake_harness.py), in a window: the checks of scripts/smoke.sh (the
# macOS app's), with what differs on these systems. On a data folder with no
# config.ini the app shows "Set up", runs harness init and config set, takes
# the key in a window of the system's own (filled by the test build with its
# fake key, sk-test-not-a-key) and pipes it to harness secret add, starts
# harness and enters; then the page, navigation, the bridge, the menu
# ("Provider and key…" too), the frame and a second start. The stand-in is
# put beside the app as harness (Windows: harness.exe, a small program that
# runs the script), where the release carries harness, and taken out after.
# DESK_SMOKE_HARNESS=PATH runs the setup once more against that real
# harness (its own data folder and file store under the smoke's temp folder,
# HERMES_HOME nowhere, and a provider of its own on a dead local address, so
# no model is ever called). DESK_SMOKE_FAKE=PATH with it (the harness-fake
# built beside that harness) is that provider instead: the first message
# typed in the desk is answered by it, as a model would, and the request it
# got carries the model's name and the key from the key window.
# usage: scripts/smoke-other.sh path/to/harness-desk[.exe] [path/to/fake-harness.exe]
#        (built by `zig build smoke`)
# Windows: run it from Git Bash; needs the WebView2 Runtime, and says SKIP
# without it. Linux: needs a display; without one it runs itself under
# xvfb-run when that is there, and says SKIP otherwise. WebGL 2 and media
# without a click are required here, and only reported on CI, whose runners
# may have no GPU or audio; speech too on Windows (WebKitGTK has none).
set -u

BIN=${1:?usage: smoke-other.sh path/to/harness-desk [path/to/fake-harness.exe]}
case $BIN in /* | ?:*) ;; *) BIN=$(pwd)/$BIN ;; esac
LAUNCHER=${2:-}
HERE=$(cd "$(dirname "$0")/.." && pwd)

case $(uname -s) in
MINGW* | MSYS* | CYGWIN*) OS=windows ;;
Linux) OS=linux ;;
*) echo "SKIP: scripts/smoke.sh is the macOS app's"; exit 0 ;;
esac

PY=python3
if [ $OS = windows ]; then
    PY=python
    if ! reg query 'HKLM\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}' //v pv > /dev/null 2>&1 &&
        ! reg query 'HKCU\Software\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}' //v pv > /dev/null 2>&1; then
        echo "SKIP: the WebView2 Runtime isn't installed here"
        exit 0
    fi
    [ -f "$LAUNCHER" ] || { echo "FAIL: Windows needs the stand-in's program (fake-harness.exe) as the second argument" >&2; exit 1; }
else
    if [ -z "${DISPLAY:-}" ] && [ -z "${WAYLAND_DISPLAY:-}" ]; then
        if command -v xvfb-run > /dev/null 2>&1; then
            exec xvfb-run -a -s "-screen 0 1600x1000x24" "$0" "$BIN"
        fi
        echo "SKIP: no display here, and no xvfb-run"
        exit 0
    fi
fi
command -v $PY > /dev/null 2>&1 || { echo "SKIP: no $PY for the stand-in harness"; exit 0; }
if [ $OS = linux ] && [ -z "${DESK_SMOKE_SOUND:-}" ]; then
    # no sound device is asked for: without a working one (Xvfb, a CI runner)
    # GStreamer can wait on it for good, and the page with it. With every
    # real output ranked out it plays into nothing, which is all the check
    # needs (that play() is allowed). DESK_SMOKE_SOUND=1 uses the machine's.
    export GST_PLUGIN_FEATURE_RANK="pulsesink:NONE,pipewiresink:NONE,alsasink:NONE,jackaudiosink:NONE,osssink:NONE,oss4sink:NONE,openalsink:NONE"
fi
# How long a start may take (a slow machine: DESK_SMOKE_START_S=150).
START_S=${DESK_SMOKE_START_S:-60}
STRICT=yes
[ -n "${CI:-}" ] && STRICT=no

# The folders twice on Windows: as this script reads them (HP, TP, OWNP) and
# as the app and the stand-in see and log them (H, T, OWN).
D=$(mktemp -d "${TMPDIR:-/tmp}/desk-smoke.XXXXXX")
mkdir -p "$D/home"
HP=$D/home
TP=$D/test
BIN_DIR=$(cd "$(dirname "$BIN")" && pwd -P)
if [ $OS = windows ]; then
    native() { cygpath -w "$1"; }
    OWNP=$BIN_DIR/harness.exe
    OWN="$(cygpath -w "$BIN_DIR")\\harness.exe"
    FAKE_HARNESS_PY=$(cygpath -w "$HERE/test/fake_harness.py")
    export FAKE_HARNESS_PY
else
    native() { echo "$1"; }
    OWNP=$BIN_DIR/harness
    OWN=$OWNP
fi
H=$(native "$HP")
T=$(native "$TP")
FAKE_KEY=sk-test-not-a-key
APP_PID=

end_pid() {
    if [ $OS = windows ]; then taskkill //F //PID "$1" > /dev/null 2>&1; else kill "$1" 2> /dev/null; fi
}
cleanup() {
    [ -n "$APP_PID" ] && kill "$APP_PID" 2> /dev/null
    [ -n "${MODEL_PID:-}" ] && kill "$MODEL_PID" 2> /dev/null
    [ -f "$HP/fake.pid" ] && end_pid "$(cat "$HP/fake.pid")"
    [ -n "${REAL_HP:-}" ] && [ -f "$REAL_HP/config.ini" ] && "$OWNP" stop --home "$REAL_HOME" > /dev/null 2>&1
    rm -f "$OWNP"
    if [ "${KEEP:-}" = 1 ]; then
        echo "# kept $D"
    else
        # (Windows: the web view's processes hold its folder a moment longer)
        i=0
        while ! rm -rf "$D" 2> /dev/null && [ $i -lt 20 ]; do sleep 0.5; i=$((i + 1)); done
    fi
}
trap cleanup EXIT

free_port() { $PY -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])' | tr -d '\r'; }
PORT=$(free_port)
OTHER=$(free_port)
export FAKE_OTHER_PORT=$OTHER
# the stand-in's harness init writes this port, as harness init writes one
export FAKE_PORT=$PORT
# nothing of the owner's: no Hermes setup to notice, and a real harness's
# secrets in a folder of the smoke's own
HERMES_HOME=$(native "$D/no-hermes")
HARNESS_STORE=$(native "$D/store")
export HERMES_HOME HARNESS_STORE
# the stand-in as the app's own harness
if [ $OS = windows ]; then cp "$LAUNCHER" "$OWNP"; else cp "$HERE/test/fake_harness.py" "$OWNP" && chmod +x "$OWNP"; fi

N=0
FAILED=0
ok() { N=$((N + 1)); echo "ok $N - $*"; }
not_ok() {
    N=$((N + 1))
    FAILED=$((FAILED + 1))
    echo "not ok $N - $*"
    echo "# app log:" && tail -15 "$TP/log" 2> /dev/null | sed 's/^/#   /'
    echo "# fake log:" && tail -8 "$HP/fake.log" 2> /dev/null | sed 's/^/#   /'
}
# soft: required here, reported on CI
check() {
    if [ "$1" = 0 ]; then ok "$2"; elif [ $STRICT = yes ]; then not_ok "$2"; else echo "# not checked on CI: $2"; fi
}

# wait_for FILE TEXT SECONDS: whether a line of FILE holds TEXT within the time
wait_for() {
    i=0
    while [ $i -lt $(($3 * 10)) ]; do
        grep -qF -- "$2" "$1" 2> /dev/null && return 0
        sleep 0.1
        i=$((i + 1))
    done
    return 1
}
# wait_count FILE TEXT N SECONDS: whether N lines of FILE hold TEXT within the time
wait_count() {
    i=0
    while [ $i -lt $(($4 * 10)) ]; do
        [ "$(count "$1" "$2")" -ge "$3" ] && return 0
        sleep 0.1
        i=$((i + 1))
    done
    return 1
}
in_log() { wait_for "$TP/log" "$1" "${2:-10}"; }
in_fake() { wait_for "$HP/fake.log" "$1" "${2:-10}"; }
count() { grep -cF -- "$2" "$1" 2> /dev/null || true; }
cmd() { echo "$*" >> "$TP/commands"; }
expect_log() { if in_log "$1" "${3:-10}"; then ok "$2"; else not_ok "$2 (no \"$1\")"; fi; }
expect_fake() { if in_fake "$1" "${3:-10}"; then ok "$2"; else not_ok "$2 (no \"$1\" from the fake)"; fi; }
# expect_again TEXT N WHAT [SECONDS]: the log holds TEXT N times
expect_again() { if wait_count "$TP/log" "$1" "$2" "${4:-10}"; then ok "$3"; else not_ok "$3 (\"$1\" fewer than $2 times)"; fi; }

# launch [HOME]
launch() {
    # (an earlier start's log, for whoever keeps the folder: KEEP=1)
    [ -f "$TP/log" ] && cp "$TP/log" "$D/log.before-$N"
    rm -f "$TP/log" "$TP/commands"
    "$BIN" --home "${1:-$H}" --test-dir "$T" >> "$D/app.out" 2>&1 &
    APP_PID=$!
}
wait_gone() {
    i=0
    while kill -0 "$APP_PID" 2> /dev/null && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
    ! kill -0 "$APP_PID" 2> /dev/null
}

# probe NAME JS: the page posts {probe: {NAME: JS's value}}, which the app
# logs; the line is in $PROBE (empty when it didn't come)
probe() {
    before=$(count "$TP/log" "\"probe\":{\"$1\"")
    cmd "js post({probe: {$1: $2}})"
    PROBE=
    if wait_count "$TP/log" "\"probe\":{\"$1\"" $((before + 1)) 10; then
        PROBE=$(grep -F "\"probe\":{\"$1\"" "$TP/log" | tail -1)
    fi
}
# desk_probe NAME JS: the same on the desk page, which has no post()
desk_probe() {
    before=$(count "$TP/log" "\"probe\":{\"$1\"")
    cmd "js (function (m) { var w = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.harness; if (w) w.postMessage(m); else window.chrome.webview.postMessage(m); })({probe: {$1: $2}})"
    PROBE=
    if wait_count "$TP/log" "\"probe\":{\"$1\"" $((before + 1)) 10; then
        PROBE=$(grep -F "\"probe\":{\"$1\"" "$TP/log" | tail -1)
    fi
}
# desk_until NAME JS TEXT [TRIES]: desk_probe until the page's answer holds TEXT
desk_until() {
    tries=0
    while :; do
        desk_probe "$1" "$2"
        case $PROBE in *"$3"*) return 0 ;; esac
        tries=$((tries + 1))
        [ "$tries" -ge "${4:-40}" ] && return 1
        sleep 0.5
    done
}
expect_probe() {
    case $PROBE in *"$1"*) ok "$2" ;; *) not_ok "$2 (the page said: ${PROBE:-nothing})" ;; esac
}
# wait_page N: the setup page shown for the Nth time, and loaded since
wait_page() {
    i=0
    while [ $i -lt 150 ]; do
        awk -v n="$1" '/^show setup/ { c++; if (c == n) at = NR } at && NR > at && /^finish about:blank/ { found = 1 } END { exit !found }' "$TP/log" 2> /dev/null && return 0
        sleep 0.1
        i=$((i + 1))
    done
    return 1
}
js_provider() { echo "var p = document.getElementById('provider'); p.value = '$1'; p.dispatchEvent(new Event('change'));"; }
js_set() { echo "document.getElementById('$1').value = '$2';"; }
js_continue="document.getElementById('continue').click();"

# ---- before harness was ever set up: "Set up" ----
launch
expect_log "ready" "the app starts" "$START_S"
expect_log "show setup" "no config.ini: the Set up screen"
expect_log "menu start=0 stop=0 autostart=- provider=0" "nothing to start or change before it is set up"
wait_page 1
probe options "Array.prototype.map.call(document.querySelectorAll('#provider option'), function (o) { return o.textContent; }).join(',')"
expect_probe "Anthropic,OpenAI,OpenRouter,opencode,Venice,omnigate,Other" "Provider offers Anthropic, OpenAI, OpenRouter, opencode, Venice, omnigate and Other"
probe model "document.getElementById('model').value"
expect_probe '"claude-haiku-5-5"' "Model starts with Anthropic's usual one"
probe fields "[document.querySelectorAll('input[type=password]').length, document.getElementById('address-row').hidden, document.getElementById('api-row').hidden].join(',')"
expect_probe '"0,true,true"' "no key field on the page; no Address or Format for Anthropic"
cmd "js $(js_provider omnigate)"
probe switched "[document.getElementById('model').value, document.getElementById('address-row').hidden].join(',')"
expect_probe '"claude-sonnet,false"' "omnigate: its usual model and an Address"
cmd "js $(js_set url og.example.com) $js_continue"
wait_page 2
probe note "document.getElementById('note').textContent"
expect_probe "Address must start with http:" "an address without http(s):// is refused on the screen"
if grep -q "^step " "$TP/log"; then not_ok "nothing runs for a form with a problem"; else ok "nothing runs for a form with a problem"; fi

# the key first, in a window of the system's own; a cancel changes nothing
cmd "js $(js_provider anthropic) $js_continue"
expect_log "ask key Anthropic key" "Continue asks for the key in the app's own window, before anything runs"
cmd "key cancel"
expect_log "key-sheet cancel secure=1" "the window's field hides what is typed"
expect_log "key cancelled" "Cancel answers"
wait_page 4
probe cancelled "document.getElementById('note').textContent"
expect_probe "Cancelled. Nothing was changed." "a cancelled key says nothing was changed"
if grep -q "^step " "$TP/log" || [ -e "$HP/config.ini" ]; then not_ok "nothing ran and nothing was written"; else ok "nothing ran and nothing was written"; fi

# a step that fails: its own line, and what was typed stays
cmd "js $(js_set model refuse-me) $js_continue"
expect_again "ask key Anthropic key" 2 "Continue asks for the key again"
cmd "key fill"
expect_log "key given" "the key is given"
expect_log "step $OWN init --home $H" "then harness init runs (the app's own copy)"
expect_log "step $OWN config set model.provider anthropic model.model refuse-me model.memory_model claude-haiku-4-5 model.worker_model claude-haiku-4-5 --home $H" "then harness config set, every pair in one call"
wait_page 6
probe refused "[document.getElementById('note').textContent, document.getElementById('model').value, document.getElementById('provider').value].join('|')"
expect_probe "model.model refuse-me is refused by the stand-in|refuse-me|anthropic" "the refused step's own line is shown, and what was typed stays"
if grep -q "^store " "$TP/log"; then not_ok "a key isn't stored after a failed step"; else ok "a key isn't stored after a failed step"; fi
if [ -e "$HP/state/setup-unfinished" ]; then ok "an unfinished first setup is marked"; else not_ok "an unfinished first setup is marked"; fi

# harness refusing the key: its own line; the next start shows Set up again
: > "$HP/fake-refuse-secret"
cmd "js $(js_set model claude-haiku-5-5) $js_continue"
expect_again "ask key Anthropic key" 3 "the key is asked for again"
cmd "key fill"
expect_log "step $OWN config set model.provider anthropic model.model claude-haiku-5-5" "Continue again runs config set"
if [ "$(count "$TP/log" "init --home")" = 1 ]; then ok "harness init isn't run again"; else not_ok "harness init isn't run again"; fi
expect_log "store $OWN secret add anthropic --stdin --home $H" "the key goes to harness secret add anthropic --stdin"
wait_page 8
probe short "document.getElementById('note').textContent"
expect_probe "nothing stored" "harness's own line for a refused key"
cmd "quit"
wait_gone
rm -f "$HP/fake-refuse-secret"
launch
expect_log "show setup" "config.ini is there but the setup isn't finished: Set up again" 60
wait_page 1
cmd "js $js_continue"
expect_log "ask key Anthropic key" "the key is asked for"
cmd "key fill"
expect_log "key-sheet fill secure=1" "the test build types its fake key into the hidden field"
expect_log "store $OWN secret add anthropic --stdin --home $H" "it goes to harness secret add anthropic --stdin"
expect_fake "secret add anthropic (17 bytes)" "harness gets it on its input"
if [ "$(tr -d '\r\n' < "$HP/fake-store/anthropic" 2> /dev/null)" = "$FAKE_KEY" ]; then ok "the stored key is the one typed"; else not_ok "the stored key is the one typed"; fi
if grep -qF '"model.provider": "anthropic"' "$HP/fake-settings.json" && grep -qF '"model.model": "claude-haiku-5-5"' "$HP/fake-settings.json"; then ok "config.ini has the provider and model"; else not_ok "config.ini has the provider and model"; fi
expect_log "mark off" "the setup is finished"
if [ -e "$HP/state/setup-unfinished" ]; then not_ok "the mark is gone"; else ok "the mark is gone"; fi

# ---- then harness is started and entered ----
expect_log "run $OWN run --home $H" "then harness run is started"
expect_fake "listening $PORT" "harness answers" 15
expect_log "load http://127.0.0.1:$PORT/enter?code=" "the app enters by a one-time code" 15
expect_fake "enter ok" "the code is accepted"
expect_log "finish http://127.0.0.1:$PORT/desk" "the desk page loads"
if [ ! -e "$HP/state/desk-code" ] && [ ! -e "$HP/state/open-request" ]; then ok "no code or request file is left"; else not_ok "a code or request file is left"; fi
expect_log "state in" "the app is in"
expect_log "ran autostart_query ok=1" "Open at login's state is asked"
expect_log "menu start=0 stop=1 autostart=off provider=1" "Stop and Provider and key… are offered once harness runs"

# ---- the page ----
if [ $OS = linux ]; then
    # the pages' process is in WebKit's sandbox wherever bubblewrap can make
    # one (the app's own probe); where it can't, the app says so and runs
    if bwrap --unshare-user --unshare-pid --ro-bind / / true 2> /dev/null; then
        expect_log "sandbox on" "the pages' process is asked into WebKit's sandbox"
        if pgrep -f "bwrap .*WebKitWebProcess" > /dev/null 2>&1; then ok "the web process runs under bubblewrap"; else not_ok "the web process runs under bubblewrap (no bwrap … WebKitWebProcess among the processes)"; fi
    else
        expect_log "sandbox off" "bubblewrap can't make a user namespace here: the app says its pages aren't sandboxed"
    fi
fi
expect_log "badge 3" "the page's badge is in the window's title"
expect_fake "report ua=" "the page reports"
if grep -F "report ua=" "$HP/fake.log" | grep -qF "harness-desk/"; then ok "the user agent names harness-desk"; else not_ok "the user agent names harness-desk"; fi
in_fake "report webgl2=" 10
check "$(grep -qF "report webgl2=yes" "$HP/fake.log"; echo $?)" "WebGL 2 is on"
in_fake "report audio=" 10
if grep -qF "report audio=NotAllowedError" "$HP/fake.log"; then not_ok "media plays without a click (NotAllowedError)"; else check "$(grep -qF "report audio=played" "$HP/fake.log"; echo $?)" "media plays without a click"; fi
if [ $OS = windows ]; then
    in_fake "report speech=" 10
    check "$(grep -qF "report speech=started" "$HP/fake.log"; echo $?)" "speech starts without a click"
else
    echo "# WebKitGTK has no speech synthesis: not checked"
fi
# what the desk's microphone button needs of the web view
probe recorder "[typeof MediaRecorder, typeof (navigator.mediaDevices || {}).getUserMedia, typeof MediaRecorder === 'function' && MediaRecorder.isTypeSupported ? ['audio/webm', 'audio/mp4', 'audio/ogg'].filter(function (t) { return MediaRecorder.isTypeSupported(t); }).join(',') : ''].join(' ')"
echo "# the web view's recorder: $PROBE"
expect_probe '"function function ' "the page can ask for the microphone and record from it"
# and a recording comes out of the recorder (of a tone the page makes: no
# microphone is needed, or asked for). WebKitGTK has no recorder without
# GStreamer's transcode plugin (gstreamer1.0-plugins-bad, which its package
# only suggests): the desk then says the microphone isn't available.
RECORDER=yes
if [ $OS = linux ] && ! ls /usr/lib/*/gstreamer-1.0/libgsttranscode.so > /dev/null 2>&1; then RECORDER=no; fi
cmd "js (function () { var say = function (v) { post({probe: {recorded: v}}); }; try { var ac = new AudioContext(), d = ac.createMediaStreamDestination(), o = ac.createOscillator(); o.connect(d); o.start(); var r = new MediaRecorder(d.stream), n = 0; r.ondataavailable = function (e) { n += e.data.size; }; r.onstop = function () { say((n > 0 ? 'bytes ' : 'empty ') + r.mimeType); }; r.onerror = function (e) { say('error ' + (e.error ? e.error.name : '')); }; r.start(); setTimeout(function () { r.stop(); }, 800); } catch (e) { say('threw ' + e.name + ': ' + e.message); } })()"
if in_log '"probe":{"recorded"' 15; then
    said=$(grep -F '"probe":{"recorded"' "$TP/log" | tail -1)
    echo "# the recorder: $said"
    case $said in
    *'"recorded":"bytes '*) ok "a recording comes out of the page's recorder" ;;
    *) if [ $RECORDER = no ]; then echo "# SKIP: a recording comes out of the page's recorder (no gstreamer1.0-plugins-bad here: WebKitGTK has no recorder without it)"; else check 1 "a recording comes out of the page's recorder"; fi ;;
    esac
else
    check 1 "a recording comes out of the page's recorder (it never said)"
fi

# ---- navigation ----
cmd "js click('next')"
expect_log "finish http://127.0.0.1:$PORT/desk/next" "a link on the desk's address stays in the window"
# a script's own click, its location, and window.open open nothing outside
# (whichever frame the layer takes the navigation for: WebKitGTK doesn't say)
expect_cancel() {
    i=0
    while [ $i -lt 100 ]; do
        for f in main sub new_window; do
            if grep -qF "nav cancel $f $1" "$TP/log" 2> /dev/null; then
                ok "$2"
                return
            fi
        done
        sleep 0.1
        i=$((i + 1))
    done
    not_ok "$2 (no \"nav cancel … $1\")"
}
for pair in "ext https://example.com/" "otherport http://127.0.0.1:$OTHER/" "userinfo http://127.0.0.1:$PORT@example.com/" "blank https://example.org/blank"; do
    id=${pair%% *}
    url=${pair#* }
    cmd "js click('$id')"
    expect_cancel "$url" "a script's click on $url opens nothing"
done
cmd "js location.href = 'https://example.net/by-script'"
expect_cancel "https://example.net/by-script" "a script's navigation elsewhere is dropped"
cmd "js window.open('https://example.net/opened')"
expect_cancel "https://example.net/opened" "window.open elsewhere is dropped"
cmd "js location.href = 'about:blank'"
expect_cancel "about:blank" "a page can't blank the window"
if grep -q "^external " "$TP/log"; then not_ok "nothing opened outside without a click: $(grep "^external " "$TP/log" | head -3)"; else ok "nothing opened outside without a click"; fi
# the person's click does
for pair in "ext https://example.com/" "otherport http://127.0.0.1:$OTHER/" "userinfo http://127.0.0.1:$PORT@example.com/" "blank https://example.org/blank"; do
    id=${pair%% *}
    url=${pair#* }
    cmd "click $id"
    expect_log "external $url" "a click on $url goes to the system browser"
done
# (a web view may refuse a file: link from a web page before the app is asked)
cmd "js click('file')"
cmd "js click('selfblank')"
expect_log "finish http://127.0.0.1:$PORT/desk/next?via=blank" "a new window on the desk's address loads in this one"
if grep -qF "file:///etc/hosts" "$TP/log" && ! grep -qF "nav cancel main file:///etc/hosts" "$TP/log"; then
    not_ok "a file: link is neither loaded nor opened"
else
    ok "a file: link is neither loaded nor opened"
fi
elsewhere=$(grep "^finish " "$TP/log" | grep -v "^finish about:blank" | grep -vF "finish http://127.0.0.1:$PORT/")
if [ -z "$elsewhere" ]; then ok "only the desk's address loaded in the window"; else not_ok "only the desk's address loaded in the window: $elsewhere"; fi

# ---- the bridge ----
cmd "js post({badge: 0})"
expect_log "badge -" "a badge of 0 clears it"
cmd "js post({attention: 'urgent'})"
expect_log "attention" "an urgent item asks for attention"
runs=$(count "$TP/log" "run $OWN run ")
cmd "js post({start: true})"
in_log 'message desk {"start":true}' 5
sleep 1
if [ "$(count "$TP/log" "run $OWN run ")" = "$runs" ]; then ok "the desk page can't start harness"; else not_ok "the desk page can't start harness"; fi
# a frame in the page is not the desk: its message is no one's
cmd "js frame()"
if in_log 'message other {"badge":77}' 10; then ok "a framed page's message is not the desk's"; else
    if grep -qF 'message desk {"badge":77}' "$TP/log"; then not_ok "a framed page's message is not the desk's"; else echo "# a framed page can't post here at all"; ok "a framed page's message is not the desk's"; fi
fi
# nor when the frame first gives itself the window's own address
cmd "js frameAs()"
if in_fake "report framedas=" 10; then
    echo "# the frame rewrote its address to the window's: $(grep -F "report framedas=" "$HP/fake.log" | tail -1 | cut -d= -f2-)"
    sleep 1
    if grep -qF 'message desk {"badge":78}' "$TP/log"; then not_ok "a framed page under the window's address is not the desk either"; else ok "a framed page under the window's address is not the desk either"; fi
else
    not_ok "a framed page under the window's address is not the desk either (the frame never reported)"
fi

# ---- what a script may put on screen ----
# (a test build shows no box, or answers its own: OK each time)
probe confirmed "confirm('the desk page asks')"
expect_probe '"confirmed":true' "the desk page's confirm is asked and answered"
if [ $OS = windows ]; then
    expect_log "native confirm desk" "the desk page's confirm is known as the desk's"
    cmd "js frameAsks()"
    expect_fake "report frameasks=false" "a framed page's confirm is dropped: it answers no"
    expect_log "native confirm frame" "a framed page's confirm is known as a frame's"
else
    # (WebKitGTK doesn't say which frame asks: one rule for all)
    expect_log "native confirm" "the confirm is the app's own box"
fi
probe prompted "prompt('a name?', 'x')"
expect_probe '"prompted":null' "prompt answers nothing"
# the web view's own menu stays shut on a click of the other button
cmd "rclick next"
expect_log "native menu kept shut" "the web view's own menu is not shown"
if [ $OS = linux ]; then
    # a file chooser is the app's own, with its line on what choosing means
    cmd "click pick"
    expect_log "native file chooser, with its note" "a file chooser says the page can read the file"
fi

# ---- reenter ----
first=$(grep -F "load http://127.0.0.1:$PORT/enter?code=" "$TP/log" | head -1)
cmd "js post({reenter: true})"
if wait_count "$HP/fake.log" "enter ok" 2 15; then
    second=$(grep -F "load http://127.0.0.1:$PORT/enter?code=" "$TP/log" | sed -n 2p)
    if [ -n "$second" ] && [ "$second" != "$first" ]; then ok "reenter enters again with a new code"; else not_ok "reenter enters again with a new code"; fi
else
    not_ok "reenter enters again"
fi
expect_again "badge 3" 2 "the desk page is back"

# ---- the menu ----
cmd "menu autostart"
expect_log "run $OWN autostart on --home $H" "Open at login runs harness autostart on"
expect_log "menu start=0 stop=1 autostart=on provider=1" "Open at login is checked"
cmd "menu autostart"
expect_log "run $OWN autostart off --home $H" "and off again"
expect_again "menu start=0 stop=1 autostart=off provider=1" 2 "Open at login is unchecked"
cmd "menu reload"
expect_log "reload" "Reload reloads the desk"

# ---- Provider and key… ----
enters=$(count "$HP/fake.log" "enter ok")
setups=$(count "$TP/log" "show setup")
cmd "menu provider"
expect_log "read ok=1" "Provider and key… reads the values in use"
wait_page $((setups + 1))
probe inuse "[document.querySelector('h1').textContent, document.getElementById('provider').value, document.getElementById('model').value, !!document.getElementById('replace'), document.getElementById('replace').checked].join('|')"
expect_probe "Provider and key|anthropic|claude-haiku-5-5|true|false" "it opens with the values in use, the key not asked for unless chosen"
cmd "js $(js_provider openai)"
probe switch "document.getElementById('model').value"
expect_probe '"gpt-5"' "another provider brings its own model"
cmd "js document.getElementById('cancel').click()"
if wait_count "$HP/fake.log" "enter ok" $((enters + 1)) 15; then ok "Cancel goes back to the desk"; else not_ok "Cancel goes back to the desk"; fi
asks=$(count "$TP/log" "ask key")
cmd "menu provider"
wait_page $((setups + 2))
cmd "js $(js_set model claude-haiku-5-5-x) $js_continue"
expect_log "step $OWN config set model.provider anthropic model.model claude-haiku-5-5-x --home $H" "a new model alone: config set, the helpers left as they are"
expect_log "alert Saved | harness is running: send /reload to use it." "config set's own line says what the change waits for"
if wait_count "$HP/fake.log" "enter ok" $((enters + 2)) 15; then ok "then the desk again"; else not_ok "then the desk again"; fi
if [ "$(count "$TP/log" "ask key")" = "$asks" ]; then ok "the key isn't asked for again unless chosen"; else not_ok "the key isn't asked for again unless chosen"; fi
cmd "menu provider"
wait_page $((setups + 4))
cmd "js document.getElementById('replace').checked = true; $js_continue"
expect_again "ask key Anthropic key" 2 "Replace the key asks for it"
cmd "key fill"
expect_again "store $OWN secret add anthropic --stdin --home $H" 2 "and stores it again"
if wait_count "$HP/fake.log" "enter ok" $((enters + 3)) 15; then ok "then the desk again"; else not_ok "then the desk again"; fi

cmd "menu stop"
expect_log "run $OWN stop --home $H" "Stop harness runs harness stop"
expect_fake "exited" "harness stops" 10
expect_again "show down" 1 "the window says harness isn't running" 20
expect_log "exit 0 run" "the harness the app started is reaped"

# ---- the frame ----
# One inside the screen's visible part, at least the window's smallest
# frame, and not the one it has. DESK_SMOKE_SCREEN="X Y W H" pretends the
# visible part is that, to try a small screen on a large one.
screen_line=$(grep "^screen " "$TP/log" | head -1)
target=none
if [ -z "$screen_line" ]; then
    not_ok "the app says where its window can go"
else
    # screen X Y W H min MW MH
    # shellcheck disable=SC2086
    set -- $screen_line
    visible="$2 $3 $4 $5"
    minimum="$7 $8"
    [ -n "${DESK_SMOKE_SCREEN:-}" ] && visible=$DESK_SMOKE_SCREEN
    current=$(grep "^frame " "$TP/log" | tail -1 | cut -d' ' -f2-)
    target=$($PY "$HERE/scripts/frame_target.py" "$visible" "$minimum" "$current" | tr -d '\r') || target=none
fi
if [ "$target" = none ]; then
    echo "# SKIP: the screen's visible part ($visible) leaves no room for another frame of at least $minimum, so the frame isn't checked"
else
    cmd "frame $target"
    expect_log "frame $target" "the window takes a new frame ($target, inside $visible)"
fi
cmd "quit"
if wait_gone; then ok "Quit quits"; else not_ok "Quit quits"; fi
launch
expect_log "ready" "the app starts again" "$START_S"
if [ "$target" = none ]; then
    echo "# SKIP: the window's frame is remembered (no other frame to set)"
elif [ "$(grep "^frame " "$TP/log" | head -1)" = "frame $target" ]; then
    ok "the window's frame is remembered"
else
    not_ok "the window's frame is remembered ($(grep "^frame " "$TP/log" | head -1), not $target)"
fi
cmd "quit"
wait_gone
# a small screen, pretended (a laptop at 150 %): the window kept from a
# larger one is made to fit, and the least size follows
HDESK_TEST_WORK="0 0 1000 600"
export HDESK_TEST_WORK
launch
unset HDESK_TEST_WORK
expect_log "screen 0 0 1000 600 min " "the app starts on a small screen" "$START_S"
# (on Linux the frame is without its title bar, which has room left for it)
title=0
[ $OS = linux ] && title=48
if awk -v t=$title '$1 == "frame" { exit !($2 >= 0 && $3 >= 0 && $2 + $4 <= 1000 && $3 + $5 + t <= 600) }' "$TP/log"; then
    ok "the window fits on it"
else
    not_ok "the window fits on it ($(grep "^frame " "$TP/log" | head -1))"
fi
if awk '$1 == "screen" { exit !($7 <= 1000 && $8 <= 600) }' "$TP/log"; then
    ok "and can be made as small as it is"
else
    not_ok "and can be made as small as it is ($(grep "^screen " "$TP/log" | head -1))"
fi
cmd "quit"
wait_gone
# its screen gone (a second one unplugged): a frame kept where no screen is
# any more comes onto the one that is left, its size as it was. Linux only:
# the file is its own way of keeping the frame.
if [ $OS = linux ]; then
    printf '5000 3000 700 400\n' > "$HP/desk-webview/window-frame"
    HDESK_TEST_WORK="0 0 1000 600"
    export HDESK_TEST_WORK
    launch
    unset HDESK_TEST_WORK
    expect_log "ready" "the app starts with a frame kept from a screen that is gone" "$START_S"
    if awk '$1 == "frame" { seen = 1; exit !($2 >= 0 && $3 >= 0 && $2 + $4 <= 1000 && $3 + $5 + 48 <= 600 && $4 == 700 && $5 == 400) } END { if (!seen) exit 1 }' "$TP/log"; then
        ok "the window comes onto the screen that is left, its size kept"
    else
        not_ok "the window comes onto the screen that is left, its size kept ($(grep "^frame " "$TP/log" | head -1))"
    fi
    cmd "quit"
    wait_gone
    # one that only hangs over an edge stays where it was put
    printf '700 300 700 400\n' > "$HP/desk-webview/window-frame"
    HDESK_TEST_WORK="0 0 1000 600"
    export HDESK_TEST_WORK
    launch
    unset HDESK_TEST_WORK
    expect_log "frame 700 300 700 400" "a window that hangs over the screen's edge stays where it was put" "$START_S"
    cmd "quit"
    wait_gone
fi
launch
expect_log "ready" "the app starts on the whole screen again" "$START_S"
# a second start is the same window, not another
"$BIN" --home "$H" --test-dir "$(native "$D/second")" >> "$D/app.out" 2>&1 &
SECOND=$!
i=0
while kill -0 "$SECOND" 2> /dev/null && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
if kill -0 "$SECOND" 2> /dev/null; then
    kill "$SECOND" 2> /dev/null
    not_ok "a second start ends at once, leaving the first window"
elif [ -e "$D/second/log" ] && grep -q "^ready" "$D/second/log"; then
    not_ok "a second start ends at once, leaving the first window (it opened one of its own)"
else
    ok "a second start ends at once, leaving the first window"
fi
cmd "quit"
wait_gone
APP_PID=

# ---- the key went nowhere but harness's input ----
leaked=
for f in "$TP/log" "$D/app.out" "$HP/fake.log" "$HP/fake-settings.json" "$HP/config.ini" "$D"/log.before-*; do
    grep -qF "$FAKE_KEY" "$f" 2> /dev/null && leaked="$leaked $f"
done
if [ -z "$leaked" ]; then ok "the key is in no log, output, setting or command line"; else not_ok "the key is in no log, output, setting or command line:$leaked"; fi

# ---- a system the web view can't be trusted on, or can't be sandboxed on ----
if [ $OS = windows ]; then
    # a WebView2 Runtime too old to refuse downloads or to tell a framed
    # page from the desk's (pretended, by a test build): the app says so
    # and doesn't run
    HDESK_TEST_OLD_RUNTIME=1
    export HDESK_TEST_OLD_RUNTIME
    launch
    unset HDESK_TEST_OLD_RUNTIME
    if wait_gone; then ok "a runtime that is too old: the app ends"; else
        not_ok "a runtime that is too old: the app ends"
        end_pid "$APP_PID"
    fi
    APP_PID=
    expect_log "native no web view: it is too old for Gweyn Harness here" "and says why" 2
    if grep -q "^ready" "$TP/log"; then not_ok "and shows no page"; else ok "and shows no page"; fi
else
    # bubblewrap that can't make a user namespace, as on a stock Ubuntu
    # 24.04 (here: a stand-in that fails, first on the PATH): the app runs,
    # its pages unsandboxed, and says so
    mkdir -p "$D/no-bwrap"
    printf '#!/bin/sh\nexit 1\n' > "$D/no-bwrap/bwrap"
    chmod +x "$D/no-bwrap/bwrap"
    OLD_PATH=$PATH
    PATH=$D/no-bwrap:$PATH
    launch
    PATH=$OLD_PATH
    expect_log "sandbox off" "without a working bubblewrap the app says its pages aren't sandboxed" "$START_S"
    expect_log "finish " "and shows its page all the same" "$START_S"
    cmd "quit"
    wait_gone
    APP_PID=
fi

# ---- the same setup against a real harness ----
if [ -n "${DESK_SMOKE_HARNESS:-}" ]; then
    REAL_HP=$D/real-home
    REAL_HOME=$(native "$REAL_HP")
    cp "$DESK_SMOKE_HARNESS" "$OWNP"
    # the provider: nothing at all, or the stand-in with one answer ready
    # (DESK_SMOKE_FAKE: the harness-fake built beside that harness)
    MODEL_URL=http://127.0.0.1:9/v1
    MODEL_DIR=$D/model
    MODEL_SAYS="The stand-in model answers."
    if [ -n "${DESK_SMOKE_FAKE:-}" ]; then
        mkdir -p "$MODEL_DIR/model"
        printf '{"choices":[{"message":{"role":"assistant","content":"%s"},"finish_reason":"stop"}],"usage":{"prompt_tokens":12,"completion_tokens":5}}' "$MODEL_SAYS" > "$MODEL_DIR/model/001.json"
        "$DESK_SMOKE_FAKE" --dir "$(native "$MODEL_DIR")" > "$D/model.out" 2>&1 &
        MODEL_PID=$!
        if wait_for "$D/model.out" "port " 10; then
            MODEL_URL=http://127.0.0.1:$(sed -n 's/^port //p' "$D/model.out" | tr -d '\r')/v1
            ok "real harness: the stand-in provider is up"
        else
            not_ok "real harness: the stand-in provider is up"
        fi
    fi
    launch "$REAL_HOME"
    expect_log "show setup" "real harness: the Set up screen" 60
    wait_page 1
    cmd "js $(js_provider other) $(js_set model smoke-model) $(js_set url $MODEL_URL) $js_continue"
    expect_log "ask key Key" "real harness: the key is asked for"
    cmd "key fill"
    expect_log "step $OWN init --home $REAL_HOME" "real harness: init"
    expect_log "step $OWN config set provider other.api openai provider other.url $MODEL_URL model.provider other model.model smoke-model" "real harness: config set"
    expect_log "store $OWN secret add other --stdin --home $REAL_HOME" "real harness: secret add other --stdin"
    expect_again "stepped ok=1" 3 "real harness: init, config set and the key all succeed"
    expect_log "run $OWN run --home $REAL_HOME" "real harness: harness run is started" 15
    expect_log "load http://127.0.0.1:" "real harness: the app enters by a one-time code" 30
    expect_log "state in" "real harness: the app is in" 30
    in_log "finish http://127.0.0.1:" 15
    if grep -q "^finish http://127.0.0.1:[0-9]*/desk" "$TP/log"; then ok "real harness: the desk page loads"; else not_ok "real harness: the desk page loads"; fi
    if [ "$("$OWNP" config get model.provider --home "$REAL_HOME" | tr -d '\r')" = other ] && [ "$("$OWNP" config get "provider other.url" --home "$REAL_HOME" | tr -d '\r')" = "$MODEL_URL" ]; then ok "real harness: config.ini has them"; else not_ok "real harness: config.ini has them"; fi
    if [ -e "$D/store/other" ]; then ok "real harness: the key is in its store (the smoke's own folder)"; else not_ok "real harness: the key is in its store (the smoke's own folder)"; fi
    # a message typed in the desk is answered by the model: the stand-in's
    # one answer, asked for by the model's name with the key from the sheet
    if [ -n "${DESK_SMOKE_FAKE:-}" ]; then
        # (typed once the page shows what was said before: it has its state
        # and its history then, and is waiting for what comes next)
        desk_until drawn "document.getElementById('log').children.length > 0" '"drawn":true' 40
        cmd "js document.getElementById('msg').value = 'Are you the model?'; document.getElementById('compose').requestSubmit();"
        if desk_until answered "Array.prototype.map.call(document.querySelectorAll('#log li.msg.harness'), function (e) { return e.textContent; }).join(' | ')" "$MODEL_SAYS" 120; then
            ok "real harness: a message typed in the desk is answered by the model"
        else
            not_ok "real harness: a message typed in the desk is answered by the model (the page said: ${PROBE:-nothing})"
            # what each side has, for whoever reads this failure
            desk_probe page "[document.getElementById('log').innerText.slice(-400), 'note: ' + document.getElementById('composeNote').textContent, 'field: ' + document.getElementById('msg').value, location.href].join(' || ')"
            echo "# the page: ${PROBE:-nothing}"
            echo "# the stand-in provider said: $(tail -3 "$D/model.out" 2> /dev/null | tr '\n' ' ')"
            echo "# requests it got: $(ls "$MODEL_DIR/requests" 2> /dev/null | tr '\n' ' ')"
            for f in "$REAL_HP"/log/*; do
                [ -f "$f" ] || continue
                echo "# harness's $(basename "$f"):"
                tail -15 "$f" | cut -c1-300 | sed 's/^/#   /'
            done
        fi
        r=$MODEL_DIR/requests/001.json
        if grep -qF '"target":"/v1/chat/completions"' "$r" 2> /dev/null && grep -qF '"model":"smoke-model"' "$r" && grep -qF 'Are you the model?' "$r"; then ok "real harness: the provider was asked for smoke-model with the message"; else not_ok "real harness: the provider was asked for smoke-model with the message"; fi
        if grep -qF "Bearer $FAKE_KEY" "$r" 2> /dev/null; then ok "real harness: with the key from the sheet"; else not_ok "real harness: with the key from the sheet"; fi
    fi
    # the conversation at its tallest: the message field is still inside the
    # window, at the size the app opens at and at its smallest
    tries=0
    while :; do
        desk_probe drawn "document.getElementById('log').children.length"
        case "$PROBE" in *'"drawn":0'* | '') ;; *) break ;; esac
        tries=$((tries + 1))
        [ "$tries" -ge 20 ] && break
        sleep 0.5
    done
    sleep 1
    cmd "js var l = document.getElementById('log'); for (var k = 0; k < 12; k++) { var li = document.createElement('li'); li.className = 'msg harness'; li.textContent = 'line ' + k; l.appendChild(li); } l.scrollTop = l.scrollHeight;"
    fits="(function () { var c = document.getElementById('compose').getBoundingClientRect(); return [document.getElementById('log').children.length >= 12 && Math.round(c.bottom) <= window.innerHeight ? 'inside' : 'outside', Math.round(c.bottom), window.innerHeight, window.innerWidth].join(' '); })()"
    desk_probe opens "$fits"
    expect_probe '"inside ' "real harness: a long conversation leaves the message field inside the window"
    # (the smallest frame the window takes, as the app said it at its start)
    cmd "frame 100 100 $(grep "^screen " "$TP/log" | head -1 | cut -d' ' -f7-8)"
    sleep 1
    desk_probe smallest "$fits"
    expect_probe '"inside ' "real harness: and inside the smallest window"
    # (the page puts the newest message back when it draws the new size, and a
    # loaded computer draws that late: its place is asked for until it is there)
    desk_until newest "(function () { var l = document.getElementById('log'); return [l.children.length >= 12 && l.scrollHeight - l.scrollTop - l.clientHeight < 2 ? 'shown' : 'hidden', l.scrollHeight, l.scrollTop, l.clientHeight].join(' '); })()" '"shown ' 10
    expect_probe '"shown ' "real harness: and the newest message is still the one shown"
    # the sound button says which way it is by its drawing, not only its colour
    sound="(function () { var b = document.getElementById('muteBtn'), d = function (id) { var e = document.getElementById(id); return e ? getComputedStyle(e).display : 'missing'; }; return [b.getAttribute('aria-pressed') === 'true' ? 'muted' : 'sounding', 'waves', d('muteWaves') === 'none' ? 'off' : 'on', 'cross', d('muteCross') === 'none' || d('muteCross') === 'missing' ? 'off' : 'on'].join(' '); })()"
    desk_probe sounding "$sound"
    expect_probe '"sounding waves on cross off"' "real harness: the sound button draws sound waves while replies may be spoken"
    cmd "js document.getElementById('muteBtn').click()"
    desk_probe muted "$sound"
    expect_probe '"muted waves off cross on"' "real harness: and a cross in their place once muted"
    cmd "js document.getElementById('muteBtn').click()"
    desk_probe unmuted "$sound"
    expect_probe '"sounding waves on cross off"' "real harness: and the waves again once unmuted"
    # the floating window (Windows): on from the desk's button, harness's
    # floating page in it; its portrait brings the desk up, it loads nothing
    # but its own page, and its own button closes it and writes it off
    if [ $OS = windows ]; then
        cmd "js document.getElementById('floatBtn').click()"
        expect_log "float on" "real harness: the floating window opens from the desk's button"
        expect_log "float ready" "real harness: and is up" 20
        expect_log "float height " "real harness: its page says its height, which the window takes" 20
        # dragged near the top of the screen, and its page grows: the window
        # comes down for it and tells the page, and goes back afterwards.
        # (where its top is, its height and what it was told, said by an
        # address it is refused; a pixel's grace for the screen's scale)
        float_at() {
            cmd "fjs location.href = 'http://example.com/$1-' + (function (y) { return [Math.abs(y) < 2 ? 'top' : Math.abs(y - 16) < 2 ? 'low' : Math.round(y), innerHeight, window.moved].join('_'); })(screenY * devicePixelRatio - $AREA_Y)"
            in_log "example.com/$1-" 10
            AT=$(grep -o "example.com/$1-[^ ]*" "$TP/log" | tail -1 | tr -d '\r')
            AT=${AT#*-}
        }
        AREA_Y=$(grep "^screen " "$TP/log" | head -1 | cut -d' ' -f3)
        cmd "fjs window.moved = 'none'; var was = window.footMoved; window.footMoved = function (px) { moved = px > 0 ? 'down' : 'up'; was(px); };"
        cmd "fdrag 200 16"
        float_at low
        LOW=$AT
        case $LOW in low_*_none) ok "real harness: the floating window is dragged near the top of the screen" ;; *) not_ok "real harness: the floating window is dragged near the top of the screen ($LOW)" ;; esac
        cmd "fjs window.chrome.webview.postMessage({ height: 339 })"
        sleep 0.5
        float_at tall
        case $AT in top_339_down) ok "real harness: grown there, its head stays on the screen" ;; *) not_ok "real harness: grown there, its head stays on the screen ($AT)" ;; esac
        cmd "fjs window.chrome.webview.postMessage({ height: $(echo "$LOW" | cut -d_ -f2) })"
        sleep 0.5
        float_at again
        if [ "$AT" = "${LOW%none}up" ]; then ok "real harness: and low again it is where it was dragged to"; else not_ok "real harness: and low again it is where it was dragged to ($AT, not $LOW)"; fi
        cmd "fjs document.getElementById('face').click()"
        expect_log "float: open the desk" "real harness: its portrait brings the desk up"
        cmd "fjs location.href = 'http://example.com/'"
        expect_log "float nav cancel http://example.com/" "real harness: it loads nothing but its own page"
        cmd "fjs document.getElementById('close').click()"
        expect_log "float off" "real harness: its own button closes it"
        if desk_until floatbtn "document.getElementById('floatBtn').getAttribute('aria-pressed')" '"floatbtn":"false"' 20; then
            ok "real harness: and the desk's button follows"
        else
            not_ok "real harness: and the desk's button follows (the page said: ${PROBE:-nothing})"
        fi
        # (the button follows at once, the file when harness has written it)
        i=0
        while ! grep -q '^float = off' "$REAL_HP/config.ini" && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
        if grep -q '^float = off' "$REAL_HP/config.ini"; then ok "real harness: and [desk] float = off is written"; else not_ok "real harness: and [desk] float = off is written"; fi
    fi
    cmd "menu provider"
    expect_log "read ok=1" "real harness: Provider and key… reads the values in use"
    wait_page 3
    probe real "[document.getElementById('provider').value, document.getElementById('model').value, document.getElementById('api').value].join('|')"
    expect_probe "other|smoke-model|openai" "real harness: the form has them"
    cmd "js document.getElementById('cancel').click()"
    cmd "menu stop"
    expect_log "run $OWN stop --home $REAL_HOME" "real harness: Stop"
    expect_log "show down" "real harness: it stops" 30
    for f in "$TP/log" "$D/app.out" "$REAL_HP/config.ini"; do
        grep -qF "$FAKE_KEY" "$f" 2> /dev/null && not_ok "real harness: the key isn't in $f"
    done
    grep -rqF "$FAKE_KEY" "$REAL_HP/log" 2> /dev/null && not_ok "real harness: the key isn't in harness's log"
    cmd "quit"
    wait_gone
    APP_PID=
fi

echo "# $N checks, $FAILED failed"
[ $FAILED = 0 ]
