#!/bin/sh
# Writes src/keysyms.zig: the keysym names XKB layouts use, with the
# character each stands for. Needs X11's keysymdef.h (x11proto-dev) and
# the XKB data (xkb-data). usage: scripts/keysyms.sh > src/keysyms.zig
set -eu
DEF=${KEYSYMDEF:-/usr/include/X11/keysymdef.h}
XKB=${XKB_ROOT:-/usr/share/X11/xkb}
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# every word inside [ ] of a key in a symbols file
find "$XKB/symbols" -type f -exec cat {} + |
    grep -o 'key *<[A-Z0-9]*> *{[^}]*}' | grep -o '\[[^]]*\]' |
    tr '[],=' '    ' | tr -s ' \t' '\n\n' | LC_ALL=C sort -u >"$T/used"
# "name HEX" for every keysym with a Unicode character
grep -E '^#define XK_[A-Za-z0-9_]+ +0x[0-9a-f]+ +/\*[ (]*U\+[0-9A-F]+' "$DEF" |
    sed -E 's/^#define XK_([A-Za-z0-9_]+) +0x([0-9a-f]+) +\/\*[ (]*U\+([0-9A-F]+).*/\1 \3 \2/' |
    LC_ALL=C sort -u -k1,1 >"$T/all"
# the used ones, and every one of Latin-1 (keys can be named by them)
{
    LC_ALL=C join "$T/all" "$T/used"
    awk 'length($3) <= 2' "$T/all"
} | LC_ALL=C sort -u -k1,1 >"$T/table"

echo '//! Keysym names and the characters they stand for: those XKB layouts'
echo '//! use, and all of Latin-1. Written by scripts/keysyms.sh from X11'"'"'s'
echo '//! keysymdef.h; sorted by name (byte order) for a binary search.'
echo 'pub const Entry = struct { name: []const u8, cp: u21 };'
echo ''
echo 'pub const table = [_]Entry{'
awk '{ printf "    .{ .name = \"%s\", .cp = 0x%s },\n", $1, $2 }' "$T/table"
echo '};'
