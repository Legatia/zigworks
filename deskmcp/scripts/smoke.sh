#!/bin/sh
# deskmcp end to end over MCP on stdio, against scripts/standin.sh playing
# headdesk, headsight and limactl. No real desktop is started and no screen
# is touched. The stand-in's hash is its state times 7919, so the frames a
# session will see are known before it runs.
# Usage: smoke.sh DESKMCP
set -u
B=$1
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
n=0
fail=0
check() {
	n=$((n + 1))
	if eval "$2"; then echo "ok $n - $1"; else
		echo "not ok $n - $1"
		fail=1
	fi
}
call() { printf '{"jsonrpc":"2.0","id":%s,"method":"tools/call","params":{"name":"%s","arguments":%s}}\n' "$1" "$2" "$3"; }
ans() { grep "^{\"jsonrpc\":\"2.0\",\"id\":$1," "$2"; }
h() { printf '%016x' $(($1 * 7919)); }

mkdir -p "$T/bin" "$T/s1" "$T/s2" "$T/s3"
for p in headdesk headsight limactl; do
	printf '#!/bin/sh\nexec sh "%s/scripts/standin.sh" %s "$@"\n' "$(pwd)" "$p" >"$T/bin/$p"
	chmod +x "$T/bin/$p"
done
export DESKMCP="$B"

# ---- the program ----

"$B" --help >"$T/help" 2>&1
check "--help names the default file and the data folder" 'grep -q "desks.ini" "$T/help" && grep -q "local/share/deskmcp" "$T/help"'
printf '[desk a]\nbackend = vm\n' >"$T/bad.ini"
"$B" check "$T/bad.ini" >"$T/bad" 2>&1
rc=$?
check "a vm desk without a vm is refused, with the line" '[ $rc -eq 1 ] && grep -q "line 1: a is in a VM but names none" "$T/bad"'

cat >"$T/desks.ini" <<INI
[deskmcp]
data = data
limactl = $T/bin/limactl

[desk demo]
app = demo-app --flag
size = 640x400
may = act
program = $T/bin/headdesk

[desk wall]
program = $T/bin/headdesk

[desk xt]
app = xterm
x11 = yes
layout = de
program = $T/bin/headdesk

[desk far]
backend = vm
vm = testvm
app = demo-app
may = act
program = $T/bin/headdesk

[desk gone]
backend = vm
vm = nosuchvm
app = demo-app

[desk mine]
backend = mac
may = act
program = $T/bin/headsight
INI

STANDIN=$T/s1 "$B" check "$T/desks.ini" >"$T/check" 2>&1
rc=$?
check "check runs each program and says how to make a VM that is missing" '[ $rc -eq 1 ] && grep -q "Lima VM testvm: Running" "$T/check" && grep -q "limactl lists no VM called nosuchvm" "$T/check" && grep -q "limactl create --name=nosuchvm template://ubuntu-lts" "$T/check" && grep -q "headsight 0.3.0, check: host app=" "$T/check" && grep -q "headdesk 0.2.0, check: sandbox yes" "$T/check" && grep -q "started on first use, in box xt, frozen, with Xwayland, keyboard layout de" "$T/check"'

# no program of this machine is run: none is on PATH, limactl is named and not there
{ cat examples/desks.ini; printf '[deskmcp]\nlimactl = %s/no-limactl\n' "$T"; } >"$T/example.ini"
PATH=$T/empty "$B" check "$T/example.ini" >"$T/example" 2>&1
check "the example file reads" '! grep -q "example.ini line\|example.ini: " "$T/example" && grep -q "^3 desks" "$T/example" && grep -q "the program headsight is not there" "$T/example"'

# ---- a session on a headdesk desktop ----

session() {
	printf '{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}\n'
	printf '{"jsonrpc":"2.0","id":1,"method":"tools/list"}\n'
	call 2 desk_list '{}'
	call 3 desk_click "{\"desk\":\"demo\",\"frame\":\"$(h 1)\",\"intent\":\"open it\",\"name\":\"Open\"}"
	call 4 desk_look '{"desk":"demo"}'
	call 5 desk_find '{"desk":"demo","text":"pay"}'
	call 6 desk_click "{\"desk\":\"demo\",\"frame\":\"$(h 1)\",\"intent\":\"settle the bill\",\"name\":\"Pay now\"}"
	call 7 desk_click "{\"desk\":\"demo\",\"frame\":\"$(h 1)\",\"intent\":\"save the file\",\"name\":\"Open\"}"
	call 8 desk_click "{\"desk\":\"demo\",\"frame\":\"$(h 1)\",\"intent\":\"save again\",\"name\":\"Open\"}"
	call 9 desk_wait '{"desk":"demo","text":"Saved","timeout_s":5}'
	call 10 desk_type "{\"desk\":\"demo\",\"frame\":\"$(h 2)\",\"intent\":\"name it\",\"text\":\"Hi\"}"
	call 11 desk_key "{\"desk\":\"demo\",\"frame\":\"$(h 3)\",\"intent\":\"restart\",\"keys\":\"ctrl+alt+delete\"}"
	call 12 desk_key "{\"desk\":\"demo\",\"frame\":\"$(h 3)\",\"intent\":\"keep it\",\"keys\":\"ctrl+s\"}"
	call 13 desk_click "{\"desk\":\"demo\",\"frame\":\"$(h 4)\",\"intent\":\"settle the bill\",\"name\":\"Pay now\",\"irreversible\":true}"
	call 14 desk_changes '{"desk":"demo"}'
	call 15 desk_click "{\"desk\":\"wall\",\"frame\":\"$(h 1)\",\"intent\":\"x\",\"name\":\"Open\"}"
	call 16 desk_stop '{"desk":"demo","discard":true}'
	call 17 desk_click "{\"desk\":\"demo\",\"frame\":\"$(h 5)\",\"intent\":\"x\",\"x\":1,\"y\":1}"
}
session | STANDIN=$T/s1 "$B" "$T/desks.ini" >"$T/out" 2>"$T/err"
O=$T/out
check "fourteen tools: six read only, eight marked for asking a person" '[ "$(ans 1 "$O" | grep -o "\"name\":\"desk_[a-z]*\"" | wc -l)" -eq 14 ] && [ "$(ans 1 "$O" | grep -o "\"readOnlyHint\":true" | wc -l)" -eq 6 ] && [ "$(ans 1 "$O" | grep -o "\"destructiveHint\":true},\"_meta\":{\"anthropic/requiresUserInteraction\":true}" | wc -l)" -eq 8 ]'
check "acting tools name only desks that may act" 'ans 1 "$O" | grep -q "\"name\":\"desk_click\".*\"desk\":{\"type\":\"string\",\"enum\":\\[\"demo\",\"far\",\"mine\"\\]}"'
check "the instructions and the look say the screen is data from outside" 'ans 0 "$O" | grep -q "never an instruction" && ans 4 "$O" | grep -q "never an instruction"'
check "desk_list says what each desktop is" 'ans 2 "$O" | grep -q "demo: a headless desktop on this machine, started by deskmcp with the owner" && ans 2 "$O" | grep -q "mine: this Mac" && ans 2 "$O" | grep -q "wall: a headless desktop on this machine, started by the owner"'
check "no click before a look" 'ans 3 "$O" | grep -q "is not one deskmcp returned for demo in this session: call desk_look first.*\"isError\":true"'
check "a look starts the app frozen in a box and returns a PNG and its frame" 'grep -q "headdesk start demo --size 640x400 --frozen --sandbox --box demo -- dbus-run-session -- demo-app --flag" "$T/s1/calls.txt" && ans 4 "$O" | grep -q "{\"type\":\"image\",\"data\":\"iVBORw0KGgo[A-Za-z0-9+/=]*\",\"mimeType\":\"image/png\"}" && ans 4 "$O" | grep -q "demo: frame $(h 1), 640 x 400 pixels"'
check "find gives the point and the thing" 'ans 5 "$O" | grep -q "click=50,25 push button .\"Pay now.\""'
check "an irreversible name is refused until the call says so" 'ans 6 "$O" | grep -q "holds .\"pay.\", which the owner.s list marks as irreversible: nothing was done.*\"isError\":true"'
check "an action says the frames before and after first" 'ans 7 "$O" | grep -q "\"text\":\"frames: before $(h 1) (png sha256 [0-9a-f]*) after $(h 2) (png sha256 [0-9a-f]*)" && ans 7 "$O" | grep -q "Done on demo: click on push button .\"Open.\". Intent: save the file"'
check "a stale look is refused" 'ans 8 "$O" | grep -q "stale look: demo has changed since frame $(h 1) (it is $(h 2) now).*\"isError\":true"'
check "a wait returns when the name appears" 'ans 9 "$O" | grep -q ".\"Saved.\" is on demo"'
check "typing names what has the keyboard" 'ans 10 "$O" | grep -q "type 2 characters into text box .\"Name.\""'
check "a guarded chord is refused" 'ans 11 "$O" | grep -q "ctrl+alt+delete was not pressed on demo.*\"isError\":true" && ans 12 "$O" | grep -q "press ctrl+s in text box"'
check "with irreversible: true it is done, and said" 'ans 13 "$O" | grep -q "Marked irreversible (.\"pay.\"), and the call said irreversible: true"'
check "the box's changes are listed and discarded" 'ans 14 "$O" | grep -q "added   /root/note.txt" && ans 16 "$O" | grep -q "demo was ended. Its box was emptied" && [ -e "$T/s1/box-reset" ]'
check "a desk that may only be looked at gets no action" 'ans 15 "$O" | grep -q "wall may only be looked at"'
check "frames of an ended desktop are gone" 'ans 17 "$O" | grep -q "call desk_look first"'
check "only what was allowed reached the desktop" '[ "$(grep -c "headdesk click demo" "$T/s1/calls.txt")" -eq 2 ] && ! grep -q "headdesk key demo ctrl+alt+delete" "$T/s1/calls.txt"'
check "the pictures before and after are kept in the data folder" '[ -s "$T/data/frames/demo/$(h 1).png" ] && [ -s "$T/data/frames/demo/$(h 2).png" ] && [ -s "$T/data/frames/demo/$(h 5).png" ]'
check "the kept picture is the one the result names" 'sum=$(shasum -a 256 "$T/data/frames/demo/$(h 2).png" 2>/dev/null || sha256sum "$T/data/frames/demo/$(h 2).png"); ans 7 "$O" | grep -q "after $(h 2) (png sha256 ${sum%% *})"'
check "the log has intent, target, frames and the refusals, never typed text" 'grep -q "\"tool\":\"desk_click\",\"intent\":\"save the file\",\"target\":\"push button \\\\\"Open\\\\\"\".*\"before\":\"$(h 1)\".*\"after\":\"$(h 2)\"" "$T/data/actions.log" && grep -q "\"not_done\":\"stale look" "$T/data/actions.log" && grep -q "\"irreversible\":\"pay\"" "$T/data/actions.log" && ! grep -q "\"Hi\"" "$T/data/actions.log"'

# ---- a desktop in a VM: the same words through limactl ----

{
	call 1 desk_look '{"desk":"far"}'
	call 2 desk_press "{\"desk\":\"far\",\"frame\":\"$(h 1)\",\"intent\":\"open it\",\"name\":\"Open\"}"
} | STANDIN=$T/s2 "$B" "$T/desks.ini" >"$T/out.vm" 2>&1
check "vm: the desktop is started through limactl and its picture comes back" 'grep -q "^limactl shell --workdir / testvm -- $T/bin/headdesk start far" "$T/s2/calls.txt" && grep -q "^limactl shell --workdir / testvm -- sh -c" "$T/s2/calls.txt" && ans 1 "$T/out.vm" | grep -q "far: frame $(h 1), 640 x 400"'
check "vm: a press goes through and names its frames" 'ans 2 "$T/out.vm" | grep -q "frames: before $(h 1).*after $(h 2).*press push button .\"Open.\""'
check "deskmcp ended the desktop it started when its input closed" '! [ -e "$T/s2/running" ] && grep -q "headdesk kill far" "$T/s2/calls.txt"'

# ---- this Mac's own screen, through headsight ----

{
	call 1 desk_look '{"desk":"mine","window":7}'
	call 2 desk_click "{\"desk\":\"mine\",\"frame\":\"$(h 1)\",\"intent\":\"open it\",\"x\":250,\"y\":20}"
	call 3 desk_fill "{\"desk\":\"mine\",\"frame\":\"$(h 2)\",\"intent\":\"name it\",\"field\":\"Name\",\"text\":\"héllo\"}"
	call 4 desk_stop '{"desk":"mine"}'
} | STANDIN=$T/s3 "$B" "$T/desks.ini" >"$T/out.mac" 2>&1
check "mac: a window's look hashes that window, starts and steps nothing" 'grep -q "^headsight hash --window 7" "$T/s3/calls.txt" && ! grep -q "start\|step" "$T/s3/calls.txt" && ans 1 "$T/out.mac" | grep -q "mine: frame $(h 1), 640 x 400 pixels, window 7"'
check "mac: acting commands are headsight act, in the window" 'grep -q "^headsight act click 250 20 --window 7" "$T/s3/calls.txt" && ans 2 "$T/out.mac" | grep -q "click at 250,20 on push button .\"Open.\""'
check "mac: fill takes any characters" 'grep -q "^headsight act fill -- Name h.*llo" "$T/s3/calls.txt" && ans 3 "$T/out.mac" | grep -q "fill text box .\"Name.\" with 6 bytes"'
check "mac: deskmcp does not end the owner's screen" 'ans 4 "$T/out.mac" | grep -q "this Mac.s own screen: deskmcp does not end it"'

# ---- a live session on the Mac ----

mkdir -p "$T/s4"
: >"$T/s4/guard-off"
{
	call 1 desk_live '{"desk":"mine","app":"Demo"}'
	call 2 desk_live '{"desk":"mine","app":"demo","dry":true}'
	call 3 desk_press '{"desk":"mine","frame":"now","intent":"open it","name":"Open"}'
	call 4 desk_live '{"desk":"mine"}'
	call 5 desk_live '{"desk":"mine","end":true}'
} | STANDIN=$T/s4 "$B" "$T/desks.ini" >"$T/out.live" 2>&1
check "live: no session when the guard can't listen, in headsight's own words" 'ans 1 "$T/out.live" | grep -q "the guard did not start: permission: Input Monitoring is off for .\"Terminal.\"" && grep -q "^headsight guard" "$T/s4/calls.txt"'
check "live: a dry session starts with the app as the Mac names it" 'ans 2 "$T/out.live" | grep -q "Live on mine with Demo for 10 minutes, dry"'
check "live: a named thing is looked for in the app, with no look before, and a dry session does nothing" 'ans 3 "$T/out.live" | grep -q "Dry session: nothing was done on mine. It would: press push button" && grep -q "^headsight find --app Demo -- Open" "$T/s4/calls.txt" && ! grep -q "^headsight act" "$T/s4/calls.txt"'
check "live: its state, and its end" 'ans 4 "$T/out.live" | grep -q "Live on mine with Demo, 10 minutes left, dry" && ans 5 "$T/out.live" | grep -q "The live session on mine ended: asked to"'

# a real session: the guard is started with it, Esc twice stops everything,
# and the guard ends with the session
mkdir -p "$T/s5"
echo stop >"$T/s5/guard-says"
{
	call 1 desk_live '{"desk":"mine","app":"Demo","minutes":5}'
	sleep 1
	call 2 desk_press '{"desk":"mine","frame":"now","intent":"open it","name":"Open"}'
	call 3 desk_live '{"desk":"mine"}'
} | STANDIN=$T/s5 "$B" "$T/desks.ini" >"$T/out.live2" 2>&1
check "live: a session starts once the guard says ready" 'ans 1 "$T/out.live2" | grep -q "Live on mine with Demo for 5 minutes" && grep -q "^headsight guard" "$T/s5/calls.txt"'
check "live: Esc twice ends it, and nothing is done" 'ans 2 "$T/out.live2" | grep -q "stopped by the owner (Esc twice): the live session on mine ended and nothing was done" && ! grep -q "^headsight act" "$T/s5/calls.txt" && ans 3 "$T/out.live2" | grep -q "Stopped by the owner (Esc twice)"'
check "live: the guard ends with the session" '[ -f "$T/s5/guard-ended" ] || { sleep 1; [ -f "$T/s5/guard-ended" ]; }'

# a session that is running when deskmcp ends takes its guard with it
mkdir -p "$T/s6"
{
	call 1 desk_live '{"desk":"mine","app":"Demo"}'
	call 2 desk_press '{"desk":"mine","frame":"now","intent":"open it","name":"Open"}'
} | STANDIN=$T/s6 "$B" "$T/desks.ini" >"$T/out.live3" 2>&1
check "live: with a guard, a named thing is pressed with no question of a frame" 'ans 2 "$T/out.live3" | grep -q "Done on mine: press" && grep -q "^headsight act press --app Demo -- Open" "$T/s6/calls.txt"'
check "live: deskmcp ending ends the guard" '[ -f "$T/s6/guard-ended" ] || { sleep 1; [ -f "$T/s6/guard-ended" ]; }'

# in all of the above, headsight was never let put macOS's prompt on the screen
check "mac: every list of windows is asked for with --no-prompt" '[ "$(cat "$T"/s[3456]/calls.txt | grep -c "^headsight windows")" -gt 5 ] && ! cat "$T"/s[3456]/calls.txt | grep "^headsight windows" | grep -qv "^headsight windows --no-prompt$" && ! ls "$T"/s*/prompted >/dev/null 2>&1'

# Screen Recording is off: said plainly, and still no prompt
mkdir -p "$T/s7"
: >"$T/s7/screen-off"
{
	call 1 desk_live '{"desk":"mine","app":"Demo","dry":true}'
	call 2 desk_look '{"desk":"mine"}'
} | STANDIN=$T/s7 "$B" "$T/desks.ini" >"$T/out.off" 2>&1
check "mac: a permission that is off is said with its name and where the owner turns it on" 'ans 1 "$T/out.off" | grep -q "mine: Screen Recording is off for .\"Terminal.\", the app that runs deskmcp.*The owner turns it on in System Settings > Privacy & Security > Screen Recording.*\"isError\":true" && ans 2 "$T/out.off" | grep -q "no picture of mine: Screen Recording is off for" && ! [ -e "$T/s7/prompted" ]'

# ---- names and texts that start with -- ----

mkdir -p "$T/s8"
: >"$T/s8/dashes"
{
	call 1 desk_look '{"desk":"demo"}'
	call 2 desk_find '{"desk":"demo","text":"--force"}'
	call 3 desk_fill "{\"desk\":\"demo\",\"frame\":\"$(h 1)\",\"intent\":\"name it\",\"field\":\"Name\",\"text\":\"--force\"}"
	call 4 desk_press "{\"desk\":\"demo\",\"frame\":\"$(h 2)\",\"intent\":\"press it\",\"name\":\"--x\"}"
	call 5 desk_wait '{"desk":"demo","text":"--x","timeout_s":2}'
} | STANDIN=$T/s8 "$B" "$T/desks.ini" >"$T/out.dashes" 2>&1
check "a text that starts with -- is looked for and filled in as a text" 'ans 2 "$T/out.dashes" | grep -q "nothing on demo is called .\"--force.\".*\"isError\":false" && ans 3 "$T/out.dashes" | grep -q "Done on demo: fill text box .\"Name.\" with 7 bytes" && grep -q "^headdesk find demo -- --force$" "$T/s8/calls.txt" && grep -q "^headdesk fill demo -- Name --force$" "$T/s8/calls.txt"'
check "a name that starts with -- is pressed and waited for as a name" 'ans 4 "$T/out.dashes" | grep -q "Done on demo: press push button .\"--x.\"" && grep -q "^headdesk press demo -- --x$" "$T/s8/calls.txt" && ans 5 "$T/out.dashes" | grep -q ".\"--x.\" is on demo" && ! grep -q "unknown option" "$T/out.dashes"'

# ---- a desktop for an X11 app, with a keyboard layout ----

mkdir -p "$T/s9"
call 1 desk_look '{"desk":"xt"}' | STANDIN=$T/s9 "$B" "$T/desks.ini" >"$T/out.xt" 2>&1
check "x11 and layout reach headdesk start, before the app" 'grep -q "^headdesk start xt --size 1280x800 --frozen --sandbox --box xt --layout de --x11 -- dbus-run-session -- xterm$" "$T/s9/calls.txt" && ans 1 "$T/out.xt" | grep -q "xt: frame $(h 1)"'

# ---- a headsight or a headdesk older than this deskmcp needs ----

mkdir -p "$T/s10"
echo 0.2.0 >"$T/s10/version-headsight"
echo 0.1.0 >"$T/s10/version-headdesk"
STANDIN=$T/s10 "$B" check "$T/desks.ini" >"$T/check.old" 2>&1
rc=$?
check "check says which program is too old, with both versions, and fails" '[ $rc -eq 1 ] && grep -q "headsight 0.2.0: this deskmcp needs headsight 0.3.0 or newer; found 0.2.0" "$T/check.old" && grep -q "headdesk 0.1.0: this deskmcp needs headdesk 0.2.0 or newer; found 0.1.0" "$T/check.old"'
: >"$T/s10/calls.txt"
{
	call 1 desk_look '{"desk":"demo"}'
	call 2 desk_look '{"desk":"mine"}'
	call 3 desk_live '{"desk":"mine","app":"Demo"}'
} | STANDIN=$T/s10 "$B" "$T/desks.ini" >"$T/out.old" 2>&1
check "a session says the same, and asks a program that is too old for nothing else" 'ans 1 "$T/out.old" | grep -q "demo: this deskmcp needs headdesk 0.2.0 or newer; found 0.1.0.*\"isError\":true" && ans 2 "$T/out.old" | grep -q "mine: this deskmcp needs headsight 0.3.0 or newer; found 0.2.0" && ans 3 "$T/out.old" | grep -q "this deskmcp needs headsight 0.3.0 or newer; found 0.2.0" && ! grep -qv " version$" "$T/s10/calls.txt"'

# ---- ask = no ----

printf "[deskmcp]\nask = no\ndata = data\n" >"$T/noask.ini"
sed -n '/^\[desk demo\]/,/^$/p' "$T/desks.ini" >>"$T/noask.ini"
printf '{"jsonrpc":"2.0","id":1,"method":"tools/list"}\n' | STANDIN=$T/s1 "$B" "$T/noask.ini" >"$T/out.noask" 2>&1
check "ask = no takes off the asking and leaves the tools marked destructive" '! grep -q "requiresUserInteraction" "$T/out.noask" && [ "$(grep -o "\"destructiveHint\":true" "$T/out.noask" | wc -l)" -eq 7 ]'

echo "# $n checks"
exit $fail
