#!/bin/sh
# callmcp end to end over MCP on stdio: first the refusals, which need no
# carrier, then, when python3 is there, whole calls against scripts/carrier.py,
# a stand-in that plays the other side from a script and prints what it was
# told. No call is placed and no real number is used.
# Usage: smoke.sh CALLMCP
set -u
B=$1
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d)
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) T=$(cd "$T" && pwd -W) ;; esac
PID=""
trap '[ -n "$PID" ] && kill "$PID" 2>/dev/null && wait "$PID" 2>/dev/null; rm -rf "$T"' EXIT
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

echo "# $n checks"
exit $fail
