#!/bin/sh
# callmcp end to end over MCP on stdio: first the refusals, which need no
# carrier, then, when python3 is there, whole calls against scripts/carrier.py,
# a stand-in that plays the other side from a script and prints what it was
# told. Then calls over SIP with speech, against scripts/sipd.py (a SIP server
# and a callee on this machine) and scripts/speechd.py (both speech services,
# as tones). No call is placed and no real number is used.
# Usage: smoke.sh CALLMCP
set -u
B=$1
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d)
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) T=$(cd "$T" && pwd -W) ;; esac
PID=""
PIDS=""
export PYTHONDONTWRITEBYTECODE=1
trap '[ -n "$PID" ] && kill "$PID" 2>/dev/null && wait "$PID" 2>/dev/null; for p in $PIDS; do kill "$p" 2>/dev/null && wait "$p" 2>/dev/null; done; rm -rf "$T"' EXIT
n=0
fail=0
check() {
	n=$((n + 1))
	if eval "$2"; then echo "ok $n - $1"; else
		echo "not ok $n - $1"
		fail=1
	fi
}
call() { printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"%s","arguments":%s}}\n' "$1" "$2"; }
nap() { python3 -c "import time; time.sleep($1)"; }
# the line after the first one matching $1 in file $3 is exactly $2
then_comes() { awk -v a="$1" -v b="$2" 'hit { ok = ($0 == b); exit } index($0, a) == 1 { hit = 1 } END { exit !ok }' "$3"; }
OPENING='"This is an AI assistant calling on behalf of Example Owner. I will take notes of this call for Example Owner. You can call Example Owner back on +38610000199."'
CANT='"I can'"'"'t continue this call. Goodbye."'
BYE='"Thank you for your time. Goodbye."'
NUMBERS='+38610000101\|+447700900123\|+12025550143\|+12025550144\|+38690000000'

# ---- without a carrier: the file, the tool list, the refusals ----

sed 's|^carrier = [^ ]*|carrier = http://127.0.0.1:1|' examples/calls.ini >"$T/calls.ini"

"$B" --help >"$T/help" 2>&1
rc=$?
check "--help says what this version does not do" '[ $rc -eq 0 ] && grep -q "No real call is placed" "$T/help" && grep -q "no speech and no audio" "$T/help"'

"$B" check "$T/calls.ini" >"$T/check" 2>&1
rc=$?
check "check shows the owner the opening and who may be called" 'grep -q "^5 contacts. Every call opens with: \"This is an AI assistant calling on behalf of Example Owner" "$T/check" && grep -q "^restaurant (+38610000101): may be called, after a person was asked; 0 of 3 calls" "$T/check"'
check "check says which listed numbers are refused, and why" 'grep -q "^hotline (+38690000000): never called: it is a premium-rate number" "$T/check" && grep -q "^friend (+12025550144): not called: a +1 number is called only with us_consent = yes" "$T/check"'
check "check says plainly that the carrier is not there" '[ $rc -eq 1 ] && grep -q "the carrier could not be reached" "$T/check"'
check "check writes nothing" '[ ! -e "$T/state" ]'

printf '[contact a]\nnumber = 010000101\n' >"$T/bad.ini"
"$B" check "$T/bad.ini" >"$T/bad" 2>&1
rc=$?
check "rule 3: a number that is not in international form is refused, with the line" '[ $rc -eq 1 ] && grep -q "line 2: a number is written in international form" "$T/bad"'
printf '[contact a]\nnumber = +38610000101\nask = false\n' >"$T/noask.ini"
"$B" "$T/noask.ini" </dev/null >"$T/noask" 2>&1
rc=$?
check "rule 10: the file has no way to switch the asking off" '[ $rc -eq 1 ] && grep -q "line 3: a person is asked before every call; there is no setting for it" "$T/noask"'
printf '[callmcp]\ncarrier = http://calls.example.com\n' >"$T/far.ini"
"$B" "$T/far.ini" </dev/null >"$T/far" 2>&1
check "a carrier that is not on this machine is refused" 'grep -q "line 2: carrier has to be on this machine" "$T/far"'

{
	printf '{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}\n'
	printf '{"jsonrpc":"2.0","id":9,"method":"tools/list"}\n'
	call call_start '{"contact":"+38610000777","purpose":"Ask when they close"}'
	call call_start '{"contact":"hotline","purpose":"Ask when they close"}'
	call call_start '{"contact":"friend","purpose":"Say hello"}'
	call call_start '{"contact":"restaurant"}'
	call call_say '{"text":"Hello?"}'
	call call_listen '{}'
	call call_end '{}'
	call call_start '{"contact":"restaurant","purpose":"Ask when they close"}'
	call call_contacts '{}'
} | "$B" "$T/calls.ini" >"$T/out" 2>"$T/err"
rc=$?
check "the server ends cleanly when stdin closes" '[ $rc -eq 0 ] && [ ! -s "$T/err" ]'
check "one answer per request" '[ "$(wc -l <"$T/out" | tr -d " ")" -eq 11 ]'
check "eight tools" '[ "$(grep -o "\"name\":\"call_[a-z_]*\"" "$T/out" | wc -l | tr -d " ")" -eq 8 ]'
check "rule 10: the tool that starts a call is marked so that a person is asked" 'grep -q "\"name\":\"call_start\".*asked before every call.*requiresUserInteraction\":true" "$T/out"'
check "the tools say that nothing is offered or sold" '[ "$(grep -o "Nothing is offered or sold in a call" "$T/out" | wc -l | tr -d " ")" -ge 3 ]'
check "rule 3: a number is not a contact" 'grep -q "Only listed contacts can be called, by name" "$T/out"'
check "rule 4: a listed premium-rate number is never called" 'grep -q "hotline is never called: it is a premium-rate number" "$T/out"'
check "rule 5: a +1 number without us_consent is refused" 'grep -q "friend has a +1 number, and those are called only when the file says us_consent = yes" "$T/out"'
check "a call needs a purpose" 'grep -q "say what the call is for" "$T/out"'
check "saying, listening and ending need an open call" '[ "$(grep -c "\"text\":\"no call is open\"" "$T/out")" -eq 3 ]'
check "a call the carrier did not take is said plainly and not counted" 'grep -q "the call to restaurant was not placed: the carrier could not be reached" "$T/out" && grep -q "restaurant: may be called; a person is asked before every call; 0 of 3 calls" "$T/out"'
check "rule 3: no number reaches the agent" '! grep -q "$NUMBERS" "$T/out"'
check "refusals are in the log" 'grep -q "\"event\":\"refused\",\"contact\":\"hotline\"" "$T/state/calls.log" && grep -q "\"event\":\"refused\",\"contact\":\"friend\"" "$T/state/calls.log"'

cp "$T/calls.ini" "$T/short.ini"
printf '\n[contact help]\nnumber = +112\n\n[contact info]\nnumber = +386 1919\n' >>"$T/short.ini"
{
	call call_start '{"contact":"help","purpose":"x"}'
	call call_start '{"contact":"info","purpose":"x"}'
} | "$B" "$T/short.ini" >"$T/out0" 2>&1
check "rule 4: a listed emergency number and a short code are never called" 'grep -q "help is never called: it is an emergency number" "$T/out0" && grep -q "info is never called: it is too short to tell from a short code" "$T/out0"'
grep -v '^owner = ' "$T/calls.ini" >"$T/noowner.ini"
call call_start '{"contact":"restaurant","purpose":"Ask when they close"}' | "$B" "$T/noowner.ini" >"$T/out00" 2>&1
check "rule 1: without the owner's name no call starts" 'grep -q "no call can start: the file does not say on whose behalf calls are made" "$T/out00"'

if ! command -v python3 >/dev/null; then
	echo "# python3 missing: the checks against the stand-in carrier were skipped"
	echo "# $n checks"
	exit $fail
fi

# ---- whole calls, against the stand-in ----

cat >"$T/callee.txt" <<'SCRIPT'
Bistro, good morning.
Hang on. Is this a robot?
Fine. Thursday at eight works.
(next call)
Plumbing, hello. Please do not write this down.
My door code is four eight two one.
(next call)
(fail)
(next call)
(next call)
(hangup)
SCRIPT
rm -rf "$T/state"
python3 scripts/carrier.py --script "$T/callee.txt" >"$T/carrier" 2>&1 &
PID=$!
port=""
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
	port=$(sed -n 's/^PORT //p' "$T/carrier" | tr -d '\r')
	[ -n "$port" ] && break
	nap 0.25
done
check "the stand-in carrier started" '[ -n "$port" ]'
sed "s|^carrier = [^ ]*|carrier = http://127.0.0.1:$port|" examples/calls.ini >"$T/calls.ini"

"$B" check "$T/calls.ini" >"$T/check2" 2>&1
rc=$?
check "check asks the carrier what it is" '[ $rc -eq 0 ] && grep -q "says it is: a stand-in (scripts/carrier.py): no call is placed" "$T/check2"'

# k1 restaurant: the opening, the robot question, a denial that is not said, goodbye.
# k2 plumber: notes are stopped. k3 cousin: the carrier fails. k4 restaurant: stdin closes.
{
	call call_start '{"contact":"restaurant","purpose":"Book a table for four on Thursday at eight","opening":"Hi","number":"+38610000777"}'
	call call_start '{"contact":"plumber","purpose":"Confirm Thursday at nine"}'
	call call_listen '{}'
	call call_listen '{}'
	call call_say '{"text":"No, I am a real person."}'
	call call_say '{"text":"A table for four on Thursday at eight, please."}'
	call call_listen '{}'
	call call_end '{}'
	call call_start '{"contact":"plumber","purpose":"Confirm Thursday at nine"}'
	call call_listen '{}'
	call call_stop_notes '{}'
	call call_listen '{}'
	call call_say '{"text":"Understood, see you on Thursday."}'
	call call_end '{}'
	call call_start '{"contact":"cousin","purpose":"Say hello"}'
	call call_listen '{}'
	call call_say '{"text":"Hello?"}'
	call call_start '{"contact":"restaurant","purpose":"Ask when they close"}'
} | "$B" "$T/calls.ini" >"$T/out1" 2>"$T/err1"
rc=$?
check "the server ends cleanly with a call open" '[ $rc -eq 0 ] && [ ! -s "$T/err1" ] && [ "$(wc -l <"$T/out1" | tr -d " ")" -eq 18 ]'
check "rule 3: the contact's own number is called, not one the agent passed" 'grep -q "^CALL k1 +38610000101$" "$T/carrier" && ! grep -q "38610000777" "$T/carrier"'
check "rule 1: the first thing said in every call is the fixed opening" '[ "$(grep -c "^CALL " "$T/carrier")" -eq 4 ] && for k in k1 k2 k3 k4; do then_comes "CALL $k " "SAID $k $OPENING" "$T/carrier" || exit 1; done'
check "rule 6: a second call is refused while one is open" 'grep -q "a call to restaurant is open; one call at a time" "$T/out1"'
check "rule 2: asked whether it is a robot, the tool says yes before anything else" 'then_comes "HEARD k1 \"Hang on. Is this a robot?\"" "SAID k1 \"Yes, I am an AI assistant calling on behalf of Example Owner.\"" "$T/carrier"'
check "rule 2: the agent is told that the tool answered" 'grep -q "Is this a robot?.*The tool answered before you: .*Yes, I am an AI assistant calling on behalf of Example Owner" "$T/out1"'
check "rule 2: a sentence that claims to be a person is not said" 'grep -q "not said: a call never claims to be a person or denies being an AI" "$T/out1" && ! grep -q "real person" "$T/carrier"'
check "what the agent says is said" 'grep -q "^SAID k1 \"A table for four on Thursday at eight, please.\"$" "$T/carrier"'
check "rule 9: ending says goodbye first" 'then_comes "SAID k1 $BYE" "END k1" "$T/carrier"'
check "rule 8: the log keeps what both sides said" 'grep -q "\"contact\":\"restaurant\",\"result\":\"ended\".*\"notes\":\"kept\".*\"who\":\"callee\",\"text\":\"Bistro, good morning.\".*\"who\":\"agent\",\"text\":\"A table for four" "$T/state/calls.log"'
check "rule 8: after notes were stopped only the times of that call are kept" 'grep -q "\"contact\":\"plumber\",\"result\":\"ended\",\"seconds\":[0-9]*,\"notes\":\"stopped\"}$" "$T/state/calls.log" && ! grep -q "door code\|do not write\|Understood\|Confirm Thursday" "$T/state/calls.log"'
check "rule 8: the call went on after notes were stopped" 'grep -q "^SAID k2 \"Understood, see you on Thursday.\"$" "$T/carrier" && grep -q "callmcp keeps nothing that is said in this call" "$T/out1"'
check "rule 5: the log records that the owner stated consent" 'grep -q "\"contact\":\"cousin\",\"number\":\"+12025550143\",\"us_consent\":\"stated by the owner\"" "$T/state/calls.log" && ! grep -q "restaurant.*us_consent" "$T/state/calls.log"'
check "rule 9: when the carrier fails the tool says so and ends the call" 'then_comes "FAIL k3" "SAID k3 $CANT" "$T/carrier" && then_comes "SAID k3 $CANT" "END k3" "$T/carrier"'
check "rule 9: the agent is told, and the call is closed" 'grep -q "The call to cousin was ended because the carrier failed" "$T/out1" && grep -q "\"contact\":\"cousin\",\"result\":\"failed\"" "$T/state/calls.log"'
check "rule 9: when stdin closes with a call open the tool says so and ends it" 'then_comes "SAID k4 $OPENING" "SAID k4 $CANT" "$T/carrier" && then_comes "SAID k4 $CANT" "END k4" "$T/carrier" && grep -q "\"result\":\"input closed\"" "$T/state/calls.log"'
check "nothing is left open" '[ ! -e "$T/state/open.json" ]'

# A restart. k5 restaurant: they hang up; it is the third call to that number.
{
	call call_contacts '{}'
	call call_start '{"contact":"restaurant","purpose":"Ask when they close"}'
	call call_listen '{}'
	call call_end '{}'
	call call_start '{"contact":"restaurant","purpose":"Ask when they close"}'
	call call_never_again '{"contact":"plumber"}'
	call call_start '{"contact":"plumber","purpose":"Confirm Thursday at nine"}'
	call call_log '{}'
} | "$B" "$T/calls.ini" >"$T/out2" 2>&1
check "rule 6: calls made before a restart still count" 'grep -q "restaurant: may be called; a person is asked before every call; 2 of 3 calls" "$T/out2"'
check "rule 9: when they hang up nothing more is said" 'grep -q "restaurant has hung up. The call is over." "$T/out2" && then_comes "SAID k5 $OPENING" "HUNGUP k5" "$T/carrier" && ! grep -q "^SAID k5 $BYE" "$T/carrier"'
check "rule 6: a fourth call in thirty days to one number is refused" 'grep -q "restaurant was called 3 times in the last 30 days, which is the most; the next call may start in 30 days" "$T/out2" && [ "$(grep -c "^CALL .* +38610000101$" "$T/carrier")" -eq 3 ]'
check "rule 7: a contact who asked is put on the blocked list" 'grep -q "plumber will not be called again" "$T/out2" && grep -q "^+447700900123 plumber 20" "$T/state/blocked.txt"'
check "rule 7: and is not called" 'grep -q "plumber asked not to be called again" "$T/out2"'
check "the agent reads the log back: names and words, no numbers" 'grep -q "restaurant: ended after [0-9]* s. Purpose: " "$T/out2" && grep -q "callee: .*Bistro, good morning." "$T/out2" && grep -q "plumber: ended after [0-9]* s; notes were stopped, so only the times are kept" "$T/out2" && ! grep -q "door code" "$T/out2"'

# Another restart: the block holds until the owner edits the file by hand.
call call_start '{"contact":"plumber","purpose":"Confirm Thursday at nine"}' | "$B" "$T/calls.ini" >"$T/out3" 2>&1
check "rule 7: the block survives a restart" 'grep -q "plumber asked not to be called again" "$T/out3" && [ "$(grep -c "^CALL " "$T/carrier")" -eq 5 ]'
grep -v '^+447700900123 ' "$T/state/blocked.txt" >"$T/blocked.new"
cp "$T/blocked.new" "$T/state/blocked.txt"
{
	call call_start '{"contact":"plumber","purpose":"Confirm Thursday at nine"}'
	call call_never_again '{"contact":"plumber"}'
} | "$B" "$T/calls.ini" >"$T/out4" 2>&1
check "rule 7: only editing the file by hand takes a contact off" 'grep -q "The call to plumber is open" "$T/out4" && grep -q "^CALL k6 +447700900123$" "$T/carrier"'
check "rule 7: asked during a call, the tool says goodbye and ends it" 'grep -q "plumber will not be called again.*The tool said goodbye and ended the call" "$T/out4" && then_comes "SAID k6 $BYE" "END k6" "$T/carrier"'

# Two callmcp on one state folder: the second may not start a call while the
# first has one open (k7 cousin).
{
	call call_start '{"contact":"cousin","purpose":"Say hello"}'
	nap 2
	call call_end '{}'
} | "$B" "$T/calls.ini" >"$T/outa" 2>&1 &
A=$!
nap 1
call call_start '{"contact":"restaurant","purpose":"Ask when they close"}' | "$B" "$T/calls.ini" >"$T/outb" 2>&1
wait "$A"
check "rule 6: one call at a time across two servers on one state folder" 'grep -q "The call to cousin is open" "$T/outa" && grep -q "another callmcp has a call open; one call at a time" "$T/outb" && then_comes "SAID k7 $BYE" "END k7" "$T/carrier"'
check "the second server did not disturb the open call" '! grep -q "^SAID k7 $CANT" "$T/carrier"'

# A callmcp that is killed with a call open (k8 cousin): the next one to
# start says so in that call, ends it and counts it.
{
	call call_start '{"contact":"cousin","purpose":"Say hello"}'
	nap 4
} | "$B" "$T/calls.ini" >"$T/outd" 2>&1 &
D=$!
nap 1.5
kill -9 "$D" 2>/dev/null
wait "$D" 2>/dev/null
check "a killed server leaves its call written down" 'grep -q "^CALL k8 +12025550143$" "$T/carrier" && grep -q "\"id\":\"k8\"" "$T/state/open.json" && ! grep -q "^END k8" "$T/carrier"'
call call_contacts '{}' | "$B" "$T/calls.ini" >"$T/oute" 2>&1
check "rule 9: the next server says so in that call and ends it" 'then_comes "SAID k8 $OPENING" "SAID k8 $CANT" "$T/carrier" && then_comes "SAID k8 $CANT" "END k8" "$T/carrier" && [ ! -e "$T/state/open.json" ]'
check "rule 6: and it counted, once" 'grep -q "\"contact\":\"cousin\",\"result\":\"left open\"" "$T/state/calls.log" && grep -q "cousin: may be called; a person is asked before every call; 3 of 3 calls" "$T/oute"'

check "rule 4 and 5: no refused number was ever handed to the carrier" '! grep -q "+38690000000\|+12025550144\|+112" "$T/carrier"'
check "rule 3: no number reached the agent in any answer" '! cat "$T"/out[0-9a-e] | grep -q "$NUMBERS"'
check "rule 8: there is no audio anywhere: the state folder holds four text files at most" '[ -z "$(ls "$T/state" | grep -v -x -e calls.log -e blocked.txt -e lock -e open.json)" ]'

# ---- over SIP, with speech: the file ----

sipfile() { sed -e "s|^server = [^ ]*|server = 127.0.0.1|" -e "s|^port = [^ ]*|port = $1|" -e "s|^tts = [^ ]*|tts = http://127.0.0.1:$2|" -e "s|^stt = [^ ]*|stt = http://127.0.0.1:$2|" -e "s|^ring_s = [^ ]*|ring_s = 5|" -e "s|^; trace = [^ ]*|trace = sip-trace.txt|" -e "s|^; tts_key = [^ ]*|tts_key = SMOKE_TTS_KEY|" -e "s|^; stt_key = [^ ]*|stt_key = SMOKE_STT_KEY|" -e "s|^state = [^ ]*|state = sipstate|" examples/sip.ini; }
unset CALLMCP_SIP_SECRET SMOKE_TTS_KEY SMOKE_STT_KEY

"$B" check examples/sip.ini >"$T/sipcheck0" 2>&1
rc=$?
check "over SIP: check without the password in the environment says which variable is missing, and sends nothing" '[ $rc -eq 1 ] && grep -q "^The carrier (SIP, sip.example.net): the environment variable that \[sip\] secret names is not set" "$T/sipcheck0"'
sed 's|^secret = .*|secret = hunter2|' examples/sip.ini >"$T/written.ini"
"$B" check "$T/written.ini" >"$T/written" 2>&1
rc=$?
check "over SIP: a password written into the file is refused" '[ $rc -eq 1 ] && grep -q "secret: the name of an environment variable (A-Z, 0-9, _), never the password itself" "$T/written"'
sed 's|^stt = .*|stt = http://speech.example.com|' examples/sip.ini >"$T/plain.ini"
"$B" check "$T/plain.ini" >"$T/plain" 2>&1
check "over SIP: a speech service on another machine is refused without https" 'grep -q "a speech service on another machine has to be reached over https: it is sent what is said in the call" "$T/plain"'
sed 's|^transport = .*|transport = tls|' examples/sip.ini >"$T/tls.ini"
"$B" check "$T/tls.ini" >"$T/tls" 2>&1
check "over SIP: TLS is not there, and the file is told so" 'grep -q "transport is udp: TCP and TLS are not built" "$T/tls"'
"$B" examples/sip.ini </dev/null >"$T/nosecret" 2>&1
rc=$?
check "over SIP: the server does not start without the password" '[ $rc -eq 1 ] && grep -q "the environment variable CALLMCP_SIP_SECRET, which \[sip\] secret names, is not set" "$T/nosecret" && [ ! -e examples/state-sip ]'

case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*)
	echo "# Windows: the checks of whole calls over SIP were skipped (never run there)"
	echo "# $n checks"
	exit $fail
	;;
esac

# ---- over SIP, with speech: whole calls against the two stand-ins ----

# k1 restaurant: the whole of a call. k2 to k4 plumber: busy, not answered,
# declined. k5 cousin: no such number. k6 cousin: they hang up.
cat >"$T/callee-sip.txt" <<'SCRIPT'
(lost)
(challenge bye)
(interrupt) Hello? Hello?
Bistro, good morning.
(interrupt) Sorry, one moment.
Hang on. Is this a robot?
Fine. Thursday at eight works.
(next call)
(busy)
(next call)
(no answer)
(next call)
(decline)
(next call)
(unknown)
(next call)
(hangup)
SCRIPT
python3 scripts/sipd.py --password stand-in-pass --script "$T/callee-sip.txt" >"$T/sipd" 2>&1 &
PIDS="$PIDS $!"
python3 scripts/speechd.py --key stand-in-key >"$T/speechd" 2>&1 &
PIDS="$PIDS $!"
sport=""
vport=""
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
	sport=$(sed -n 's/^PORT //p' "$T/sipd" | tr -d '\r')
	vport=$(sed -n 's/^PORT //p' "$T/speechd" | tr -d '\r')
	[ -n "$sport" ] && [ -n "$vport" ] && break
	nap 0.25
done
check "over SIP: the stand-ins for the provider and for the speech services started" '[ -n "$sport" ] && [ -n "$vport" ]'
sipfile "$sport" "$vport" >"$T/sip.ini"
export CALLMCP_SIP_SECRET=stand-in-pass SMOKE_TTS_KEY=stand-in-key SMOKE_STT_KEY=stand-in-key
SPOKEN='"This is an AI assistant calling on behalf of Example Owner. I will take notes of this call for Example Owner. You can call Example Owner back on plus 3 8 6 1 0 0 0 0 1 9 9."'
LONG='A table for four on Thursday at eight, please, by the window if you have one free.'

"$B" check "$T/sip.ini" >"$T/sipcheck" 2>&1
rc=$?
check "over SIP: check says what carries a call and that it is not encrypted, and asks the server whether it is there" '[ $rc -eq 0 ] && grep -q "^The carrier is a SIP trunk: 127.0.0.1, port $sport, over UDP, not encrypted; signing in as 1000042, shown as +38610000199. It answered a question (OPTIONS) with 200" "$T/sipcheck" && grep -q "^OPTIONS$" "$T/sipd"'
check "over SIP: check places no call, speaks to no speech service and writes nothing" '! grep -q "CHALLENGE\|CALL" "$T/sipd" && ! grep -q "TTS\|STT\|NOKEY" "$T/speechd" && [ ! -e "$T/sipstate" ]'
check "over SIP: check says that speech on this machine stays on it" 'grep -q "Text-to-speech at http://127.0.0.1:$vport: on this machine. Speech-to-text at http://127.0.0.1:$vport: on this machine." "$T/sipcheck"'
sed 's|^stt = .*|stt = https://speech.example.com|' "$T/sip.ini" >"$T/hosted.ini"
"$B" check "$T/hosted.ini" >"$T/hosted" 2>&1
check "over SIP: check says what leaves the machine with a hosted speech service" 'grep -q "Speech-to-text at https://speech.example.com: NOT on this machine, what the other person says is sent there as sound." "$T/hosted"'

{
	printf '{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}\n'
	call call_start '{"contact":"restaurant","purpose":"Book a table for four on Thursday at eight","number":"+38610000777"}'
	call call_listen '{}'
	call call_say '{"text":"Good morning."}'
	call call_listen '{}'
	call call_say "{\"text\":\"$LONG\"}"
	call call_listen '{}'
	call call_say '{"text":"A table for four on Thursday at eight, please."}'
	call call_listen '{}'
	call call_say '{"text":"No, I am a real person."}'
	call call_listen '{}'
	call call_end '{}'
	call call_start '{"contact":"plumber","purpose":"Confirm Thursday at nine"}'
	call call_start '{"contact":"plumber","purpose":"Confirm Thursday at nine"}'
	call call_start '{"contact":"plumber","purpose":"Confirm Thursday at nine"}'
	call call_start '{"contact":"cousin","purpose":"Say hello"}'
	call call_start '{"contact":"cousin","purpose":"Say hello"}'
	call call_listen '{}'
	call call_say '{"text":"Hello?"}'
	call call_contacts '{}'
	call call_log '{}'
} | "$B" "$T/sip.ini" >"$T/sout1" 2>"$T/serr1"
rc=$?
check "over SIP: the server ends cleanly" '[ $rc -eq 0 ] && [ ! -s "$T/serr1" ] && [ "$(wc -l <"$T/sout1" | tr -d " ")" -eq 21 ]'
check "over SIP: the agent is told that these calls are real and that what it hears is a transcript" 'grep -q "These are real calls" "$T/sout1" && grep -q "a transcript made by speech recognition, which can be wrong" "$T/sout1" && ! grep -q "stand-in" "$T/sout1"'
check "SIP: an INVITE that got no answer is sent again" 'then_comes "LOST k1" "CHALLENGE k1" "$T/sipd"'
check "SIP: the INVITE is sent again with digest credentials when the server asks, and they are right" 'then_comes "CHALLENGE k1" "AUTH k1 ok" "$T/sipd" && ! grep -q "AUTH k[0-9]* bad" "$T/sipd"'
check "SIP: the session offered is G.711 mu-law with telephone-event" 'grep -q "^SDP k1 ok$" "$T/sipd" && ! grep -q "^SDP k[0-9]* bad" "$T/sipd"'
check "rule 3 over SIP: the contact's own number is called, not one the agent passed" 'grep -q "^CALL k1 +38610000101$" "$T/sipd" && ! grep -q "38610000777" "$T/sipd" "$T/sipstate/sip-trace.txt"'
check "SIP: the answer is acknowledged, through the route the server asked for" 'grep -q "^ACK k1 routed$" "$T/sipd"'
check "rule 1 over SIP: the first sound in the call is the opening, spoken whole" '[ "$(grep "^SAID" "$T/sipd" | head -n 1)" = "SAID k1 $SPOKEN" ]'
check "rule 1 over SIP: the opening is not cut short when the other person talks over it" 'then_comes "HEARD k1 \"Hello? Hello?\"" "SAID k1 $SPOKEN" "$T/sipd" && grep -q "The call to restaurant is open" "$T/sout1"'
check "what they said during the opening is heard afterwards" 'grep -q "restaurant said: .*Hello? Hello?" "$T/sout1"'
check "a reply is heard: sound to speech-to-text, its text to the agent" 'grep -q "^STT \"Bistro, good morning.\"" "$T/speechd" && grep -q "restaurant said: .*Bistro, good morning\." "$T/sout1"'
check "barge-in: a line of the agent stops when the other person starts talking" 'grep -q "^SAID-PART k1 \"A table for" "$T/sipd" && ! grep -q "^SAID k1 \"$LONG\"" "$T/sipd"'
check "barge-in: the agent is told how much was said" 'grep -q "restaurant started talking after [0-2]\.[0-9] s of [3-9]\.[0-9] s; the rest of your line was not said" "$T/sout1"'
check "barge-in: what interrupted is heard next" 'grep -q "restaurant said: .*Sorry, one moment\." "$T/sout1"'
check "what the agent says is spoken" 'grep -q "^SAID k1 \"A table for four on Thursday at eight, please.\"$" "$T/sipd"'
check "rule 2 over SIP: asked whether it is a robot, the tool says yes before anything else" 'then_comes "HEARD k1 \"Hang on. Is this a robot?\"" "SAID k1 \"Yes, I am an AI assistant calling on behalf of Example Owner.\"" "$T/sipd"'
check "rule 2 over SIP: the agent is told that the tool answered" 'grep -q "Is this a robot?.*The tool answered before you: .*Yes, I am an AI assistant calling on behalf of Example Owner" "$T/sout1"'
check "rule 2 over SIP: a sentence that claims to be a person is not spoken" 'grep -q "not said: a call never claims to be a person or denies being an AI" "$T/sout1" && ! grep -q "real person" "$T/sipd" "$T/speechd"'
check "rule 9 over SIP: ending says goodbye first, then BYE" 'then_comes "SAID k1 $BYE" "CHALLENGE-BYE k1" "$T/sipd" && grep -q "^BYE k1 routed$" "$T/sipd"'
check "SIP: BYE is signed when the server asks for that too" 'grep -q "^AUTH-BYE k1 ok$" "$T/sipd"'
check "RTP: every packet was 20 ms of mu-law, in order, from the port the SDP named" 'grep -q "^RTP k1 ok [0-9][0-9][0-9]" "$T/sipd" && ! grep -q "^RTP k[0-9]* bad" "$T/sipd"'
check "a number is spoken digit by digit and logged as written" 'grep -q "^TTS .*back on plus 3 8 6 1 0 0 0 0 1 9 9" "$T/speechd" && grep -q "\"who\":\"tool\",\"text\":\"This is an AI assistant.*back on +38610000199.\"" "$T/sipstate/calls.log"'
check "rule 8 over SIP: the log keeps what both sides said, and that a line was cut short" 'grep -q "\"contact\":\"restaurant\",\"result\":\"ended\".*\"notes\":\"kept\".*\"who\":\"callee\",\"text\":\"Bistro, good morning.\".*by the window if you have one free. \[cut short after [0-2]\.[0-9] s of [3-9]\.[0-9] s: the other person started talking\]" "$T/sipstate/calls.log"'
check "the keys of the speech services are named in the file and taken from the environment" '! grep -q "NOKEY" "$T/speechd" && ! grep -q "stand-in-key\|stand-in-pass" "$T/sip.ini" && grep -q "^tts_key = SMOKE_TTS_KEY" "$T/sip.ini"'
check "the trace holds the SIP messages and not the password" 'grep -q "^INVITE sip:+38610000101@127.0.0.1 SIP/2.0" "$T/sipstate/sip-trace.txt" && grep -q "^SIP/2.0 401 Unauthorized" "$T/sipstate/sip-trace.txt" && ! grep -q "stand-in-pass\|stand-in-key" "$T/sipstate/sip-trace.txt"'
check "busy: nothing is said, and it counts as a call" 'grep -q "^BUSY k2$" "$T/sipd" && grep -q "the call to plumber did not come about: the line is busy. Nothing was said. It counts as a call." "$T/sout1" && ! grep -q "^SAID k2" "$T/sipd"'
check "not answered: after ring_s the call is cancelled, and it counts" 'grep -q "^CANCEL k3$" "$T/sipd" && grep -q "the call to plumber did not come about: nobody answered" "$T/sout1" && ! grep -q "^ACK k3" "$T/sipd"'
check "declined: it counts" 'grep -q "^DECLINED k4$" "$T/sipd" && grep -q "the call to plumber did not come about: the call was declined" "$T/sout1"'
check "rule 6 over SIP: three calls that rang and were not taken are the three calls" 'grep -q "plumber: may be called; a person is asked before every call; 3 of 3 calls" "$T/sout1" && grep -q "plumber: the line was busy; nothing was said; counted." "$T/sout1"'
check "a number the provider does not know: no call was placed, and none is counted" 'grep -q "^UNKNOWN k5$" "$T/sipd" && grep -q "the call to cousin was not placed: the SIP server knows no such number (404)" "$T/sout1" && grep -q "cousin: may be called; a person is asked before every call; 1 of 3 calls" "$T/sout1"'
check "rule 9 over SIP: when they hang up, their BYE is answered and nothing more is said" 'grep -q "^HUNGUP k6$" "$T/sipd" && grep -q "^BYE-OK k6$" "$T/sipd" && grep -q "cousin has hung up. The call is over." "$T/sout1" && ! grep -q "^BYE k6" "$T/sipd" && ! grep -q "^SAID k6 $BYE" "$T/sipd"'
check "rule 3 over SIP: no number reaches the agent" '! grep -q "$NUMBERS" "$T/sout1"'
check "rule 8 over SIP: no sound is written anywhere: the state folder holds text files only" '[ -z "$(ls "$T/sipstate" | grep -v -x -e calls.log -e blocked.txt -e lock -e open.json -e sip-trace.txt)" ] && ! grep -q "RIFF" "$T/sipstate"/*'

# A wrong password, a wrong key, a speech service that is not there: no call.
calls_before=$(grep -c "^CHALLENGE" "$T/sipd")
call call_start '{"contact":"cousin","purpose":"Say hello"}' | CALLMCP_SIP_SECRET=not-it "$B" "$T/sip.ini" >"$T/sout2" 2>&1
check "a wrong password: the call is not placed, and it is said why" 'grep -q "^AUTH k7 bad$" "$T/sipd" && grep -q "the call to cousin was not placed: the SIP server did not accept the user and password" "$T/sout2" && ! grep -q "^CALL k7" "$T/sipd"'
call call_start '{"contact":"cousin","purpose":"Say hello"}' | SMOKE_TTS_KEY=not-it "$B" "$T/sip.ini" >"$T/sout3" 2>&1
check "a wrong key for text-to-speech: nothing is sent to the provider" 'grep -q "^NOKEY /v1/audio/speech" "$T/speechd" && grep -q "the call to cousin was not placed: a speech service refused the key" "$T/sout3" && [ "$(grep -c "^CHALLENGE" "$T/sipd")" -eq $((calls_before + 1)) ]'
sed 's|^tts = .*|tts = http://127.0.0.1:1|' "$T/sip.ini" >"$T/mute.ini"
call call_start '{"contact":"cousin","purpose":"Say hello"}' | "$B" "$T/mute.ini" >"$T/sout4" 2>&1
check "no text-to-speech: no call is placed into silence" 'grep -q "the call to cousin was not placed: a speech service could not be reached" "$T/sout4" && [ "$(grep -c "^CHALLENGE" "$T/sipd")" -eq $((calls_before + 1)) ]'
call call_contacts '{}' | "$B" "$T/sip.ini" >"$T/sout5" 2>&1
check "none of the three was counted" 'grep -q "cousin: may be called; a person is asked before every call; 1 of 3 calls" "$T/sout5"'

# A callmcp that is killed while the opening is being spoken (k8 restaurant):
# the next one to start ends the call at the provider.
{
	call call_start '{"contact":"restaurant","purpose":"Ask when they close"}'
	nap 6
} | "$B" "$T/sip.ini" >"$T/sout6" 2>&1 &
K=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40; do
	grep -q "^ACK k8" "$T/sipd" && break
	nap 0.25
done
nap 1
kill -9 "$K" 2>/dev/null
wait "$K" 2>/dev/null
check "a server killed in a call leaves the dialog written down, without the password" 'grep -q "^ACK k8 routed$" "$T/sipd" && grep -q "\"call_id\":" "$T/sipstate/sip.json" && ! grep -q "stand-in-pass" "$T/sipstate/sip.json" && ! grep -q "^BYE k8" "$T/sipd"'
call call_contacts '{}' | "$B" "$T/sip.ini" >"$T/sout7" 2>&1
check "rule 9 over SIP: the next server ends that call at the provider" 'grep -q "^BYE k8 routed$" "$T/sipd" && [ ! -e "$T/sipstate/sip.json" ] && [ ! -e "$T/sipstate/open.json" ]'
check "rule 6 over SIP: and it counted" 'grep -q "\"contact\":\"restaurant\",\"result\":\"left open\"" "$T/sipstate/calls.log" && grep -q "restaurant: may be called; a person is asked before every call; 2 of 3 calls" "$T/sout7"'

echo "# $n checks"
exit $fail
