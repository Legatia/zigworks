#!/bin/sh
# keygate end to end, against a stand-in service on this machine. Uses a
# throwaway directory for the values, the rules and the log; never the
# system keychain.
set -u
KG=$1
ECHO=$2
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

"$KG" rm > /dev/null 2> "$W/err"; code "rm without a name: usage" $? 2
"$KG" rm ../rules 2> "$W/err"; code "rm refuses a name that is a path" $? 2
[ -f "$W/rules" ] && ok "rm with a path as the name removes nothing" || bad "rm with a path as the name removes nothing"
"$KG" rm 'Bad Name' 2> "$W/err"; code "rm refuses a name the rules wouldn't take" $? 2
"$KG" rm nosuch 2> "$W/err"; code "rm of a name that isn't stored fails" $? 1
says "rm of a name that isn't stored says so" "$W/err" "nothing stored under nosuch"
"$KG" rm svc 2>/dev/null && ok "rm" || bad "rm"
"$KG" rm svc 2>/dev/null; code "rm a second time fails" $? 1
"$KG" list | grep -q 'not stored' && ok "list after rm" || bad "list after rm"

printf 'smoke: %d ok, %d failed\n' "$n_ok" "$n_bad"
[ "$n_bad" -eq 0 ]
