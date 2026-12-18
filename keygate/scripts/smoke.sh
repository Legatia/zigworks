#!/bin/sh
# keygate end to end, against a stand-in service on this machine. Uses a
# throwaway directory for the values, the rules and the log; never the
# system keychain.
set -u
KG=$1
ECHO=$2
STANDIN=$3
# the installed keygate, signed with the hardened runtime (macOS only; "-" elsewhere)
SIGNED=${4:--}
W=$(mktemp -d)
n_ok=0
n_bad=0
ok() { n_ok=$((n_ok + 1)); printf 'ok   %s\n' "$1"; }
bad() { n_bad=$((n_bad + 1)); printf 'FAIL %s\n' "$1"; }
# code NAME GOT WANT: an exit code; says NAME FILE TEXT: FILE has TEXT
code() { if [ "$2" -eq "$3" ]; then ok "$1"; else bad "$1: exit $2, want $3"; fi; }
says() { if grep -q -F -e "$3" "$2"; then ok "$1"; else bad "$1: $(cat "$2")"; fi; }
cleanup() {
  [ -n "${SERVE_PID:-}" ] && kill "$SERVE_PID" 2>/dev/null
  [ -n "${ECHO_PORT:-}" ] && curl -s "http://127.0.0.1:$ECHO_PORT/quit" >/dev/null 2>&1
  [ -n "${STANDIN_PID:-}" ] && kill "$STANDIN_PID" 2>/dev/null
  rm -rf "$W"
}
trap cleanup EXIT

export KEYGATE_STORE="$W/store" KEYGATE_RULES="$W/rules" KEYGATE_LOG="$W/log.jsonl"
VALUE='sk_test_smoke_value_0123456789'

"$ECHO" > "$W/echo.port" &
for i in 1 2 3 4 5 6 7 8 9 10; do [ -s "$W/echo.port" ] && break; sleep 0.2; done
ECHO_PORT=$(tr -d '\r\n' < "$W/echo.port")

cat > "$W/rules" <<RULES
[svc]
upstream = http://127.0.0.1:$ECHO_PORT/base
header = Authorization: Bearer {secret}
allow = GET /items/
allow = POST /submit
env = SVC_TOKEN
RULES
chmod 600 "$W/rules"

"$KG" > /dev/null 2>&1; code "no command: usage" $? 2
"$KG" bogus > /dev/null 2>&1; code "unknown command: usage" $? 2
"$KG" help | grep -q '^  keygate serve' && ok "help" || bad "help"
"$KG" version | grep -q '^keygate [0-9]' && ok "version" || bad "version"

printf '%s\n' "$VALUE" | "$KG" add svc --stdin 2>/dev/null && ok "add from a pipe" || bad "add from a pipe"
printf '%s\n' "$VALUE" | "$KG" add svc 2>/dev/null; [ $? -eq 2 ] && ok "add refuses a pipe without --stdin" || bad "add refuses a pipe without --stdin"
printf 'short\n' | "$KG" add tiny --stdin 2>/dev/null; [ $? -eq 1 ] && ok "add refuses a short value" || bad "add refuses a short value"
"$KG" list | grep -q '^svc .* stored$' && ok "list shows it stored" || bad "list shows it stored"
"$KG" list | grep -q "^svc  http://127.0.0.1:$ECHO_PORT/base  2 allow lines  stored\$" && ok "list shows the upstream with its port" || bad "list shows the upstream with its port: $("$KG" list)"
"$KG" list | grep -q "$VALUE" && bad "list never shows the value" || ok "list never shows the value"
printf '%s\n' "$VALUE" | "$KG" add 'Bad Name' --stdin 2> "$W/err"; code "add refuses a name the rules wouldn't take" $? 2

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) ;; # no Unix permissions to check
  *)
    chmod 666 "$W/rules"
    "$KG" list >/dev/null 2>&1 && bad "refuses a rules file others can change" || ok "refuses a rules file others can change"
    chmod 600 "$W/rules"
    ;;
esac

"$KG" serve --port nine > /dev/null 2> "$W/err"; code "serve --port takes a number" $? 2
"$KG" serve --bogus > /dev/null 2> "$W/err"; code "serve refuses an unknown option" $? 2
KEYGATE_RULES="$W/none" "$KG" serve --port 0 > /dev/null 2> "$W/err"; code "serve without a rules file fails" $? 1
says "serve without a rules file says so" "$W/err" "no rules file at"
: > "$W/rules.empty"; chmod 600 "$W/rules.empty"
KEYGATE_RULES="$W/rules.empty" "$KG" serve --port 0 > /dev/null 2> "$W/err"; code "serve with an empty rules file fails" $? 1
says "serve with an empty rules file says so" "$W/err" "the rules file names no secrets"
printf '[Bad Name]\n' > "$W/rules.bad"; chmod 600 "$W/rules.bad"
KEYGATE_RULES="$W/rules.bad" "$KG" list > /dev/null 2> "$W/err"; code "a rules file with a mistake fails" $? 1
says "a rules file with a mistake: the line and the reason" "$W/err" "rules.bad:1: "

# the same secret plus two that are not stored yet: one expired, one not
cat "$W/rules" > "$W/rules.more"
cat >> "$W/rules.more" <<RULES
[old]
upstream = http://127.0.0.1:$ECHO_PORT
header = X-Key: {secret}
allow = GET /
expires = 2020-01-01
[new]
upstream = http://127.0.0.1:$ECHO_PORT
header = X-Key: {secret}
allow = GET /
expires = 2099-12-31
env = NEW_TOKEN
RULES
chmod 600 "$W/rules.more"
KEYGATE_RULES="$W/rules.more" "$KG" serve --port 0 > /dev/null 2> "$W/err"; code "serve with a value missing fails" $? 1
says "serve with a value missing says which" "$W/err" "no value stored for old; run: keygate add old"
KEYGATE_RULES="$W/rules.more" "$KG" list > "$W/list.out" 2> "$W/err"; code "list with expiry dates" $? 0
grep -q '^old .* expired 2020-01-01T00:00:00Z  not stored: keygate add old$' "$W/list.out" && ok "list shows an expired rule" || bad "list shows an expired rule: $(cat "$W/list.out")"
grep -q '^new .* expires 2099-12-31T00:00:00Z  not stored: keygate add new$' "$W/list.out" && ok "list shows when a rule expires" || bad "list shows when a rule expires: $(cat "$W/list.out")"
"$KG" list extra > /dev/null 2> "$W/err"; code "list takes no arguments" $? 2

"$KG" serve --port 0 --env-file "$W/env" > "$W/serve.out" 2> "$W/serve.err" &
SERVE_PID=$!
for i in 1 2 3 4 5 6 7 8 9 10; do [ -s "$W/env" ] && break; sleep 0.2; done
TOKEN=$(grep '^SVC_TOKEN=' "$W/env" | cut -d= -f2- | tr -d '\r')
URL=$(grep '^KEYGATE_SVC_URL=' "$W/env" | cut -d= -f2- | tr -d '\r')
case "$TOKEN" in kg-svc-*) ok "serve gives a placeholder" ;; *) bad "serve gives a placeholder" ;; esac
grep -q "$VALUE" "$W/env" "$W/serve.out" && bad "serve never prints the value" || ok "serve never prints the value"

R=$(curl -s -H "Authorization: Bearer $TOKEN" "$URL/items/7?q=1")
echo "$R" | grep -q '^GET /base/items/7?q=1$' && ok "request reaches the service" || bad "request reaches the service: $R"
echo "$R" | grep -q 'Authorization: Bearer \[keygate:svc\]' && ok "echoed value comes back masked" || bad "echoed value comes back masked: $R"
echo "$R" | grep -q "$VALUE" && bad "caller never sees the value" || ok "caller never sees the value"
[ "$(curl -s -o /dev/null -w '%{http_code}' "$URL/items/7")" = 401 ] && ok "no placeholder: 401" || bad "no placeholder: 401"
[ "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $TOKEN" "$URL/admin")" = 403 ] && ok "path outside the rules: 403" || bad "path outside the rules: 403"
[ "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $TOKEN" "$URL/items/7")" = 403 ] && ok "method outside the rules: 403" || bad "method outside the rules: 403"
[ "$(curl -s -o /dev/null -w '%{http_code}' -H "Host: evil.example" -H "Authorization: Bearer $TOKEN" "$URL/items/7")" = 403 ] && ok "foreign Host: 403" || bad "foreign Host: 403"
[ "$(curl -s -o /dev/null -w '%{http_code}' -H "Connection: Upgrade" -H "Upgrade: websocket" -H "Authorization: Bearer $TOKEN" "$URL/items/7")" = 400 ] && ok "upgrade: 400" || bad "upgrade: 400"

R=$(curl -s -X POST -H "Authorization: Bearer $TOKEN" -H "Content-Type: text/plain" --data "hello body" "$URL/submit")
echo "$R" | grep -q '^POST /base/submit$' && ok "POST reaches the service" || bad "POST reaches the service: $R"
echo "$R" | grep -q '^Content-Length: 10$' && ok "POST carries the body's length" || bad "POST carries the body's length: $R"
[ "$(echo "$R" | tail -n 1)" = "hello body" ] && ok "POST carries the body" || bad "POST carries the body: $R"
C=$(curl -s -o "$W/compressed.out" -w '%{http_code}' -H "Authorization: Bearer $TOKEN" "$URL/items/compressed")
[ "$C" = 502 ] && ok "compressed answer: 502" || bad "compressed answer: 502, got $C"
says "compressed answer: says why" "$W/compressed.out" "the service answered compressed"

# a second gateway on the same port must not start
PORT=${URL#http://127.0.0.1:}; PORT=${PORT%%/*}
"$KG" serve --port "$PORT" > /dev/null 2> "$W/second.err" &
SECOND_PID=$!
i=0
while kill -0 "$SECOND_PID" 2>/dev/null && [ "$i" -lt 25 ]; do sleep 0.2; i=$((i + 1)); done
if kill -0 "$SECOND_PID" 2>/dev/null; then
  kill "$SECOND_PID" 2>/dev/null
  bad "port in use: the second gateway kept running"
else
  wait "$SECOND_PID"; code "port in use: the second gateway fails" $? 1
  says "port in use: says so" "$W/second.err" "can't listen on 127.0.0.1:$PORT"
fi

O=$("$KG" run svc -- sh -c 'echo "v=$SVC_TOKEN"' 2>/dev/null)
[ "$O" = 'v=[keygate:svc]' ] && ok "run masks the value in output" || bad "run masks the value in output: $O"
"$KG" run svc -- sh -c 'exit 3' 2>/dev/null; [ $? -eq 3 ] && ok "run passes the exit code on" || bad "run passes the exit code on"
"$KG" run svc > /dev/null 2> "$W/err"; code "run without a command: usage" $? 2
"$KG" run -- sh -c 'exit 0' > /dev/null 2> "$W/err"; code "run without a name: usage" $? 2
"$KG" run nosuch -- sh -c 'exit 0' > /dev/null 2> "$W/err"; code "run with a name the rules don't have fails" $? 1
says "run with a name the rules don't have says so" "$W/err" "nosuch is not in the rules file"
"$KG" run svc -- "$W/no-such-program" > /dev/null 2> "$W/err"; code "run with a command that isn't there fails" $? 1
says "run with a command that isn't there says so" "$W/err" "can't run"
KEYGATE_RULES="$W/rules.more" "$KG" run new -- sh -c 'exit 0' > /dev/null 2> "$W/err"; code "run without a stored value fails" $? 1
says "run without a stored value says so" "$W/err" "no value stored for new; run: keygate add new"
printf 'old_value_0123456789\n' | "$KG" add old --stdin 2>/dev/null
printf 'new_value_0123456789\n' | "$KG" add new --stdin 2>/dev/null
KEYGATE_RULES="$W/rules.more" "$KG" run old -- sh -c 'echo ran' > "$W/out" 2> "$W/err"; code "run with an expired rule fails" $? 1
says "run with an expired rule says so" "$W/err" "the rule for old has expired"
[ -s "$W/out" ] && bad "run with an expired rule runs nothing" || ok "run with an expired rule runs nothing"
O=$(KEYGATE_RULES="$W/rules.more" "$KG" run svc,new -- sh -c 'echo "a=$SVC_TOKEN b=$NEW_TOKEN"; echo "e=$NEW_TOKEN" >&2' 2> "$W/err")
[ "$O" = 'a=[keygate:svc] b=[keygate:new]' ] && ok "run with two names masks both" || bad "run with two names masks both: $O"
says "run masks the command's error output too" "$W/err" "e=[keygate:new]"
grep -q -e "$VALUE" -e 'new_value_0123456789' "$W/err" && bad "run never prints a value" || ok "run never prints a value"
KEYGATE_RULES="$W/rules.more" "$KG" run svc,old -- sh -c 'echo ran' > "$W/out" 2> "$W/err"; code "run with one expired name of two fails" $? 1

kill "$SERVE_PID" 2>/dev/null; SERVE_PID=
[ "$(grep -c '"result":"allowed"' "$W/log.jsonl")" -ge 3 ] && ok "allowed uses logged" || bad "allowed uses logged"
[ "$(grep -c '"result":"denied"' "$W/log.jsonl")" -ge 4 ] && ok "refusals logged" || bad "refusals logged"
grep -q -e "$VALUE" -e "$TOKEN" "$W/log.jsonl" && bad "log holds neither value nor placeholder" || ok "log holds neither value nor placeholder"

grep -q '"method":"RUN","path":"sh","result":"allowed","status":3' "$W/log.jsonl" && ok "run logged with its exit code" || bad "run logged with its exit code"
grep -q '"result":"failed","reason":"the service answered compressed' "$W/log.jsonl" && ok "refused answer logged" || bad "refused answer logged"


# ---- wallets: a key keygate makes and signs with; a stand-in Solana RPC ----
"$STANDIN" > "$W/standin.port" &
STANDIN_PID=$!
for i in 1 2 3 4 5 6 7 8 9 10; do [ -s "$W/standin.port" ] && break; sleep 0.2; done
SP=$(tr -d '\r\n' < "$W/standin.port")
cat "$W/rules" > "$W/rules.wallet"
cat >> "$W/rules.wallet" <<RULES

[wallet:yield]
chain = solana
rpc = http://127.0.0.1:$SP/rpc
per_day = 3
RULES
chmod 600 "$W/rules.wallet"
printf '[wallet:yield]\nchain = solana\nrpc = http://127.0.0.1:%s/rpc\n' "$SP" > "$W/rules.wonly"; chmod 600 "$W/rules.wonly"
export KEYGATE_RULES="$W/rules.wallet"

"$KG" wallet > /dev/null 2>&1; code "wallet without a command: usage" $? 2
"$KG" wallet new 'Bad Name' > /dev/null 2> "$W/err"; code "wallet new refuses a name the rules wouldn't take" $? 2
"$KG" wallet address yield > /dev/null 2> "$W/err"; code "wallet address before new fails" $? 1
says "wallet address before new says what to run" "$W/err" "keygate wallet new yield"
"$KG" wallet new yield > "$W/new.out" 2> "$W/new.err"; code "wallet new" $? 0
ADDR=$(tr -d '\r\n' < "$W/new.out")
case "$ADDR" in *[!1-9A-HJ-NP-Za-km-z]* | "") bad "wallet new prints the address only: $ADDR" ;; *) [ ${#ADDR} -ge 32 ] && [ ${#ADDR} -le 44 ] && ok "wallet new prints the address only" || bad "wallet new prints the address only: $ADDR" ;; esac
"$KG" wallet new yield > /dev/null 2> "$W/err"; code "wallet new a second time fails" $? 1
says "wallet new a second time says one is stored" "$W/err" "a key is stored for wallet yield already"
[ "$("$KG" wallet address yield | tr -d '\r')" = "$ADDR" ] && ok "wallet address" || bad "wallet address"
"$KG" list > "$W/list.out" 2>&1; code "list with a wallet section" $? 0
grep -q "^wallet:yield  solana  $ADDR\$" "$W/list.out" && ok "list shows the wallet and its address" || bad "list shows the wallet and its address: $(cat "$W/list.out")"
printf 'some_value_0123456789\n' | "$KG" add wallet-yield --stdin 2> "$W/err"; code "add refuses a wallet's store name" $? 2
"$KG" rm wallet-yield 2> "$W/err"; code "rm refuses a wallet's store name" $? 2
[ "$("$KG" wallet address yield | tr -d '\r')" = "$ADDR" ] && ok "the wallet's key is still there" || bad "the wallet's key is still there"

tx() { curl -s "http://127.0.0.1:$SP/tx?kind=$1&wallet=$ADDR${2:+&fault=$2}"; }
tx klend_deposit > "$W/req.json"
"$KG" wallet sign yield < "$W/req.json" > "$W/sign.out" 2> "$W/sign.err"; code "wallet sign: a lending deposit is signed" $? 0
says "wallet sign answers the signature and the transaction" "$W/sign.out" '"ok":true,"signature":"'
tx kvault_withdraw > "$W/req2.json"
"$KG" wallet sign yield < "$W/req2.json" > "$W/sign2.out" 2>&1; code "wallet sign: a vault withdrawal is signed" $? 0
for f in token_transfer second_signer other_market cu_price sim_more foreign_table; do
  tx klend_deposit "$f" > "$W/bad.json"
  "$KG" wallet sign yield < "$W/bad.json" > "$W/bad-$f.out" 2>&1; code "wallet sign refuses a bad transaction ($f)" $? 1
  says "wallet sign says why it refused ($f)" "$W/bad-$f.out" '"ok":false,"why":"'
done
"$KG" wallet sign yield < "$W/req.json" > /dev/null 2>&1; code "wallet sign: a third signature today" $? 0
"$KG" wallet sign yield < "$W/req.json" > "$W/day.out" 2>&1; code "wallet sign: per_day refuses a fourth" $? 1
says "wallet sign: per_day says so" "$W/day.out" "per_day: 3 signatures today"
KEYGATE_RULES="$W/rules" "$KG" wallet sign yield < "$W/req.json" > "$W/nosec.out" 2>&1; code "wallet sign without a [wallet:yield] section fails" $? 1
says "wallet sign without a section says so" "$W/nosec.out" "no [wallet:yield] section"
echo 'not json' | "$KG" wallet sign yield > "$W/junk.out" 2>&1; code "wallet sign refuses what isn't a request" $? 1
printf '[wallet:yield]\nchain = bitcoin\n' > "$W/rules.broken"; chmod 600 "$W/rules.broken"
KEYGATE_RULES="$W/rules.broken" "$KG" wallet sign yield < "$W/req.json" > "$W/broken.out" 2>&1; code "wallet sign with rules that don't read fails" $? 1
says "wallet sign says what is wrong with the rules" "$W/broken.out" "keygate's rules: "
grep -q '"action":"sign","result":"refused","reason":"keygate'"'"'s rules: ' "$W/log.jsonl" && ok "a rules file that doesn't read is logged" || bad "a rules file that doesn't read is logged"

"$KG" wallet export yield < /dev/null > "$W/export.out" 2> "$W/export.err"; code "wallet export refused away from a terminal" $? 1
says "wallet export says it needs a terminal" "$W/export.err" "only at a terminal"
[ -s "$W/export.out" ] && bad "wallet export printed nothing" || ok "wallet export printed nothing"
"$KG" wallet remove yield < /dev/null > /dev/null 2> "$W/remove.err"; code "wallet remove refused away from a terminal" $? 1
says "wallet remove says it needs a terminal" "$W/remove.err" "only at a terminal"
[ "$("$KG" wallet address yield | tr -d '\r')" = "$ADDR" ] && ok "after a refused remove the key is still there" || bad "after a refused remove the key is still there"

KEYGATE_RULES="$W/rules.wonly" "$KG" serve --port 0 > /dev/null 2> "$W/err"; code "serve with wallets only fails" $? 1
says "serve with wallets only says why" "$W/err" "names no API keys to serve"
KEYGATE_RULES="$W/rules.wonly" "$KG" list > "$W/list2.out" 2>&1; code "list with wallets only" $? 0

grep -q '"wallet":"yield","action":"new","address":"'"$ADDR"'"' "$W/log.jsonl" && ok "wallet new logged" || bad "wallet new logged"
[ "$(grep -c '"wallet":"yield","action":"sign","result":"signed"' "$W/log.jsonl")" -eq 3 ] && ok "three signatures logged" || bad "three signatures logged"
[ "$(grep -c '"wallet":"yield","action":"sign","result":"refused"' "$W/log.jsonl")" -ge 8 ] && ok "refusals logged with why" || bad "refusals logged with why"
SEEDHEX=$(od -An -tx1 "$W/store/wallet-yield" | tr -d ' \n')
[ ${#SEEDHEX} -eq 64 ] && ok "the store keeps a 32-byte key" || bad "the store keeps a 32-byte key: ${#SEEDHEX}"
if cat "$W"/*.out "$W"/*.err "$W/log.jsonl" | tr -d '\n' | grep -q -i -e "${SEEDHEX%????????????????????????????????????????}"; then bad "the key is in no output and no log line"; else ok "the key is in no output and no log line"; fi
export KEYGATE_RULES="$W/rules"

# ---- cards: added and removed only at a terminal ----
"$KG" card > /dev/null 2>&1; code "card without a command: usage" $? 2
"$KG" card add 'Bad Name' > /dev/null 2>&1; code "card add refuses a name the rules wouldn't take" $? 2
printf '4242424242424242\n12/30\n123\nA N OWNER\n' | "$KG" card add shop > "$W/card-add.out" 2> "$W/card-add.err"; code "card add through a pipe fails" $? 1
says "card add through a pipe says it needs a terminal" "$W/card-add.err" "runs only at a terminal"
[ -s "$W/card-add.out" ] && bad "card add through a pipe prints nothing" || ok "card add through a pipe prints nothing"
[ -e "$W/store/card-shop" ] && bad "card add through a pipe stores nothing" || ok "card add through a pipe stores nothing"
"$KG" card list > "$W/card-list.out" 2> "$W/err"; code "card list on a store without cards" $? 0
[ -s "$W/card-list.out" ] && bad "card list on a store without cards prints nothing: $(cat "$W/card-list.out")" || ok "card list on a store without cards prints nothing"
"$KG" card remove shop < /dev/null > /dev/null 2> "$W/err"; code "card remove refused away from a terminal" $? 1
says "card remove says it needs a terminal" "$W/err" "only at a terminal"
printf 'some_value_0123456789\n' | "$KG" add card-x --stdin 2> "$W/err"; code "add refuses a card's store name" $? 2
"$KG" rm card-x 2> "$W/err"; code "rm refuses a card's store name" $? 2
says "rm of a card's store name says what to run" "$W/err" "keygate card remove"
printf '[card:shop]\npayees = shop.example\nmax_per_payment = 100 EUR\nper_month = 300 EUR\n' > "$W/rules.card"; chmod 600 "$W/rules.card"
KEYGATE_RULES="$W/rules.card" "$KG" list > /dev/null 2> "$W/err"; code "a rules file with a card section reads" $? 0
printf '[card-shop]\nupstream = https://x.example\n' > "$W/rules.cardkey"; chmod 600 "$W/rules.cardkey"
KEYGATE_RULES="$W/rules.cardkey" "$KG" list > /dev/null 2> "$W/err"; code "an API key's section may not take a card's store name" $? 1
says "a card's store name as a section says to use [card:NAME]" "$W/err" "[card:NAME]"

"$KG" rm > /dev/null 2> "$W/err"; code "rm without a name: usage" $? 2
"$KG" rm ../rules 2> "$W/err"; code "rm refuses a name that is a path" $? 2
[ -f "$W/rules" ] && ok "rm with a path as the name removes nothing" || bad "rm with a path as the name removes nothing"
"$KG" rm 'Bad Name' 2> "$W/err"; code "rm refuses a name the rules wouldn't take" $? 2
"$KG" rm nosuch 2> "$W/err"; code "rm of a name that isn't stored fails" $? 1
says "rm of a name that isn't stored says so" "$W/err" "nothing stored under nosuch"
"$KG" rm svc 2>/dev/null && ok "rm" || bad "rm"
"$KG" rm svc 2>/dev/null; code "rm a second time fails" $? 1
"$KG" list | grep -q 'not stored' && ok "list after rm" || bad "list after rm"

# ---- macOS: the installed keygate ignores DYLD_INSERT_LIBRARIES ----
# The hardened runtime keeps DYLD_* out only while System Integrity
# Protection is on (the default); some CI Macs run with it off.
if [ "$SIGNED" != "-" ] && ! csrutil status 2>/dev/null | grep -q enabled; then
  echo "# skipped the DYLD_INSERT_LIBRARIES check: System Integrity Protection is off on this Mac ($(csrutil status 2>&1 | head -1))"
  codesign -dv "$SIGNED" > "$W/codesign.out" 2>&1
  grep -q 'flags=.*runtime' "$W/codesign.out" && ok "the installed keygate has the hardened runtime" || bad "the installed keygate has the hardened runtime: $(cat "$W/codesign.out")"
elif [ "$SIGNED" != "-" ]; then
  if command -v cc >/dev/null 2>&1; then
    printf '#include <unistd.h>\n__attribute__((constructor)) static void marker(void) { write(2, "INJECTED-INTO-KEYGATE\\n", 22); }\n' > "$W/inject.c"
    if cc -dynamiclib -o "$W/inject.dylib" "$W/inject.c" 2> "$W/cc.err"; then
      # the test build isn't hardened: the library gets in, so the check below means something
      DYLD_INSERT_LIBRARIES="$W/inject.dylib" "$KG" version > "$W/dyld-test.out" 2>&1
      says "an unhardened build takes an injected library (the marker works)" "$W/dyld-test.out" "INJECTED-INTO-KEYGATE"
      DYLD_INSERT_LIBRARIES="$W/inject.dylib" "$SIGNED" version > "$W/dyld.out" 2>&1
      grep -q "INJECTED-INTO-KEYGATE" "$W/dyld.out" && bad "the installed keygate ignores DYLD_INSERT_LIBRARIES" || ok "the installed keygate ignores DYLD_INSERT_LIBRARIES"
      grep -q '^keygate [0-9]' "$W/dyld.out" && ok "the installed keygate runs" || bad "the installed keygate runs: $(cat "$W/dyld.out")"
      codesign -dv "$SIGNED" > "$W/codesign.out" 2>&1
      grep -q 'flags=.*runtime' "$W/codesign.out" && ok "the installed keygate has the hardened runtime" || bad "the installed keygate has the hardened runtime: $(cat "$W/codesign.out")"
    else
      echo "# skipped the DYLD_INSERT_LIBRARIES check: cc couldn't build the test library"
    fi
  else
    echo "# skipped the DYLD_INSERT_LIBRARIES check: no cc"
  fi
fi

printf 'smoke: %d ok, %d failed\n' "$n_ok" "$n_bad"
[ "$n_bad" -eq 0 ]
