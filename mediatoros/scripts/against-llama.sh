#!/bin/sh
# Holds the training engine against llama.cpp itself: the same model file, the
# same tokens, and for every place the score each gives to every token there
# is; and once more with rows of numbers in place of a quarter of the tokens,
# which is how a picture reaches a model. Then the engine trains for forty steps, and llama.cpp loads the adapter
# it wrote and is asked again. This is how each kind of model the engine knows
# was checked, and how a new kind or a real file of a kind should be.
#
# usage: sh scripts/against-llama.sh LIBRARY [MODEL [QUANTIZE]]
#
# LIBRARY is llama.dll, libllama.so or libllama.dylib of a llama.cpp release.
# Without MODEL it writes a small model of each kind (tests/make_model.c, with
# numbers by chance) and goes through them all; that takes a minute.
#
# With MODEL, a real file, it does the same for that one. llama.cpp rounds
# what passes through packed weights to 8 bits and the engine does not, so on a
# packed file the two differ by more than rounding and this says "not alike".
# QUANTIZE, llama.cpp's llama-quantize, settles that: it writes the same model
# as plain floats (four bytes a weight, so a large file for a while), which
# llama.cpp then loads while the engine reads the packed one.
#
# Needs zig on PATH (ZIG=... names another). Ends with 0 when all were alike.
set -eu

here=$(cd "$(dirname "$0")/.." && pwd)
[ $# -ge 1 ] || { sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
LIB=$1 MODEL=${2:-} QUANTIZE=${3:-}
ZIG=${ZIG:-zig}
if command -v cygpath > /dev/null; then real() { cygpath -m "$1"; }; else real() { echo "$1"; }; fi
case $(uname -s) in
MINGW* | MSYS*) libs="-ld3d11 -ldxgi -lole32 -loleaut32 -ladvapi32 -lsetupapi" ;;
*) libs="-lm -ldl -lpthread" ;;
esac

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM
work=$(real "$tmp")
cd "$here"
src=$(ls src/*.c | grep -v "/main.c\|/backend_llama.c")
# shellcheck disable=SC2086
"$ZIG" cc -O2 -std=c11 -Iinclude -Isrc tests/against_llama.c $src $libs -o "$work/against" 2> "$tmp/build" || { cat "$tmp/build" >&2; exit 1; }
"$ZIG" cc -O2 -std=c11 -Iinclude -Isrc tests/make_model.c -lm -o "$work/make_model" 2> "$tmp/build" || { cat "$tmp/build" >&2; exit 1; }
against=$tmp/against make=$tmp/make_model
[ -f "$against" ] || against=$against.exe
[ -f "$make" ] || make=$make.exe

bad=0
# one NAME MODEL [OTHER]: before any step, then after forty
one() {
    echo "$1"
    "$against" "$LIB" "$2" "${3:--}" 2> "$tmp/err" | sed 's/^with rows/  &/; s/^/  as it is:      /' || true
    "$against" "$LIB" "$2" "${3:--}" > /dev/null 2>&1 || { bad=$((bad + 1)); echo "  NOT ALIKE"; }
    "$against" "$LIB" "$2" "${3:--}" 40 "$work/adapter.gguf" > "$tmp/out" 2> "$tmp/err" || { bad=$((bad + 1)); echo "  NOT ALIKE after training"; }
    sed 's/^ *step/  step/; s/^with rows/  &/; s/^\([0-9 ]\)/  after 40 steps: \1/' "$tmp/out"
}

if [ -z "$MODEL" ]; then
    # KIND WINDOW: a window above 0 gives four blocks, every other one looking back so far; below 0 eight,
    # with the blocks that look back left unsaid, as real files of the kind gemma3 leave it
    for model in "qwen3 0" "qwen2 0" "llama 0" "smollm3 0" "gemma3 0" "gemma3 7" "gemma3 -7"; do
        set -- $model
        "$make" "$work/tiny.gguf" 300 "$1" "$2" plain
        name="$1, a small model with numbers by chance"
        [ "$2" = 0 ] || name="$name, window $2"
        one "$name" "$work/tiny.gguf"
    done
else
    model=$(real "$MODEL")
    if [ -n "$QUANTIZE" ]; then
        "$QUANTIZE" --allow-requantize "$model" "$work/plain.gguf" F32 > "$tmp/quantize" 2>&1 || { tail -5 "$tmp/quantize" >&2; exit 1; }
        AGAINST_PIECE=${AGAINST_PIECE:-256} one "$MODEL, against the same as plain floats" "$model" "$work/plain.gguf"
    else
        AGAINST_PIECE=${AGAINST_PIECE:-256} one "$MODEL" "$model"
    fi
fi
[ $bad = 0 ] && echo "all alike" || echo "$bad not alike"
[ $bad = 0 ]
