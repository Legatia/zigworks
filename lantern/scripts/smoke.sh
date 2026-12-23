#!/bin/sh
# smoke.sh LANTERN: the built program, asked as phones ask it, with curl.
# (scripts/two-phones.mjs does the same in a real Chrome, calls included.)
set -u
BIN=$1
D=$(mktemp -d "${TMPDIR:-/tmp}/lantern-smoke.XXXXXX")
PORT=$((20000 + $$ % 9000)); SPORT=$((PORT + 10000)); B=http://127.0.0.1:$PORT
state=$D/state; command -v cygpath > /dev/null 2>&1 && state=$(cygpath -w "$D/state")
N=0; BAD=0; PID=
ok() { N=$((N + 1)); echo "ok $N - $1"; }
not_ok() { N=$((N + 1)); BAD=$((BAD + 1)); echo "not ok $N - $1"; }
has() { case "$2" in *"$1"*) ok "$3" ;; *) not_ok "$3 (got: $2)" ;; esac; }
hasnt() { case "$2" in *"$1"*) not_ok "$3 (got: $2)" ;; *) ok "$3" ;; esac; }
start() {
    "$BIN" serve --http $PORT --https $SPORT --state "$state" --wifi Demo --password demo-1234 "$@" > "$D/out" 2>&1 &
    PID=$!
    i=0
    until curl -s -m 2 "$B/api/about" > /dev/null 2>&1 || [ $i -ge 50 ]; do sleep 0.1; i=$((i + 1)); done
}
stop() { kill "$PID" 2> /dev/null; wait "$PID" 2> /dev/null; PID=; }
trap 'stop; rm -rf "$D"' EXIT
post() { curl -s -m 5 -X POST -H "X-Lantern: ${3:-}" --data "$2" "$B/api/$1"; }
news() { curl -s -m 5 -H "X-Lantern: $1" "$B/api/news?after=0"; }
token() { echo "$1" | sed -n 's/.*"token":"\([0-9a-f]*\)".*/\1/p'; }

start
has '"wifi":"Demo"' "$(curl -s -m 5 "$B/api/about")" "it answers"
has '"secure":false,"keys":""' "$(curl -s -m 5 "$B/api/about")" "the plain page claims no keys"
has '<h1 id="title">' "$(curl -s -m 5 "$B/")" "with the page"
has "302 $B/" "$(curl -s -m 5 -o /dev/null -w '%{http_code} %{redirect_url}' -H 'Host: captive.apple.com' "$B/hotspot-detect.html")" "a phone looking for the internet is led to the page"
A=$(token "$(post join '{"name":"Anna"}')"); M=$(token "$(post join '{"name":"Marek"}')"); O=$(token "$(post join '{"name":"Anna"}')")
has '"name":"Anna 2"' "$(news "$O")" "people join; a second Anna is told apart"
has '"ok":true' "$(post say '{"to":0,"text":"to all","n":1}' "$A")" "a text to all"
post say '{"to":2,"text":"to Marek","n":2}' "$A" > /dev/null
post say '{"to":2,"text":"to Marek","n":2}' "$A" > /dev/null
got=$(news "$M")
has 'to all' "$got" "reaches the others"
if [ "$(echo "$got" | grep -o 'to Marek' | wc -l)" -eq 1 ]; then ok "a text sent twice is there once"; else not_ok "a text sent twice is there once"; fi
hasnt 'to Marek' "$(news "$O")" "and one to a person is nobody else's"
has '401' "$(curl -s -m 5 -o /dev/null -w '%{http_code}' "$B/api/news?after=0")" "who hasn't joined reads nothing"
long=$(printf '%01100d' 0)
has '"error":"long"' "$(post say '{"to":0,"text":"'"$long"'"}' "$A")" "a text too long is refused"
has '"error":"text"' "$(post say '{"to":0,"text":"a\u0007b"}' "$A")" "and one with control characters"
curl -s -m 5 -I -H 'Content-Length: 0' -o /dev/null "$B/"
curl -s -m 5 -X POST -H 'Host: app.example.com' -H 'Transfer-Encoding: chunked' --data x -o /dev/null "$B/collect"
has '"wifi":"Demo"' "$(curl -s -m 5 "$B/api/about")" "odd requests don't end it"
post state '{"state":"help"}' "$O" > /dev/null
has '"state":"help"' "$(news "$A")" "a call for help is seen"
stop
start
got=$(news "$M")
has 'to Marek' "$got" "after a restart the texts are there, and the phone is known"
has '"state":"help"' "$got" "and a call for help stands"
has '"error":"plain"' "$(post renew '{"token":"00000000000000000000000000000000"}' "$M")" "a phone's secret isn't changed over the plain page"
hasnt "$M" "$(cat "$D/state/kept.jsonl")" "no phone's secret is on the disk"
stop
start --plain link
has '"only_https":true' "$(curl -s -m 5 "$B/api/about")" "a node for https alone says so"
has '"error":"plain"' "$(post join '{"name":"Ola"}')" "and nobody joins over its plain page"
has '"error":"plain"' "$(news "$M")" "nor reads there"
"$BIN" serve --plain maybe > /dev/null 2>&1; [ $? -eq 2 ] && ok "--plain knows two words" || not_ok "--plain knows two words"
"$BIN" serve --nonsense x > /dev/null 2>&1; [ $? -eq 2 ] && ok "an unknown option is refused" || not_ok "an unknown option is refused"
echo "# $N checks, $BAD failed"
[ $BAD -eq 0 ]
