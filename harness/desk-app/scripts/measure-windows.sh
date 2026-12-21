#!/bin/sh
# What the Windows desk app costs while it runs: the processor (as a share
# of one core), the GPU and memory of the app and every WebView2 process
# under it, and harness's own processor, in each case below, N seconds each.
# harness runs on a new data folder with the stand-in model (harness-fake on
# 127.0.0.1): no real model, no key, no network; the owner's own data
# folder, secrets and settings are never read (HOME and the key store point
# into the work folder). Under Git Bash on Windows, with Windows PowerShell.
#
#   sh scripts/measure-windows.sh --harness PATH --fake PATH --app DIR
#                                 [--work DIR] [--out DIR] [--seconds N]
#
#   --harness  harness.exe (as the release builds it: zig build
#              -Doptimize=ReleaseSafe -Dstrip=true)
#   --fake     harness-fake.exe, built beside it
#   --app      the folder with harness-desk.exe and WebView2Loader.dll
#              (zig build app -Doptimize=ReleaseSafe -Dwebview2=DIR)
#   --work     the data folder and logs (default: a new temporary folder)
#   --out      where desk.json and desk.md go (default: WORK/results)
#   --seconds  each case's length (default 60)
#
# The cases: the desk window shown and minimized, resting and with an item
# open (a question of the stand-in's), with no portrait (the drawn outline
# a new install shows) and with a portrait (a drawn one, made here; the
# still and eyes-closed photos only, no fitted 3D head).
set -eu

here=$(cd "$(dirname "$0")/.." && pwd)
H=""
F=""
APP=""
work=""
out=""
secs=60
while [ $# -gt 0 ]; do
	case "$1" in
	--harness) H=$2; shift 2 ;;
	--fake) F=$2; shift 2 ;;
	--app) APP=$2; shift 2 ;;
	--work) work=$2; shift 2 ;;
	--out) out=$2; shift 2 ;;
	--seconds) secs=$2; shift 2 ;;
	*) echo "usage: sh scripts/measure-windows.sh --harness PATH --fake PATH --app DIR [--work DIR] [--out DIR] [--seconds N]" >&2; exit 2 ;;
	esac
done
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) ;; *) echo "measure-windows.sh: Windows (Git Bash) only" >&2; exit 2 ;; esac
[ -n "$H" ] && [ -n "$F" ] && [ -n "$APP" ] || { echo "measure-windows.sh: --harness, --fake and --app are needed" >&2; exit 2; }
[ -n "$work" ] || work=$(mktemp -d)
mkdir -p "$work"
work=$(cd "$work" && pwd)
[ -n "$out" ] || out="$work/results"
mkdir -p "$out"
out=$(cd "$out" && pwd)

say() { echo "measure: $*" >&2; }
w() { cygpath -w "$1"; }
PSH="powershell -NoProfile -ExecutionPolicy Bypass -File $(w "$here/scripts/measure-windows.ps1")"
export HOME="$work/userhome" HERMES_HOME="$work/no-hermes" HARNESS_NO_BROWSER=1 HARNESS_STORE="$(w "$work/secrets")"
mkdir -p "$HOME"
home=$work/home
HW=$(w "$home")
FPID=""
HPID=""
APID=""
cleanup() {
	if [ -n "$APID" ]; then taskkill //F //PID "$APID" >/dev/null 2>&1 || true; fi
	if [ -n "$HPID" ]; then "$H" --home "$HW" stop >/dev/null 2>&1 || taskkill //F //PID "$HPID" >/dev/null 2>&1 || true; fi
	if [ -n "$FPID" ]; then kill "$FPID" 2>/dev/null || true; fi
}
trap cleanup EXIT

# ---- the stand-in model, the data folder, harness ----
rm -rf "$work/fake" "$home"
mkdir -p "$work/fake/model"
"$F" --dir "$(w "$work/fake")" >"$work/fake.out" 2>&1 &
FPID=$!
i=0
until grep -q "^port " "$work/fake.out" 2>/dev/null; do i=$((i + 1)); [ $i -lt 100 ] || { say "harness-fake did not start"; exit 1; }; sleep 0.1; done
URL="http://127.0.0.1:$(sed -n 's/^port //p' "$work/fake.out" | tr -d '\r')"
"$H" --home "$HW" init >/dev/null 2>&1 </dev/null
"$H" --home "$HW" config set model.url "$URL" >/dev/null
"$H" --home "$HW" config set chat.telegram off >/dev/null
printf 'og-measure-stand-in-key-1\n' | "$H" --home "$HW" secret add omnigate --stdin >/dev/null 2>&1
$PSH -Do portrait -Dir "$(w "$home/avatars/measure-portrait")" >/dev/null
"$H" --home "$HW" run >"$work/harness.out" 2>&1 &
i=0
until [ -s "$home/state/desk.json" ]; do i=$((i + 1)); [ $i -lt 100 ] || { say "harness did not start"; exit 1; }; sleep 0.2; done
# harness's Windows process: the one running on this data folder
HPID=$(powershell -NoProfile -Command "(Get-CimInstance Win32_Process -Filter \"Name='harness.exe'\" | Where-Object { \$_.CommandLine -like '*$(w "$home")*' -and \$_.CommandLine -like '* run*' } | Select-Object -First 1).ProcessId" | tr -d '\r')
[ -n "$HPID" ] || { say "harness's process wasn't found"; exit 1; }
port=$(sed -n 's/.*"port": *\([0-9]*\).*/\1/p' "$home/state/desk.json" | head -n 1)
BASE="http://127.0.0.1:$port"

# our own session on the desk's API, before the app takes its code
rm -f "$home/state/desk-code"
: >"$home/state/open-request"
i=0
until [ -s "$home/state/desk-code" ]; do i=$((i + 1)); [ $i -lt 100 ] || { say "no desk code"; exit 1; }; sleep 0.1; done
curl -s -c "$work/cookie" -o /dev/null "$BASE/enter?code=$(tr -d '\r\n' <"$home/state/desk-code")"
api() { curl -s -b "$work/cookie" "$@"; }
post() { api -X POST -H 'content-type: application/json' --data "$2" "$BASE/desk/api/$1" >/dev/null; }

# ---- the app ----
"$APP/harness-desk.exe" --home "$HW" >"$work/app.out" 2>&1 &
sleep 15
# (by its path: the process Git Bash started isn't always the app's own)
APID=$(powershell -NoProfile -Command "(Get-Process harness-desk -ErrorAction SilentlyContinue | Where-Object { \$_.Path -eq '$(w "$APP")\harness-desk.exe' } | Select-Object -First 1).Id" | tr -d '\r')
[ -n "$APID" ] || { say "the desk app did not start"; exit 1; }

# ---- the cases ----
ASK='{"content":[{"type":"tool_use","id":"q","name":"ask_owner","input":{"question":"Pay the electricity bill of 184.20 PLN on Friday?","choices":["Yes, Friday","Not yet"]}}],"stop_reason":"tool_use"}'
TEXT='{"content":[{"type":"text","text":"Noted."}],"stop_reason":"end_turn"}'
# the stand-in's next answers (its files are numbered by request)
next_says() {
	n=$(($(ls "$work/fake/requests" 2>/dev/null | wc -l) + 1))
	printf '%s' "$1" >"$work/fake/model/$(printf %03d $n).json"
	printf '%s' "$2" >"$work/fake/model/$(printf %03d $((n + 1))).json"
}
items() { api "$BASE/desk/api/state" >"$work/state.json"; $PSH -Do answers -Dir "$(w "$work/state.json")" | tr -d '\r'; }
open_item() {
	[ -n "$(items)" ] && return 0
	next_says "$ASK" "$TEXT"
	post send '{"conv":"main","text":"The bill?"}'
	i=0
	until [ -n "$(items)" ]; do i=$((i + 1)); [ $i -lt 50 ] || { say "no item opened"; exit 1; }; sleep 0.2; done
}
answer_all() {
	items | while read -r id key; do post answer "{\"id\":$id,\"key\":\"$key\",\"text\":null}"; done
	i=0
	until [ -z "$(items)" ]; do i=$((i + 1)); [ $i -lt 50 ] || { say "an item stayed open"; exit 1; }; sleep 0.2; done
}
rows="$work/rows.tsv"
: >"$rows"
avatar_now=""
measure_case() { # AVATAR WINDOW STATE
	if [ "$1" != "$avatar_now" ]; then
		post settings "{\"avatar\":\"$1\"}"
		avatar_now=$1
		sleep 5
	fi
	if [ "$3" = needs ]; then open_item; else answer_all; fi
	$PSH -Do window -AppPid "$APID" -Show "$2" >/dev/null || { say "the desk window wasn't found"; exit 1; }
	sleep 5
	say "$1, window $2, $3 ($secs s)"
	line=$($PSH -Do sample -AppPid "$APID" -HarnessPid "$HPID" -Seconds "$secs" | tr -d '\r')
	printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$line" >>"$rows"
}
for av in butler measure-portrait; do
	for st in resting needs; do
		for win in show min; do measure_case "$av" "$win" "$st"; done
	done
done
answer_all

# ---- what was measured on what ----
jesc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\n\r'; }
machine=$($PSH -Do machine | tr -d '\r')
mval() { printf '%s\n' "$machine" | sed -n "s/^$1=//p"; }
os_name=$(cmd //c ver 2>/dev/null | tr -d '\r' | sed -n '/./{p;q;}' || true)
commit=$(git -C "$here" rev-parse HEAD 2>/dev/null || echo unknown)
dirty=false
[ -z "$(git -C "$here" status --porcelain 2>/dev/null)" ] || dirty=true
version=$("$H" version 2>/dev/null | tr -d '\r' || echo unknown)
date_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
kv() { printf '%s\n' "$1" | tr '\t' '\n' | sed -n "s/^$2=//p"; }
what() {
	a="with no portrait (the drawn outline)"
	[ "$1" = measure-portrait ] && a="with a drawn portrait (still and eyes-closed photos, no 3D head)"
	s="resting"
	[ "$3" = needs ] && s="an item open (needs you)"
	wn="the desk window shown"
	[ "$2" = min ] && wn="the desk window minimized"
	printf '%s, %s, %s' "$wn" "$s" "$a"
}
{
	printf '{\n  "format": "desk-measure 1",\n  "date_utc": "%s",\n' "$date_utc"
	printf '  "machine": {"os_name": "%s", "cpu": "%s", "gpu": "%s", "cores": "%s", "memory_bytes": "%s", "webview2_runtime": "%s"},\n' \
		"$(jesc "$os_name")" "$(jesc "$(mval cpu)")" "$(jesc "$(mval gpu)")" "$(mval cores)" "$(mval memory_bytes)" "$(mval webview2)"
	printf '  "build": {"harness_version": "%s", "git_commit": "%s", "git_dirty": %s, "harness": "given", "app": "given"},\n' "$(jesc "$version")" "$commit" "$dirty"
	printf '  "method": {"seconds_each": %s, "processor": "CPU time of the app and every process under it (WebView2: browser, GPU, renderers, utilities) over the span, as a share of one core", "gpu": "the GPU engines'"'"' use by those processes, the mean of a sample every 5 s", "memory": "private bytes and working set summed at the end", "model": "harness-fake on 127.0.0.1"},\n' "$secs"
	printf '  "results": [\n'
	first=1
	while IFS="$(printf '\t')" read -r av win st rest; do
		[ $first = 1 ] || printf ',\n'
		first=0
		printf '    {"avatar": "%s", "window": "%s", "state": "%s", "what": "%s", "processes": %s, "cpu_core_pct": %s, "gpu_pct": %s, "private_mib": %s, "working_mib": %s, "harness_cpu_core_pct": %s, "seconds": %s}' \
			"$av" "$win" "$st" "$(what "$av" "$win" "$st")" "$(kv "$rest" processes)" "$(kv "$rest" cpu_core_pct)" "$(kv "$rest" gpu_pct)" "$(kv "$rest" private_mib)" "$(kv "$rest" working_mib)" "$(kv "$rest" harness_cpu_core_pct)" "$(kv "$rest" seconds)"
	done <"$rows"
	printf '\n  ]\n}\n'
} >"$out/desk.json"
{
	printf '| Case | Processor (%% of one core) | GPU (%%) | Private memory (MiB) | Processes | harness (%% of one core) |\n'
	printf '|---|---:|---:|---:|---:|---:|\n'
	while IFS="$(printf '\t')" read -r av win st rest; do
		printf '| %s | %s | %s | %s | %s | %s |\n' "$(what "$av" "$win" "$st")" "$(kv "$rest" cpu_core_pct)" "$(kv "$rest" gpu_pct)" "$(kv "$rest" private_mib)" "$(kv "$rest" processes)" "$(kv "$rest" harness_cpu_core_pct)"
	done <"$rows"
} >"$out/desk.md"
say "written: $out/desk.json, $out/desk.md"
