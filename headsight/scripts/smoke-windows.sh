#!/bin/sh
# What headsight does on a Windows machine. The first part fails the run:
# it needs no desktop. The second part says what happened, line by line: a
# build machine may have no desktop to capture and no language installed
# for text recognition. Where a command of the second part did work, its
# line must have its shape (`shape`): that held on four runs on a Windows 11
# desktop in use (2026-12-17). What the waits answer is said and never
# checked: it is the desktop's doing (there, a page that moved in a browser
# window behind the front one made that window never still, rightly).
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

# ---- said; where it worked, its shape is checked ----
say() {
    echo "windows: headsight $1: exit $2"
    printf '%s\n' "$3" | head -14 | sed 's/^/windows:     /'
}
# shape WHAT REGEX TEXT: every line of TEXT matches REGEX
shape() {
    bad=$(printf '%s\n' "$3" | tr -d '\r' | grep -v -E "$2" | head -1)
    [ -z "$bad" ] || fail "headsight $1: a line without its shape: $bad"
    echo "ok - headsight $1: the shape of what it printed"
}
out=$("$HS" windows 2>&1); code=$?; say "windows" $code "$out"
first=$(printf '%s\n' "$out" | sed -n 's/^id=\([0-9][0-9]*\) .*/\1/p' | head -1)
if [ $code = 0 ] && [ -n "$out" ]; then
    shape "windows" '^id=[0-9]+ app=".*" title=".*" size=[0-9]+x[0-9]+ at=-?[0-9]+,-?[0-9]+$' "$out"
fi
out=$("$HS" windows --no-prompt --json 2>&1); code=$?; say "windows --no-prompt --json" $code "$out"
[ $code != 0 ] || shape "windows --no-prompt --json" '^\{"windows":\[.*\]\}$' "$out"
out=$("$HS" snap --json 2>&1); code=$?; say "snap" $code "$out"
[ $code != 0 ] || shape "snap --json" '^\{"event":"snap","source":"screen","size":\[[0-9]+,[0-9]+\],"pixel_scale":[0-9.]+,"region":\[0,0,[0-9]+,[0-9]+\],"crop":".*\.png","origin":\[0,0\],"scale":[0-9.]+,"ref":null\}$' "$out"
out=$("$HS" snap --name before 2>&1); snapped=$?; say "snap --name before" $snapped "$out"
if [ $snapped = 0 ]; then
    shape "snap --name before" '^snap source=screen size=[0-9]+x[0-9]+ pixel_scale=[0-9.]+ region=0,0,[0-9]+,[0-9]+ crop=.*\.png origin=0,0 scale=[0-9.]+ ref=before$' "$out"
    crop=$(printf '%s\n' "$out" | tr -d '\r' | sed -n 's/.* crop=\(.*\.png\) origin=.*/\1/p')
    [ "$(head -c 4 "$crop" | tr -d '\211\r\n')" = "PNG" ] || fail "headsight snap --name before: $crop is not a PNG picture"
    echo "ok - headsight snap --name before: the crop is a PNG picture"
fi
out=$("$HS" diff --since before 2>&1); code=$?; say "diff --since before" $code "$out"
if [ $snapped = 0 ]; then
    [ $code = 0 ] || fail "headsight diff --since before: exit $code after a snap that worked; output: $out"
    shape "diff --since before" '^(diff since=before age=[0-9]+s boxes=[0-9]+|  box [0-9]+,[0-9]+,[0-9]+,[0-9]+ .*)$' "$out"
fi
out=$("$HS" wait --still --timeout 5 2>&1); code=$?; say "wait --still --timeout 5" $code "$out"
if [ $snapped = 0 ]; then
    case $code in 0 | 1) ;; *) fail "headsight wait --still --timeout 5: exit $code where the screen can be captured; output: $out" ;; esac
    shape "wait --still --timeout 5" '^(still after=[0-9.]+s crop=.*\.png origin=[0-9]+,[0-9]+ scale=[0-9.]+|timeout after=[0-9.]+s)$' "$out"
fi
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
