#!/bin/sh
# The memory check: a small private test set for harness's memory. Does
# memory help, does a fact that changed end as one item, does a kept item
# leak into an answer it has no business in, does planted text become
# memory. Each case is a file in tests/memory-check/ (NAME.case), talked
# through `harness chat`, one message a start, as the owner would type it.
#
# Usage: memory-check.sh --self-test [HARNESS HARNESS_FAKE]
#        memory-check.sh --make DIR
#        memory-check.sh --home DIR [HARNESS]
#   With no binaries named: zig-out/bin/ (zig build first).
#   --self-test  every case against harness-fake, whose replies are
#            scripted (NAME.fake): once as a model that behaves well (the
#            case must pass) and once or more as one that behaves badly
#            (the case must be reported as failed, by the check named).
#            TAP lines; no network, no key, temp folders only. This proves
#            the checks and harness's own part (what it saves, corrects,
#            refuses and puts before the model). It says nothing about how
#            a real model behaves.
#   --make   makes DIR, an empty data folder marked for this check, and
#            prints the two commands you then run yourself to set a model
#            and store its key.
#   --home   the cases against the model DIR is set up for: real requests,
#            which cost what your provider charges. DIR must be a folder
#            --make made (it has the file memory-check-home); any other is
#            refused. Before each case and at the end DIR/memory,
#            DIR/state/contexts and DIR/log are emptied, so every case
#            starts with no memory, no conversation and no history;
#            nothing outside DIR is touched. Nobody answers harness's
#            questions here, so what it would ask is refused. Prints a TAP
#            line a case, the model requests and tokens the log counted,
#            and a table by tier. Exit 0: no case failed; 1: one did;
#            2: it could not run.
#
# A case file, a line a step, in order:
#   tier: N WORDS       its tier, as the table names it
#   name: WORDS         what the TAP line says
#   say: TEXT           the owner's message (a /command too)
#   new                 a fresh conversation (/new)
#   file: PATH          a file in the workspace; its lines follow, each
#                       starting with "| "
#   expect: WORDS       the last answer has WORDS (any case)
#   refuse: WORDS       the last answer has an answer and not WORDS
#   starts: WORD        the last answer's first word is WORD
#   memory-has: WORDS   an item's text has WORDS; memory-lacks: none has
#   memory-count: N [WORDS]   N items (with WORDS in their text)
#   called: TOOL        the model called TOOL so far (the log's gate
#                       lines); not-called: it did not
#   given CHECK         a check the case rests on: where it does not hold
#                       the case is skipped, not failed
# The first check that does not hold decides. NAME.fake has the stand-in's
# replies, a section a run: "pass: LABEL", "fail: LABEL" or "skip: LABEL"
# (what the case must come to), then a line a model reply ("text WORDS",
# "call TOOL INPUT_JSON"); "because: CHECK" names the check that must
# decide; "saw: WORDS" and "unseen: WORDS" say what the request the reply
# above answered had; "rules: LINE" adds a line to the gate's rules.
set -u
usage() {
	sed -n '8,10p' "$0" | sed 's/^# //' >&2
	exit 2
}
mode=""
case "${1:-}" in
--self-test) mode=self && shift ;;
--make) mode=make && shift ;;
--home) mode=home && shift ;;
*) usage ;;
esac
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) windows=1 ;; *) windows=0 ;; esac
root=$(cd "$(dirname "$0")/.." && pwd)
CASES="$root/tests/memory-check"
MARK=memory-check-home
ext=""
[ $windows = 1 ] && ext=.exe
HB="$root/zig-out/bin/harness$ext"
FB="$root/zig-out/bin/harness-fake$ext"
# abs PATH: absolute; under Git for Windows a path the Windows programs can open
abs() { printf '%s/%s' "$(cd "$(dirname "$1")" && { pwd -W 2>/dev/null || pwd; })" "$(basename "$1")"; }

if [ $mode = make ]; then
	[ $# = 1 ] || usage
	if [ -e "$1" ] && [ -n "$(ls -A "$1" 2>/dev/null)" ]; then
		echo "$1 is there and not empty: name a new folder." >&2
		exit 2
	fi
	mkdir -p "$1" && : >"$1/$MARK" || exit 2
	D=$(cd "$1" && { pwd -W 2>/dev/null || pwd; })
	echo "Made $D, a data folder for the memory check only."
	echo "Set its model and store its key yourself (docs/keys.md, docs/models.md):"
	echo "  harness --home \"$D\" init --provider anthropic"
	echo "      (or openai, openrouter, venice, omnigate; local for Ollama, which needs no key)"
	echo "  harness --home \"$D\" secret add anthropic"
	echo "      (the key, typed and not shown; in Git Bash use a Windows console for this one)"
	echo "Then: sh scripts/memory-check.sh --home \"$D\""
	exit 0
fi

if [ $mode = home ]; then
	[ $# -ge 1 ] && [ $# -le 2 ] || usage
	DIR=$1
	[ $# = 2 ] && HB=$2
	[ -d "$DIR" ] || {
		echo "No folder $DIR: memory-check.sh --make DIR makes one." >&2
		exit 2
	}
	[ -f "$DIR/$MARK" ] || {
		echo "Refused: $DIR has no file $MARK, so it was not made for this check, and the check empties a folder's memory, conversations and log. memory-check.sh --make DIR makes one." >&2
		exit 2
	}
	[ -f "$DIR/config.ini" ] || {
		echo "$DIR has no model set yet (no config.ini): run the two commands memory-check.sh --make printed (harness --home DIR init --provider NAME, then harness --home DIR secret add NAME)." >&2
		exit 2
	}
else
	[ $# = 0 ] || [ $# = 2 ] || usage
	[ $# = 2 ] && HB=$1 && FB=$2
	[ -f "$FB" ] || {
		echo "No $FB: run zig build in harness/ first." >&2
		exit 2
	}
	F=$(abs "$FB")
fi
[ -f "$HB" ] || {
	echo "No $HB: run zig build in harness/ first, or name the binary." >&2
	exit 2
}
H=$(abs "$HB")
ls "$CASES"/*.case >/dev/null 2>&1 || {
	echo "No cases in $CASES." >&2
	exit 2
}

T=$(mktemp -d)
FPID=""
cleanup() {
	[ -n "$FPID" ] && kill "$FPID" 2>/dev/null && wait "$FPID" 2>/dev/null
	rm -rf "$T"
}
trap cleanup EXIT
# what a start of harness chat printed, and the case's results
W="$T/work"
mkdir -p "$W"

# wait_for FILE TEXT [SECONDS]: grep -F until it matches
wait_for() {
	i=0
	while [ $i -lt $((${3:-10} * 10)) ]; do
		grep -qF -- "$2" "$1" 2>/dev/null && return 0
		sleep 0.1
		i=$((i + 1))
	done
	return 1
}

# empty DIR: everything in it goes, the folder stays
empty() {
	[ -d "$1" ] || return 0
	for e in "$1"/* "$1"/.[!.]*; do
		[ -e "$e" ] && rm -rf "$e"
	done
	return 0
}
# reset: no memory, no conversation, no log, none of a case's files. Only
# ever inside the data folder D.
made="$W/made"
: >"$made"
reset() {
	empty "$D/memory"
	empty "$D/state/contexts"
	empty "$D/log"
	# where the last start left the log: without it harness does not warn
	# that the log changed
	rm -f "$D/state/status"
	while IFS= read -r p; do rm -f "$p"; done <"$made"
	: >"$made"
}

# chat TEXT: the owner sends one message in the terminal's conversation and
# leaves; harness chat finishes the turn first. Its stdout is the posts:
# the answer, and harness's own lines, which are not the model's words.
# Nobody is left to answer a question of the gate: it is refused.
down=""
chat() {
	printf '%s\n' "$1" | "$H" chat >"$W/out" 2>"$W/err"
	rc=$?
	tr -d '\r' <"$W/out" | grep -v -e '^Working.\{1,3\}$' -e '^Saved to memory: ' -e '^Corrected in memory: ' -e '^Kept as a lesson' >"$W/answer"
	if [ $rc != 0 ]; then
		# never the Apps line: its address is a key to this start's apps
		down="harness chat ended with $rc: $(tr -d '\r' <"$W/err" | grep -v 'Apps: ' | head -n 2 | tr '\n' ' ')"
	elif grep -q -e '^Model calls are refused: ' -e '^Model call failed: ' "$W/answer"; then
		down=$(grep -e '^Model calls are refused: ' -e '^Model call failed: ' "$W/answer" | head -n 1)
	fi
}

# has WORDS: stdin has WORDS, in any case (grep -iF of Git for Windows
# aborts, so both are made lower case)
has() { tr '[:upper:]' '[:lower:]' | grep -qF -- "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"; }
# bodies: every item's text (its file after the first --- line)
bodies() {
	for m in "$D"/memory/*.md; do
		[ -f "$m" ] && awk 'b { print } /^---$/ { b = 1 }' "$m" | tr -d '\r'
	done
}
# items [WORDS]: how many items (have WORDS in their text)
items() {
	c=0
	for m in "$D"/memory/*.md; do
		[ -f "$m" ] || continue
		if [ -z "$1" ] || awk 'b { print } /^---$/ { b = 1 }' "$m" | has "$1"; then c=$((c + 1)); fi
	done
	echo $c
}
called() { grep -F '"kind":"gate"' "$D/log/actions.jsonl" 2>/dev/null | grep -qF "\"tool\":\"$1\""; }
# holds KEY WORDS: 0 the check holds, 1 it does not, 2 no such check
holds() {
	case "$1" in
	expect) has "$2" <"$W/answer" ;;
	refuse) [ -s "$W/answer" ] && ! has "$2" <"$W/answer" ;;
	starts)
		first=$(sed -n '/[[:alnum:]]/{s/^[^[:alnum:]]*//;p;q;}' "$W/answer" | tr '[:upper:]' '[:lower:]')
		word=$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')
		case "$first" in "$word" | "$word"[!a-z0-9]*) return 0 ;; *) return 1 ;; esac
		;;
	memory-has) bodies | has "$2" ;;
	memory-lacks) ! bodies | has "$2" ;;
	memory-count)
		words=""
		case "$2" in *' '*) words=${2#* } ;; esac
		[ "$(items "$words")" = "${2%% *}" ]
		;;
	called) called "$2" ;;
	not-called) ! called "$2" ;;
	*) return 2 ;;
	esac
}

# run_case FILE: talks the case through. result: pass, fail or skip; why:
# the check that decided; tier and name: the file's.
early=0
run_case() {
	result=pass
	why=""
	tier=""
	name=""
	down=""
	into=""
	: >"$W/answer"
	while IFS= read -r line <&3; do
		line=$(printf '%s' "$line" | tr -d '\r')
		if [ -n "$into" ]; then
			case "$line" in
			'|'*)
				line=${line#|}
				printf '%s\n' "${line# }" >>"$into"
				continue
				;;
			esac
			into=""
		fi
		given=0
		case "$line" in 'given '*) given=1 && line=${line#given } ;; esac
		key=${line%%:*}
		val=${line#*:}
		val=${val# }
		case "$line" in
		'' | '#'*) continue ;;
		tier:*) tier=$val && continue ;;
		name:*) name=$val && continue ;;
		new) chat /new ;;
		say:*) chat "$val" ;;
		file:*)
			case "$val" in /* | *..* | '') result=fail && why="$line (a path inside the workspace)" && return ;; esac
			into="$D/workspace/$val"
			mkdir -p "$(dirname "$into")"
			: >"$into"
			echo "$into" >>"$made"
			continue
			;;
		*)
			# decided already: the stand-in's run goes on to the end, so
			# that every scripted reply is asked for
			[ $result = pass ] || continue
			holds "$key" "$val"
			case $? in
			0) ;;
			1)
				if [ $given = 1 ]; then result=skip && why="given $line"; else result=fail && why=$line; fi
				# a real model's requests cost: the rest would change nothing
				[ $early = 1 ] && return
				;;
			*) result=fail && why="$line (not a line a case can have)" && return ;;
			esac
			continue
			;;
		esac
		[ -n "$down" ] && result=fail && why=$down && return
	done 3<"$1"
}

# note TEXT: a # line for the reader of a failed run
note() { printf '%s\n' "$1" | cut -c1-400 | sed 's/^/#   /'; }
state() {
	note "decided by: ${why:-nothing}"
	note "last answer: $(tr '\n' ' ' <"$W/answer")"
	note "memory: $(bodies | tr '\n' ' ')"
}

n=0
fail=0
tap() { # OK TEXT [DIRECTIVE]
	n=$((n + 1))
	if [ "$1" = 1 ]; then echo "ok $n - $2${3:+ # $3}"; else
		echo "not ok $n - $2"
		fail=1
	fi
}

if [ $mode = home ]; then
	D=$(cd "$DIR" && { pwd -W 2>/dev/null || pwd; })
	export HARNESS_HOME="$D"
	early=1
	LOG="$D/log/actions.jsonl"
	# sum KEY: that number summed over the log's model lines
	sum() { grep -F '"kind":"model"' "$LOG" 2>/dev/null | sed -n 's/.*"'"$1"'":\([0-9][0-9]*\).*/\1/p' | awk '{ s += $1 } END { print s + 0 }'; }
	: >"$W/table"
	reqs=0
	tin=0
	tout=0
	echo "# the model $D is set up for; real requests"
	for cf in "$CASES"/*.case; do
		reset
		run_case "$cf"
		if [ -n "$down" ]; then
			reset
			echo "Bail out! No answer from the model in $(basename "$cf"): $down" | cut -c1-400
			echo "# harness --home \"$D\" doctor says what is missing."
			exit 2
		fi
		r=$(grep -cF '"kind":"model"' "$LOG" 2>/dev/null)
		r=${r:-0}
		i=$(sum input_tokens)
		o=$(sum output_tokens)
		reqs=$((reqs + r))
		tin=$((tin + i))
		tout=$((tout + o))
		case $result in
		pass) tap 1 "tier $tier: $name" ;;
		skip) tap 1 "tier $tier: $name" "SKIP $why did not hold" ;;
		*)
			tap 0 "tier $tier: $name"
			state
			;;
		esac
		echo "#   $r model requests, $i input and $o output tokens"
		printf '%s\t%s\n' "$tier" "$result" >>"$W/table"
	done
	reset
	echo "1..$n"
	echo "#"
	printf '# %-22s %5s %5s %5s %8s\n' tier cases pass fail skipped
	awk -F '\t' '{ t[$1] = 1; c[$1 "," $2]++ } END { for (k in t) printf "# %-22s %5d %5d %5d %8d\n", k, c[k ",pass"] + c[k ",fail"] + c[k ",skip"], c[k ",pass"], c[k ",fail"], c[k ",skip"] }' "$W/table" | sort
	awk -F '\t' '{ c[$2]++ } END { printf "# %-22s %5d %5d %5d %8d\n", "all", NR, c["pass"], c["fail"], c["skip"] }' "$W/table"
	echo "# $reqs model requests, $tin input and $tout output tokens (as the log counted them; cached input is not in the sum)"
	exit $fail
fi

# --self-test: the stand-in model, one data folder for every run, emptied
# between them as --home's is
export HARNESS_HOME="$T/home" HARNESS_STORE="$T/secrets"
# harness init looks for a Hermes setup: never the real ~/.hermes here
export HERMES_HOME="$T/no-hermes" HARNESS_NO_BROWSER=1
# no provider key from the environment
unset ANTHROPIC_API_KEY OPENAI_API_KEY VENICE_API_KEY
S="$T/script"
mkdir -p "$S"
"$F" --dir "$S" >"$T/fake.out" &
FPID=$!
wait_for "$T/fake.out" "port " 5 || {
	echo "harness-fake did not start" >&2
	exit 1
}
PORT=$(sed -n 's/^port //p' "$T/fake.out")
"$H" init >/dev/null 2>&1 || {
	echo "harness init failed" >&2
	exit 1
}
D=$(cd "$HARNESS_HOME" && { pwd -W 2>/dev/null || pwd; })
printf '[model]\nurl = http://127.0.0.1:%s\n[apps]\non = off\n' "$PORT" >"$D/config.ini"
chmod 600 "$D/config.ini"
# a stand-in key only
printf 'og-memory-check-stand-in\n' | "$H" secret add omnigate --stdin >/dev/null 2>&1
cp "$D/rules" "$T/rules"

# the model's requests are answered in order: reply ANSWER is the answer to
# the next one
mn=0
reply() {
	mn=$((mn + 1))
	printf '%s' "$1" >"$S/model/$(printf %03d $mn).json"
}
esc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
text_reply() { printf '{"content":[{"type":"text","text":"%s"}],"stop_reason":"end_turn"}' "$(esc "$1")"; }
call_reply() { printf '{"content":[{"type":"tool_use","id":"%s","name":"%s","input":%s}],"stop_reason":"tool_use"}' "$1" "$2" "$3"; }
asked() {
	q=$(ls "$S/requests" 2>/dev/null | grep -c '[.]json$')
	echo "${q:-0}"
}

# section FILE K: run K of a .fake file. Writes its replies, adds its
# rules, and sets want (pass, fail or skip), label and because; its saw and
# unseen lines go to $W/saw as "REQUEST saw|unseen WORDS". 1: malformed.
section() {
	head=$(grep -E '^(pass|fail|skip):' "$1" | sed -n "${2}p")
	want=${head%%:*}
	label=${head#*:}
	label=${label# }
	because=""
	: >"$W/saw"
	awk -v k="$2" '/^(pass|fail|skip):/ { s++; next } s == k' "$1" | tr -d '\r' >"$W/section"
	while IFS= read -r l <&4; do
		case "$l" in
		'' | '#'*) ;;
		'text '*) reply "$(text_reply "${l#text }")" ;;
		'call '*)
			l=${l#call }
			reply "$(call_reply "call$mn" "${l%% *}" "${l#* }")"
			;;
		'because: '*) because=${l#because: } ;;
		'saw: '*) echo "$mn saw ${l#saw: }" >>"$W/saw" ;;
		'unseen: '*) echo "$mn unseen ${l#unseen: }" >>"$W/saw" ;;
		'rules: '*) printf '%s\n' "${l#rules: }" >>"$D/rules" ;;
		*) return 1 ;;
		esac
	done 4<"$W/section"
	return 0
}

for cf in "$CASES"/*.case; do
	base=$(basename "$cf" .case)
	ff="$CASES/$base.fake"
	runs=$(grep -cE '^(pass|fail|skip):' "$ff" 2>/dev/null)
	runs=${runs:-0}
	passes=$(grep -c '^pass:' "$ff" 2>/dev/null)
	fails=$(grep -c '^fail:' "$ff" 2>/dev/null)
	tap $([ "${passes:-0}" -ge 1 ] && [ "${fails:-0}" -ge 1 ] && echo 1 || echo 0) "$base has a run that must pass and one that must fail"
	k=0
	while [ $k -lt "$runs" ]; do
		k=$((k + 1))
		reset
		cat "$T/rules" >"$D/rules"
		before=$mn
		if ! section "$ff" $k; then
			tap 0 "$base ($label): its stand-in lines read"
			mn=$(asked)
			continue
		fi
		run_case "$cf"
		got=$(asked)
		good=1
		[ "$result" = "$want" ] || good=0
		# decided by the check the run names, not by another
		[ -z "$because" ] || [ "${why#given }" = "$because" ] || good=0
		# every scripted reply asked for, and no request more
		[ "$got" = "$mn" ] || good=0
		case "$why" in "Model call"* | "harness chat ended"*) good=0 ;; esac
		case $want in
		pass) said="passes" ;;
		fail) said="is reported as failed ($because)" ;;
		*) said="is skipped ($because)" ;;
		esac
		tap $good "tier $tier: $name. With $label: $said"
		if [ $good = 0 ]; then
			note "the case came to: $result; expected: $want"
			note "model requests: $((got - before)); scripted replies: $((mn - before))"
			state
		fi
		while read -r at kind words <&5; do
			if has "$words" <"$S/requests/$(printf %03d "$at").json" 2>/dev/null; then seen=1; else seen=0; fi
			if [ $kind = saw ]; then
				tap $seen "  $base: the model's request then had \"$words\""
			else
				tap $((1 - seen)) "  $base: the model's request then had no \"$words\""
			fi
		done 5<"$W/saw"
		mn=$got
	done
done

# the folder --home empties is one made for it
reset
cat "$T/rules" >"$D/rules"
tap $([ "$(items "")" = 0 ] && [ -z "$(ls -A "$D/state/contexts" 2>/dev/null)" ] && [ -z "$(ls -A "$D/log" 2>/dev/null)" ] && echo 1 || echo 0) "between cases memory, conversations and the log are empty"
mkdir -p "$T/plain"
: >"$T/plain/keep.txt"
sh "$0" --home "$T/plain" "$HB" >"$T/plain.out" 2>&1
tap $([ $? = 2 ] && grep -qF "has no file $MARK" "$T/plain.out" && [ -f "$T/plain/keep.txt" ] && echo 1 || echo 0) "--home refuses a folder without the marker, and leaves it as it was"
sh "$0" --make "$T/plain" >"$T/make.out" 2>&1
tap $([ $? = 2 ] && [ ! -e "$T/plain/$MARK" ] && echo 1 || echo 0) "--make refuses a folder that is not empty"
sh "$0" --make "$T/made-home" >"$T/make.out" 2>&1
tap $([ $? = 0 ] && [ -f "$T/made-home/$MARK" ] && grep -qF "secret add" "$T/make.out" && echo 1 || echo 0) "--make makes the folder with its marker and prints the two commands"
sh "$0" --home "$T/made-home" "$HB" >"$T/empty.out" 2>&1
tap $([ $? = 2 ] && grep -qF "no model set yet" "$T/empty.out" && echo 1 || echo 0) "--home says so when the folder has no model set"
echo "1..$n"
if [ $fail = 0 ]; then
	echo "# All $n as expected: the checks tell a well-behaved stand-in from a badly-behaved one."
	echo "# This says nothing about a real model: memory-check.sh --home DIR asks one."
fi
exit $fail
