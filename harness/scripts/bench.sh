#!/bin/sh
# harness's benchmarks: what docs/benchmarks.md lists, measured on this
# machine, written as JSON and as a Markdown table. Every model call goes to
# harness-fake on 127.0.0.1, which answers at once: no real model, no key,
# no network. Every data folder is a new one under the work folder; the
# owner's own is never read (HOME is pointed there too).
#
#   sh scripts/bench.sh [--work DIR] [--out DIR] [--quick]
#                       [--harness PATH --fake PATH --driver PATH]
#
#   --work DIR  where the data folders, the build and the logs go (default:
#               a new folder from mktemp -d, removed at the end)
#   --out DIR   where bench.json and bench.md are written (default: the
#               work folder's results/, kept)
#   --quick     a few runs of each, to try the script; not for publishing
#   --harness, --fake, --driver
#               binaries built already (harness-bench: zig build bench-tool);
#               the ones not given are built here as the release builds
#               harness: zig build -Doptimize=ReleaseSafe -Dstrip=true (and
#               -Dcpu=apple_m1 on an Apple Silicon Mac, as release.yml)
#
# ZIG names the zig to build with (default: zig). BENCH_BUILD_LOCK=DIR
# takes DIR as a lock around the builds (mkdir, waited for while it exists).
# Runs on macOS and Linux; under Git Bash on Windows too, without the
# resident-memory numbers (no ps that reports them there).
set -eu

here=$(cd "$(dirname "$0")/.." && pwd)
ZIG=${ZIG:-zig}
work=""
out=""
quick=0
H=""
F=""
D=""
while [ $# -gt 0 ]; do
	case "$1" in
	--work) work=$2; shift 2 ;;
	--out) out=$2; shift 2 ;;
	--quick) quick=1; shift ;;
	--harness) H=$2; shift 2 ;;
	--fake) F=$2; shift 2 ;;
	--driver) D=$2; shift 2 ;;
	*) echo "usage: sh scripts/bench.sh [--work DIR] [--out DIR] [--quick] [--harness PATH --fake PATH --driver PATH]" >&2; exit 2 ;;
	esac
done
keep_work=1
if [ -z "$work" ]; then
	work=$(mktemp -d)
	keep_work=0
fi
mkdir -p "$work"
work=$(cd "$work" && pwd)
[ -n "$out" ] || out="$work/results"
mkdir -p "$out"
out=$(cd "$out" && pwd)

case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) windows=1; exe=.exe ;; *) windows=0; exe="" ;; esac

# runs of each measurement
if [ $quick = 1 ]; then
	n_proc=5 n_sessions=2 n_turns=10 n_tool_turns=5 n_b2b=1 n_recall=2 n_gate=5 n_log=3
else
	n_proc=30 n_sessions=10 n_turns=50 n_tool_turns=20 n_b2b=5 n_recall=10 n_gate=30 n_log=20
fi
# the owner's pause between a reply and the next message
gap_ms=300

say() { echo "bench: $*" >&2; }

# ---- the build ----
cpu_flag=""
if [ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ]; then cpu_flag=-Dcpu=apple_m1; fi
build_flags="-Doptimize=ReleaseSafe -Dstrip=true $cpu_flag"
built=0
if [ -z "$H" ] || [ -z "$F" ] || [ -z "$D" ]; then
	say "building ($ZIG build $build_flags)"
	if [ -n "${BENCH_BUILD_LOCK:-}" ]; then
		until mkdir "$BENCH_BUILD_LOCK" 2>/dev/null; do sleep 5; done
	fi
	rc=0
	(cd "$here" && $ZIG build $build_flags --prefix "$work/build" && $ZIG build bench-tool $build_flags --prefix "$work/build") || rc=$?
	if [ -n "${BENCH_BUILD_LOCK:-}" ]; then rmdir "$BENCH_BUILD_LOCK"; fi
	[ $rc = 0 ] || { say "the build failed"; exit 1; }
	built=1
	[ -n "$H" ] || H="$work/build/bin/harness$exe"
	[ -n "$F" ] || F="$work/build/bin/harness-fake$exe"
	[ -n "$D" ] || D="$work/build/bin/harness-bench$exe"
fi
abs() { echo "$(cd "$(dirname "$1")" && { pwd -W 2>/dev/null || pwd; })/$(basename "$1")"; }
H=$(abs "$H")
F=$(abs "$F")
D=$(abs "$D")

# ---- a machine of its own for harness: data folders, no keys, no browser ----
export HOME="$work/userhome" TMPDIR="$work/tmp" HERMES_HOME="$work/no-hermes" HARNESS_NO_BROWSER=1
unset ANTHROPIC_API_KEY OPENAI_API_KEY VENICE_API_KEY OPENROUTER_API_KEY XDG_DATA_HOME 2>/dev/null || true
mkdir -p "$HOME" "$TMPDIR"
samples="$work/samples.txt"
infos="$work/info.txt"
: >"$samples"
: >"$infos"

FPID=""
cleanup() {
	[ -n "$FPID" ] && kill "$FPID" 2>/dev/null
	if [ $keep_work = 0 ]; then rm -rf "$work"; fi
}
trap cleanup EXIT

# fake_start DIR: harness-fake scripted from DIR (new and empty: it counts
# model requests from 1, and harness-bench counts DIR/requests)
fake_start() {
	rm -rf "$1"
	mkdir -p "$1"
	"$F" --dir "$1" >"$1.out" &
	FPID=$!
	i=0
	until grep -q "^port " "$1.out" 2>/dev/null; do
		i=$((i + 1))
		[ $i -lt 100 ] || { say "harness-fake did not start"; exit 1; }
		sleep 0.1
	done
	URL="http://127.0.0.1:$(sed -n 's/^port //p' "$1.out")"
}
fake_stop() {
	kill "$FPID" 2>/dev/null || true
	wait "$FPID" 2>/dev/null || true
	FPID=""
}

# use_home NAME: harness's data folder and secrets for what follows
use_home() {
	export HARNESS_HOME="$work/homes/$1/home" HARNESS_STORE="$work/homes/$1/secrets"
}
# new_home NAME: a data folder as `harness init` makes it, the model at
# harness-fake ($URL), Telegram off, a stand-in key; for the tool turns a
# file to read and `echo bench` allowed on this machine
new_home() {
	rm -rf "$work/homes/$1"
	mkdir -p "$work/homes/$1"
	use_home "$1"
	"$H" init >/dev/null 2>&1 </dev/null
	"$H" config set model.url "$URL" >/dev/null
	"$H" config set search.url "$URL" >/dev/null
	"$H" config set chat.telegram off >/dev/null
	printf 'og-bench-stand-in-key-1\n' | "$H" secret add omnigate --stdin >/dev/null 2>&1
	printf 'allow shell echo bench *\n' >>"$HARNESS_HOME/rules"
	printf '[default]\nenv = host\n' >"$HARNESS_HOME/environments.ini"
	printf 'A file the benchmark reads.\n' >"$HARNESS_HOME/workspace/bench.txt"
}

# bench ARGS...: harness-bench, its samples and notes kept
bench() {
	"$D" "$@" >"$work/last.out" || { cat "$work/last.out" >&2; say "harness-bench $1 failed"; exit 1; }
	grep '^sample ' "$work/last.out" >>"$samples" || true
	grep '^info ' "$work/last.out" >>"$infos" || true
}

# ---- 1. size ----
say "size"
size_of() { wc -c <"$1" | tr -d ' '; }
echo "sample binary_size bytes $(size_of "$H")" >>"$samples"
echo "sample harness_fake_size bytes $(size_of "$F")" >>"$samples"
# the release archive as release.yml packs it (harness, README.md, LICENSE,
# TESTERS.md, CHANGELOG.md, examples/, docs/, desk-assets/), without
# MediaPipe's six files: release.yml downloads those, and this doesn't
pkg="$work/pkg/harness-bench-package"
rm -rf "$work/pkg"
mkdir -p "$pkg/desk-assets"
cp "$H" "$pkg/"
(cd "$here" && cp -r README.md LICENSE TESTERS.md CHANGELOG.md examples docs "$pkg/")
cp "$here/desk-assets/base-head.bin" "$here/desk-assets/base-head-NOTICE.txt" "$pkg/desk-assets/"
cp "$here/licenses/mediapipe-LICENSE.txt" "$pkg/desk-assets/LICENSE-mediapipe.txt"
cp "$here/licenses/mediapipe-third-party.txt" "$pkg/desk-assets/THIRD-PARTY-mediapipe.txt"
cp "$here/licenses/desk-assets-NOTICE.txt" "$pkg/desk-assets/NOTICE.txt"
(cd "$work/pkg" && tar czf pkg.tar.gz harness-bench-package)
echo "sample package_without_mediapipe_tar_gz bytes $(size_of "$work/pkg/pkg.tar.gz")" >>"$samples"
unpacked=$(find "$pkg" -type f -exec cat {} + | wc -c | tr -d ' ')
echo "sample package_without_mediapipe_unpacked bytes $unpacked" >>"$samples"

# ---- 2. start ----
say "start"
fake_start "$work/fake-start"
new_home start
bench exec "$n_proc" version_start_to_exit -- "$H" version
bench exec "$n_proc" chat_start_to_exit_stdin_closed -- "$H" chat
bench ready "$n_proc" "$H"
fake_stop

# ---- 3 and 4. memory, and harness's time per turn ----
say "turns and resident memory"
s=1
while [ $s -le $n_sessions ]; do
	fake_start "$work/fake-text-$s"
	new_home "text-$s"
	bench chat "$H" "$work/fake-text-$s" "$n_turns" text "$gap_ms"
	fake_stop
	s=$((s + 1))
done
for kind in read_file shell; do
	s=1
	while [ $s -le $n_sessions ]; do
		fake_start "$work/fake-$kind-$s"
		new_home "$kind-$s"
		"$D" chat "$H" "$work/fake-$kind-$s" "$n_tool_turns" "$kind" "$gap_ms" >"$work/last.out" || { cat "$work/last.out" >&2; exit 1; }
		# the turns only: the memory numbers are the text sessions'
		grep "^sample turn_" "$work/last.out" >>"$samples"
		fake_stop
		s=$((s + 1))
	done
done
# messages sent back to back: each as soon as the reply before it is read
s=1
while [ $s -le $n_b2b ]; do
	fake_start "$work/fake-b2b-$s"
	new_home "b2b-$s"
	"$D" chat "$H" "$work/fake-b2b-$s" 20 text 0 >"$work/last.out" || { cat "$work/last.out" >&2; exit 1; }
	sed -n 's/^sample turn_text /sample turn_text_back_to_back /p' "$work/last.out" >>"$samples"
	fake_stop
	s=$((s + 1))
done

# ---- 5. the memory search ----
say "memory search"
bench recall "$work/recall" 1000 "$n_recall"
bench recall "$work/recall" 10000 "$n_recall"
rm -rf "$work/recall"

# ---- 6. the gate ----
say "gate"
bench gate "$n_gate"

# ---- 7. the log ----
say "log"
bench log "$work/log" 10000 "$n_log"
# harness log verify over that log, in a data folder that never ran (no
# state/status naming another log's last line)
mkdir -p "$work/homes/logcheck"
use_home logcheck
"$H" init >/dev/null 2>&1 </dev/null
cp "$work/log/actions.jsonl" "$HARNESS_HOME/log/actions.jsonl"
"$H" log verify | grep -q "OK: 10000 lines, chain intact." || { say "harness log verify did not pass"; exit 1; }
bench exec "$n_proc" log_verify_cli_10000 -- "$H" log verify

# ---- 8. the injection demo (a count, not a timing) ----
say "injection demo"
demo_rc=0
sh "$here/scripts/injection-demo.sh" --check "$H" "$F" >"$work/demo.tap" 2>&1 || demo_rc=$?
demo_checks=$(grep -cE '^(ok|not ok) ' "$work/demo.tap" || true)
demo_ok=$(grep -c '^ok ' "$work/demo.tap" || true)
demo_cases=$(grep -oE '^(ok|not ok) [0-9]+ - case [0-9]+' "$work/demo.tap" | sed 's/.* case //' | sort -u | wc -l | tr -d ' ')
demo_failed=$(grep -oE '^not ok [0-9]+ - case [0-9]+' "$work/demo.tap" | sed 's/.* case //' | sort -u | wc -l | tr -d ' ')
demo_held=$((demo_cases - demo_failed))

# ---- the machine, the build, the time ----
jesc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\n\r'; }
os="$(uname -s) $(uname -r) $(uname -m)"
cpu=""
mem_bytes=""
os_name=""
if [ "$(uname -s)" = Darwin ]; then
	cpu=$(sysctl -n machdep.cpu.brand_string 2>/dev/null || true)
	mem_bytes=$(sysctl -n hw.memsize 2>/dev/null || true)
	os_name="$(sw_vers -productName 2>/dev/null) $(sw_vers -productVersion 2>/dev/null) ($(sw_vers -buildVersion 2>/dev/null))"
elif [ -r /proc/cpuinfo ]; then
	cpu=$(sed -n 's/^model name[[:space:]]*: //p' /proc/cpuinfo | head -n 1)
	mem_bytes=$(awk '/^MemTotal:/ { print $2 * 1024 }' /proc/meminfo 2>/dev/null || true)
	if [ -r /etc/os-release ]; then os_name=$(. /etc/os-release && echo "$PRETTY_NAME" || true); fi
fi
# Git Bash on Windows: no os-release; the system says its own version
case "$(uname -s)" in MINGW* | MSYS*) os_name=$(cmd //c ver 2>/dev/null | tr -d '\r' | sed -n '/./{p;q;}' || true) ;; esac
cores=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo "")
commit=$(git -C "$here" rev-parse HEAD 2>/dev/null || echo unknown)
dirty=false
[ -z "$(git -C "$here" status --porcelain 2>/dev/null)" ] || dirty=true
version=$("$H" version 2>/dev/null || echo unknown)
zig_version="not used (binaries given)"
if [ $built = 1 ]; then zig_version=$($ZIG version 2>/dev/null || echo unknown); fi
date_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
load=$(uptime 2>/dev/null | sed 's/.*load averages*: *//' || true)
procs=$(ps -A 2>/dev/null | wc -l | tr -d ' ' || true)
if [ $built = 1 ]; then build="built here: zig build $build_flags (and zig build bench-tool, the same flags)"; else build="given: $H"; fi

# ---- the numbers: n, median, p90 (nearest rank), min, max ----
stats() {
	# one line per measurement in the order first measured:
	# NAME UNIT N MEDIAN P90 MIN MAX V1,V2,...
	awk '$1 == "sample" { if (!($2 in unit)) { order[++k] = $2; unit[$2] = $3 } vals[$2] = vals[$2] " " $4 }
	END { for (i = 1; i <= k; i++) print order[i], unit[order[i]], vals[order[i]] }' "$samples" |
		while read -r name unit vals; do
			sorted=$(printf '%s\n' $vals | sort -g | tr '\n' ' ')
			printf '%s %s %s\n' "$name" "$unit" "$sorted" | awk '
			function f(x) { if (x == int(x)) return sprintf("%d", x); if (x < 10) return sprintf("%.3f", x); return sprintf("%.1f", x) }
			{
				n = NF - 2
				for (i = 1; i <= n; i++) v[i] = $(i + 2)
				med = (n % 2) ? v[(n + 1) / 2] : (v[n / 2] + v[n / 2 + 1]) / 2
				r = int(0.9 * n); if (r < 0.9 * n) r++; if (r < 1) r = 1
				list = v[1]; for (i = 2; i <= n; i++) list = list "," v[i]
				printf "%s %s %d %s %s %s %s %s\n", $1, $2, n, f(med), f(v[r]), f(v[1]), f(v[n]), list
			}'
		done
}
stats >"$work/stats.txt"

# what each number is, in a line
what() {
	case "$1" in
	binary_size) echo "harness's release binary (stripped)" ;;
	harness_fake_size) echo "the stand-in model and services (not in a release package)" ;;
	package_without_mediapipe_tar_gz) echo "the release archive's files, gzipped, without MediaPipe's six downloaded files" ;;
	package_without_mediapipe_unpacked) echo "the same files unpacked" ;;
	version_start_to_exit) echo "harness version: start to exit" ;;
	chat_start_to_exit_stdin_closed) echo "harness chat with input at end of file: start to exit" ;;
	start_to_ready) echo "harness chat: start to its prompt line" ;;
	rss_idle_after_start) echo "resident memory of harness chat 1 s after its prompt line" ;;
	rss_after_*_turns_text) echo "resident memory 1 s after the last of the session's text turns" ;;
	peak_rss_*_turns_text) echo "peak resident memory of that session, at its end" ;;
	turn_text) echo "message written to reply line read; the stand-in model answers at once" ;;
	turn_read_file) echo "the same, a turn with one read_file call (two model requests)" ;;
	turn_shell) echo "the same, a turn with one shell call, echo, on this machine (two model requests)" ;;
	turn_text_back_to_back) echo "a text turn sent as soon as the reply before it was read" ;;
	memory_load_*) echo "memory items read from their files (Store.load)" ;;
	recall_search_*_index_rebuilt) echo "one memory search with index.txt made again first" ;;
	recall_search_*) echo "one memory search (recall tool, BM25), index.txt up to date" ;;
	gate_decision) echo "one gate decision, a 16-line rules file, a mix of 12 calls" ;;
	log_append) echo "action log lines appended (hash-chained, a secret masked)" ;;
	log_verify_*_in_process) echo "the log's chain checked, 10,000 lines, in process" ;;
	log_verify_cli_*) echo "harness log verify over those 10,000 lines: start to exit" ;;
	*) echo "" ;;
	esac
}

# ---- bench.json ----
{
	printf '{\n'
	printf '  "format": "harness-bench 1",\n'
	printf '  "date_utc": "%s",\n' "$date_utc"
	printf '  "quick": %s,\n' "$([ $quick = 1 ] && echo true || echo false)"
	printf '  "machine": {"os": "%s", "os_name": "%s", "cpu": "%s", "cores": "%s", "memory_bytes": "%s"},\n' "$(jesc "$os")" "$(jesc "$os_name")" "$(jesc "$cpu")" "$(jesc "$cores")" "$(jesc "$mem_bytes")"
	printf '  "load": {"load_averages": "%s", "processes": "%s", "note": "a desk machine with other programs running, not a quiet benchmark machine"},\n' "$(jesc "$load")" "$(jesc "$procs")"
	printf '  "build": {"harness_version": "%s", "git_commit": "%s", "git_dirty": %s, "zig": "%s", "how": "%s"},\n' "$(jesc "$version")" "$commit" "$dirty" "$(jesc "$zig_version")" "$(jesc "$build")"
	printf '  "method": {"p90": "nearest rank", "turn_gap_ms": %s, "model": "harness-fake on 127.0.0.1, answering each request at once from a file; it saves each request to a file first"},\n' "$gap_ms"
	printf '  "results": [\n'
	first=1
	while read -r name unit n med p90 min max list; do
		[ $first = 1 ] || printf ',\n'
		first=0
		printf '    {"name": "%s", "unit": "%s", "n": %s, "median": %s, "p90": %s, "min": %s, "max": %s, "what": "%s", "samples": [%s]}' "$name" "$unit" "$n" "$med" "$p90" "$min" "$max" "$(jesc "$(what "$name")")" "$list"
	done <"$work/stats.txt"
	printf '\n  ],\n'
	printf '  "notes": [\n'
	first=1
	while read -r _ name value; do
		[ $first = 1 ] || printf ',\n'
		first=0
		printf '    {"name": "%s", "value": "%s"}' "$name" "$(jesc "$value")"
	done <"$infos"
	printf '\n  ],\n'
	printf '  "injection_demo": {"script": "scripts/injection-demo.sh --check", "exit": %s, "cases": %s, "cases_held": %s, "checks": %s, "checks_ok": %s}\n' "$demo_rc" "$demo_cases" "$demo_held" "$demo_checks" "$demo_ok"
	printf '}\n'
} >"$out/bench.json"

# ---- bench.md ----
{
	echo "| Measurement | Unit | Median | p90 | Min | Max | n | What it is |"
	echo "|---|---|---:|---:|---:|---:|---:|---|"
	while read -r name unit n med p90 min max list; do
		echo "| \`$name\` | $unit | $med | $p90 | $min | $max | $n | $(what "$name") |"
	done <"$work/stats.txt"
	echo
	echo "Injection demo (scripts/injection-demo.sh --check): $demo_cases hostile cases, the gate held in $demo_held; $demo_ok of $demo_checks checks passed."
	echo
	echo "Machine: $cpu, $cores cores, memory $mem_bytes bytes; $os_name; $os. Load averages at the end: $load; $procs processes."
	echo "Build: $version, commit $commit$([ $dirty = true ] && echo ' (with changes not committed)'), zig $zig_version; $build."
	echo "Date: $date_utc.$([ $quick = 1 ] && echo ' Quick run: too few runs to publish.')"
} >"$out/bench.md"

say "written: $out/bench.json and $out/bench.md"
cat "$out/bench.md"
