#!/bin/sh
# Measures MediatorOS with a real model and writes the numbers as JSON and as a
# Markdown table. Every number is what the program itself, or llama.cpp's own
# llama-bench, reports about real work on this machine; nothing is simulated.
#
# usage: sh scripts/bench.sh --llama LIBRARY --gguf FILE [--llama-bench PROGRAM]
#            [--train-llama LIBRARY] [--program FILE] [--threads N] [--out DIR] [--quick]
#
# Without --llama-bench the comparison with llama.cpp's own tool is left out.
# Training is done by the program's own engine; with --train-llama (a llama.cpp
# that can train adapters) one round is also left to that library, to compare.
# All on the CPU. About 15 minutes; --quick tries the script.
set -eu

here=$(cd "$(dirname "$0")/.." && pwd)
LLAMA= GGUF= LLAMA_BENCH= TRAIN= PROGRAM= OUT= THREADS=0 QUICK=0
while [ $# -gt 0 ]; do
    case $1 in
    --quick) QUICK=1; shift; continue ;;
    --llama | --gguf | --llama-bench | --train-llama | --program | --threads | --out) [ $# -gt 1 ] || { echo "$1 needs a value" >&2; exit 2; } ;;
    *) echo "bench.sh: \"$1\" is not something it knows; see the top of the file" >&2; exit 2 ;;
    esac
    case $1 in
    --llama) LLAMA=$2 ;; --gguf) GGUF=$2 ;; --llama-bench) LLAMA_BENCH=$2 ;; --train-llama) TRAIN=$2 ;;
    --program) PROGRAM=$2 ;; --threads) THREADS=$2 ;; --out) OUT=$2 ;;
    esac
    shift 2
done
[ -n "$LLAMA" ] && [ -n "$GGUF" ] || { echo "bench.sh needs --llama LIBRARY and --gguf FILE" >&2; exit 2; }
# what the program is told has to be a path it understands, also from Git Bash
if command -v cygpath > /dev/null; then real() { cygpath -m "$1"; }; else real() { echo "$1"; }; fi
case $(uname -s) in MINGW* | MSYS*) windows=1 ;; *) windows=0 ;; esac

tmp=$(mktemp -d)
work=$(real "$tmp")
training=
stop_training() {
    [ -z "$training" ] || { kill "$training" 2> /dev/null; wait "$training" 2> /dev/null; } || true
    training=
}
trap 'stop_training; rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM

if [ -z "$PROGRAM" ]; then
    (cd "$here" && zig build -Doptimize=ReleaseFast -Dstrip=true --prefix "$work/built") > "$tmp/build" 2>&1 || { cat "$tmp/build" >&2; exit 1; }
    PROGRAM=$tmp/built/bin/mediatoros
    how="zig $(zig version) build -Doptimize=ReleaseFast -Dstrip=true"
else how="given"; fi
[ -f "$PROGRAM" ] || PROGRAM=$PROGRAM.exe
[ -f "$PROGRAM" ] || { echo "there is no $PROGRAM" >&2; exit 1; }
# work that uses a model pauses training only where that is what is measured
MEDIATOROS_BUSY_NAME=mediatoros-bench-$$
export MEDIATOROS_BUSY_NAME

cores=$("$PROGRAM" probe 2> /dev/null > "$tmp/probe"; if [ $windows = 1 ]; then echo "${NUMBER_OF_PROCESSORS:-1}"; else getconf _NPROCESSORS_ONLN; fi)
[ "$THREADS" -gt 0 ] || THREADS=$(((cores + 1) / 2))
rounds=10 runs=5 chats=8 n_out=64
[ $QUICK = 0 ] || { rounds=2; runs=1; chats=2; n_out=16; }

say() { echo "$*" >&2; }

# How busy the processor is now, in percent.
load() {
    if [ $windows = 1 ]; then
        powershell.exe -NoProfile -Command '(1..2 | % { (Get-CimInstance Win32_Processor | Measure-Object LoadPercentage -Average).Average } | Measure-Object -Average).Average.ToString([cultureinfo]::InvariantCulture)' | tr -d '\r'
    elif [ -r /proc/stat ]; then
        a=$(sed -n 1p /proc/stat); sleep 1; b=$(sed -n 1p /proc/stat)
        echo "$a $b" | awk '{ n = NF / 2; for (i = 2; i <= n; i++) { t += $(i + n) - $i }; d = $(5 + n) - $5; print t > 0 ? 100 * (1 - d / t) : 0 }'
    else top -l 2 -n 0 | awk '/CPU usage/ { v = 100 - $7 } END { print v + 0 }'; fi
}
# Waits for the other programs on this machine, five minutes at most: a part
# that begins beside somebody's build is not worth measuring.
quiet() {
    looks=0
    while :; do
        l=$(load)
        looks=$((looks + 1))
        if [ $looks -gt 125 ] || awk "BEGIN { exit !($l < 15) }"; then break; fi
    done
    echo "$l" >> "$tmp/load"
}

# add NAME UNIT WHAT < numbers, one per line
add() {
    sort -g | awk -v name="$1" -v unit="$2" -v what="$3" -v md="$tmp/table" '
        NF { v[++n] = $1 }
        END {
            if (!n) { print "no value for " name > "/dev/stderr"; exit 1 }
            m = n % 2 ? v[(n + 1) / 2] : (v[n / 2] + v[n / 2 + 1]) / 2
            p = int(0.9 * n + 0.999999); if (p > n) p = n
            s = ""; for (i = 1; i <= n; i++) s = s (i > 1 ? "," : "") v[i]
            printf "    {\"name\": \"%s\", \"unit\": \"%s\", \"n\": %d, \"median\": %.6g, \"p90\": %.6g, \"min\": %s, \"max\": %s, \"what\": \"%s\", \"samples\": [%s]},\n", name, unit, n, m, v[p], v[1], v[n], what, s
            f = m >= 10000 ? "%d" : "%.4g" # no powers of ten in the table
            printf "| `%s` | %s | " f " | " f " | " f " | %d | %s |\n", name, unit, m, v[1], v[n], n, what >> md
        }' >> "$tmp/results"
}

wc -c < "$PROGRAM" | tr -d ' ' | add program_size bytes "the program, stripped"

# ---------- the same model through MediatorOS and through llama-bench -------
text="The quick brown fox jumps over the lazy dog and runs away. "
prompt=$(awk -v t="$text" 'BEGIN { for (i = 0; i < 39; i++) printf "%s", t; print "The quick brown fox" }')
# asks NAME N_OUT PROMPT: seconds to the first token, tokens per second after it, tokens read
asks() {
    MEDIATOROS_BUSY_NAME=$1 "$PROGRAM" generate --llama "$LLAMA" --gguf "$GGUF" --threads "$THREADS" --ctx 1024 --n-out "$2" --prompt "$3" 2>&1 > /dev/null |
        awk '/ prompt tokens in / { print $5, $9, $1; ok = 1 } END { exit !ok }'
}
own() { "$LLAMA_BENCH" -m "$GGUF" -t "$THREADS" -dev none -r 1 -o json "$@" 2> /dev/null > "$tmp/own"; awk -F'[:,]' '/"avg_ts"/ { print $2 + 0 }' "$tmp/own"; }
say "reading and writing, $rounds rounds"
i=0
while [ $i -lt $rounds ]; do
    i=$((i + 1))
    quiet
    asks "$MEDIATOROS_BUSY_NAME" $n_out "$prompt" > "$tmp/one"
    read -r first rate tokens < "$tmp/one"
    echo "$first $tokens" | awk '{ print $2 / $1 }' >> "$tmp/read"
    echo "$rate" >> "$tmp/write"
    [ -n "$LLAMA_BENCH" ] || continue
    own -p "$tokens" -n 0 >> "$tmp/own_read"
    own -p 0 -n $n_out -d "$tokens" >> "$tmp/own_write"
done
add read tokens/s "reading a prompt of $tokens tokens" < "$tmp/read"
[ -z "$LLAMA_BENCH" ] || add read_llama_bench tokens/s "the same by llama.cpp's own llama-bench, in turn" < "$tmp/own_read"
add write tokens/s "writing $n_out tokens after it" < "$tmp/write"
[ -z "$LLAMA_BENCH" ] || add write_llama_bench tokens/s "the same by llama-bench" < "$tmp/own_write"
build=$([ -z "$LLAMA_BENCH" ] || awk -F'[:,]' '/"build_number"/ { print $2 + 0; exit }' "$tmp/own")

# ---------- four chats while a long job runs ---------------------------------
cat > "$tmp/trace.json" <<'T'
{ "models": ["small-3b-q4"], "jobs": [
  { "t": 0.0, "class": "background",  "model": "small-3b-q4", "prompt": 1500, "out": 400 },
  { "t": 1.0, "class": "interactive", "model": "small-3b-q4", "prompt": 100,  "out": 30 },
  { "t": 3.0, "class": "interactive", "model": "small-3b-q4", "prompt": 100,  "out": 30 },
  { "t": 5.0, "class": "interactive", "model": "small-3b-q4", "prompt": 100,  "out": 30 },
  { "t": 7.0, "class": "interactive", "model": "small-3b-q4", "prompt": 100,  "out": 30 } ] }
T
say "four chats while a long job runs, $runs runs of each order"
quiet
"$PROGRAM" measure --llama "$LLAMA" --gguf "$GGUF" --threads "$THREADS" --max-ctx 1900 --out "$work/costs.json" > /dev/null 2>&1
value() { sed 's/.*"real":true//; s/"real":false.*//' "$tmp/run" | tr ',{}' '\n\n\n' | awk -F: -v k="\"$1\"" '$1 == k { print $2; exit }'; }
i=0
while [ $i -lt $runs ]; do
    i=$((i + 1))
    for p in fifo priority; do
        quiet
        "$PROGRAM" run --trace "$work/trace.json" --policy $p --llama "$LLAMA" --gguf "$GGUF" --threads "$THREADS" --costs "$work/costs.json" --json > "$tmp/run" 2> "$tmp/err" || { cat "$tmp/err" >&2; exit 1; }
        [ "$(value failed)" = 0 ] || { echo "requests failed" >&2; exit 1; }
        value ttft_p50 >> "$tmp/first_$p"
        value ttft_p95 >> "$tmp/last_$p"
        value makespan_s >> "$tmp/all_$p"
        sed 's/.*"real":true,"failed":0,"requests"://; s/\],"interactive".*/]/; s/^/    {"policy": "'$p'", "requests": /; s/$/},/' "$tmp/run" >> "$tmp/turns"
    done
done
add chat_first_word_in_order s "a long job runs and four chats come in; first come, first served: the usual wait for the first token" < "$tmp/first_fifo"
add chat_first_word_mediated s "the same with chats first (priority)" < "$tmp/first_priority"
add chat_longest_wait_in_order s "the longest wait of the four, first come, first served" < "$tmp/last_fifo"
add chat_longest_wait_mediated s "the longest wait of the four, chats first" < "$tmp/last_priority"
add all_done_in_order s "until all five requests are done, first come, first served" < "$tmp/all_fifo"
add all_done_mediated s "the same with chats first" < "$tmp/all_priority"

# ---------- training, and chatting while it runs ------------------------------
pairs=$(real "$here/examples/village.jsonl")
# train NAME ROUNDS LIBRARY [more arguments]
train() {
    t_name=$1 t_rounds=$2 t_lib=$3
    shift 3
    "$PROGRAM" finetune --llama "$t_lib" --gguf "$GGUF" --pairs "$pairs" --out "$work/$t_name.gguf" --rounds "$t_rounds" --threads "$THREADS" "$@"
}
# the most memory one process of this program has held so far, in GB
held() {
    if [ $windows = 1 ]; then
        powershell.exe -NoProfile -Command '(Get-Process mediatoros -ErrorAction SilentlyContinue | Measure-Object PeakWorkingSet64 -Maximum).Maximum' | tr -d '\r' | awk '$1 > 0 { print $1 / 1e9 }'
    elif [ -r /proc/self/status ]; then
        cat /proc/[0-9]*/status 2> /dev/null | awk '/^Name:/ { mine = $2 == "mediatoros" } mine && /^VmHWM:/ && $2 > m { m = $2 } END { if (m) print m * 1024 / 1e9 }'
    else ps -axo rss=,comm= | awk '/mediatoros/ && $1 > m { m = $1 } END { if (m) print m * 1024 / 1e9 }'; fi
}
# on_its_own NAME KEY_ENDING ROUNDS WHO LIBRARY [more arguments]: training with nothing beside it, timed and weighed
on_its_own() {
    o_name=$1 o_key=$2 o_rounds=$3 o_who=$4
    shift 4
    quiet
    : > "$tmp/held"
    train "$o_name" "$o_rounds" "$@" > "$tmp/$o_name" 2>&1 &
    training=$!
    while kill -0 $training 2> /dev/null; do held >> "$tmp/held"; sleep 5; done
    wait $training || { tail -3 "$tmp/$o_name" >&2; exit 1; }
    training=
    sort -g "$tmp/held" | tail -1 | add "training_memory$o_key" GB "the most memory the training process held meanwhile, $o_who"
    awk '/ steps, usually / { print $1 }' "$tmp/$o_name" | add "training_steps$o_key" steps "how many steps that was, $o_who"
    awk '/ steps, usually / { print $4 }' "$tmp/$o_name" | add "training_step$o_key" s "the usual time of one training step on up to 256 tokens of examples/village.jsonl, nothing else running, $o_who"
}
if [ $QUICK = 0 ]; then
    # A processor is faster for its first half minute of work than after it. So
    # the engine trains for about two minutes too, as the library's round does:
    # more rounds, and at a rate so low that none of them is the last.
    say "training on its own"
    on_its_own alone "" 6 "with the program's own engine, six rounds" "$LLAMA" --rate 0.00002
    if [ -n "$TRAIN" ]; then
        say "the same, left to the library that trains"
        on_its_own library _library 1 "left to the library given as --train-llama, one round" "$TRAIN" --engine library
    fi
fi
say "chatting while it trains, $chats times each"
short=$(awk -v t="$text" 'BEGIN { for (i = 0; i < 9; i++) printf "%s", t; print "The quick brown fox" }')
i=0
while [ $i -lt $chats ]; do
    i=$((i + 1))
    quiet
    asks "$MEDIATOROS_BUSY_NAME" $n_out "$short" >> "$tmp/idle"
done
train beside 50 "$LLAMA" > "$tmp/beside" 2>&1 &
training=$!
i=0
until grep -q "step 1 of" "$tmp/beside"; do
    i=$((i + 1))
    [ $i -lt 600 ] && kill -0 $training 2> /dev/null || { cat "$tmp/beside" >&2; exit 1; }
    sleep 0.5
done
i=0
while [ $i -lt $chats ]; do
    i=$((i + 1))
    sleep 4 # it goes on a second after a model was last in use
    asks "$MEDIATOROS_BUSY_NAME" $n_out "$short" >> "$tmp/paused"
    sleep 4
    asks "$MEDIATOROS_BUSY_NAME-other" $n_out "$short" >> "$tmp/unnoticed" # as a program it knows nothing of
done
n=$(grep -c "paused: a model is in use" "$tmp/beside" || true)
[ "$n" -ge $chats ] || { echo "training paused $n times, not $chats" >&2; exit 1; }
stop_training
tokens=$(awk '{ print $3; exit }' "$tmp/idle")
for c in idle paused unnoticed; do
    case $c in
    idle) what="nothing else running" ;;
    paused) what="while a model is being trained, which pauses for it" ;;
    unnoticed) what="while a model is being trained, without the pause" ;;
    esac
    awk '{ print $1 }' "$tmp/$c" | add "chat_first_word_$c" s "a question of $tokens tokens, until the first token: $what"
    awk '{ print $2 }' "$tmp/$c" | add "chat_write_$c" tokens/s "writing the answer, $n_out tokens: $what"
done

# ---------- what it was measured on --------------------------------------------
from_probe() { tr ',{}[' '\n\n\n\n' < "$tmp/probe" | awk -F'":' -v k="\"$1" '$1 == k { gsub(/^"|"$/, "", $2); print $2; exit }'; }
cpu=$(tr '{' '\n' < "$tmp/probe" | sed -n 's/.*"id":"cpu0","name":"\([^"]*\)".*/\1/p' | head -1)
commit=$(git -C "$here" rev-parse HEAD 2> /dev/null || echo unknown)
dirty=$([ -z "$(git -C "$here" status --porcelain . 2> /dev/null)" ] && echo false || echo true)
day=$(date -u +%Y-%m-%d)
name=$(from_probe os)-$(from_probe arch)-$day
[ -n "$OUT" ] || OUT=.
mkdir -p "$OUT"
{
    echo '{'
    echo '  "format": "mediatoros-bench 1",'
    echo "  \"date_utc\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\","
    echo "  \"quick\": $([ $QUICK = 1 ] && echo true || echo false),"
    echo "  \"machine\": {\"os\": \"$(from_probe os)\", \"arch\": \"$(from_probe arch)\", \"cpu\": \"$cpu\", \"cores\": $cores, \"memory_bytes\": $(from_probe bytes)},"
    echo "  \"load\": {\"percent_before_each_part\": [$(paste -sd, "$tmp/load")], \"note\": \"the processor's use by everything else, just before each part; it waited up to five minutes for less than 15\"},"
    echo "  \"build\": {\"git_commit\": \"$commit\", \"git_dirty\": $dirty, \"how\": \"$how\"},"
    echo "  \"model\": {\"file\": \"$(basename "$GGUF")\", \"llama_cpp_build\": \"${build:-unknown}\", \"threads\": $THREADS, \"device\": \"cpu\"},"
    echo '  "results": ['
    sed '$ s/,$//' "$tmp/results"
    echo '  ],'
    echo '  "turns": ['
    sed '$ s/,$//' "$tmp/turns"
    echo '  ]'
    echo '}'
} > "$OUT/$name.json"
{
    echo '| Measurement | Unit | Median | Min | Max | n | What it is |'
    echo '|---|---|---:|---:|---:|---:|---|'
    cat "$tmp/table"
} > "$OUT/$name.md"
cat "$OUT/$name.md"
say "written: $OUT/$name.json and .md"
