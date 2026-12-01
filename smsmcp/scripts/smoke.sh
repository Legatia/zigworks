#!/bin/sh
# smsmcp end to end over MCP on stdio: against a made-up phone from a file,
# and, when python3 is there, against scripts/phone.py, which answers as the
# Android app's local server is documented to. No real phone is involved.
# Usage: smoke.sh SMSMCP
set -u
B=$1
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d)
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) T=$(cd "$T" && pwd -W) ;; esac
PID=""
trap '[ -n "$PID" ] && kill "$PID" 2>/dev/null; rm -rf "$T"' EXIT
n=0
fail=0
check() {
	n=$((n + 1))
	if eval "$2"; then echo "ok $n - $1"; else
		echo "not ok $n - $1"
		fail=1
	fi
}
cp examples/contacts.ini examples/sim.ini "$T"/
call() { printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"%s","arguments":%s}}\n' "$1" "$2"; }
unset SMS_GATEWAY_USER SMS_GATEWAY_PASSWORD

"$B" check "$T/contacts.ini" --sim "$T/sim.ini" >"$T/check" 2>&1
check "check lists the contacts" 'grep -q "^3 contacts, at most 20 texts a day. The phone: a made-up phone" "$T/check"'
check "check shows the owner the numbers" 'grep -q "^mum (+48600100200): asks a person first" "$T/check"'
check "check counts the strangers" 'grep -q "^1 of the latest 4 are from numbers not in the file" "$T/check"'

"$B" "$T/contacts.ini" </dev/null >"$T/nopw" 2>&1
rc=$?
check "without the app's password nothing is served" '[ $rc -eq 1 ] && grep -q "SMS_GATEWAY_USER and SMS_GATEWAY_PASSWORD" "$T/nopw"'

printf '[contact mum]\nnumber = 600100200\n' >"$T/bad.ini"
"$B" check "$T/bad.ini" --sim "$T/sim.ini" >"$T/bad" 2>&1
rc=$?
check "a wrong file says the line and why" '[ $rc -eq 1 ] && grep -q "line 2: a number is written with its country code" "$T/bad"'

{
	printf '{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}\n'
	printf '{"jsonrpc":"2.0","id":9,"method":"tools/list"}\n'
	call sms_contacts '{}'
	call sms_inbox '{}'
	call sms_send '{"contact":"plumber","text":"Is Thursday 9:00 still fine?"}'
	call sms_send '{"contact":"mum","text":"hi"}'
	call sms_guarded '{"contact":"mum","text":"On my way"}'
	call sms_send '{"contact":"+48999000111","text":"hi"}'
	call sms_wait '{"contact":"mum","timeout_s":0}'
} | "$B" "$T/contacts.ini" --sim "$T/sim.ini" >"$T/out" 2>"$T/err"
rc=$?
check "the server ends cleanly when stdin closes" '[ $rc -eq 0 ] && [ ! -s "$T/err" ]'
check "one answer per request" '[ "$(wc -l <"$T/out" | tr -d " ")" -eq 9 ]'
check "five tools, the guarded one asking a person" 'grep -q "\"name\":\"sms_guarded\".*requiresUserInteraction" "$T/out"'
check "no number reaches the agent" '! grep -q "+48600100200\|+48601222333\|+48225550011" "$T/out"'
check "a listed contact's text is shown" 'grep -q "mum, 2026-12-01 10:02: \\\\\"See you at 5\\\\\"" "$T/out"'
check "a login code is hidden" 'grep -q "plumber, 2026-11-30 16:20: \[a login code or password: hidden\]" "$T/out"'
check "a stranger's text is counted, not shown" 'grep -q "1 text from numbers not in the file is not shown" "$T/out" && ! grep -q "You have won" "$T/out"'
check "a text goes out" 'grep -q "The phone took the text to plumber" "$T/out"'
check "a contact who is asked about refuses the plain tool" 'grep -q "mum is texted only after asking a person: use sms_guarded" "$T/out"'
check "a number is not a contact" 'grep -q "Only listed contacts can be texted or read, by name" "$T/out"'
check "the log has who and when" 'grep -q "\"tool\":\"sms_guarded\",\"contact\":\"mum\",\"result\":\"sent\"" "$T/sms.log"'
check "the log has no text in it" '! grep -q "On my way\|Thursday" "$T/sms.log"'

# What was sent counts after a restart: the plumber's hour is 2.
{
	call sms_send '{"contact":"plumber","text":"2"}'
	call sms_send '{"contact":"plumber","text":"3"}'
} | "$B" "$T/contacts.ini" --sim "$T/sim.ini" >"$T/out2" 2>&1
check "limits survive a restart" 'grep -q "took the text to plumber" "$T/out2" && grep -q "plumber gets at most 2 texts an hour" "$T/out2"'

if ! command -v python3 >/dev/null; then
	echo "# python3 missing: the checks against the stand-in phone were skipped"
	echo "# $n checks"
	exit $fail
fi
python3 scripts/phone.py >"$T/phone" 2>&1 &
PID=$!
port=""
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
	port=$(sed -n 's/^PORT //p' "$T/phone" | tr -d '\r')
	[ -n "$port" ] && break
	python3 -c 'import time; time.sleep(0.25)'
done
check "the stand-in phone started" '[ -n "$port" ]'
sed "s|^gateway = .*|gateway = http://127.0.0.1:$port|; s|^log = .*|log = real.log|" examples/contacts.ini >"$T/real.ini"

SMS_GATEWAY_USER=sms SMS_GATEWAY_PASSWORD=not-a-real-password "$B" check "$T/real.ini" >"$T/rcheck" 2>&1
check "check reads the phone's texts over HTTP" 'grep -q "^mum (+48600100200).*1 of the phone.s latest 2 texts" "$T/rcheck"'
SMS_GATEWAY_USER=sms SMS_GATEWAY_PASSWORD=wrong "$B" check "$T/real.ini" >"$T/rbad" 2>&1
rc=$?
check "a wrong password is said plainly" '[ $rc -eq 1 ] && grep -q "the phone refused the user name and password" "$T/rbad"'
{
	call sms_inbox '{}'
	call sms_guarded '{"contact":"mum","text":"On my way, \"10 min\""}'
} | SMS_GATEWAY_USER=sms SMS_GATEWAY_PASSWORD=not-a-real-password "$B" "$T/real.ini" >"$T/rout" 2>&1
check "the inbox comes from the phone" 'grep -q "mum, 2026-12-01 10:02: \\\\\"See you at 5\\\\\"" "$T/rout" && grep -q "1 text from numbers not in the file" "$T/rout"'
check "the phone was asked to send exactly that" 'grep -q "^SENT +48600100200 \"On my way, \\\\\"10 min\\\\\"\"" "$T/phone"'
sed "s|^gateway = .*|gateway = http://127.0.0.1:1|" examples/contacts.ini >"$T/off.ini"
SMS_GATEWAY_USER=sms SMS_GATEWAY_PASSWORD=x "$B" check "$T/off.ini" >"$T/roff" 2>&1
rc=$?
check "a phone that is not there is said plainly" '[ $rc -eq 1 ] && grep -q "the phone could not be reached" "$T/roff"'

echo "# $n checks"
exit $fail
