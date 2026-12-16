#!/bin/sh
# What headsight does on a Windows machine. The first part fails the run:
# it needs no desktop. The second part only says what happened, line by
# line: a build machine may have no desktop to capture and no language
# installed for text recognition.
# usage: sh scripts/smoke-windows.sh path/to/headsight.exe
set -u

HS=$1
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
# crops and references go under %TEMP%\headsight
TEMP=$(cygpath -w "$T" 2>/dev/null || echo "$T")
TMP=$TEMP
export TEMP TMP
PNG=$(cygpath -w "$HERE/../src/testdata/invoice.png" 2>/dev/null || echo "$HERE/../src/testdata/invoice.png")

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

expect() {
    want=$1
    text=$2
    shift 3
    out=$("$HS" "$@" 2>&1)
    got=$?
    [ "$got" = "$want" ] || fail "headsight $*: exit $got, want $want; output: $out"
    case $out in *"$text"*) ;; *) fail "headsight $*: output lacks '$text': $out" ;; esac
    echo "ok - headsight $*"
}

expect 0 "snap" -- help
expect 0 "--file" -- help text
expect 0 "headsight " -- version
expect 2 "unknown command" -- frobnicate
expect 2 "--change" -- wait
expect 2 "--file reads an image file in place of a source" -- text --file x.png --window Notepad
expect 4 "camera is not read on Windows" -- snap --source camera
expect 4 "camera is not read on Windows" -- text --source camera
expect 4 "no file at" -- text --file "$TEMP\\missing.png"
expect 4 "macOS only" -- tree
expect 2 "no reference named" -- drop missing
# a lone -- ends the options; --no-prompt is taken (it only matters on macOS)
expect 2 'no reference named "--json"' -- drop -- --json
expect 2 "unexpected argument '--role' for 'find'" -- find -- Save --role
expect 2 "--no-prompt does not apply to 'drop'" -- drop missing --no-prompt

# ---- said, not checked ----
say() {
    echo "windows: headsight $1: exit $2"
    printf '%s\n' "$3" | head -14 | sed 's/^/windows:     /'
}
out=$("$HS" windows 2>&1); say "windows" $? "$out"
first=$(printf '%s\n' "$out" | sed -n 's/^id=\([0-9][0-9]*\) .*/\1/p' | head -1)
out=$("$HS" windows --no-prompt --json 2>&1); say "windows --no-prompt --json" $? "$out"
out=$("$HS" snap --json 2>&1); say "snap" $? "$out"
out=$("$HS" snap --name before 2>&1); say "snap --name before" $? "$out"
out=$("$HS" diff --since before 2>&1); say "diff --since before" $? "$out"
out=$("$HS" wait --still --timeout 5 2>&1); say "wait --still --timeout 5" $? "$out"
out=$("$HS" wait --change --timeout 3 2>&1); say "wait --change --timeout 3" $? "$out"
if [ -n "$first" ]; then
    out=$("$HS" wait --still --window "$first" --timeout 5 2>&1); say "wait --still --window $first --timeout 5" $? "$out"
    out=$("$HS" wait --change --window "$first" --timeout 3 2>&1); say "wait --change --window $first --timeout 3" $? "$out"
else
    echo "windows: no window listed, so wait on a window was not tried"
fi
start=$(date +%s)
out=$("$HS" text --file "$PNG" 2>&1); code=$?
say "text --file invoice.png ($(($(date +%s) - start)) s)" $code "$out"
out=$("$HS" text --file "$PNG" --region 0,0,640,80 --json 2>&1); say "text --file invoice.png --region 0,0,640,80 --json" $? "$out"
out=$("$HS" text --region 0,0,600,300 2>&1); say "text --region 0,0,600,300 (the screen)" $? "$out"
echo "smoke: all ok"
