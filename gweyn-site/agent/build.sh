#!/bin/sh
# Builds gate.wasm from harness's own sources and gate_wasm.zig.
#
# harness/src is copied unchanged into a temporary folder beside the wrapper
# (Zig imports only files inside a module's own folder) and compiled for
# wasm32-wasi. gate.wasm.txt records the Zig version and the SHA-256 of the
# sources and of the result. Never edit gate.wasm by hand: run this.
#
#   gweyn-site/agent/build.sh            # writes gate.wasm and gate.wasm.txt here
#   gweyn-site/agent/build.sh OUT_DIR    # writes them to OUT_DIR instead (the test)
#
# ZIG names the compiler (default: zig on PATH; Zig 0.17.1).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
dest=${1:-$here}
zig=${ZIG:-zig}

sum() { shasum -a 256 "$@" | cut -d' ' -f1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/src"
cp -R "$repo/harness/src/." "$tmp/src/"
cp "$here/gate_wasm.zig" "$tmp/src/gate_wasm.zig"
(cd "$tmp/src" && "$zig" build-exe gate_wasm.zig -target wasm32-wasi -O ReleaseSmall \
  -fno-entry -rdynamic -fstrip --name gate --cache-dir "$tmp/cache")

# what it was built from: the wrapper and every harness source file
sources=$( (cd "$repo/harness/src" && find . -type f -name '*.zig' | LC_ALL=C sort | while read -r f; do printf '%s  %s\n' "$(sum "$f")" "$f"; done) | sum)
mkdir -p "$dest"
cp "$tmp/src/gate.wasm" "$dest/gate.wasm"
{
  echo "gate.wasm, built by gweyn-site/agent/build.sh. Do not edit it by hand."
  echo "zig $("$zig" version), wasm32-wasi, ReleaseSmall"
  echo "harness/src/*.zig sha256-of-list $sources"
  echo "gate_wasm.zig sha256 $(sum "$here/gate_wasm.zig")"
  echo "gate.wasm sha256 $(sum "$dest/gate.wasm")"
} > "$dest/gate.wasm.txt"
cat "$dest/gate.wasm.txt"
