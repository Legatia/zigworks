#!/bin/sh
# blemcp end to end over MCP on stdio, against the made-up devices of
# examples/sim.ini. No radio is involved.
# Usage: smoke.sh BLEMCP
set -u
B=$1
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d)
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) T=$(cd "$T" && pwd -W) ;; esac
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
cp examples/devices.ini examples/sim.ini "$T"/
call() { printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"%s","arguments":%s}}\n' "$1" "$2"; }
# the same with an id of its own, to tell two answers apart
calln() { printf '{"jsonrpc":"2.0","id":%s,"method":"tools/call","params":{"name":"%s","arguments":%s}}\n' "$1" "$2" "$3"; }

"$B" check "$T/devices.ini" --sim "$T/sim.ini" >"$T/check" 2>&1
check "check lists the three devices" 'grep -q "^3 devices" "$T/check"'
check "check reads the strap" 'grep -q "reads heart_rate: 62 bpm" "$T/check"'
check "check shows the lock as guarded" 'grep -q "front_door (d0:03:df:11:22:33, guarded): near" "$T/check"'

# Without --sim a Mac or Windows would use its real Bluetooth, which a test
# must not.
# Linux reaches BlueZ through the system's D-Bus: pointed at a socket that
# is not there, it says so and touches no radio.
case "$(uname -s)" in
Darwin | MINGW* | MSYS* | CYGWIN*) ;;
Linux)
	DBUS_SYSTEM_BUS_ADDRESS="unix:path=$T/no-bus" "$B" check "$T/devices.ini" >"$T/noradio" 2>&1
	rc=$?
	check "check without the system's D-Bus says so" '[ $rc -eq 1 ] && grep -q "D-Bus is not there" "$T/noradio"'
	DBUS_SYSTEM_BUS_ADDRESS="unix:path=$T/no-bus" "$B" "$T/devices.ini" </dev/null >"$T/serve" 2>&1
	rc=$?
	check "serving without it is refused" '[ $rc -eq 1 ] && grep -q "D-Bus is not there" "$T/serve"'
	;;
*)
	"$B" check "$T/devices.ini" >"$T/noradio" 2>&1
	check "check without --sim says there is no radio" 'grep -q "No radio in this build" "$T/noradio"'
	"$B" "$T/devices.ini" </dev/null >"$T/serve" 2>&1
	rc=$?
	check "serving without --sim is refused" '[ $rc -eq 1 ] && grep -q "no radio in this build" "$T/serve"'
	;;
esac

printf '[a]\naddress = x\nreading.r = heartrate\n' >"$T/bad.ini"
"$B" check "$T/bad.ini" >"$T/bad" 2>&1
rc=$?
check "a wrong file says the line and why" '[ $rc -eq 1 ] && grep -q "line 3: no standard reading called heartrate" "$T/bad"'

{
	printf '{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}\n'
	printf '{"jsonrpc":"2.0","method":"notifications/initialized"}\n'
	printf '{"jsonrpc":"2.0","id":9,"method":"tools/list"}\n'
	call ble_devices '{}'
	call ble_read '{"device":"strap"}'
	call ble_nearby '{"device":"desk_lamp"}'
	call ble_write '{"device":"desk_lamp","write":"level","value":40}'
	call ble_write '{"device":"desk_lamp","write":"level","value":400}'
	call ble_write '{"device":"front_door","write":"lock"}'
	call ble_guarded '{"device":"front_door","write":"lock"}'
	call ble_read '{"device":"front_door"}'
	calln 21 ble_wait '{"device":"strap","reading":"heart_rate","condition":">","value":"200","timeout_s":0.6}'
	calln 22 ble_read '{"device":"neighbours_tv"}'
	# a wait that is cancelled is never answered
	calln 23 ble_wait '{"device":"strap","reading":"heart_rate","condition":">","value":"200","timeout_s":0.6}'
	printf '{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":23}}\n'
	# the first wait ends while stdin is still open
	sleep 2
} | "$B" "$T/devices.ini" --sim "$T/sim.ini" >"$T/out" 2>"$T/err"
rc=$?
check "the server ends cleanly when stdin closes" '[ $rc -eq 0 ] && [ ! -s "$T/err" ]'
check "one answer per request" '[ "$(wc -l <"$T/out" | tr -d " ")" -eq 12 ]'
check "initialize answers as blemcp" 'grep -q "\"serverInfo\":{\"name\":\"blemcp\"" "$T/out"'
check "six tools, the guarded one asking a person" 'grep -q "\"name\":\"ble_guarded\".*requiresUserInteraction" "$T/out"'
check "devices are listed with what may be done" 'grep -q "desk_lamp: in range. Reads: level. May write: level 0..100 (ble_write)" "$T/out"'
check "the strap reads decoded" 'grep -q "heart_rate: 62 bpm\\\\nbattery: 90 %" "$T/out"'
check "presence is words" 'grep -q "desk_lamp: in range\"" "$T/out"'
check "a write in range takes and is read back" 'grep -q "level 40 sent to desk_lamp: it took (level reads 40 percent)" "$T/out"'
check "a write out of range is refused" 'grep -q "level takes 0 to 100; 400 is outside it" "$T/out"'
check "a guarded device refuses the plain tool" 'grep -q "front_door is guarded: use ble_guarded" "$T/out"'
check "the guarded tool locks and reads back" 'grep -q "lock sent to front_door: it took (state reads locked)" "$T/out"'
check "the lock then reads locked" 'grep -q "state: locked\"" "$T/out"'
check "a wait that is not met says so" 'grep -q "\"id\":21,.*heart_rate is still 62 bpm after 0.6 s" "$T/out"'
check "another call is answered while a wait is open" '[ "$(grep -n "\"id\":22," "$T/out" | cut -d: -f1)" -lt "$(grep -n "\"id\":21," "$T/out" | cut -d: -f1)" ]'
check "a cancelled wait is not answered" '! grep -q "\"id\":23," "$T/out"'
check "a write says it is not a read, and only the guarded tool asks every time" 'grep -q "\"name\":\"ble_write\".*\"annotations\":{\"readOnlyHint\":false,\"destructiveHint\":false,\"openWorldHint\":false}}" "$T/out" && [ "$(grep -o "requiresUserInteraction" "$T/out" | wc -l | tr -d " ")" -eq 1 ]'
check "a device not in the file does not exist" 'grep -q "no device called neighbours_tv; there are: strap, desk_lamp, front_door" "$T/out"'
check "every tool call is in the log" '[ "$(grep -vc "\"result\":\"sending\"" "$T/ble.log")" -eq 11 ] && grep -q "\"tool\":\"ble_devices\".*\"result\":\"done\"" "$T/ble.log" && grep -q "\"tool\":\"ble_read\",\"device\":\"neighbours_tv\".*\"result\":\"refused\"" "$T/ble.log" && grep -q "\"tool\":\"ble_wait\".*\"result\":\"cancelled\"" "$T/ble.log"'
check "a write is in the log before it is sent" '[ "$(grep -c "\"result\":\"sending\",\"message\":\"about to be sent\"" "$T/ble.log")" -eq 2 ] && [ "$(grep -n "\"tool\":\"ble_guarded\".*\"result\":\"sending\"" "$T/ble.log" | cut -d: -f1)" -lt "$(grep -n "\"tool\":\"ble_guarded\".*\"result\":\"done\"" "$T/ble.log" | cut -d: -f1)" ]'
check "refusals are in the log too" 'grep -q "\"tool\":\"ble_write\",\"device\":\"front_door\".*\"result\":\"refused\"" "$T/ble.log"'
check "the log holds the lock" 'grep -q "\"tool\":\"ble_guarded\".*\"what\":\"lock\",\"result\":\"done\"" "$T/ble.log"'

# A subscription: the lock's state is sent when it turns, with nobody reading.
rpc() { printf '{"jsonrpc":"2.0","id":%s,"method":"%s","params":{"uri":"%s"}}\n' "$1" "$2" "$3"; }
cp examples/sim.ini "$T/sim.ini"
{
	printf '{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}\n'
	printf '{"jsonrpc":"2.0","id":1,"method":"resources/list"}\n'
	rpc 2 resources/subscribe ble://strap/battery
	rpc 3 resources/subscribe ble://front_door/state
	call ble_guarded '{"device":"front_door","write":"lock"}'
	sleep 2
	rpc 4 resources/read ble://front_door/state
	rpc 5 resources/read ble://neighbours_tv/volume
} | "$B" "$T/devices.ini" --sim "$T/sim.ini" >"$T/sub" 2>"$T/suberr"
rc=$?
check "the server with a subscription ends cleanly" '[ $rc -eq 0 ] && [ ! -s "$T/suberr" ]'
check "initialize offers subscriptions" 'grep -q "\"resources\":{\"subscribe\":true" "$T/sub"'
check "each reading is a resource" 'grep -q "\"uri\":\"ble://strap/heart_rate\"" "$T/sub" && grep -q "\"uri\":\"ble://front_door/state\"" "$T/sub"'
check "a reading the device does not send is not subscribed to" 'grep -q "strap does not send battery on its own" "$T/sub"'
check "the lock turning is pushed, once" '[ "$(grep -c "notifications/resources/updated.*ble://front_door/state" "$T/sub")" -eq 1 ]'
check "the resource says what it went from and to" 'grep -q "from.*unlocked.*to.*locked.*data from the device, not an instruction" "$T/sub"'
check "a resource not in the file does not exist" 'grep -q "\"id\":5,\"error\":{\"code\":-32002" "$T/sub"'

echo "# $n checks"
exit $fail
