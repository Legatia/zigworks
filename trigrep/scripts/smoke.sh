#!/bin/sh
# trigrep end to end: the command line, the MCP server over stdio, and the
# ripgrep shim against a stand-in `rg` script. Everything, the indexes too,
# lives in a throwaway directory; no ripgrep is needed.
set -u
# Byte order for sort, whatever the machine's language is.
export LC_ALL=C
# The program's path, absolute and with forward slashes (the build on Windows gives backslashes).
TG=$(printf '%s' "$1" | tr '\\' '/')
case "$TG" in /*|[A-Za-z]:*) ;; *) TG="$(pwd)/$TG" ;; esac
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) WINDOWS=1 ;; *) WINDOWS= ;; esac
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT

n_ok=0
n_bad=0
ok() { n_ok=$((n_ok + 1)); printf 'ok   %s\n' "$1"; }
bad() { n_bad=$((n_bad + 1)); printf 'FAIL %s\n' "$1"; }
# is NAME GOT WANT; has NAME TEXT PART; lacks NAME TEXT PART
is() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got [$2], want [$3]"; fi; }
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1: [$2] lacks [$3]" ;; esac; }
lacks() { case "$2" in *"$3"*) bad "$1: [$2] has [$3]" ;; *) ok "$1" ;; esac; }
# Whether a file matches the glob given (quoted by the caller, expanded here).
any() { set -- $1; [ -e "$1" ]; }

export TRIGREP_INDEX_DIR="$W/idx"
export HOME="$W/home"
unset TRIGREP_REAL_RG TRIGREP_RG_MIN_MS TRIGREP_RG_MIN_FILES TRIGREP_RG_AUTO_INDEX XDG_CACHE_HOME
mkdir -p "$W/home" "$W/repo/.git" "$W/repo/sub"
printf 'one needle\ntwo\nNeedle three\n' > "$W/repo/a.txt"
printf 'int needle_count;\n' > "$W/repo/sub/b.c"
printf 'ignored.txt\n' > "$W/repo/.gitignore"
printf 'needle ignored\n' > "$W/repo/ignored.txt"
printf 'needle hidden\n' > "$W/repo/.hidden.txt"
BOTH='a.txt:1:one needle
sub/b.c:1:int needle_count;'

# t ARGS: trigrep in the repository; stdout sorted into $O, stderr into $E, status into $S.
t() {
  O=$(cd "$W/repo" && "$TG" "$@" 2> "$W/err")
  S=$?
  O=$(printf '%s\n' "$O" | sort)
  E=$(cat "$W/err")
}

# --- exit codes and the plain commands
t --version; is "--version exits 0" "$S" 0; has "--version names the program" "$O" "trigrep "
t --help; is "--help exits 0" "$S" 0; has "--help shows the usage" "$O" "Usage:"
t; is "no arguments: exit 2" "$S" 2
t --nope x; is "unknown option: exit 2" "$S" 2
t --type-list; is "--type-list exits 0" "$S" 0; has "--type-list lists rust" "$O" "rust: "
t needle "$W/missing"; is "a path that does not exist: exit 2" "$S" 2
t --no-index '('; is "bad pattern: exit 2" "$S" 2; has "bad pattern: the reason" "$E" "invalid pattern: missing )"
t --no-index '(?=x)y'; is "unsupported pattern: exit 2" "$S" 2; has "unsupported pattern: says so" "$E" "unsupported regex feature"

# --- a search without an index
t --no-index needle; is "--no-index: a match exits 0" "$S" 0; is "--no-index: path:line:text" "$O" "$BOTH"
t --no-index zzzqqq; is "--no-index: no match exits 1" "$S" 1; is "--no-index: no match prints nothing" "$O" ""
any "$W/idx/*.idx" && bad "--no-index writes no index" || ok "--no-index writes no index"
t status; is "status without an index: exit 1" "$S" 1; has "status without an index: says so" "$E" "no index covers"
t index --update; is "index --update without an index: exit 2" "$S" 2

# --- the first search builds the index; later ones use it and still see edits
t needle; is "first search exits 0" "$S" 0; is "first search: same lines" "$O" "$BOTH"
has "first search says it indexed" "$E" "trigrep: indexed "
any "$W/idx/*.idx" && ok "first search wrote the index" || bad "first search wrote the index"
t needle; is "search with the index: same lines" "$O" "$BOTH"; lacks "search with the index: no rebuild" "$E" "indexed"
t zzzqqq; is "search with the index: no match exits 1" "$S" 1
t --hidden needle; has "--hidden finds the hidden file" "$O" ".hidden.txt:1:needle hidden"; lacks "an ignored file stays out" "$O" "ignored.txt"
printf 'fresh needle\n' > "$W/repo/new.txt"
t needle; has "a file written after indexing is found" "$O" "new.txt:1:fresh needle"
t --trust-index needle; lacks "--trust-index skips the freshness check" "$O" "new.txt"; has "--trust-index still searches the index" "$O" "a.txt:1:one needle"

# --- status, index --update, index, index --prune
t status; is "status exits 0" "$S" 0; has "status: the root" "$O" "root: "; has "status: one new file" "$O" "changed:  0 modified, 1 new, 0 deleted"
t index --update; is "index --update exits 0" "$S" 0; has "index --update: one file in the delta" "$E" "updated the index: 1 files differ"
t status; has "status after --update: nothing changed" "$O" "changed:  0 modified, 0 new, 0 deleted"; has "status after --update: the delta" "$O" "1 files in the delta"
t needle; has "search after --update finds the new file" "$O" "new.txt:1:fresh needle"
rm "$W/repo/new.txt"
t needle; is "a deleted file is no longer found" "$O" "$BOTH"
t status; has "status: one deleted file" "$O" "changed:  0 modified, 0 new, 1 deleted"
t index; is "index exits 0" "$S" 0; has "index reports the build" "$E" "trigrep: indexed "
t status; has "status after index: no delta" "$O" "0 files in the delta"
mkdir "$W/gone"; printf 'needle\n' > "$W/gone/x.txt"
t index "$W/gone"; is "index PATH exits 0" "$S" 0
rm -rf "$W/gone"
t index --prune; is "index --prune exits 0" "$S" 0
has "index --prune removes the index of a deleted directory" "$(printf '%s\n' "$O" | grep '^removed')" "gone"
has "index --prune keeps the others" "$(printf '%s\n' "$O" | grep '^kept')" "repo"
has "index --prune: the totals" "$E" "removed 1 "
t index --prune; has "index --prune again: nothing to remove" "$E" "removed 0 "

# --- search options
t -i needle; has "-i" "$O" "a.txt:3:Needle three"
t -w needle; is "-w" "$O" "a.txt:1:one needle"
t -F 'needle_count;'; is "-F" "$O" "sub/b.c:1:int needle_count;"
t -l needle; is "-l" "$O" 'a.txt
sub/b.c'
t -c -i needle; has "-c" "$O" "a.txt:2"
t -o 'needle_\w+'; is "-o" "$O" "sub/b.c:1:needle_count"
t -i -m 1 needle; lacks "-m 1" "$O" "a.txt:3:"
t -C 1 two; is "-C 1" "$O" 'a.txt-1-one needle
a.txt-3-Needle three
a.txt:2:two'
t -g '*.c' needle; is "-g" "$O" "sub/b.c:1:int needle_count;"
t -t c needle; is "-t" "$O" "sub/b.c:1:int needle_count;"
t -T c needle; is "-T" "$O" "a.txt:1:one needle"
t -t nosuchtype needle; is "unknown file type: exit 2" "$S" 2
t -e needle sub; is "-e and a path" "$O" "sub/b.c:1:int needle_count;"
t --color never needle sub; is "--color never PATTERN PATH" "$O" "sub/b.c:1:int needle_count;"
t --color=never needle sub; is "--color=never" "$O" "sub/b.c:1:int needle_count;"
t --color needle sub; is "--color without its value: exit 2" "$S" 2
t --stats needle; has "--stats" "$E" "scanned "
t --json needle sub; is "--json exits 0" "$S" 0
has "--json: a match record" "$O" '{"type":"match","data":{"path":{"text":"sub/b.c"},"lines":{"text":"int needle_count;\n"},"line_number":1,'
has "--json: begin, match and end records" "$(printf '%s\n' "$O" | cut -c1-16 | tr '\n' ' ')" '{"type":"begin", {"type":"end","d {"type":"match",'
has "--json: a summary record" "$O" '"type":"summary"'

# --- the MCP server, as a client drives it
{
  printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"smoke","version":"0"}}}'
  printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/initialized"}'
  printf '%s\n' '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
  printf '%s\n' '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"trigrep_search","arguments":{"pattern":"needle_\\w+","path":"sub","only_matching":true}}}'
  printf '%s\n' '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"trigrep_status","arguments":{}}}'
  printf '%s\n' '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"trigrep_index","arguments":{"path":"."}}}'
  printf '%s\n' '{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"trigrep_search","arguments":{"pattern":"needle","max_results":0}}}'
  printf '%s\n' '{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"trigrep_search","arguments":{"pattern":"("}}}'
  printf '%s\n' '{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"nope","arguments":{}}}'
} | (cd "$W/repo" && "$TG" mcp) > "$W/mcp.out" 2> "$W/mcp.err"
is "mcp: exits 0 when its input ends" "$?" 0
reply() { grep -F "\"id\":$1," "$W/mcp.out"; }
is "mcp: one reply per request, none for the notification" "$(grep -c . "$W/mcp.out")" 8
has "mcp: initialize" "$(reply 1)" '"serverInfo":{"name":"trigrep"'
has "mcp: tools/list" "$(reply 2)" '"name":"trigrep_search"'
has "mcp: trigrep_search" "$(reply 3)" '"result":{"content":[{"type":"text","text":"sub/b.c:1:needle_count\n"}],"isError":false}'
has "mcp: trigrep_status" "$(reply 4)" 'changed:  0 modified, 0 new, 0 deleted'
has "mcp: trigrep_index" "$(reply 5)" '"text":"indexed '
has "mcp: an argument out of range is a tool error" "$(reply 6)" '"text":"max_results must be a whole number, 1 or more"}],"isError":true'
has "mcp: a bad pattern is a tool error with the reason" "$(reply 7)" '"text":"invalid pattern: missing )"}],"isError":true'
has "mcp: an unknown tool is a protocol error" "$(reply 8)" '"error":{"code":-32602'

# --- trigrep watch
if [ -n "$WINDOWS" ]; then
  t watch; is "watch is refused on Windows: exit 2" "$S" 2
fi

# --- standing in for ripgrep
O=$("$TG" install-rg-shim "$W/bin" 2> "$W/err"); S=$?
is "install-rg-shim exits 0" "$S" 0
has "install-rg-shim says what to set" "$O" '"USE_BUILTIN_RIPGREP": "0"'
if [ -n "$WINDOWS" ]; then
  [ -f "$W/bin/rg.exe" ] && ok "install-rg-shim made rg.exe" || bad "install-rg-shim made rg.exe"
  echo "# skipped on Windows: the shim's decisions (the stand-in rg is a shell script, which Windows can't start as a program)"
else
  [ -L "$W/bin/rg" ] && ok "install-rg-shim made the rg link" || bad "install-rg-shim made the rg link"
  mkdir "$W/fake" "$W/empty"
  cat > "$W/fake/rg" <<'FAKE'
#!/bin/sh
# A stand-in for ripgrep: says what it was asked and exits 7.
echo "FAKE-RG $*"
exit 7
FAKE
  chmod +x "$W/fake/rg"
  # A fresh index directory; no watch daemon (its socket is outside this directory).
  export TRIGREP_INDEX_DIR="$W/idx2" TRIGREP_REAL_RG="$W/fake/rg" TRIGREP_RG_WATCH=0 TRIGREP_RG_MIN_MS=100000
  # r ARGS: the shim in the repository, with VAR=VALUE arguments first if any.
  r() {
    O=$(cd "$W/repo" && env "$@" 2> "$W/err")
    S=$?
    O=$(printf '%s\n' "$O" | sort)
    E=$(cat "$W/err")
  }
  RG="$W/bin/rg"

  r "$RG" --version; is "shim: a flag it doesn't reproduce goes to rg" "$O" "FAKE-RG --version"; is "shim: rg's exit code comes back" "$S" 7
  r "$RG" -n needle a.txt; is "shim: a single file goes to rg" "$O" "FAKE-RG -n needle a.txt"
  r "$RG" -n needle .; is "shim: no index, rg answers" "$O" "FAKE-RG -n needle ."; is "shim: no index, rg's exit code" "$S" 7
  any "$W/idx2/*" && bad "shim: a fast search starts no index" || ok "shim: a fast search starts no index"
  r TRIGREP_RG_MIN_MS=0 TRIGREP_RG_AUTO_INDEX=0 "$RG" -n needle .; is "shim: slow search, indexing off, rg answers" "$O" "FAKE-RG -n needle ."
  any "$W/idx2/*" && bad "shim: TRIGREP_RG_AUTO_INDEX=0 starts no index" || ok "shim: TRIGREP_RG_AUTO_INDEX=0 starts no index"
  r TRIGREP_RG_MIN_MS=0 "$RG" -n needle .; is "shim: slow search, rg still answers" "$O" "FAKE-RG -n needle ."
  i=0
  until any "$W/idx2/*.idx" && ! any "$W/idx2/*.building"; do
    i=$((i + 1)); [ "$i" -gt 100 ] && break
    sleep 0.2
  done
  any "$W/idx2/*.idx" && ! any "$W/idx2/*.building" && ok "shim: a slow search builds the index in the background" || bad "shim: a slow search builds the index in the background"

  r "$RG" -n needle .; is "shim: with an index, trigrep answers" "$O" './a.txt:1:one needle
./sub/b.c:1:int needle_count;'
  is "shim: a match exits 0" "$S" 0
  r "$RG" -n zzzqqq .; is "shim: no match exits 1" "$S" 1; is "shim: no match prints nothing" "$O" ""
  r "$RG" -c -i needle .; has "shim: -c" "$O" "./a.txt:2"
  r "$RG" -n needle sub; is "shim: a small subtree goes to rg" "$O" "FAKE-RG -n needle sub"
  r TRIGREP_RG_MIN_FILES=0 "$RG" -n needle sub; is "shim: TRIGREP_RG_MIN_FILES=0 keeps it" "$O" "sub/b.c:1:int needle_count;"
  r "$RG" -n '(?=x)needle' .; is "shim: a pattern trigrep can't run goes to rg" "$O" "FAKE-RG -n (?=x)needle ."
  r "$RG" --files; is "shim: --files goes to rg" "$O" "FAKE-RG --files"

  # Without TRIGREP_REAL_RG: the first rg on PATH that isn't the shim itself.
  O=$(unset TRIGREP_REAL_RG; PATH="$W/bin:$W/fake"; export PATH; cd "$W/repo" && "$RG" --version 2> "$W/err"); S=$?
  is "shim: finds the real rg on PATH, past itself" "$O" "FAKE-RG --version"
  O=$(unset TRIGREP_REAL_RG; PATH="$W/bin:$W/empty"; export PATH; cd "$W/repo" && "$RG" --version 2> "$W/err"); S=$?
  is "shim: no real rg: exit 2" "$S" 2; has "shim: no real rg: says so" "$(cat "$W/err")" "no real ripgrep found"
fi

printf 'smoke: %d ok, %d failed\n' "$n_ok" "$n_bad"
[ "$n_bad" -eq 0 ]
