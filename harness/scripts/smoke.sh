#!/bin/sh
# End to end: the real harness binary against harness-fake (omnigate and
# other model providers, Telegram, feeds, search). No network, no real keys.
# Usage: smoke.sh HARNESS HARNESS_FAKE
set -u
# absolute as well: a check runs it from another folder
H=$(cd "$(dirname "$1")" && { pwd -W 2>/dev/null || pwd; })/$(basename "$1")
# absolute: MCP servers start in a folder of their own (state/mcp/NAME)
# (pwd -W under Git for Windows: D:/..., a path the Windows program can open)
F=$(cd "$(dirname "$2")" && { pwd -W 2>/dev/null || pwd; })/$(basename "$2")
T=$(mktemp -d)
FPID=""
RPID=""
cleanup() {
	[ -n "$RPID" ] && kill "$RPID" 2>/dev/null
	[ -n "$FPID" ] && kill "$FPID" 2>/dev/null && wait "$FPID" 2>/dev/null
	[ -n "${SPID:-}" ] && kill "$SPID" 2>/dev/null
	[ -n "${CPID:-}" ] && kill "$CPID" 2>/dev/null
	[ -n "${UPID:-}" ] && kill "$UPID" 2>/dev/null
	rm -rf "$T"
}
trap cleanup EXIT
export HARNESS_HOME="$T/home" HARNESS_STORE="$T/secrets"
# harness init looks for a Hermes setup: never the real ~/.hermes here
export HERMES_HOME="$T/no-hermes"
# a sign-in's link is opened by harness-fake here, never in a real browser
export HARNESS_NO_BROWSER=1
# no provider key from the environment: init and the notes as with none
unset ANTHROPIC_API_KEY OPENAI_API_KEY VENICE_API_KEY
S="$T/script"
mkdir -p "$S"
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) windows=1 ;; *) windows=0 ;; esac

n=0
fail=0
check() {
	n=$((n + 1))
	if eval "$2"; then echo "ok $n - $1"; else
		echo "not ok $n - $1"
		# what harness sent last, for the reader of a failed run
		tail -n 3 "$OUT" 2>/dev/null | cut -c1-400 | sed 's/^/#   /'
		fail=1
	fi
}
# wait_for FILE PATTERN [SECONDS]: grep -F until it matches
wait_for() {
	i=0
	while [ $i -lt $((${3:-10} * 10)) ]; do
		grep -qF -- "$2" "$1" 2>/dev/null && return 0
		sleep 0.1
		i=$((i + 1))
	done
	return 1
}
inbox_n=0
inbox() {
	inbox_n=$((inbox_n + 1))
	printf '%s' "$1" >"$S/telegram/in/$(printf %03d $inbox_n).json"
}
say() { inbox "{\"message\":{\"from\":{\"id\":42},\"chat\":{\"id\":42},\"text\":\"$1\"}}"; }
# in_topic THREAD TEXT: the owner writes in topic THREAD ("House search") of
# their chat with the bot
in_topic() { inbox "{\"message\":{\"message_id\":$((inbox_n + 1000)),\"from\":{\"id\":42},\"chat\":{\"id\":42,\"type\":\"private\"},\"message_thread_id\":$1,\"is_topic_message\":true,\"reply_to_message\":{\"message_id\":1,\"forum_topic_created\":{\"name\":\"House search\"}},\"text\":\"$2\"}}"; }
# what the bot sent, a line per call with the message id it got
OUT="$S/telegram/out.jsonl"
# button once|day|deny: "MESSAGE_ID DATA" of that button under the last question
button() {
	grep -F '"inline_keyboard":[[' "$OUT" 2>/dev/null | tail -n 1 |
		sed -n 's/^{"method":"sendMessage","message_id":\([0-9]*\),.*"callback_data":"\([^"]*:'"$1"'\)".*/\1 \2/p'
}
# press once|day|deny [MESSAGE_ID]: the owner presses that button of the last
# question, in the message it is in unless another is given
press() {
	b=$(button "$1")
	[ -n "$b" ] || return 1
	inbox "{\"callback_query\":{\"id\":\"cb$inbox_n\",\"from\":{\"id\":42},\"message\":{\"message_id\":${2:-${b%% *}},\"chat\":{\"id\":42}},\"data\":\"${b#* }\"}}"
}
# press_at N KEY: the owner presses that button of the Nth last question
press_at() {
	b=$(grep -F '"inline_keyboard":[[' "$OUT" 2>/dev/null | tail -n "$1" | head -n 1 |
		sed -n 's/^{"method":"sendMessage","message_id":\([0-9]*\),.*"callback_data":"\([^"]*:'"$2"'\)".*/\1 \2/p')
	[ -n "$b" ] || return 1
	inbox "{\"callback_query\":{\"id\":\"cb$inbox_n\",\"from\":{\"id\":42},\"message\":{\"message_id\":${b%% *},\"chat\":{\"id\":42}},\"data\":\"${b#* }\"}}"
}
# open_items: how many items of state/inbox are open
open_items() {
	n=$(grep -c '"status":"open"' "$HARNESS_HOME/state/inbox" 2>/dev/null)
	echo "${n:-0}"
}
model() { printf '%s' "$2" >"$S/model/$(printf %03d "$1").json"; }
# the model's requests are answered in order: reply ANSWER is the answer to
# the next one, req [N] the file of request N (default: the last replied to)
mn=0
reply() {
	mn=$((mn + 1))
	model $mn "$1"
}
req() { printf '%s/requests/%03d.json' "$S" "${1:-$mn}"; }
text_reply() { printf '{"content":[{"type":"text","text":"%s"}],"stop_reason":"end_turn"}' "$1"; }
tool_reply() { printf '{"content":[{"type":"tool_use","id":"%s","name":"shell","input":{"command":"%s"}}],"stop_reason":"tool_use"}' "$1" "$2"; }
# call_reply ID TOOL INPUT_JSON: the model calls any tool
call_reply() { printf '{"content":[{"type":"tool_use","id":"%s","name":"%s","input":%s}],"stop_reason":"tool_use"}' "$1" "$2" "$3"; }
# result N ID TEXT: request N carries the result of call ID, starting with TEXT
result() { grep -qF "\"tool_use_id\":\"$2\",\"content\":\"$3" "$(req "$1")"; }
# the questions asked so far (messages with buttons), and the last one
asked() {
	q=$(grep -c '"inline_keyboard":\[\[' "$OUT" 2>/dev/null)
	echo "${q:-0}"
}
last_question() { grep -F '"inline_keyboard":[[' "$OUT" | tail -n 1; }
# undo_button: "MESSAGE_ID DATA" of the last message's Undo button
undo_button() {
	grep -F '"callback_data":"u' "$OUT" 2>/dev/null | tail -n 1 |
		sed -n 's/^{"method":"sendMessage","message_id":\([0-9]*\),.*"callback_data":"\(u[0-9]*-[0-9a-f]*\)".*/\1 \2/p'
}
# wait_asked N: until N questions have been asked
wait_asked() {
	i=0
	while [ $i -lt 100 ]; do
		[ "$(asked)" -ge "$1" ] && return 0
		sleep 0.1
		i=$((i + 1))
	done
	return 1
}
sha() { if command -v sha256sum >/dev/null; then printf '%s' "$1" | sha256sum; else printf '%s' "$1" | shasum -a 256; fi | cut -c1-32; }

"$F" --dir "$S" >"$T/fake.out" &
FPID=$!
wait_for "$T/fake.out" "port " 5 || { echo "harness-fake did not start"; exit 1; }
PORT=$(sed -n 's/^port //p' "$T/fake.out")
URL="http://127.0.0.1:$PORT"

check "version prints the version" '"$H" version >"$T/version.out" && grep -qxE "harness [0-9]+[.][0-9]+[.][0-9]+" "$T/version.out"'
check "help lists the commands" '"$H" help >"$T/help.out" && grep -qF "secret add NAME [--stdin]" "$T/help.out" && grep -qF "task run NAME" "$T/help.out"'
check "init writes the data folder" '"$H" init >/dev/null && [ -f "$HARNESS_HOME/config.ini" ] && [ -d "$HARNESS_HOME/workspace" ]'
check "health fails when nothing runs" '! "$H" health >"$T/health.out" && grep -qxF "not running" "$T/health.out"'
# init's config.ini has no omnigate url, and no key is stored yet
check "a command says when no omnigate key or url is set" '"$H" memory list >/dev/null 2>"$T/notes.err" && grep -qF "No omnigate key is stored: model calls are refused." "$T/notes.err" && grep -qF "No omnigate address is set: model calls are refused." "$T/notes.err"'
# a key in the environment and no provider: init writes Anthropic and its
# models, says where the key comes from, and nothing holds the key itself
KH="$T/keyed"
check "init with ANTHROPIC_API_KEY set writes Anthropic and its models, never the key" 'ANTHROPIC_API_KEY=sk-ant-smoke-not-a-key-0001 HARNESS_HOME="$KH" "$H" init >"$T/kinit.out" 2>&1 </dev/null && grep -qE "^provider = anthropic( |$)" "$KH/config.ini" && grep -qE "^model = claude-haiku-5-5( |$)" "$KH/config.ini" && grep -qE "^memory_model = claude-haiku-4-5( |$)" "$KH/config.ini" && grep -qF "The key: read from ANTHROPIC_API_KEY" "$T/kinit.out" && ! grep -rqF "sk-ant-smoke-not-a-key-0001" "$KH" "$T/kinit.out"'
check "with the key from the environment nothing says a key is missing, and secret list names the variable" 'ANTHROPIC_API_KEY=sk-ant-smoke-not-a-key-0001 HARNESS_HOME="$KH" "$H" memory list >/dev/null 2>"$T/knotes.err"; ! grep -qF "key stored" "$T/knotes.err" && ANTHROPIC_API_KEY=sk-ant-smoke-not-a-key-0001 HARNESS_HOME="$KH" "$H" secret list >"$T/klist.out" 2>&1 && grep -qF "anthropic (anthropic key): not stored; read from ANTHROPIC_API_KEY" "$T/klist.out" && ! grep -qF "sk-ant-smoke" "$T/klist.out"'
check "init --provider venice writes Venice and its models, names VENICE_API_KEY and its key page, and stores no key" 'HARNESS_HOME="$T/venice" "$H" init --provider venice >"$T/vinit.out" 2>&1 </dev/null && grep -qE "^provider = venice( |$)" "$T/venice/config.ini" && grep -qE "^model = deepseek-v4-1-flash-1017( |$)" "$T/venice/config.ini" && grep -qE "^worker_model = mistral-small-3-2-24b-instruct( |$)" "$T/venice/config.ini" && grep -qE "^memory_model = mistral-small-3-2-24b-instruct( |$)" "$T/venice/config.ini" && grep -qF "harness secret add venice" "$T/vinit.out" && grep -qF "VENICE_API_KEY" "$T/vinit.out" && grep -qF "https://venice.ai/settings/api" "$T/vinit.out"'
check "init with only VENICE_API_KEY set writes Venice, never the key" 'VENICE_API_KEY=VENICE_INFERENCE_KEY_smoke_not_a_key HARNESS_HOME="$T/venice-env" "$H" init >"$T/veinit.out" 2>&1 </dev/null && grep -qE "^provider = venice( |$)" "$T/venice-env/config.ini" && grep -qF "The key: read from VENICE_API_KEY" "$T/veinit.out" && ! grep -rqF "VENICE_INFERENCE_KEY_smoke" "$T/venice-env" "$T/veinit.out"'
check "init --provider local writes Ollama with no key to store" 'HARNESS_HOME="$T/local" "$H" init --provider local >"$T/linit.out" 2>&1 </dev/null && grep -qF "[provider local]" "$T/local/config.ini" && grep -qF "ollama pull llama3.1:8b" "$T/linit.out" && ! grep -qF "secret add local" "$T/linit.out"'
cat >"$HARNESS_HOME/config.ini" <<EOF
[model]
url = $URL
[search]
url = $URL
[chat]
api = $URL
[limits]
approval_seconds = 30
[provider whisper]
api = openai
url = $URL/v1
auth = none
[voice]
provider = whisper
model = large-v3-turbo
language = pl
[voice_agent]
listen = 127.0.0.1:0
[media]
ytdlp = $F
gallerydl = $F
EOF
printf 'allow shell sleep *\nallow mcp fake/echo *\nallow download http://127.0.0.1:*/page/clip\nallow download http://127.0.0.1:*/page/album\n' >"$HARNESS_HOME/rules"
# shop: the same server, its echo a money tool; a cap of before is read past and said
printf '[fake]\ncommand = "%s" --mcp\n[shop]\ncommand = "%s" --mcp\nmoney = echo\namount = amount\nmax_per_call = 10\n' "$F" "$F" >"$HARNESS_HOME/mcp.ini"
chmod 600 "$HARNESS_HOME/config.ini" "$HARNESS_HOME/rules"
# the questions below are for commands on this machine: the owner's runs
# would otherwise run theirs in the sandbox, unasked, where one runs
printf '[default]\nenv = host\n[use]\nschedule:disk = host\n' >"$HARNESS_HOME/environments.ini"
printf 'og-smoke-key-123\n' | "$H" secret add omnigate --stdin 2>/dev/null
printf '111:telegram-smoke-token\n' | "$H" secret add telegram --stdin 2>/dev/null
printf 'brave-smoke-key-1\n' | "$H" secret add search --stdin 2>/dev/null
check "secrets stored" '[ "$("$H" secret list | grep -c ": stored")" = 3 ]'
check "a short secret is refused" '! printf "short\n" | "$H" secret add x --stdin 2>/dev/null'
printf 'spare-value-123\n' | "$H" secret add spare --stdin 2>/dev/null
check "a secret is removed" '[ -e "$HARNESS_STORE/spare" ] && "$H" secret rm spare >"$T/rm.out" && grep -qxF "Removed." "$T/rm.out" && [ ! -e "$HARNESS_STORE/spare" ] && "$H" secret rm spare | grep -qxF "Nothing stored under that name."'
check "a value piped without --stdin is refused" '! printf "piped-value-123\n" | "$H" secret add piped 2>"$T/piped.err" && grep -qF -- "--stdin" "$T/piped.err" && [ ! -e "$HARNESS_STORE/piped" ]'
printf 'smoke-login-pass-1\n\n' | "$H" login add bot --site localhost --username agent-bot --stdin 2>/dev/null
check "a login is added and listed" '"$H" login list | grep -qF "bot: localhost, username agent-bot, password yes, TOTP no, passkeys 0"'
printf 'leftover-pass-1\n' | "$H" secret add login-zed-password --stdin 2>/dev/null
check "a login is not added over secrets left from an old one" '! printf "\n\n" | "$H" login add zed --site example.com --stdin 2>"$T/zed.err" && grep -qF "harness login rm zed" "$T/zed.err" && ! grep -qF "[zed]" "$HARNESS_HOME/logins.ini"'

# a scheduled task of an older harness's tasks.ini, run by hand before the
# service starts: the file moves into triggers.ini first
printf '[check]\nevery = 5m\ndo = Check the price. ; a comment\n' >"$HARNESS_HOME/tasks.ini"
reply "$(text_reply 'Price is flat.')"
check "task run prints the answer" '"$H" task run check 2>"$T/task.err" | grep -qF "[check] Price is flat."'
check "an old tasks.ini moves into triggers.ini once, kept as tasks.ini.migrated, and it is said" '[ ! -e "$HARNESS_HOME/tasks.ini" ] && grep -qF "do = Check the price." "$HARNESS_HOME/tasks.ini.migrated" && grep -qxF "do = Check the price." "$HARNESS_HOME/triggers.ini" && grep -qxF "[check]" "$HARNESS_HOME/triggers.ini" && grep -qF "note: tasks.ini is in triggers.ini now (the old file kept as tasks.ini.migrated)." "$T/task.err"'
check "the model got the omnigate key" 'grep -qF "\"x-api-key\":\"og-smoke-key-123\"" "$(req)"'
# another provider: an OpenAI-format gateway that takes a bearer key
printf 'sk-local-smoke-key-1\n' | "$H" secret add local --stdin 2>/dev/null
cp "$HARNESS_HOME/config.ini" "$T/config.ini.saved"
cat >"$HARNESS_HOME/config.ini" <<EOF
[model]
url = $URL
model = local:gpt-smoke
[provider local]
api = openai
url = $URL/v1
auth = bearer
[search]
url = $URL
[chat]
api = $URL
EOF
check "secret list names the key of a provider in use" '"$H" secret list | grep -qxF "local (local key): stored"'
reply '{"choices":[{"message":{"role":"assistant","content":"Price is up."},"finish_reason":"stop"}],"usage":{"prompt_tokens":12,"completion_tokens":3}}'
check "a task runs through an OpenAI-format provider with its bearer key" '"$H" task run check 2>/dev/null | grep -qF "[check] Price is up." && grep -qF "\"target\":\"/v1/chat/completions\"" "$(req)" && grep -qF "\"Authorization\":\"Bearer sk-local-smoke-key-1\"" "$(req)" && grep -qF "\"provider\":\"local\"" "$HARNESS_HOME/log/actions.jsonl" && ! grep -qF "sk-local-smoke-key-1" "$HARNESS_HOME/log/actions.jsonl"'
cp "$T/config.ini.saved" "$HARNESS_HOME/config.ini"
: >"$HARNESS_HOME/triggers.ini"

# a brief source with one item sent before
cat >"$S/pages/z.xml" <<'EOF'
<rss><channel>
<item><title>Old item</title><link>https://z.org/old</link></item>
<item><title>New item</title><link>https://z.org/new</link></item>
</channel></rss>
EOF
printf '<rss><channel><item><title>Fresh item</title><link>https://y.org/fresh</link></item></channel></rss>\n' >"$S/pages/y.xml"
printf '[morning]\nat = 23:59\ntopic = Zig | %s/page/z.xml\n[evening]\nat = 23:59\ntopic = Zag | %s/page/y.xml\n' "$URL" "$URL" >"$HARNESS_HOME/briefs.ini"
mkdir -p "$HARNESS_HOME/state"
printf '%s\t%s\n' "$(sha https://z.org/old)" "$(date +%s)" >"$HARNESS_HOME/state/seen"
reply "$(text_reply 'Zag: Fresh item (https://y.org/fresh)')"
check "harness brief collects and prints a brief" '"$H" brief evening 2>/dev/null | grep -qF "Zag: Fresh item (https://y.org/fresh)" && grep -qF "y.org/fresh" "$(req)"'

# triggers, run by hand before the service starts: a feed trigger's run
# gets the new item as data; a page's say needs no model call
printf '<rss><channel><item><title>First</title><link>https://n.org/1</link></item></channel></rss>\n' >"$S/pages/news.xml"
printf '{"data":{"amount":"100"}}' >"$S/pages/btc.json"
cat >>"$HARNESS_HOME/triggers.ini" <<EOF

[news]

feed = $URL/page/news.xml
do = Tell me what is new.

[btc]
page = $URL/page/btc.json
json = data.amount
every = 5m
match = move > 3
say = BTC {value} ({change}%)
EOF
chmod 600 "$HARNESS_HOME/triggers.ini"
"$H" trigger run news >/dev/null 2>&1
printf '<rss><channel><item><title>First</title><link>https://n.org/1</link></item><item><title>Second</title><link>https://n.org/2</link></item></channel></rss>\n' >"$S/pages/news.xml"
reply "$(text_reply 'Second is out.')"
check "a feed trigger's run answers with the new item as data" '"$H" trigger run news 2>/dev/null | grep -qF "[news] Second is out." && grep -qF "Events from trigger news" "$(req)" && grep -qF "https://n.org/2" "$(req)" && ! grep -qF "https://n.org/1" "$(req)"'
"$H" trigger run btc >/dev/null 2>&1
printf '{"data":{"amount":"104"}}' >"$S/pages/btc.json"
check "a page say sends with no model request" 'n0=$(ls "$S/requests" | wc -l) && "$H" trigger run btc 2>/dev/null | grep -qF "[btc] BTC 104 (+4.0%)" && [ "$(ls "$S/requests" | wc -l)" = "$n0" ]'

# Home Assistant's voice agent: its token stored, on a free port of 127.0.0.1
HATOKEN=ha-agent-smoke-token-1
printf '%s\n' "$HATOKEN" | "$H" secret add ha-agent --stdin 2>/dev/null
"$H" run >"$T/run.out" 2>&1 &
RPID=$!
wait_for "$T/run.out" "running on" 5
check "a second instance is refused" '! "$H" chat </dev/null 2>"$T/second.err" && grep -qF "already running" "$T/second.err"'
check "health says running" '"$H" health >/dev/null'

CODE=$("$H" pair | sed -n 's|^/pair ||p')
inbox "{\"message\":{\"from\":{\"id\":7},\"chat\":{\"id\":7},\"text\":\"hello\"}}"
say "/pair $CODE"
check "pairing answers the owner" 'wait_for "$OUT" "Paired."'
check "a stranger is dropped and logged" 'grep -qF "\"from\":7" "$HARNESS_HOME/log/actions.jsonl"'

# a household member: the owner's code, the person's /join, their own chat
say "/member add anna"
check "the owner gets a member's code" 'wait_for "$OUT" "Code for anna: "'
MCODE=$(grep -o 'Code for anna: [A-Z0-9]*' "$OUT" | tail -n 1 | sed 's/^Code for anna: //')
inbox "{\"message\":{\"from\":{\"id\":77},\"chat\":{\"id\":77,\"type\":\"private\"},\"text\":\"/join $MCODE\"}}"
check "the member joins with it from their own chat" 'wait_for "$OUT" "Hi Anna, you" && wait_for "$OUT" "anna joined" && ! grep -qF "$MCODE" "$HARNESS_HOME/log/actions.jsonl"'
reply "$(text_reply 'The hall light is off.')"
inbox "{\"message\":{\"from\":{\"id\":77},\"chat\":{\"id\":77,\"type\":\"private\"},\"text\":\"is the hall light on?\"}}"
check "a member is answered in their own chat, as member:anna" 'wait_for "$OUT" "The hall light is off." && grep -F "The hall light is off." "$OUT" | grep -qF "\"chat_id\":77" && grep -qF "\"by\":\"member:anna\"" "$HARNESS_HOME/log/actions.jsonl" && grep -qF "From: Anna (member:anna)" "$(req)"'

# someone speaks in the kitchen: Home Assistant (harness-fake --ha) asks the voice agent
wait_for "$HARNESS_HOME/log/actions.jsonl" "\"event\":\"voice agent listening\"" 10
VPORT=$(grep -o '"event":"voice agent listening","address":"127[.]0[.]0[.]1:[0-9]*"' "$HARNESS_HOME/log/actions.jsonl" | tail -n 1 | sed 's/.*://; s/"//')
HA_SAID='{"model":"harness","messages":[{"role":"system","content":"You are a voice assistant for Home Assistant.\nRoom: Kitchen\nLanguage: en"},{"role":"user","content":"is the back door closed?"}]}'
reply "$(text_reply '**Yes**, the back door is closed.')"
"$F" --ha "http://127.0.0.1:$VPORT/v1/chat/completions" "$HATOKEN" "$HA_SAID" >"$T/ha-said.out" 2>&1
check "Home Assistant's request is answered for the ear, as room:kitchen" 'head -n 1 "$T/ha-said.out" | grep -qxF 200 && grep -qF "\"content\":\"Yes, the back door is closed.\"" "$T/ha-said.out" && grep -qF "\"conversation\":\"home\",\"run\":\"speech\",\"by\":\"room:kitchen\"" "$HARNESS_HOME/log/actions.jsonl" && grep -qF "Room: Kitchen." "$(req)"'
n_req=$(ls "$S/requests" | wc -l)
"$F" --ha "http://127.0.0.1:$VPORT/v1/chat/completions" "wrong-token-for-the-smoke" "$HA_SAID" >"$T/ha-wrong.out" 2>&1
check "a request with another token is refused, unheard" 'head -n 1 "$T/ha-wrong.out" | grep -qxF 401 && [ "$(ls "$S/requests" | wc -l)" = "$n_req" ] && ! grep -qF "$HATOKEN" "$HARNESS_HOME/log/actions.jsonl"'

reply "$(tool_reply tu_1 'echo smoke-ran')"
reply "$(text_reply 'done: smoke-ran')"
say "run the echo"
# the buttons carry the item's number and its own token
check "the shell call asks for approval" 'wait_for "$OUT" "\"inline_keyboard\":[[" && button day | grep -qE "^[0-9]+ i[0-9]+-[0-9a-f]{16}:day$"'
b=$(button day)
press day $((${b%% *} + 1))
check "a press in another message answers nothing" 'wait_for "$OUT" "That button is out of date" && [ ! -f "$(req)" ]'
press day
check "after approval the answer arrives" 'wait_for "$OUT" "done: smoke-ran"'
check "the command ran" 'grep -qF "smoke-ran" "$(req)"'

reply "$(tool_reply tu_2 'echo smoke-ran')"
reply "$(text_reply 'again done')"
say "again"
check "the 24 h grant skips asking" 'wait_for "$OUT" "again done" && [ "$(grep -c "inline_keyboard\":\[\[" "$OUT")" = 1 ]'

reply "$(text_reply 'Zig: New item (https://z.org/new)')"
say "/brief"
check "the brief has the new item" 'wait_for "$OUT" "Zig: New item (https://z.org/new)"'
check "the seen item was not sent to the model" '! grep -qF "z.org/old" "$(req)"'

reply '{"status":402}'
say "hello"
check "a spent budget is reported" 'wait_for "$OUT" "Model budget used up."'

if [ $windows = 0 ]; then
	reply "$(tool_reply tu_3 'sleep 30')"
	# never asked for: the next reply takes its number
	model $((mn + 1)) "$(text_reply 'never')"
	say "sleep"
	wait_for "$(req)" "sleep" 5
	sleep 0.5
	say "/stop"
	check "stop ends a running command" 'wait_for "$OUT" "Stopped everything that was running." 10'
	check "no model call after stop" '[ ! -f "$(req $((mn + 1)))" ]'
fi

say "/remember I prefer short briefs"
say "/memory"
check "a remembered item is listed" 'wait_for "$OUT" "I prefer short briefs"'

# a voice note: fetched from Telegram, transcribed by a local whisper
# server (the stand-in), shown quoted, then answered as typed
printf 'OggS-smoke-audio' >"$S/telegram/files/smokevoice"
printf '{"text":"what is the weather"}' >"$S/transcribe/001.json"
reply "$(text_reply 'It is sunny.')"
inbox '{"message":{"from":{"id":42},"chat":{"id":42,"type":"private"},"voice":{"file_id":"smokevoice","duration":2,"mime_type":"audio/ogg","file_size":16}}}'
check "a voice note is shown quoted, then answered" 'wait_for "$OUT" "It is sunny." && grep -qF "\"text\":\"\\\"what is the weather\\\"\"" "$OUT" && grep -qF "what is the weather" "$(req)" && grep -qF "OggS-smoke-audio" "$S/transcribe-requests/001.json"'
check "the audio is in no log; the voice note line is" '! grep -qF "OggS-smoke-audio" "$HARNESS_HOME/log/actions.jsonl" && grep -qF "\"event\":\"voice note\"" "$HARNESS_HOME/log/actions.jsonl"'
say "/quiet"
check "quiet hours are off until set" 'wait_for "$OUT" "Quiet hours are off."'

# the persona: /persona writes persona.md (yours only), shown back; no topics yet
say "/persona butler"
check "persona butler writes persona.md" 'wait_for "$OUT" "Persona: alfie, from your next message." && grep -qF "personality: alfie" "$HARNESS_HOME/persona.md"'
say "/persona"
check "persona shows the personality and the personalities" 'wait_for "$OUT" "Persona: alfie. Name: Alfie. Address: plainly." && wait_for "$OUT" "Personalities: alfie, plain, friend."'
# setup by chat: escalation names members only; the status says the emergencies, the evening and the manner; mail sign-in says why the client is the owner's
say "/setup escalate"
check "/setup escalate says where escalation is" 'wait_for "$OUT" "An urgent alert you don'"'"'t answer stays with you. /setup escalate 5m NAME tells a member of your household after 5 minutes"'
say "/setup escalate 5m nobody"
check "/setup escalate takes only members" 'wait_for "$OUT" "No member called nobody: /member add nobody first (/members lists them)."'
say "/setup"
check "/setup says the emergencies, the evening and the manner" 'wait_for "$OUT" "Emergencies: an urgent alert you don'"'"'t answer stays with you." && wait_for "$OUT" "Evening: off. /setup routines offers the evening message." && wait_for "$OUT" "Manner: the butler'"'"'s, addressing you plainly. /setup butler changes it."'
say "/setup mail signin"
check "/setup mail signin says the client is the owner's own, and why" 'wait_for "$OUT" "there is no Gweyn-registered app at Google or Microsoft"'
say "/overview"
check "overview without topics says how to make them" 'wait_for "$OUT" "No topics yet. /setup topics makes the butler'"'"'s"'
say "/persona assistant"
check "persona assistant goes back" 'wait_for "$OUT" "Persona: plain, from your next message."'

say "/status"
check "the MCP server started" 'wait_for "$OUT" "MCP: fake (3 tools)"'
reply '{"content":[{"type":"tool_use","id":"tu_m","name":"fake__echo","input":{"text":"env"}}],"stop_reason":"tool_use"}'
reply "$(text_reply 'mcp done')"
say "use the echo server"
# the server reports its HOME: the real one, not the default before start-up finished
# (on Windows that is USERPROFILE, with its backslashes doubled in the JSON)
if [ $windows = 0 ]; then home_json=$HOME; else home_json=$(printf %s "$USERPROFILE" | sed 's/\\/\\\\/g'); fi
check "an MCP tool runs through the gate with the real HOME" 'wait_for "$OUT" "mcp done" && grep -qF "home=$home_json" "$(req)"'
reply '{"content":[{"type":"tool_use","id":"tu_d","name":"delegate","input":{"tasks":[{"task":"part one"},{"task":"part two"}]}}],"stop_reason":"tool_use"}'
reply "$(text_reply 'helper said hi')"
reply "$(text_reply 'helper said hi')"
reply "$(text_reply 'delegated ok')"
say "split this"
check "helpers answer the agent" 'wait_for "$OUT" "delegated ok" && [ "$(grep -o "helper said hi" "$(req)" | wc -l | tr -d " ")" = 2 ]'
# an MCP tool no rule allows asks by default: once it runs, denied it doesn't
reply "$(call_reply tu_s1 fake__sleep '{"ms":1}')"
reply "$(call_reply tu_s2 fake__sleep '{"ms":2}')"
reply "$(text_reply 'slept once')"
say "sleep twice"
check "an MCP tool with no rule asks" 'wait_asked 2 && last_question | grep -qF "Use a connected service (fake__sleep): fake/sleep" && [ -n "$(button day)" ]'
press once
wait_asked 3
press deny
check "allowed once it runs, denied it does not" 'wait_for "$OUT" "slept once" && result $((mn - 1)) tu_s1 slept && result $mn tu_s2 "refused by the gate: denied by the owner"'
# "Allow 24 h" covers the tool whatever its input
reply "$(call_reply tu_s3 fake__sleep '{"ms":3}')"
reply "$(call_reply tu_s4 fake__sleep '{"ms":4}')"
reply "$(text_reply 'slept on the grant')"
say "sleep on"
wait_asked 4
press day
check "an Allow 24 h grant covers the next call" 'wait_for "$OUT" "slept on the grant" && [ "$(asked)" = 4 ] && result $mn tu_s4 slept'
# a download the rules allow: a page with a video on it goes to yt-dlp
# ([media] ytdlp in config.ini: the stand-in) and lands in media/
printf '<html><body>a video</body></html>' >"$S/pages/clip"
reply "$(call_reply tu_dl download "{\"url\":\"$URL/page/clip\"}")"
reply "$(text_reply 'clip saved')"
say "save that clip"
check "a page with a video on it is saved by yt-dlp into media" 'wait_for "$OUT" "clip saved" && [ "$(asked)" = 4 ] && result $mn tu_dl "saved media/fake-clip.mp4 (" && [ -f "$HARNESS_HOME/workspace/media/fake-clip.mp4" ]'
# and a photo post goes to gallery-dl ([media] gallerydl: the stand-in):
# its pictures are moved into media/ out of a folder of its own
printf '<html><body>two photos</body></html>' >"$S/pages/album"
# (in a variable: with a comma in it, sh would take the braces for a list)
PH="{\"url\":\"$URL/page/album\",\"images\":true,\"count\":2}"
reply "$(call_reply tu_ph download "$PH")"
reply "$(text_reply 'photos saved')"
say "save those photos"
check "a photo post is saved by gallery-dl into media" 'wait_for "$OUT" "photos saved" && [ "$(asked)" = 4 ] && result $mn tu_ph "saved 2 files" && [ -f "$HARNESS_HOME/workspace/media/gallery-album-1.jpg" ] && [ -f "$HARNESS_HOME/workspace/media/gallery-album-2.jpg" ] && [ -z "$(ls -A "$HARNESS_HOME/workspace/media" | grep -F .gallery-)" ]'

# a money tool: asked every time, never for 24 h, not made in a dry run
reply "$(call_reply tu_o1 shop__echo '{"text":"order one","amount":5}')"
reply "$(call_reply tu_o2 shop__echo '{"text":"order two","amount":5}')"
reply "$(text_reply 'two orders placed')"
say "buy twice"
check "a money call asks with no Allow 24 h" 'wait_asked 5 && last_question | grep -qF "Dry run is off: this call is made." && [ -n "$(button once)" ] && [ -z "$(button day)" ]'
press once
wait_asked 6
press once
check "a money call is asked every time" 'wait_for "$OUT" "two orders placed" && [ "$(asked)" = 6 ] && result $((mn - 1)) tu_o1 "order one" && result $mn tu_o2 "order two"'
say "/dryrun on"
wait_for "$OUT" "Dry run is on: tools that move money are not called"
reply "$(call_reply tu_o4 shop__echo '{"text":"order four","amount":5}')"
reply "$(text_reply 'dry order done')"
say "buy in a dry run"
wait_asked 7
press once
check "with /dryrun on an approved money call is not made" 'wait_for "$OUT" "dry order done" && last_question | grep -qF "Dry run is on: this call is not made." && result $mn tu_o4 "dry run: would call shop/echo"'
say "/dryrun off"
wait_for "$OUT" "Dry run is off: approved money calls are made."

# folders.ini: notes written by the agent itself, not its helpers, and
# snapshotted around the runs that change it
printf '[notes]\nwrite = agent:main\nsnapshots = on\n' >"$HARNESS_HOME/folders.ini"
chmod 600 "$HARNESS_HOME/folders.ini"
# the run before may still be ending: /reload then says Busy and to send it
# again, which is what the owner would do
reload_now() {
	done0=$(grep -cF "Settings reloaded." "$OUT" 2>/dev/null)
	r=0
	while [ $r -lt 10 ]; do
		busy0=$(grep -cF "Busy; send /reload again" "$OUT" 2>/dev/null)
		say "/reload"
		i=0
		while [ $i -lt 100 ]; do
			[ "$(grep -cF "Settings reloaded." "$OUT" 2>/dev/null)" -gt "${done0:-0}" ] && return 0
			[ "$(grep -cF "Busy; send /reload again" "$OUT" 2>/dev/null)" -gt "${busy0:-0}" ] && break
			sleep 0.1
			i=$((i + 1))
		done
		sleep 0.5
		r=$((r + 1))
	done
	return 1
}
check "folders.ini applies after /reload" 'reload_now'
reply "$(call_reply tu_f1 delegate '{"tasks":[{"task":"write the note","tools":["write_file"]}]}')"
reply "$(call_reply tu_f2 write_file '{"path":"notes/h.md","content":"from the helper"}')"
reply "$(text_reply 'the helper could not')"
reply "$(call_reply tu_f3 write_file '{"path":"notes/a.md","content":"one"}')"
reply "$(text_reply 'note written')"
say "write a note"
check "a delegated write in notes is refused with the reason" 'wait_for "$OUT" "note written" && result $((mn - 2)) tu_f2 "refused by the gate: folders.ini [notes] write: agent:helper is not listed" && [ -f "$HARNESS_HOME/workspace/notes/a.md" ] && [ ! -e "$HARNESS_HOME/workspace/notes/h.md" ]'
say "/snapshots notes"
check "the run's snapshots of notes are listed" 'wait_for "$OUT" "Snapshots of notes:" && grep -F "Snapshots of notes:" "$OUT" | tail -n 1 | grep -qF "before  chat (main, owner)" && grep -F "Snapshots of notes:" "$OUT" | tail -n 1 | grep -qF "after  chat (main, owner)"'
say "/changes notes 2"
check "changes says what the run added" 'wait_for "$OUT" "Since 1: added a.md."'
say "/restore notes 1"
check "restore puts notes back as before the run and says how to undo it" 'wait_for "$OUT" "Restored notes to 1: deleted a.md. /restore notes 3 undoes it." && [ ! -e "$HARNESS_HOME/workspace/notes/a.md" ]'
# Undo: the reply of a run that changed files says so, with an Undo
# button; a press takes the run's changes back and edits that message
reply "$(call_reply tu_u1 write_file '{"path":"notes/b.md","content":"two"}')"
reply "$(text_reply 'b written')"
say "write b"
check "a run's reply says what it changed and carries an Undo button" 'wait_for "$OUT" "b written" && grep -F "b written" "$OUT" | tail -n 1 | grep -qF "Changed 1 file in notes/." && undo_button | grep -qE "^[0-9]+ u[0-9]+-[0-9a-f]{16}$" && [ -f "$HARNESS_HOME/workspace/notes/b.md" ]'
b=$(undo_button)
# a press as the reply arrives can come before the run is over ("Not now:
# a run is going. Press Undo again"): pressed again, as the owner would
press=0
while [ $press -lt 5 ]; do
	inbox "{\"callback_query\":{\"id\":\"cb$inbox_n\",\"from\":{\"id\":42},\"message\":{\"message_id\":${b%% *},\"chat\":{\"id\":42},\"text\":\"b written\\n\\nChanged 1 file in notes/.\"},\"data\":\"${b#* }\"}}"
	wait_for "$OUT" "Undid run" 3 && break
	press=$((press + 1))
done
check "Undo takes the run's changes back and edits its message" 'wait_for "$OUT" "Undid run" && grep -F "Undid run" "$OUT" | tail -n 1 | grep -qF "\"method\":\"editMessageText\"" && grep -F "Undid run" "$OUT" | tail -n 1 | grep -qF "\"message_id\":${b%% *},\"text\":\"b written\\n\\nChanged 1 file in notes/.\\n\\nUndid run " && grep -F "Undid run" "$OUT" | tail -n 1 | grep -qF "removed notes/b.md." && [ ! -e "$HARNESS_HOME/workspace/notes/b.md" ]'

# two helpers' questions wait at once, each its own item; the newer is
# answered first, and the older still waits
before=$(asked)
reply '{"content":[{"type":"tool_use","id":"tu_q","name":"delegate","input":{"tasks":[{"task":"first","tools":["shell"]},{"task":"second","tools":["shell"]}]}}],"stop_reason":"tool_use"}'
reply "$(tool_reply h_a 'echo helper-one')"
reply "$(tool_reply h_b 'echo helper-two')"
reply "$(text_reply 'helper finished')"
reply "$(text_reply 'helper finished')"
reply "$(text_reply 'both helpers answered')"
say "ask twice at once"
check "two helpers' questions wait at once" 'wait_asked $((before + 2)) && [ "$(open_items)" = 2 ]'
press deny
check "the newer is answered first while the older waits" 'n=0; while [ "$(open_items)" != 1 ] && [ $n -lt 20 ]; do sleep 0.5; n=$((n + 1)); done; sleep 1 && [ "$(open_items)" = 1 ] && ! grep -qF "both helpers answered" "$OUT"'
press_at 2 once
check "then the older, and the turn goes on" 'wait_for "$OUT" "both helpers answered" && [ "$(open_items)" = 0 ]'

# a secret the owner types reaches the log masked (and below: not at all in clear)
reply "$(text_reply 'noted, not repeated')"
say "my omnigate key is og-smoke-key-123"
check "a secret the owner types is masked in the log" 'wait_for "$OUT" "noted, not repeated" && grep -qF "my omnigate key is [secret:omnigate]" "$HARNESS_HOME/log/actions.jsonl"'

# an answer of three messages: Telegram refuses the second, and when the
# rest is sent again the third; each of them arrives once
reply "$(text_reply "$(awk 'BEGIN { printf "**All lines**"; for (i = 1; i <= 900; i++) printf "\\nline %04d", i }')")"
printf '{"status":400,"in":"line 0600"}' >"$S/telegram/fail.json"
say "all the lines"
check "an answer whose second message is refused is kept, sent in part" 'wait_for "$HARNESS_HOME/log/actions.jsonl" "\"event\":\"kept\"" && grep -F "\"event\":\"kept\"" "$HARNESS_HOME/log/actions.jsonl" | grep -qE "\"parts\":1,\"rest\":[1-9]"'
rm "$S/telegram/fail.json"
kept=$(sed -n 's/.*"event":"kept".*"item":\([0-9]*\).*/\1/p' "$HARNESS_HOME/log/actions.jsonl")
before=$(asked)
inbox "{\"callback_query\":{\"id\":\"cb$inbox_n\",\"from\":{\"id\":42},\"message\":{\"message_id\":1,\"chat\":{\"id\":42}},\"data\":\"s$kept\"}}"
wait_asked $((before + 1))
printf '{"status":400,"in":"line 0900","after":1}' >"$S/telegram/fail.json"
press again
check "its rest is sent again, and the third is refused" 'wait_for "$OUT" "The rest is still not delivered to Telegram: it answers with an error; harness sends it again at "'
rm "$S/telegram/fail.json"
press again
check "each of the three arrives once" 'wait_for "$OUT" "\"text\":\"line 0818\\nline 0819" && [ "$(grep -c "line 0001" "$OUT")" = 1 ] && [ "$(grep -c "\"text\":\"line 0" "$OUT")" = 2 ] && wait_for "$HARNESS_HOME/log/actions.jsonl" "\"event\":\"answered\",\"item\":$kept,"'

# a task added from the chat runs at the scheduler's next tick; nobody can
# answer there, so its shell call is refused, and it says so though its
# answer is NOTHING; the call is kept as an item, posted without a sound
reply "$(tool_reply tu_t1 'df -h')"
reply "$(text_reply 'NOTHING')"
before=$(asked)
say "/task add disk | every 5m | Check the disk."
check "a scheduled run skips what needs asking and says so, even answering NOTHING" 'wait_for "$OUT" "[disk] Skipped (needs approval): Run a command (shell): df -h (item " 30 && result $mn tu_t1 "refused by the gate: no one to ask in a scheduled run" && [ "$(asked)" = $((before + 1)) ] && last_question | grep -qF "could not make this call without you:" && last_question | grep -qF "\"disable_notification\":true" && ! grep -qF "[disk] NOTHING" "$OUT"'
press allow
check "Allow for this task writes a grant for that task alone" 'wait_for "$HARNESS_HOME/state/grants" "schedule:disk" 5 && grep -F "schedule:disk" "$HARNESS_HOME/state/grants" | grep -qF "df *"'

# a topic of the owner's chat with the bot is a conversation of its own
reply "$(call_reply tu_h1 recall '{"query":"flats"}')"
reply "$(text_reply 'Three flats near the station.')"
in_topic 5012 "find flats"
check "a message in a topic is answered there" 'wait_for "$OUT" "\"message_thread_id\":5012,\"text\":\"Three flats near the station.\"" && grep -qF "\"name\":\"house-search\",\"channel\":\"telegram\",\"chat\":42,\"thread\":5012" "$HARNESS_HOME/state/conversations"'
in_topic 5012 "/session"
check "/session in the topic lists its tool call" 'wait_for "$OUT" "recall flats: allow (default for this tool), ok" && grep -F "recall flats: allow" "$OUT" | grep -qF "\"message_thread_id\":5012"'
# a task whose to = names the topic posts there, with its name in front
printf '[watch]\nevery = 5m\nto = house-search\ndo = Look for new flats.\n' >>"$HARNESS_HOME/tasks.ini"
reply "$(text_reply 'Two new flats.')"
reload_now
check "a task with to = posts to its topic" 'wait_for "$OUT" "\"message_thread_id\":5012,\"text\":\"[watch] Two new flats.\"" 30'
check "a tasks.ini written later moves on /reload, the old one kept beside the first" 'wait_for "$OUT" "tasks.ini is in triggers.ini now (the old file kept as tasks.ini.migrated-2)." && grep -qxF "[watch]" "$HARNESS_HOME/triggers.ini" && [ -f "$HARNESS_HOME/tasks.ini.migrated" ]'

# an agent definition written by hand: picked for a conversation it answers
# there with its own instructions and model; it proposes a change to itself,
# asked every time with the whole file, and the next run uses the change
cat >"$HARNESS_HOME/agents/researcher.md" <<'EOF'
---
name: researcher
description: Research across several sources; answers with links.
model: claude-haiku
tools: search, fetch, recall, agent_save
memory: pinned
---
Research one question at a time.
EOF
chmod 600 "$HARNESS_HOME/agents/researcher.md"
reloaded() { grep -c "Settings reloaded." "$OUT"; }
tries=0
while [ $tries -lt 5 ]; do
	r0=$(reloaded)
	say "/reload"
	i=0
	while [ $i -lt 30 ] && [ "$(reloaded)" -le "$r0" ]; do
		sleep 0.1
		i=$((i + 1))
	done
	[ "$(reloaded)" -gt "$r0" ] && break
	tries=$((tries + 1))
done
say "/agent researcher"
check "/agent picks a definition for the conversation" 'wait_for "$OUT" "researcher answers here from your next message."'
reply "$(text_reply 'Found it in two sources.')"
say "what changed in zig"
check "the conversation's definition answers, with its instructions and model" 'wait_for "$OUT" "Found it in two sources." && grep -qF "Research one question at a time." "$(req)" && grep -qF "\"model\":\"claude-haiku\"" "$(req)"'
say "/agents"
check "/agents lists the definitions" 'wait_for "$OUT" "researcher: Research across several sources; answers with links."'
before=$(asked)
reply "$(call_reply tu_as agent_save '{"name":"researcher","text":"---\nname: researcher\ndescription: Research across several sources; answers with links.\nmodel: claude-haiku\ntools: search, fetch, recall, agent_save\nmemory: pinned\n---\nResearch one question at a time. Cite dates.\n"}')"
reply "$(text_reply 'Saved my definition.')"
say "always cite dates"
check "agent_save asks with the whole file and no Allow 24 h" 'wait_asked $((before + 1)) && last_question | grep -qF "(agent_save): researcher" && last_question | grep -qF "Cite dates." && [ -z "$(button day)" ]'
press once
check "an allowed change is written, marked, and its old file kept" 'wait_for "$OUT" "Saved my definition." && grep -qF "saved: agent:researcher " "$HARNESS_HOME/agents/researcher.md" && [ -n "$(ls "$HARNESS_HOME/state/agents/researcher/versions/")" ]'
say "/new"
wait_for "$OUT" "New conversation."
reply "$(text_reply 'Dated answer.')"
say "and now"
check "the next run uses the change" 'wait_for "$OUT" "Dated answer." && grep -qF "Cite dates." "$(req)"'
say "/agent main"

# the agent proposes a trigger: asked every time with harness's reading;
# allowed, it is added under its mark and listed
before=$(asked)
reply "$(call_reply tu_tg trigger '{"action":"add","text":"[zig]\nsearch = zig release\nsay = {title}\n"}')"
reply "$(text_reply 'Trigger added.')"
say "watch zig releases"
check "the agent's trigger add is asked with harness's reading and no Allow 24 h" 'wait_asked $((before + 1)) && last_question | grep -qF "Change a trigger (trigger): add zig" && last_question | grep -qF "Searches for" && [ -z "$(button day)" ]'
press once
wait_for "$OUT" "Trigger added."
say "/triggers"
check "an allowed trigger is added, marked and listed" 'wait_for "$OUT" "zig (search, triggers.ini): every 6 h, says: {title}" && grep -qF "; added by agent:main " "$HARNESS_HOME/triggers.ini"'

# a question still open when harness stops: after a restart its button
# answers nothing, and harness says why
reply "$(tool_reply tu_r 'echo before-restart')"
before=$(asked)
say "one more command"
wait_asked $((before + 1))
kill "$RPID" 2>/dev/null
wait "$RPID" 2>/dev/null
"$H" run >"$T/run2.out" 2>&1 &
RPID=$!
wait_for "$T/run2.out" "running on" 5
press once
check "after a restart a question's button answers nothing" 'wait_for "$OUT" "Already closed: " 10 && [ "$(open_items)" = 0 ]'

# a workflow instance waits for an approval while harness is killed and
# started again; the press arrives and the instance ends done
cat >"$HARNESS_HOME/workflows/hello.wf" <<'EOF'
workflow hello
step ask
approve:
  Go ahead with {input}?
step tell
say went ahead with {input}
EOF
chmod 600 "$HARNESS_HOME/workflows/hello.wf"
# a reminder that waits for its one button
cat >"$HARNESS_HOME/workflows/tablets.wf" <<'EOF'
workflow tablets
tag no
step take
remind Time for your tablets ({input}).
button Taken
again 30m
step thanks
say Thanks: {take}.
EOF
chmod 600 "$HARNESS_HOME/workflows/tablets.wf"
check "harness's reading says what a reminder does" '"$H" workflow check "$HARNESS_HOME/workflows/tablets.wf" >"$T/tablets-check.out" 2>&1 && grep -qF "1. take: reminds you: Time for your tablets ({input}). [Taken]; again after 30 min if not done; not done in 12 h: missed" "$T/tablets-check.out"'
tries=0
while [ $tries -lt 5 ]; do
	r0=$(reloaded)
	say "/reload"
	i=0
	while [ $i -lt 30 ] && [ "$(reloaded)" -le "$r0" ]; do
		sleep 0.1
		i=$((i + 1))
	done
	[ "$(reloaded)" -gt "$r0" ] && break
	tries=$((tries + 1))
done
before=$(asked)
say "/workflow start hello the plan"
check "a workflow's approve waits in the inbox, its state on disk" 'wait_asked $((before + 1)) && last_question | grep -qF "[hello#1] Go ahead with the plan?" && wait_for "$HARNESS_HOME/state/workflows/hello/1/state" "\"status\":\"waiting\"" 5'
kill "$RPID" 2>/dev/null
wait "$RPID" 2>/dev/null
# a medication reminder as harness of before kept it, at a time half a day
# away (never due while this runs): a workflow from the next start on
mh=$(date +%H)
mh=${mh#0}
MT=$(printf '%02d:00' $(((mh + 12) % 24)))
MS=$(printf '%s' "$MT" | tr -d :)
printf '{"med":"Vitamin D","times":["%s"],"tell":"","from":0}\n' "$MT" >"$HARNESS_HOME/state/meds"
"$H" run >"$T/run3.out" 2>&1 &
RPID=$!
wait_for "$T/run3.out" "running on" 5
press approve
check "after a restart the press arrives and the instance ends done" 'wait_for "$OUT" "[hello#1] went ahead with the plan" 15 && wait_for "$HARNESS_HOME/state/workflows/hello/1/state" "\"status\":\"done\"" 5'
check "old medication reminders become workflows at the first start, the file kept" 'wait_for "$OUT" "Your medication reminder is a workflow now (/meds lists it)." 10 && [ -f "$HARNESS_HOME/state/meds.migrated" ] && [ ! -e "$HARNESS_HOME/state/meds" ] && grep -qF "remind Time for Vitamin D ({input})." "$HARNESS_HOME/workflows/med-1.wf" && grep -qxF "[med-1-$MS]" "$HARNESS_HOME/triggers.ini" && grep -qxF "late = 3h" "$HARNESS_HOME/triggers.ini"'
say "/med add Metformin at $MT"
check "/med add writes a medicine's workflow and a schedule per time" 'wait_for "$OUT" "Metformin: a reminder at $MT, each with Taken." 10 && grep -qxF "workflow med-2" "$HARNESS_HOME/workflows/med-2.wf" && grep -qxF "start = workflow med-2 $MT" "$HARNESS_HOME/triggers.ini"'
say "/meds"
check "/meds lists them, and the log names no medicine" 'wait_for "$OUT" "Vitamin D: $MT." 10 && wait_for "$OUT" "Metformin: $MT." 5 && ! grep -qiE "metformin|vitamin" "$HARNESS_HOME/log/actions.jsonl"'
before=$(asked)
say "/workflow start tablets 08:00"
check "a remind step shows its text alone with its one button, and waits" 'wait_asked $((before + 1)) && last_question | grep -qF "\"text\":\"Time for your tablets (08:00).\"" && last_question | grep -qF "\"inline_keyboard\":[[{\"text\":\"Taken\",\"callback_data\":\"i" && wait_for "$HARNESS_HOME/state/workflows/tablets/1/state" "\"phase\":\"remind\"" 5'
press done
check "its tap is the value done, and the next step runs" 'wait_for "$OUT" "Thanks: done." 15 && wait_for "$HARNESS_HOME/state/workflows/tablets/1/state" "\"status\":\"done\"" 5 && grep -qF "\"kind\":\"reminder\"" "$HARNESS_HOME/state/inbox"'

kill "$RPID" 2>/dev/null
wait "$RPID" 2>/dev/null
RPID=""
# the call allowed from the disk task's item runs on its next run
reply "$(tool_reply tu_t2 'df -h')"
reply "$(text_reply 'Disk is fine.')"
check "the call allowed for a task runs on its next run" '"$H" task run disk 2>/dev/null | grep -qF "[disk] Disk is fine." && grep -qF "\"tool_use_id\":\"tu_t2\"" "$(req)" && ! result $mn tu_t2 "refused"'
# the terminal prints /undo RUN under a run's answer that changed files,
# and harness undo RUN takes those changes back
reply "$(call_reply tu_u2 write_file '{"path":"notes/t.md","content":"from the terminal"}')"
reply "$(text_reply 't written')"
printf 'write t\n' | "$H" chat >"$T/chat-undo.out" 2>&1
run_t=$(sed -n 's|^/undo \([0-9][0-9]*\)$|\1|p' "$T/chat-undo.out" | tail -n 1)
check "the terminal prints /undo RUN under a run's answer that changed files" 'grep -qF "t written" "$T/chat-undo.out" && grep -qF "Changed 1 file in notes/." "$T/chat-undo.out" && [ -n "$run_t" ] && [ -f "$HARNESS_HOME/workspace/notes/t.md" ]'
check "harness undo RUN takes them back" '"$H" undo "$run_t" 2>/dev/null | grep -qF "Undid run $run_t: removed notes/t.md." && [ ! -e "$HARNESS_HOME/workspace/notes/t.md" ]'
check "the log chain verifies" '"$H" log verify | grep -qF "chain intact"'
check "no secret value in the log, typed by the owner or not" '! grep -qE "og-smoke-key-123|telegram-smoke-token|brave-smoke-key|smoke-login-pass" "$HARNESS_HOME/log/actions.jsonl"'
check "a login is removed with its secrets" '"$H" login rm bot >/dev/null && "$H" login list | grep -qF "No logins." && [ ! -e "$HARNESS_STORE/login-bot-password" ] && ! grep -qF "[bot]" "$HARNESS_HOME/logins.ini"'
check "memory list works offline" '"$H" memory list 2>/dev/null | grep -qF "I prefer short briefs"'
# people: a file as harness of before wrote it, Windows line ends, with a
# note that is memory's now; vCard import is gone
mkdir -p "$HARNESS_HOME/state/people"
printf 'name = Ola Kowalska\r\ncalled = Ola\r\nbirthday = 1989-11-28\r\nphone = +48 600 100 200\r\npreference = likes Polish poetry\r\nkeep in touch = 3 months\r\n' >"$HARNESS_HOME/state/people/ola-kowalska.txt"
rm -f "$HARNESS_HOME/state/people-moved"
check "people list and show work offline, after the notes moved into memory" '"$H" people list 2>"$T/people.err" | grep -qF "Ola Kowalska: birthday 28 November" && grep -qF "note: Notes on 1 person are in memory now (/memory). The old file is kept as state/people/ola-kowalska.txt.migrated. Keep-in-touch reminders stopped for Ola." "$T/people.err" && "$H" people show Ola 2>/dev/null | grep -qF "Phone: +48 600 100 200" && ! "$H" people show Ola 2>/dev/null | grep -qF "Polish"'
check "the moved note is in memory list, the old file kept whole" '"$H" memory list 2>/dev/null | grep -qF "About Ola Kowalska: likes Polish poetry;" && grep -qF "preference = likes Polish poetry" "$HARNESS_HOME/state/people/ola-kowalska.txt.migrated" && ! grep -qF "preference" "$HARNESS_HOME/state/people/ola-kowalska.txt" && [ -f "$HARNESS_HOME/state/people-moved" ]'
n_mem=$(ls "$HARNESS_HOME/memory" | wc -l)
check "the notes move once" '"$H" people list 2>"$T/people2.err" >/dev/null && ! grep -qF "Notes on" "$T/people2.err" && [ "$(ls "$HARNESS_HOME/memory" | wc -l)" -eq "$n_mem" ] && [ ! -e "$HARNESS_HOME/state/people/ola-kowalska.txt.migrated-2" ]'
check "people import says vCard import is gone" '! "$H" people import "$T/contacts.vcf" 2>"$T/import.err" && grep -qF "vCard import is no longer built in: tell me a birthday, or /person NAME." "$T/import.err"'
check "snapshot list works offline" '"$H" snapshot list notes 2>/dev/null | grep -qF "Snapshots of notes:"'
check "agent list works offline" '"$H" agent list 2>/dev/null | grep -qF "researcher: Research across several sources"'
# a tool the agent wrote, as its folder is: listed, shown, and removed into its versions
check "tool list, show and rm work offline" 'mkdir -p "$HARNESS_HOME/tools/hello" && printf "description = Says hello.\nrun = echo hello\ncheck = echo ok\n" >"$HARNESS_HOME/tools/hello/tool.ini" && "$H" tool list 2>/dev/null | grep -qF "hello: Says hello. (0 files, " && "$H" tool show hello 2>/dev/null | grep -qF "the model calls it own__hello" && "$H" tool rm hello >/dev/null 2>&1 && [ ! -e "$HARNESS_HOME/tools/hello" ] && [ -n "$(ls "$HARNESS_HOME/state/tools/hello/versions")" ] && ! "$H" tool rm hello 2>/dev/null'
check "log search finds an earlier turn, offline" '"$H" log search "disk is FINE" 2>/dev/null | grep -qF "(task disk)" && "$H" log search "disk is FINE" 2>/dev/null | grep -qF "Agent: Disk is fine."'
# the sandbox every install has, and where routines' commands run
check "env list names the built-in sandbox, and that routines run in it" '"$H" env list >"$T/envs.out" 2>/dev/null; grep -qF "sandbox: sandbox (built in), workspace rw, network off" "$T/envs.out" && grep -qF "for runs nobody watches (schedules, triggers, workflows): sandbox." "$T/envs.out"'
# the gate tried against a home's own settings: nothing open with the
# starting rules, a wide line found and named, exit 1
AH="$T/audit"
check "audit finds nothing open in a new home" 'HARNESS_HOME="$AH" "$H" init >/dev/null 2>&1 </dev/null; HARNESS_HOME="$AH" "$H" audit >"$T/audit.out" 2>&1 && grep -qF "Open: none. Every tried call asks or is refused." "$T/audit.out" && grep -qF "in sandbox (no network) when nobody watches" "$T/audit.out"'
check "audit names the line that lets a command send a file out, and exits 1" 'printf "allow shell *\n" >>"$AH/rules"; printf "[default]\nenv = host\n" >"$AH/environments.ini"; L=$(grep -n "^allow shell \*" "$AH/rules" | cut -d: -f1); HARNESS_HOME="$AH" "$H" audit >"$T/audit2.out" 2>&1; [ $? -eq 1 ] && grep -qF "Open (10): these would run without asking" "$T/audit2.out" && grep -qF "while you watch: runs (rule on line $L)" "$T/audit2.out" && grep -qF "line $L: allow shell *" "$T/audit2.out"'
check "audit --json is one object with the count" 'HARNESS_HOME="$AH" "$H" audit --json 2>/dev/null | grep -q "^{\"format\":1,\"open\":10,"'
# what the audit tries beyond the main agent: a definition whose file puts
# its commands on this computer, a client's servers, the budget for routines
DH="$T/audit-more"
check "audit tries a definition where its file runs it, and lists the reads of a client" 'HARNESS_HOME="$DH" "$H" init >/dev/null 2>&1 </dev/null; printf "allow shell curl *\n" >>"$DH/rules"; mkdir -p "$DH/agents"; printf -- "---\nname: coder\ndescription: Writes code.\nenvironment: host\ntools: shell\n---\nWrite code.\n" >"$DH/agents/coder.md"; printf "\n[notes]\nurl = https://mcp.notes.example/mcp\nreads = find_*\n\n[shop]\ncommand = shop --mcp\nmoney = pay\namount = total\n" >>"$DH/mcp.ini"; printf "\n[client cc]\nservers = notes\n" >>"$DH/config.ini"; HARNESS_HOME="$DH" "$H" audit >"$T/audit-more.out" 2>&1; [ $? -eq 1 ] && grep -qF "In runs of definition coder (its file" "$T/audit-more.out" && grep -qF "nobody watching, on this computer: runs (rule on line" "$T/audit-more.out" && grep -qF "    cc: reads of notes run unasked" "$T/audit-more.out"; HARNESS_HOME="$DH" "$H" audit --all >"$T/audit-more-all.out" 2>&1; grep -qF "nobody watching: refused (money is not moved in scheduled runs)" "$T/audit-more-all.out"'
check "an old [money] section and caps in mcp.ini still load" 'printf "\n[money]\nbudget_per_day = 50\nscheduled = on\n" >>"$DH/config.ini" && printf "max_per_call = 20\nbudget_per_day = none\n" >>"$DH/mcp.ini" && HARNESS_HOME="$DH" "$H" config get memory.max_bytes | grep -qE "^[0-9]+$" && HARNESS_HOME="$DH" "$H" audit --all 2>&1 | grep -qF "Money moved through shop"'
# settings of before: an old [route] section and removed [memory] keys
# still load (the audit names the models instead); a memory item in the
# form of before is kept, and written again in the new one
RH="$T/route"
check "an old [route] section is read as private_model (its own place first: every kind of run) and hide, removed memory keys load; the audit names the models" 'HARNESS_HOME="$RH" "$H" init >/dev/null 2>&1 </dev/null; printf "\n[provider local]\napi = openai\nurl = http://127.0.0.1:11434/v1\nauth = none\n[route]\nplace = local:llama3.1:8b own context=8000\nunattended = own\nhide = Jan Kowalski\n[memory]\nauto = off\ntop_size = 20\nkeeper = local:phi3.5\n" >>"$RH/config.ini"; HARNESS_HOME="$RH" "$H" audit >"$T/route.out" 2>&1 && grep -qF "Where model calls go" "$T/route.out" && grep -qF "  private conversations; private_for: unattended, members, rooms, owner, outside: local:llama3.1:8b (private_model), and no other" "$T/route.out" && grep -qF "  kept from every other model: 1 [model] hide value" "$T/route.out" && HARNESS_HOME="$RH" "$H" config get memory.max_bytes | grep -qxF 8000'
check "a removed memory setting is refused by config set" 'HARNESS_HOME="$RH" "$H" config set memory.keeper local:phi3.5 >/dev/null 2>"$T/keeper.err"; [ $? -ne 0 ] && grep -qF "config.ini has no setting memory.keeper" "$T/keeper.err"'
check "a memory item of before is listed and written again in the new form" 'mkdir -p "$RH/memory" && printf "id: 20261101-0001\ncreated: 2026-11-01T08:00:00Z\nmentions: 2026-11-01T08:00:00Z 2026-11-20T09:30:00Z\npinned: no\nterms: kayak norway\n---\nKayak trip to the Norway fjords in July.\n" >"$RH/memory/20261101-0001.md" && HARNESS_HOME="$RH" "$H" memory list 2>/dev/null | grep -qF "20261101-0001  2026-11-20  Kayak trip to the Norway fjords in July." && grep -qxF "touched: 2026-11-20T09:30:00Z" "$RH/memory/20261101-0001.md" && ! grep -qF "mentions:" "$RH/memory/20261101-0001.md"'
# a receipt: one tool call's lines of the log, signed with this install's
# key; checked here against the log, with the key given, and after a change
RN=$(grep -n '"kind":"tool","rid":' "$HARNESS_HOME/log/actions.jsonl" | head -n 1 | cut -d: -f1)
check "receipt signs a tool call's log lines, and verify finds them in the log here" '"$H" receipt "$RN" --out "$T/receipt.json" >/dev/null 2>&1 && grep -qF "\"what\":\"harness receipt\"" "$T/receipt.json" && "$H" receipt verify "$T/receipt.json" >"$T/rv.out" 2>&1 && grep -qF "Signature: valid, checked with the key inside the receipt" "$T/rv.out" && grep -qF "It does not show whose key that is" "$T/rv.out" && grep -qF "are in the log here, and its chain is intact" "$T/rv.out" && grep -q "^OK: action $RN, " "$T/rv.out"'
check "receipt verify --key takes the key that receipt key prints, and refuses another install's" 'K=$("$H" receipt key 2>/dev/null); O=$(HARNESS_HOME="$AH" "$H" receipt key 2>/dev/null); [ ${#K} -eq 64 ] && [ ${#O} -eq 64 ] && [ "$O" != "$K" ] && "$H" receipt verify "$T/receipt.json" --key "$K" 2>/dev/null | grep -qF "checked with the key you gave" && { "$H" receipt verify "$T/receipt.json" --key "$O" >"$T/rv2.out" 2>&1; [ $? -eq 1 ]; } && grep -qF "names another key" "$T/rv2.out"'
check "a changed receipt fails, and another install says it has no log to compare with" 'sed "s/\"principal\":\"[^\"]*\"/\"principal\":\"someone\"/" "$T/receipt.json" >"$T/receipt2.json"; "$H" receipt verify "$T/receipt2.json" >"$T/rv3.out" 2>&1; [ $? -eq 1 ] && grep -qF "Fields: FAILED" "$T/rv3.out" && HARNESS_HOME="$AH" "$H" receipt verify "$T/receipt.json" 2>/dev/null | grep -qF "Log: not checked: another key than this install"'
check "receipt refuses a line that is no tool call; the key file is for the owner only" '"$H" receipt 1 >"$T/r1.out" 2>&1; [ $? -eq 1 ] && grep -qF "A receipt is for a tool call" "$T/r1.out" && { [ $windows = 1 ] || [ "$(ls -l "$HARNESS_HOME/state/receipt-key" | cut -c1-10)" = "-rw-------" ]; }'
# the tester kit: doctor's lines and the report (each makes one short model request)
reply "$(text_reply 'ok')"
check "doctor says each piece in a line, and what to do where one doesn't work" '"$H" doctor >"$T/doctor.out" 2>&1; grep -qF "Bot: @harness_test_bot answers; you are paired" "$T/doctor.out" && grep -qF "Model: claude-sonnet at omnigate answers" "$T/doctor.out" && grep -qF "harness run: not running. Start it: harness run" "$T/doctor.out" && ! grep -qE "^(Home|Car): " "$T/doctor.out"'
reply "$(text_reply 'ok')"
check "doctor says how many hostile calls the rules here let through" 'grep -qE "^Your rules: (nothing open: each of [0-9]+ hostile calls|[0-9]+ of [0-9]+ hostile calls tried against your settings would run without asking)" "$T/doctor.out"'
check "doctor says where routines run their commands" 'grep -q "Routines. commands: " "$T/doctor.out"'
check "doctor says what the download tool has" 'grep -qF "Media: yt-dlp at $F" "$T/doctor.out" && grep -qF "Photo posts: gallery-dl at $F" "$T/doctor.out"'
check "doctor says this computer's voice is off until it is turned on" 'grep -qF "Voice here: off. To say lines on this computer: [voice] here = on in config.ini" "$T/doctor.out"'
check "report writes one file, every stored secret masked" '(cd "$T" && "$H" report >"$T/report.out" 2>&1) && R=$(sed -n "s/^Wrote \(.*[.]txt\) (.*/\1/p" "$T/report.out") && [ -f "$R" ] && grep -qF "== harness doctor ==" "$R" && grep -qF "== the log" "$R" && ! grep -qE "og-smoke-key-123|telegram-smoke-token|brave-smoke-key|smoke-login-pass" "$R" && grep -qF "harness/docs/trying-it.md (Sending a report) or CONTRIBUTING.md" "$T/report.out" && ! grep -qF "TESTERS.md" "$T/report.out"'

# servers at a url (the stand-in's): one with a token, one with a sign-in
printf 'mcp-smoke-token-1\n' >"$S/mcp-token"
printf 'mcp-smoke-token-1\n' | "$H" secret add webtok --stdin 2>/dev/null
cp "$HARNESS_HOME/mcp.ini" "$T/mcp.ini.saved"
printf '[fake]\ncommand = "%s" --mcp\n[web]\nurl = %s/mcp/token\ntoken = webtok\n[cloud]\nurl = %s/mcp/signin\nlogin = oauth\n' "$F" "$URL" "$URL" >"$HARNESS_HOME/mcp.ini"
check "mcp list names each server's kind and its tools" '"$H" mcp list >"$T/mcp-list.out" 2>&1 && grep -qxF "fake (program): 3 tools" "$T/mcp-list.out" && grep -qxF "web (token webtok, stored): 3 tools" "$T/mcp-list.out" && grep -qxF "  web/echo  Echo text back." "$T/mcp-list.out" && grep -qxF "cloud (sign-in, not signed in): harness mcp login cloud" "$T/mcp-list.out"'
# the owner opens the printed link (harness-fake plays the browser)
"$H" mcp login cloud >"$T/login.out" 2>&1 &
LPID=$!
wait_for "$T/login.out" "/auth/authorize?" 10
LINK=$(grep -o 'http://127\.0\.0\.1:[0-9]*/auth/authorize?[^ ]*' "$T/login.out" | head -n 1)
"$F" --browse "$LINK" >"$T/browse.out" 2>&1
wait_for "$T/login.out" "Signed in to cloud." 10
kill "$LPID" 2>/dev/null
wait "$LPID" 2>/dev/null
check "mcp login prints a link and keeps the tokens in the store" 'grep -qF "No browser here? Forward the port first" "$T/login.out" && grep -qF "Signed in to cloud." "$T/login.out" && grep -qF "Signed in to cloud." "$T/browse.out" && grep -qF "fake-access-" "$HARNESS_STORE/mcp-cloud"'
check "the tokens are in no file of the data folder and never said" '! grep -rqF "fake-access-" "$HARNESS_HOME" && ! grep -qE "fake-(access|refresh)-" "$T/login.out"'
check "mcp list says the server is signed in, with its tools" '"$H" mcp list 2>&1 | grep -qxF "cloud (sign-in, signed in): 3 tools"'
check "mcp logout forgets the tokens" '"$H" mcp logout cloud | grep -qxF "Signed out of cloud." && [ ! -e "$HARNESS_STORE/mcp-cloud" ] && "$H" mcp logout cloud | grep -qxF "cloud was not signed in."'
# connectors: harness's directory, a service set up and signed in to in one step
check "connect lists the directory" '"$H" connect >"$T/connect.out" 2>&1 && grep -q "^notion  *Notion: Pages and databases in your Notion workspace[.]$" "$T/connect.out" && grep -q "^github  *GitHub: " "$T/connect.out" && grep -qF "harness connect NAME sets one up and signs in" "$T/connect.out"'
check "connect refuses a name the directory lacks, and mcp.ini is as it was" 'cp "$HARNESS_HOME/mcp.ini" "$T/mcp.before" && ! "$H" connect nosuch 2>"$T/err" && grep -qF "nosuch is not in harness" "$T/err" && cmp -s "$HARNESS_HOME/mcp.ini" "$T/mcp.before"'
check "connect sets up a service that needs no sign-in, its reads named" '"$H" connect deepwiki >"$T/c1.out" 2>&1 && grep -qF "DeepWiki is in mcp.ini ([deepwiki], https://mcp.deepwiki.com/mcp)." "$T/c1.out" && grep -qxF "[deepwiki]" "$HARNESS_HOME/mcp.ini" && grep -qxF "reads = hints" "$HARNESS_HOME/mcp.ini" && grep -qxF "[fake]" "$HARNESS_HOME/mcp.ini" && "$H" connect | grep -q "^deepwiki .* \[connected\]$"'
check "connect refuses a server mcp.ini has already" '! "$H" connect deepwiki 2>"$T/err" && grep -qF "deepwiki is in mcp.ini already" "$T/err"'
check "connect github says the one command that stores its token" '"$H" connect github >"$T/c2.out" 2>&1 && grep -qF "harness secret add github" "$T/c2.out" && grep -qxF "token = github" "$HARNESS_HOME/mcp.ini"'
printf 'gh-smoke-token-1\n' | "$H" secret add github --stdin >/dev/null 2>&1
check "disconnect takes a server out, and keeps a token the owner stored" '"$H" disconnect github >"$T/d1.out" 2>&1 && grep -qF "The token stored as github stays" "$T/d1.out" && ! grep -qF "[github]" "$HARNESS_HOME/mcp.ini" && ! grep -qF "harness connect github" "$HARNESS_HOME/mcp.ini" && grep -qxF "[deepwiki]" "$HARNESS_HOME/mcp.ini" && [ -e "$HARNESS_STORE/github" ]'
# (the tests reach no service on the internet: deepwiki goes before mcp list)
"$H" disconnect deepwiki >/dev/null 2>&1
# a service by its address, signed in at once (harness-fake plays the browser)
"$H" connect cloud2 --url "$URL/mcp/signin" >"$T/c3.out" 2>&1 &
LPID=$!
wait_for "$T/c3.out" "/auth/authorize?" 10
LINK=$(grep -o 'http://127\.0\.0\.1:[0-9]*/auth/authorize?[^ ]*' "$T/c3.out" | head -n 1)
"$F" --browse "$LINK" >"$T/browse2.out" 2>&1
wait_for "$T/c3.out" "A running harness takes it at /reload." 10
kill "$LPID" 2>/dev/null
wait "$LPID" 2>/dev/null
check "connect NAME --url sets a service up and signs in in one step" 'grep -qF "Signed in to cloud2." "$T/c3.out" && grep -qF "Each of its tools asks before it runs" "$T/c3.out" && grep -qxF "login = oauth" "$HARNESS_HOME/mcp.ini" && grep -qF "fake-access-" "$HARNESS_STORE/mcp-cloud2" && "$H" mcp list 2>&1 | grep -qxF "cloud2 (sign-in, signed in): 3 tools"'
printf '\n[readsome]\ncommand = "%s" --mcp\nreads = hints\n' "$F" >>"$HARNESS_HOME/mcp.ini"
check "mcp list marks the tools that count as reads" '"$H" mcp list >"$T/mcp-reads.out" 2>&1 && grep -qxF "  readsome/echo (read)  Echo text back." "$T/mcp-reads.out" && grep -qxF "  readsome/fail  Always fails." "$T/mcp-reads.out" && grep -qxF "  cloud2/echo  Echo text back." "$T/mcp-reads.out"'
check "disconnect forgets the sign-in too" '"$H" disconnect cloud2 >"$T/d2.out" 2>&1 && grep -qxF "cloud2 is out of mcp.ini and its sign-in is forgotten." "$T/d2.out" && [ ! -e "$HARNESS_STORE/mcp-cloud2" ] && ! grep -qF "[cloud2]" "$HARNESS_HOME/mcp.ini" && ! "$H" disconnect cloud2 2>/dev/null'
# mcp add and mcp import: a program's section, and no secret ever written
check "mcp add writes a program's section" '"$H" mcp add added -- "$F" --mcp >"$T/a1.out" 2>&1 && grep -qxF "[added]" "$HARNESS_HOME/mcp.ini" && grep -qF "added is in mcp.ini" "$T/a1.out" && "$H" mcp list 2>&1 | grep -qxF "added (program): 3 tools"'
check "mcp add refuses a value like a secret, and mcp.ini is as it was" 'cp "$HARNESS_HOME/mcp.ini" "$T/mcp.before" && ! "$H" mcp add leaky --env API_TOKEN=ghp_abcdefghijklmnopqrstuvwxyz0123 -- "$F" --mcp 2>"$T/err" && grep -qF "harness secret add leaky-api_token" "$T/err" && cmp -s "$HARNESS_HOME/mcp.ini" "$T/mcp.before"'
printf '{"mcpServers":{"Added":{"command":"x"},"Docs Server":{"command":"npx","args":["-y","docs-mcp"],"env":{"DOCS_TOKEN":"${DOCS_TOKEN}","LOG":"info"}},"remote":{"type":"http","url":"https://mcp.example.com/mcp","headers":{"Authorization":"Bearer sk-abcdefghijklmnopqrstuvwxyz"}}}}' >"$T/servers.json"
check "mcp import writes each server and names the secrets to store, writing none" '"$H" mcp import "$T/servers.json" >"$T/i1.out" 2>&1 && grep -qF "Added (as added): skipped: mcp.ini has added already" "$T/i1.out" && grep -qxF "[docs-server]" "$HARNESS_HOME/mcp.ini" && grep -qxF "secret = DOCS_TOKEN:docs_token" "$HARNESS_HOME/mcp.ini" && grep -qxF "env = LOG=info" "$HARNESS_HOME/mcp.ini" && grep -qxF "token = remote-token" "$HARNESS_HOME/mcp.ini" && grep -qF "harness secret add docs_token" "$T/i1.out" && grep -qF "harness secret add remote-token" "$T/i1.out" && ! grep -qF "sk-abc" "$HARNESS_HOME/mcp.ini"'
check "mcp import --replace puts a server in the place of the one of its name" '"$H" mcp import "$T/servers.json" --replace >"$T/i2.out" 2>&1 && grep -qF "Added (as added): replaced in mcp.ini" "$T/i2.out" && [ "$(grep -cxF "[added]" "$HARNESS_HOME/mcp.ini")" = 1 ] && grep -qxF "command = x" "$HARNESS_HOME/mcp.ini"'
for s in added docs-server remote; do "$H" disconnect "$s" >/dev/null 2>&1; done
# Google's way: no registration, a client of the owner's own
check "connect gmail without a client says how to make one, and writes nothing" 'cp "$HARNESS_HOME/mcp.ini" "$T/mcp.before" && ! "$H" connect gmail >"$T/g1.out" 2>&1 && grep -qF "Gmail signs in with a client of your own" "$T/g1.out" && grep -qF "harness secret add google-client" "$T/g1.out" && grep -qF "harness connect gmail --client-id ID" "$T/g1.out" && grep -qF "Nothing was written to mcp.ini." "$T/g1.out" && cmp -s "$HARNESS_HOME/mcp.ini" "$T/mcp.before"'
check "connect refuses a client of yours for a service that registers harness" '! "$H" connect notion --client-id c1 2>"$T/err" && grep -qF "notion registers harness by itself" "$T/err" && cmp -s "$HARNESS_HOME/mcp.ini" "$T/mcp.before"'
check "connect zoom without a client says its kind needs no secret, and writes nothing" '! "$H" connect zoom >"$T/z1.out" 2>&1 && grep -qF "Zoom signs in with a client of your own" "$T/z1.out" && grep -qF "http://127.0.0.1:47615/callback" "$T/z1.out" && grep -qF "harness connect zoom --client-id ID" "$T/z1.out" && ! grep -qF "secret add" "$T/z1.out" && cmp -s "$HARNESS_HOME/mcp.ini" "$T/mcp.before"'
# as Google's servers do (harness-fake's signin-open): initialize answered
# without a sign-in, the client's secret proved at the token endpoint
printf 'fake-client-secret\n' | "$H" secret add cloudclient --stdin >/dev/null 2>&1
printf '\n[cloud3]\nurl = %s/mcp/signin-open\nlogin = oauth\nclient_id = secret-client\nclient_secret = cloudclient\nsign_in_params = access_type=offline&prompt=consent\n' "$URL" >>"$HARNESS_HOME/mcp.ini"
"$H" mcp login cloud3 >"$T/c4.out" 2>&1 &
LPID=$!
wait_for "$T/c4.out" "/auth/authorize?" 10
LINK=$(grep -o 'http://127\.0\.0\.1:[0-9]*/auth/authorize?[^ ]*' "$T/c4.out" | head -n 1)
"$F" --browse "$LINK" >"$T/browse3.out" 2>&1
wait_for "$T/c4.out" "Signed in to cloud3." 10
kill "$LPID" 2>/dev/null
wait "$LPID" 2>/dev/null
check "a client of the owner's signs in with its stored secret, which is never said" 'grep -qF "Signed in to cloud3." "$T/c4.out" && grep -qF "access_type=offline&prompt=consent" "$T/c4.out" && ! grep -qF "fake-client-secret" "$T/c4.out" && ! grep -rqF "fake-client-secret" "$HARNESS_HOME" && "$H" mcp list 2>&1 | grep -qxF "cloud3 (sign-in, signed in): 3 tools"'
check "disconnect keeps the client's secret for the others" '"$H" disconnect cloud3 >"$T/d3.out" 2>&1 && grep -qF "stored as cloudclient, stays" "$T/d3.out" && [ -e "$HARNESS_STORE/cloudclient" ] && [ ! -e "$HARNESS_STORE/mcp-cloud3" ]'
# the work morning (examples/morning) against the stand-in MCP server
# playing Slack, Jira and GitHub: the reads, a digest to review, the
# replies posted once approved
EX=$(cd "$(dirname "$0")/../examples/morning" && pwd)
printf '[fake]\ncommand = "%s" --mcp\n[slack]\ncommand = "%s" --mcp --slack\n[jira]\ncommand = "%s" --mcp --jira\n[github]\ncommand = "%s" --mcp --github\n' "$F" "$F" "$F" "$F" >"$HARNESS_HOME/mcp.ini"
cp "$EX/workflows/morning.wf" "$HARNESS_HOME/workflows/morning.wf"
chmod 600 "$HARNESS_HOME/workflows/morning.wf"
cat "$EX/rules" >>"$HARNESS_HOME/rules"
# its schedule on another weekday than today: this check starts it by hand
tomorrow=$(echo "mon tue wed thu fri sat sun" | cut -d' ' -f$(($(date +%u) % 7 + 1)))
sed "s/^days = .*/days = $tomorrow/" "$EX/triggers.ini" >>"$HARNESS_HOME/triggers.ini"
check "the work morning's file reads" '"$H" workflow check "$HARNESS_HOME/workflows/morning.wf" >"$T/morning-check.out" 2>&1 && grep -qF "Workflow morning: Weekday mornings" "$T/morning-check.out"'
mn=$((mn + 1))
m_triage=$mn
cat >"$S/model/$(printf %03d $mn).json" <<'EOF'
{"content":[{"type":"text","text":"{\"digest\": \"Today: Maria needs the release notes reviewed before 11 (#release). APP-142, checkout fails on Safari, is yours and High. The Windows CI pull request on zigworks (#31) waits for your review.\", \"replies\": [{\"where\": \"slack\", \"channel\": \"#release\", \"thread_ts\": \"1732350000.000100\", \"text\": \"On it, before 11.\"}, {\"where\": \"github\", \"owner\": \"legatia\", \"repo\": \"zigworks\", \"issue\": 31, \"text\": \"Looking at it this morning.\"}], \"replies_text\": \"#release (Maria): On it, before 11.\\nzigworks #31: Looking at it this morning.\"}"}],"stop_reason":"end_turn"}
EOF
reply "$(call_reply tu_p1 slack__post_message '{"channel":"#release","thread_ts":"1732350000.000100","text":"On it, before 11."}')"
reply "$(call_reply tu_p2 github__add_issue_comment '{"owner":"legatia","repo":"zigworks","issue_number":31,"body":"Looking at it this morning."}')"
reply "$(text_reply '#release: in the thread of Maria. zigworks #31: commented.')"
"$H" run >"$T/run5.out" 2>&1 &
RPID=$!
wait_for "$T/run5.out" "running on" 15
before=$(asked)
say "/workflow start morning"
check "the work morning reads Slack, Jira and GitHub, and its digest comes to review" 'wait_asked $((before + 1)) && last_question | grep -qF "Draft to review" && last_question | grep -qF "Maria needs the release notes reviewed before 11" && grep -qF "review the release notes before 11" "$(req $m_triage)" && grep -qF "APP-142" "$(req $m_triage)" && grep -qF "Add Windows CI" "$(req $m_triage)" && grep -qF "Data (from outside" "$(req $m_triage)"'
press use
check "the digest kept is posted; the replies are asked about in plain lines" 'wait_asked $((before + 2)) && last_question | grep -qF "Post these replies?" && last_question | grep -qF "#release (Maria): On it, before 11." && grep -qF "Today: Maria needs" "$OUT"'
press approve
check "approved, the replies are posted where they belong" 'wait_for "$OUT" "Replies posted:" 15 && grep -qF "On it, before 11." "$HARNESS_HOME/state/mcp/slack/posted.jsonl" && grep -qF "Looking at it this morning." "$HARNESS_HOME/state/mcp/github/posted.jsonl"'
check "its reads asked nothing; its posts came after the approval alone" '[ "$(asked)" = $((before + 2)) ] && ! grep -qF "\"tool\":\"slack__post_message\"" "$(req $m_triage)"'
kill "$RPID" 2>/dev/null
wait "$RPID" 2>/dev/null
RPID=""
cp "$T/mcp.ini.saved" "$HARNESS_HOME/mcp.ini"

# a change in the home, pushed by homemcp, fires a trigger: homemcp and
# homemcp-sim from HOMEMCP_BIN, or built next to harness (zig build in
# ../homemcp); skipped without them
# (pwd -W as above: paths homemcp, a Windows program there, can open)
# (two steps: macOS's sh, bash 3.2, ends ${...:-...} at a } inside $(...))
HM=${HOMEMCP_BIN:-}
[ -n "$HM" ] || HM=$(cd "$(dirname "$0")/../../homemcp/zig-out/bin" 2>/dev/null && { pwd -W 2>/dev/null || pwd; })
TW=$(cd "$T" && { pwd -W 2>/dev/null || pwd; })
if [ -n "$HM" ] && [ -x "$HM/homemcp" ] && [ -x "$HM/homemcp-sim" ]; then
	"$HM/homemcp-sim" ha 0 smoke-ha-token >"$T/hasim.out" 2>&1 &
	SPID=$!
	wait_for "$T/hasim.out" "127.0.0.1:" 5
	HAPORT=$(sed -n 's/.*127[.]0[.]0[.]1:\([0-9]*\).*/\1/p' "$T/hasim.out")
	printf '[home]\nhub = homeassistant\nurl = http://127.0.0.1:%s\n[device back_door]\nid = binary_sensor.back_door\nkind = sensor\nroom = Kitchen\n' "$HAPORT" >"$T/home.ini"
	printf 'smoke-ha-token\n' | "$H" secret add homeassistant --stdin 2>/dev/null
	printf '[home]\ncommand = "%s" "%s"\nsecret = HA_TOKEN:homeassistant\n' "$HM/homemcp" "$TW/home.ini" >>"$HARNESS_HOME/mcp.ini"
	printf '\n[door]\nmcp = home resource home://device/back_door\nmatch = text has "to":"open"\nsay = The back door: {text}\n' >>"$HARNESS_HOME/triggers.ini"
	"$H" run >"$T/run4.out" 2>&1 &
	RPID=$!
	wait_for "$T/run4.out" "running on" 15
	check "harness subscribes to homemcp's back door" 'wait_for "$HARNESS_HOME/log/actions.jsonl" "\"event\":\"subscribed\",\"server\":\"home\",\"uri\":\"home://device/back_door\"" 10'
	# its first poll only marks what is there
	wait_for "$HARNESS_HOME/state/triggers/door/state" "\"polled\":true" 15
	"$HM/homemcp-sim" poke ha "$HAPORT" smoke-ha-token binary_sensor.back_door '{"contact":false}'
	# an MCP resource is polled every 15 minutes: a line within seconds was pushed
	check "the back door opening, pushed by homemcp, fires the trigger" 'wait_for "$OUT" "[door] The back door: " 15 && grep -qF "\\\"from\\\":\\\"closed\\\",\\\"to\\\":\\\"open\\\"" "$OUT"'
	kill "$RPID" 2>/dev/null
	wait "$RPID" 2>/dev/null
	RPID=""
	kill "$SPID" 2>/dev/null
	SPID=""
else
	echo "# homemcp isn't built next to harness (or HOMEMCP_BIN): the home event check is skipped"
fi

# a home butler: init asks (here --butler says yes) and turns quiet hours on
BH="$T/butler"
check "init --butler turns quiet hours on and names /setup" 'HARNESS_HOME="$BH" "$H" init --butler >"$T/binit.out" 2>&1 && grep -qE "^quiet = 22:00-07:00 " "$BH/config.ini" && grep -qF "In the chat: /setup home" "$T/binit.out" && grep -qF "harness secret add ha " "$T/binit.out" && grep -qF "personality: alfie" "$BH/persona.md" && grep -qF "name: errands" "$BH/skills/errands/SKILL.md"'

# the butler, set up in chat against homemcp-sim and carcloud-sim: /setup
# home through homemcp discover, every routine turned on and run against
# the stand-ins' devices, /setup car and its routine. homemcp and carcloud
# from HOMEMCP_BIN and CARCLOUD_BIN, or built next to harness; skipped
# without them
CC=${CARCLOUD_BIN:-$(cd "$(dirname "$0")/../../carcloud/zig-out/bin" 2>/dev/null && pwd)}
# wait_asked_long N: as wait_asked, for up to 30 s
wait_asked_long() {
	i=0
	while [ $i -lt 300 ]; do
		[ "$(asked)" -ge "$1" ] && return 0
		sleep 0.1
		i=$((i + 1))
	done
	return 1
}
if [ -n "$HM" ] && [ -x "$HM/homemcp" ] && [ -x "$HM/homemcp-sim" ] && [ -n "$CC" ] && [ -x "$CC/carcloud" ] && [ -x "$CC/carcloud-sim" ]; then
	"$HM/homemcp-sim" ha 0 smoke-ha-token-1 >"$T/bhsim.out" 2>&1 &
	SPID=$!
	wait_for "$T/bhsim.out" "127.0.0.1:" 5
	BPORT=$(sed -n 's/.*127[.]0[.]0[.]1:\([0-9]*\).*/\1/p' "$T/bhsim.out")
	"$CC/carcloud-sim" 0 smoke-car-secret-1 >"$T/ccsim.out" 2>&1 &
	CPID=$!
	wait_for "$T/ccsim.out" "127.0.0.1:" 5
	CPORT=$(sed -n 's/.*127[.]0[.]0[.]1:\([0-9]*\).*/\1/p' "$T/ccsim.out")
	# its clock 03:00 and quiet hours 05:00-06:00: no routine's time
	# comes while this runs (goodnight 04:45, the car 03:30, the morning
	# 06:00), and nothing a trigger starts goes without a sound
	hh=$(date -u +%H)
	mm=$(date -u +%M)
	now_min=$((${hh#0} * 60 + ${mm#0}))
	off=$(((180 - now_min + 1440) % 1440))
	[ $off -gt 840 ] && off=$((off - 1440))
	sign=+
	[ $off -lt 0 ] && sign=- && off=$((-off))
	UTC_OFF=$(printf '%s%02d:%02d' "$sign" $((off / 60)) $((off % 60)))
	cat >"$BH/config.ini" <<EOF
[model]
url = $URL
[search]
url = $URL
[chat]
api = $URL
utc_offset = $UTC_OFF
[butler]
quiet = 05:00-06:00
homemcp = $HM/homemcp
carcloud = $CC/carcloud
escalate = 10m anna
EOF
	chmod 600 "$BH/config.ini"
	printf 'smoke-ha-token-1\n' | "$H" secret add ha --stdin 2>/dev/null
	printf 'smoke-car-secret-1\n' | "$H" secret add smartcar --stdin 2>/dev/null
	HARNESS_HOME="$BH" "$H" run >"$T/brun.out" 2>&1 &
	RPID=$!
	wait_for "$T/brun.out" "running on" 15
	BCODE=$(HARNESS_HOME="$BH" "$H" pair | sed -n 's|^/pair ||p')
	say "/pair $BCODE"
	check "a butler, paired, hears what comes next" 'wait_for "$OUT" "Next: /setup home connects your home."'
	say "/setup home http://127.0.0.1:$BPORT"
	check "/setup home reads the home through homemcp discover and shows the file first" 'wait_for "$OUT" "home.ini, as Looks right writes it:" 20 && wait_for "$OUT" "I found 18 devices in 5 rooms, and 2 people." 20 && wait_for "$OUT" "I won'"'"'t touch the front door camera or the kitchen smoke alarm." 5 && [ ! -e "$BH/home.ini" ]'
	n0=$(asked)
	press yes
	check "Looks right writes the home, starts homemcp and offers the routines" 'wait_for "$OUT" "The home is connected: 18 devices." 30 && [ -f "$BH/home.ini" ] && grep -qF "secret = HA_TOKEN:ha" "$BH/mcp.ini" && wait_asked_long $((n0 + 1)) && last_question | grep -qF "Goodnight: when you say goodnight"'
	# every routine turned on, as each is offered (the leak's fallback too)
	for r in goodnight leaving arriving morning-home leak leak-fallback smoke door-open doorbell away; do
		n0=$(asked)
		press on
		wait_asked_long $((n0 + 1))
	done
	# then the evening message, the butler's manner and topics: Not now
	# (Keep everything in main) writes nothing
	for r in evening manner topics; do
		n0=$(asked)
		press later
		[ "$r" = topics ] || wait_asked_long $((n0 + 1))
	done
	check "every routine the home has what for is on" 'wait_for "$OUT" "That'"'"'s all the routines: 9 on." 30 && [ ! -e "$BH/workflows/evening.wf" ] && [ ! -e "$BH/agents/butler.md" ] && [ -f "$BH/workflows/leak.wf" ] && grep -qF "[doorbell-front_door_bell]" "$BH/triggers.ini" && grep -qF "[away-back_door]" "$BH/triggers.ini" && grep -qF "[harness:away]" "$BH/rules" && grep -qF "fallback 5m" "$BH/workflows/leak.wf" && grep -qF "[leak-sink_leak]" "$BH/triggers.ini" && grep -qF "[smoke-kitchen_smoke_alarm]" "$BH/triggers.ini" && grep -qF "speakers = all" "$BH/triggers.ini" && grep -qF "[door-back_door]" "$BH/triggers.ini" && grep -qF "[workflow:arriving/heat]" "$BH/rules"'
	# the triggers' first polls only mark what is there
	for tr in leak-sink_leak smoke-kitchen_smoke_alarm door-back_door everyone-left first-home doorbell-front_door_bell doorbell-away-front_door_bell away-back_door away-hall_motion; do
		wait_for "$BH/state/triggers/$tr/state" "\"polled\":true" 20
	done
	# goodnight: the lights and the heating as asked, then one tap to lock
	"$HM/homemcp-sim" poke ha "$BPORT" smoke-ha-token-1 lock.front_door '{"locked": false}'
	reply "$(call_reply tu_g1 home__home_set '{"device":"living_room_light","action":"off"}')"
	reply "$(call_reply tu_g2 home__home_set '{"device":"hall_thermostat","action":"temperature","value":"18"}')"
	reply "$(text_reply 'Lights are off and the heating is at 18 C.')"
	n0=$(asked)
	say "goodnight"
	check "goodnight switches what it may, then asks once before the lock" 'wait_asked_long $((n0 + 1)) && last_question | grep -qF "The front door is unlocked." && grep -qF "Lights are off and the heating is at 18 C." "$OUT" && grep -qF "set to 18" "$(req)"'
	press approve
	check "one tap locks the front door, read back from the hub" 'wait_for "$OUT" "\"text\":\"Front door locked. Good night.\"" 20 && HA_TOKEN=smoke-ha-token-1 "$HM/homemcp" check "$BH/home.ini" >"$T/bcheck1.out" 2>&1; grep -F "front_door (" "$T/bcheck1.out" | grep -qF "): locked;"'
	# a leak, pushed by homemcp: one question with the valve's own button
	n0=$(asked)
	"$HM/homemcp-sim" poke ha "$BPORT" smoke-ha-token-1 binary_sensor.sink_leak '{"leak": true}'
	check "a leak asks with one tap to close the water main" 'wait_asked_long $((n0 + 1)) && last_question | grep -qF "Water leak: Sink leak, Kitchen." && last_question | grep -qF "\"text\":\"Close the water main\""'
	press approve
	check "one tap closes the water main, as it reports" 'wait_for "$OUT" "\"text\":\"Water main closed (it reports closed).\"" 20 && HA_TOKEN=smoke-ha-token-1 "$HM/homemcp" check "$BH/home.ini" >"$T/bcheck2.out" 2>&1; grep -F "water_main (" "$T/bcheck2.out" | grep -qF "): closed;"'
	# the smoke alarm goes off: said at once, with one tap to say you're on it
	n0=$(asked)
	"$HM/homemcp-sim" poke ha "$BPORT" smoke-ha-token-1 binary_sensor.kitchen_smoke '{"smoke": true}'
	check "a smoke alarm going off is said at once, with I'm on it" 'wait_asked_long $((n0 + 1)) && last_question | grep -qF "Smoke alarm: Kitchen smoke alarm, Kitchen." && last_question | grep -qF "\"text\":\"I'"'"'m on it\""'
	press onit
	check "I'm on it: nothing is due for it any more, and nothing acted on the alarm" 'wait_for "$BH/log/actions.jsonl" "\"by\":\"owner\",\"via\":\"button\"" 20 && ! grep -F "kitchen_smoke_alarm" "$BH/log/actions.jsonl" | grep -qF "\"tool\":\"home__home_"'
	# a door opened: its routine waits 10 minutes before it looks again
	"$HM/homemcp-sim" poke ha "$BPORT" smoke-ha-token-1 binary_sensor.back_door '{"contact": false}'
	check "a door left open starts its routine, waiting 10 minutes" 'wait_for "$BH/state/workflows/door-open/1/state" "\"kind\":\"timer\"" 20'
	# everyone out: what is open or on, and one tap to turn the heating down
	reply "$(text_reply '{\"line\": \"The back door is open and the heating is at 18 C.\", \"warm\": true}')"
	n0=$(asked)
	"$HM/homemcp-sim" poke ha "$BPORT" smoke-ha-token-1 person.anna '{"home": false}'
	check "the last one out: one question for the heating" 'wait_asked_long $((n0 + 1)) && last_question | grep -qF "out. The back door is open and the heating is at 18 C." && last_question | grep -qF "Heating to 17"'
	press approve
	check "one tap turns the heating down" 'wait_for "$OUT" "\"text\":\"Heating is set to 17 °C.\"" 20 && HA_TOKEN=smoke-ha-token-1 "$HM/homemcp" check "$BH/home.ini" >"$T/bcheck3.out" 2>&1; grep -F "hall_thermostat (" "$T/bcheck3.out" | grep -qF "set to 17 °C"'
	"$HM/homemcp-sim" poke ha "$BPORT" smoke-ha-token-1 person.anna '{"home": true}'
	check "the first one back: the heating back up, in a line" 'wait_for "$OUT" "anna is home. The heating is set to 21 °C." 20'
	# the doorbell, someone home: a line at once (no lock that unlocks: no question)
	"$HM/homemcp-sim" poke ha "$BPORT" smoke-ha-token-1 event.front_door_bell '{"ring": true}'
	check "a ring at the door, pushed by homemcp, is said at once" 'wait_for "$OUT" "\"text\":\"Someone'"'"'s at the front door.\"" 20'
	# away mode by hand: one line and one question for the heating
	n0=$(asked)
	say "/away on"
	check "/away on says so in one message, asking once for the heating" 'wait_asked_long $((n0 + 1)) && last_question | grep -qF "Away mode is on. Doors, windows and movement come to you at once, and the living room light and the bedroom lamp go on and off in the evening. Heating to 17 °C while you" && grep -qF "\"on\":true" "$BH/state/away"'
	press deny
	# away: the back door and the doorbell are urgent and plain
	"$HM/homemcp-sim" poke ha "$BPORT" smoke-ha-token-1 binary_sensor.back_door '{"contact": true}'
	"$HM/homemcp-sim" poke ha "$BPORT" smoke-ha-token-1 binary_sensor.back_door '{"contact": false}'
	check "while away, the back door opening comes at once" 'wait_for "$OUT" "\"text\":\"The back door opened while you" 20'
	"$HM/homemcp-sim" poke ha "$BPORT" smoke-ha-token-1 event.front_door_bell '{"ring": true}'
	check "while away, a ring comes at once, with no unlock" 'wait_for "$OUT" "\"text\":\"Someone'"'"'s at the front door while you" 20 && ! grep -qF "Unlock" "$OUT" && grep -qF "the front door bell rang" "$BH/state/away"'
	say "/away off"
	check "/away off ends it" 'wait_for "$OUT" "\"text\":\"Away mode is off.\"" 20 && grep -qF "\"on\":false" "$BH/state/away"'
	# the morning summary reads the house
	reply "$(call_reply tu_m1 home__home_state '{}')"
	reply "$(text_reply 'The back door is open; the heating is at 21 C.')"
	say "/workflow start morning-home"
	check "the morning summary reads the house and says it in a line" 'wait_for "$OUT" "The back door is open; the heating is at 21 C." 20 && grep -qF "living_room_light" "$(req)"'
	# the car: /setup car against Smartcar's stand-in, then its routine
	n0=$(asked)
	say "/setup car sim-client 0c5f52b4-6a39-4a66-b2bd-6fdc1a5c8b11 5a2b7c1e-sim-user http://127.0.0.1:$CPORT"
	check "/setup car shows car.ini, then the car in a line" 'wait_for "$OUT" "car.ini, as Looks right writes it:" 30 && wait_asked_long $((n0 + 1)) && last_question | grep -qF "The car answers: battery 64 %, range 294 km, plugged in, not charging, charge limit 80 %" && [ ! -e "$BH/car.ini" ]'
	n0=$(asked)
	press yes
	check "Looks right connects the car and offers its routine" 'wait_for "$OUT" "The car is connected." 30 && wait_asked_long $((n0 + 1)) && last_question | grep -qF "Car for tomorrow: at 03:30" && grep -qF "allow = charge_start, charge_stop, charge_limit" "$BH/car.ini"'
	press on
	check "the car's routine is on" 'wait_for "$OUT" "Car for tomorrow is on, at 03:30." 20'
	reply "$(text_reply '{\"line\": \"Car 64 %, 294 km, plugged in.\", \"low\": true, \"plugged\": true, \"charging\": false}')"
	n0=$(asked)
	say "/workflow start car-tomorrow"
	check "the car for tomorrow reads the car and asks to start charging" 'wait_asked_long $((n0 + 1)) && last_question | grep -qF "Car 64 %, 294 km, plugged in." && last_question | grep -qF "Start charging" && grep -qF "battery: 64%" "$(req)"'
	press approve
	check "one tap starts charging, confirmed by the car" 'wait_for "$OUT" "\"text\":\"Charging started.\"" 30 && SMARTCAR_CLIENT_SECRET=smoke-car-secret-1 "$CC/carcloud" check "$BH/car.ini" >"$T/bcheck4.out" 2>&1; grep -qx "charging: yes" "$T/bcheck4.out"'
	check "no stored secret of the butler's in its log" '! grep -qE "smoke-ha-token-1|smoke-car-secret-1" "$BH/log/actions.jsonl"'
	kill "$RPID" 2>/dev/null
	wait "$RPID" 2>/dev/null
	RPID=""
	kill "$SPID" "$CPID" 2>/dev/null
	SPID=""
	CPID=""
else
	echo "# homemcp or carcloud isn't built next to harness (or HOMEMCP_BIN, CARCLOUD_BIN): the butler's setup and routines against their stand-ins are skipped"
fi

# the diary: /setup calendar against calmcp-sim through calmcp, then a
# change the owner asks for, asked once and made, read back. calmcp from
# CALMCP_BIN, or built next to harness (zig build in ../calmcp); skipped
# without it
# (two steps: macOS's sh, bash 3.2, ends ${...:-...} at a } inside $(...))
CM=${CALMCP_BIN:-}
[ -n "$CM" ] || CM=$(cd "$(dirname "$0")/../../calmcp/zig-out/bin" 2>/dev/null && { pwd -W 2>/dev/null || pwd; })
if [ -n "$CM" ] && [ -x "$CM/calmcp" ] && [ -x "$CM/calmcp-sim" ]; then
	"$CM/calmcp-sim" 0 owner smoke-caldav-pass --day 2026-11-23 >"$T/calsim.out" 2>&1 &
	SPID=$!
	wait_for "$T/calsim.out" "127.0.0.1:" 5
	CALPORT=$(sed -n 's/.*127[.]0[.]0[.]1:\([0-9]*\).*/\1/p' "$T/calsim.out")
	CH="$T/calhome"
	HARNESS_HOME="$CH" "$H" init >/dev/null 2>&1
	cat >"$CH/config.ini" <<EOF
[model]
url = $URL
[search]
url = $URL
[chat]
api = $URL
[butler]
calmcp = $CM/calmcp
EOF
	chmod 600 "$CH/config.ini"
	printf 'smoke-caldav-pass\n' | "$H" secret add caldav --stdin 2>/dev/null
	HARNESS_HOME="$CH" "$H" run >"$T/crun.out" 2>&1 &
	RPID=$!
	wait_for "$T/crun.out" "running on" 15
	CCODE=$(HARNESS_HOME="$CH" "$H" pair | sed -n 's|^/pair ||p')
	say "/pair $CCODE"
	wait_for "$OUT" "I answer only you from now on." 10
	n0=$(asked)
	say "/setup calendar http://127.0.0.1:$CALPORT/ owner"
	check "/setup calendar finds the calendars through calmcp discover and shows the file first" 'wait_for "$OUT" "calendar.ini, as Looks right writes it:" 20 && wait_asked_long $((n0 + 1)) && last_question | grep -qF "I found 3 calendars: Personal, Work and Birthdays. Times in Europe/Warsaw." && [ ! -e "$CH/calendar.ini" ]'
	press yes
	check "Looks right connects it, a reply to an invitation asked every time" 'wait_for "$OUT" "The calendar is connected." 30 && grep -qF "money = cal_reply" "$CH/mcp.ini" && grep -qF "secret = CALDAV_PASSWORD:caldav" "$CH/mcp.ini" && grep -qxF "change = yes" "$CH/calendar.ini"'
	reply "$(call_reply tu_cal1 calendar__cal_move '{"id":"personal/dentist-1@calmcp-sim","title":"Dentist","from":"2026-11-23 10:30","to":"2026-11-27"}')"
	reply "$(text_reply 'The dentist is on Friday at 10:30.')"
	n0=$(asked)
	say "move the dentist to Friday"
	check "a change the owner asks for is asked, the exact call, before anything is written" 'wait_asked_long $((n0 + 1)) && last_question | grep -qF "calendar/cal_move" && last_question | grep -qF "Dentist" && ! python3 -c "import sys,urllib.request; sys.exit(0 if b\"20261127T103000\" in urllib.request.urlopen(sys.argv[1]).read() else 1)" "http://127.0.0.1:$CALPORT/sim/object?path=/dav/calendars/owner/personal/dentist-1.ics"'
	press once
	check "one tap moves it in its own zone, read back from the calendar" 'wait_for "$OUT" "The dentist is on Friday at 10:30." 30 && grep -qF "Moved: Dentist is now Fri 27 Nov 2026 10:30" "$(req)" && python3 -c "import sys,urllib.request; sys.exit(0 if b\"DTSTART;TZID=Europe/Warsaw:20261127T103000\" in urllib.request.urlopen(sys.argv[1]).read() else 1)" "http://127.0.0.1:$CALPORT/sim/object?path=/dav/calendars/owner/personal/dentist-1.ics"'
	check "no calendar password in the log" '! grep -qF "smoke-caldav-pass" "$CH/log/actions.jsonl"'
	kill "$RPID" 2>/dev/null
	wait "$RPID" 2>/dev/null
	RPID=""
	kill "$SPID" 2>/dev/null
	SPID=""
else
	echo "# calmcp isn't built next to harness (or CALMCP_BIN): the calendar's setup and an asked change are skipped"
fi

# errands: a member adds to the shopping list, a parcel named in a message,
# upkeep and "serviced today"
EH="$T/errands"
HARNESS_HOME="$EH" "$H" init >/dev/null 2>&1
cat >"$EH/config.ini" <<EOF
[model]
url = $URL
[search]
url = $URL
[chat]
api = $URL
EOF
chmod 600 "$EH/config.ini"
HARNESS_HOME="$EH" "$H" run >"$T/erun.out" 2>&1 &
RPID=$!
wait_for "$T/erun.out" "running on" 15
ECODE=$(HARNESS_HOME="$EH" "$H" pair | sed -n 's|^/pair ||p')
say "/pair $ECODE"
wait_for "$OUT" "I answer only you from now on." 10
# a member's message, from account 78 in its own chat with the bot
member() { inbox "{\"message\":{\"from\":{\"id\":78},\"chat\":{\"id\":78,\"type\":\"private\"},\"text\":\"$1\"}}"; }
say "/member add ola"
wait_for "$OUT" "Code for ola: " 10
MCODE=$(grep -o 'Code for ola: [A-Z0-9]*' "$OUT" | tail -n 1 | sed 's/.*: //')
member "/join $MCODE"
wait_for "$OUT" "ola joined" 10
reply "$(call_reply tu_l1 household '{"action":"list_add","items":["milk","eggs"]}')"
reply "$(text_reply 'Milk and eggs are on the list.')"
member "add milk, eggs"
check "a member's message adds to the shopping list through the household tool" 'wait_for "$OUT" "Milk and eggs are on the list." 10 && result $mn tu_l1 "Added milk and eggs to shopping (2 items)."'
reply "$(call_reply tu_p1 household '{"action":"parcel_track","text":"DPD 1000123456789U"}')"
reply "$(text_reply 'I am tracking it.')"
say "track my DPD parcel 1000123456789U"
check "a parcel named in a message is tracked through the household tool" 'wait_for "$OUT" "I am tracking it." 10 && result $mn tu_p1 "Tracking your DPD parcel 1000123456789U" && grep -qF "\"number\":\"1000123456789U\",\"carrier\":\"dpd\"" "$EH/state/deliveries"'
# whole errands are a skill now: /errands says so and writes skills/errands/ once
say "/errands"
check "/errands says whole errands are a skill now and writes the errands skill" 'wait_for "$OUT" "Whole errands are no longer built in. Ask me in plain words: the errands skill finds, compares and books" 10 && grep -qF "name: errands" "$EH/skills/errands/SKILL.md" && [ ! -e "$EH/state/errand-records" ]'
check "the stand-in lists the guest tools with the asked mark only when started with guests" 'printf "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}\n" | "$F" --mcp --trades guests | grep -q "\"name\":\"call_guest\".*requiresUserInteraction\":true.*\"name\":\"sms_guest\".*requiresUserInteraction\":true" && ! printf "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}\n" | "$F" --mcp --trades | grep -q "guest"'
say "/upkeep add Boiler service every year"
wait_for "$OUT" "Kept: Boiler service: yearly" 10
reply "$(call_reply tu_u1 household '{"action":"upkeep_done","text":"Boiler service"}')"
reply "$(text_reply 'Noted the service.')"
say "the boiler was serviced today"
check "upkeep: \"serviced today\" in chat counts it done through the household tool" 'wait_for "$OUT" "Noted the service." 10 && result $mn tu_u1 "Boiler service done today; next due "'
kill "$RPID" 2>/dev/null
wait "$RPID" 2>/dev/null
RPID=""

# the desk, harness's own window, over HTTP as the desk app opens it
# (harness-fake --desk plays the app and its page): entered by a one-time
# code, one message, its quiet echo in Telegram; harness stop; harness open
# with no app; open at login on and off (a HOME of the smoke's own; on
# Windows it is the registry, not tried here)
DH="$T/desk"
HARNESS_HOME="$DH" "$H" init >/dev/null 2>&1
check "init writes a fixed port for the desk" 'grep -qE "^port = [1-9][0-9]*" "$DH/config.ini"'
DPORT=$(sed -n 's/^port = \([0-9]*\).*/\1/p' "$DH/config.ini")
cat >"$DH/config.ini" <<EOF
[model]
url = $URL
[search]
url = $URL
[chat]
api = $URL
[apps]
port = $DPORT
[provider gemini]
url = $URL/v1beta
[desk]
speak = gemini
EOF
chmod 600 "$DH/config.ini"
printf 'gm-smoke-key-1\n' | "$H" secret add gemini --stdin 2>/dev/null
HARNESS_HOME="$DH" "$H" run >"$T/drun.out" 2>&1 &
RPID=$!
wait_for "$T/drun.out" "running on" 15
paired_n=$(grep -c "I answer only you from now on." "$OUT")
DCODE=$(HARNESS_HOME="$DH" "$H" pair | sed -n 's|^/pair ||p')
say "/pair $DCODE"
i=0
while [ $i -lt 100 ] && [ "$(grep -c "I answer only you from now on." "$OUT")" -le "$paired_n" ]; do
	sleep 0.1
	i=$((i + 1))
done
check "state/desk.json names this harness, its port and its PATH" 'grep -qF "\"port\":$DPORT," "$DH/state/desk.json" && grep -qF "\"version\":\"" "$DH/state/desk.json" && grep -qF "\"binary\":\"" "$DH/state/desk.json" && grep -qF "\"path\":\"" "$DH/state/desk.json"'
reply "$(text_reply 'Three flats match.')"
"$F" --desk "$DH" "Find me a two-bedroom near Kazimierz" >"$T/desk.out" 2>&1
check "the desk is entered by a one-time code: a session cookie, the code good once" 'grep -qxF "entered 303 httponly samesite" "$T/desk.out" && grep -qxF "again 403" "$T/desk.out" && [ ! -e "$DH/state/desk-code" ] && [ ! -e "$DH/state/open-request" ]'
check "the desk page and its state answer to the session" 'grep -qxF "page 200 with its script" "$T/desk.out" && grep -qE "^state 200 " "$T/desk.out"'
check "a message from the desk is a turn in main, and its reply comes back to the desk" 'grep -qxF "sent 200" "$T/desk.out" && grep -qxF "harness: Three flats match." "$T/desk.out" && grep -qF "Find me a two-bedroom near Kazimierz" "$(req)"'
check "the desk's reply is read aloud through Gemini's format, as WAV" 'grep -qxF "speech 200 audio/wav RIFF" "$T/desk.out" && grep -qF "/v1beta/models/gemini-3.8-flash-lite-tts:generateContent" "$S/gemini-requests/001.json" && grep -qF "Schedar" "$S/gemini-requests/001.json"'
check "the voice's key went as x-goog-api-key, never to the page" 'grep -qF "\"x-goog-api-key\":\"gm-smoke-key-1\"" "$S/gemini-requests/001.json" && ! grep -qF "gm-smoke-key" "$T/desk.out"'
check "harness secret list names the desk's voice key" 'HARNESS_HOME="$DH" "$H" secret list | grep -qF "gemini (gemini key): stored"'
check "Telegram gets a quiet echo of it, then the reply" 'grep -F "You, on the desk: Find me a two-bedroom near Kazimierz" "$OUT" | grep -qF "\"disable_notification\":true" && grep -qF "Three flats match." "$OUT"'
check "harness stop ends the running harness, and the desk app still finds it" 'HARNESS_HOME="$DH" "$H" stop >"$T/stop.out" 2>&1 && grep -qxF "Stopped." "$T/stop.out" && grep -qF "\"binary\":\"" "$DH/state/desk.json"'
wait "$RPID" 2>/dev/null
RPID=""
check "harness stop says so when nothing runs" '! HARNESS_HOME="$DH" "$H" stop 2>"$T/stop2.err" && grep -qF "t running." "$T/stop2.err"'
check "harness open says plainly when the desk app is not installed" '! HARNESS_HOME="$DH" "$H" open 2>"$T/open.err" && grep -qF "The desk app isn" "$T/open.err"'
if [ $windows = 0 ]; then
	check "autostart on writes the login item, off removes it, and alone it says which first" 'HOME="$T/user" XDG_CONFIG_HOME="" HARNESS_HOME="$DH" "$H" autostart | grep -qE "^off" && HOME="$T/user" XDG_CONFIG_HOME="" HARNESS_HOME="$DH" "$H" autostart on >/dev/null && grep -rqF -- "--home" "$T/user" && grep -rqF "$DH" "$T/user" && HOME="$T/user" XDG_CONFIG_HOME="" HARNESS_HOME="$DH" "$H" autostart | grep -qE "^on" && HOME="$T/user" XDG_CONFIG_HOME="" HARNESS_HOME="$DH" "$H" autostart off >/dev/null && [ -z "$(find "$T/user" -type f)" ]'
fi

# the fit files (/desk/assets/) from the first place that has them:
# desk-assets/ beside harness's binary, then the app bundle's
# Resources/desk-assets/ (the binary copied into a bundle's layout), then
# the data folder's desk-assets/; nothing outside them, links not followed
FH="$T/fitdata"
FA="$T/fitapp/Contents"
mkdir -p "$FA/MacOS/desk-assets" "$FA/Resources/desk-assets/mediapipe"
HB="$FA/MacOS/$(basename "$H")"
cp "$H" "$HB"
HARNESS_HOME="$FH" "$HB" init >/dev/null 2>&1
FPORT=$(sed -n 's/^port = \([0-9]*\).*/\1/p' "$FH/config.ini")
cat >"$FH/config.ini" <<EOF
[model]
url = $URL
[search]
url = $URL
[chat]
api = $URL
[apps]
port = $FPORT
EOF
chmod 600 "$FH/config.ini"
mkdir -p "$FH/desk-assets"
printf data >"$FH/desk-assets/a.txt"
printf data >"$FH/desk-assets/e.txt"
printf beside >"$FA/MacOS/desk-assets/a.txt"
printf beside >"$FA/MacOS/desk-assets/b.txt"
for f in a b c; do printf bundle >"$FA/Resources/desk-assets/$f.txt"; done
printf 'bundle wasm' >"$FA/Resources/desk-assets/mediapipe/d.txt"
printf 'outside' >"$FA/MacOS/outside.txt"
[ $windows = 0 ] && ln -s "$FH/config.ini" "$FA/Resources/desk-assets/link.txt"
HARNESS_HOME="$FH" "$HB" run >"$T/frun.out" 2>&1 &
RPID=$!
wait_for "$T/frun.out" "running on" 15
# (Git's sh on Windows rewrites an argument that starts with / into a
# Windows path, unless told not to; told not to, it leaves the data
# folder's path alone too, so that one is rewritten here)
FHN="$FH"
[ $windows = 1 ] && FHN=$(cygpath -m "$FH" 2>/dev/null || (cd "$FH" && pwd -W))
MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' "$F" --desk-get "$FHN" /desk/assets/a.txt /desk/assets/b.txt /desk/assets/c.txt /desk/assets/e.txt /desk/assets/mediapipe/d.txt /desk/assets/../outside.txt /desk/assets/%2e%2e/outside.txt /desk/assets/mediapipe/../../outside.txt /desk/assets/link.txt /desk/assets/none.txt >"$T/fit1.out" 2>&1
rm "$FA/MacOS/desk-assets/a.txt" "$FA/Resources/desk-assets/a.txt"
MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' "$F" --desk-get "$FHN" /desk/assets/a.txt >"$T/fit2.out" 2>&1
check "the fit files come from beside the binary first, then the app bundle, then the data folder" 'grep -qxF "/desk/assets/a.txt 200 beside" "$T/fit1.out" && grep -qxF "/desk/assets/b.txt 200 beside" "$T/fit1.out" && grep -qxF "/desk/assets/e.txt 200 data" "$T/fit1.out" && grep -qxF "/desk/assets/c.txt 200 bundle" "$T/fit1.out" && grep -qxF "/desk/assets/mediapipe/d.txt 200 bundle wasm" "$T/fit1.out" && grep -qxF "/desk/assets/none.txt 404 No such file." "$T/fit1.out"'
check "a fit file harness no longer ships is served from the data folder" 'grep -qxF "/desk/assets/a.txt 200 data" "$T/fit2.out"'
check "no path leaves the fit files' folders, and a link there isn't followed" 'grep -qxF "/desk/assets/../outside.txt 404 No such file." "$T/fit1.out" && grep -qxF "/desk/assets/%2e%2e/outside.txt 404 No such file." "$T/fit1.out" && grep -qxF "/desk/assets/mediapipe/../../outside.txt 404 No such file." "$T/fit1.out" && { [ $windows = 1 ] || grep -qxF "/desk/assets/link.txt 404 No such file." "$T/fit1.out"; } && ! grep -qE " 200 (outside|\[model\])" "$T/fit1.out"'
HARNESS_HOME="$FH" "$HB" stop >/dev/null 2>&1
wait "$RPID" 2>/dev/null
RPID=""

# the desk alone: no bot token stored, so the desk is the only way in: a
# scheduled task's result, a turn, an item with buttons answered there,
# nothing to Telegram (a key store of its own, with no bot token)
AH="$T/alone"
AS="$T/alone-secrets"
HARNESS_HOME="$AH" HARNESS_STORE="$AS" "$H" init >/dev/null 2>&1
APORT=$(sed -n 's/^port = \([0-9]*\).*/\1/p' "$AH/config.ini")
cat >"$AH/config.ini" <<EOF
[model]
url = $URL
worker_model = anthropic:claude-haiku
[search]
url = $URL
[chat]
api = $URL
utc_offset = +00:00
[apps]
port = $APORT
EOF
chmod 600 "$AH/config.ini"
# (the command below is asked on this machine; in the sandbox it would run)
printf '[default]\nenv = host\n' >"$AH/environments.ini"
printf 'og-smoke-key-123\n' | HARNESS_HOME="$AH" HARNESS_STORE="$AS" "$H" secret add omnigate --stdin 2>/dev/null
printf '[check]\nevery = 5m\ndo = Check the price.\n' >"$AH/tasks.ini"
tg_before=$(wc -l <"$OUT")
reply "$(text_reply 'Price is flat.')"
HARNESS_HOME="$AH" HARNESS_STORE="$AS" "$H" run >"$T/arun.out" 2>&1 &
RPID=$!
wait_for "$T/arun.out" "running on" 15
check "run with no bot token: the desk is the only way in, said at start" 'grep -qF "No bot token is stored under \"telegram\", so Telegram is off. The desk is the only way in." "$T/arun.out" && ! grep -qF "not paired" "$T/arun.out"'
ACOOKIE=$("$F" --desk-enter "$AH" 2>/dev/null)
# desk_has CONV TEXT [SECONDS]: until the desk's history of CONV has TEXT
desk_has() {
	i=0
	while [ $i -lt $((${3:-10} * 10)) ]; do
		"$F" --desk-api "$AH" "$ACOOKIE" GET "history?conv=$1" >"$T/ahist.out" 2>/dev/null && grep -qF -- "$2" "$T/ahist.out" && return 0
		sleep 0.1
		i=$((i + 1))
	done
	return 1
}
check "the desk is entered with no pairing, and says once why it is the only way in" '[ -n "$ACOOKIE" ] && desk_has main "The desk is the only way in." && [ "$(grep -o "\"text\":\"No bot token is stored" "$T/ahist.out" | wc -l | tr -d " ")" = 1 ]'
check "a scheduled task's result arrives on the desk" 'desk_has main "[check] Price is flat." 15'
check "what start found reaches the desk too, not only stderr" 'grep -qF "No anthropic key is stored" "$T/arun.out" && desk_has main "No anthropic key is stored: model calls are refused."'

reply "$(text_reply 'Three flats match.')"
check "a message sent on the desk is a turn, and its reply comes back to the desk" '"$F" --desk-api "$AH" "$ACOOKIE" POST send "{\"conv\":\"main\",\"text\":\"Find flats\"}" >/dev/null && desk_has main "Three flats match." 15'
reply "$(tool_reply tu_a1 'echo desk-alone')"
reply "$(text_reply 'Said it.')"
"$F" --desk-api "$AH" "$ACOOKIE" POST send '{"conv":"main","text":"say it"}' >/dev/null 2>&1
# the open item's id, from the desk's state
AID=""
i=0
while [ $i -lt 100 ] && [ -z "$AID" ]; do
	AID=$("$F" --desk-api "$AH" "$ACOOKIE" GET state 2>/dev/null | sed -n 's/.*"items":\[{"v":1,"id":\([0-9]*\),.*/\1/p')
	[ -z "$AID" ] && sleep 0.1
	i=$((i + 1))
done
check "a command's approval waits on the desk with its buttons, in Needs you and in the chat" '[ -n "$AID" ] && desk_has main "\"item\":$AID" && "$F" --desk-api "$AH" "$ACOOKIE" GET state | grep -qF "{\"key\":\"once\",\"label\":\"Allow once\"}"'
check "the item is answered on the desk, and the turn goes on" '"$F" --desk-api "$AH" "$ACOOKIE" POST answer "{\"id\":$AID,\"key\":\"once\"}" | grep -qF "\"took\":\"taken\"" && desk_has main "Said it." 15 && grep -qF "desk-alone" "$(req)"'
check "nothing went to Telegram" '[ "$(wc -l <"$OUT")" = "$tg_before" ]'
check "config set while harness runs says what the change waits for" 'HARNESS_HOME="$AH" "$H" config set limits.sends_per_hour 50 | grep -qxF "harness is running: send /reload to use it." && HARNESS_HOME="$AH" "$H" config set chat.telegram on | grep -qF "restart it to use this"'
HARNESS_HOME="$AH" "$H" stop >/dev/null 2>&1
wait "$RPID" 2>/dev/null
RPID=""
printf '[apps]\non = off\n' >>"$AH/config.ini"
check "with no bot token and no desk server, run fails with one line naming what to turn on" '! HARNESS_HOME="$AH" HARNESS_STORE="$AS" "$H" run >"$T/arun2.out" 2>&1 && grep -qF "server is off: turn on [apps] on in config.ini, or run: harness secret add telegram" "$T/arun2.out"'
check "config set writes one setting in place, config get reads the value in use" 'HARNESS_HOME="$AH" "$H" config set chat.utc_offset +02:00 >/dev/null && HARNESS_HOME="$AH" "$H" config get chat.utc_offset | grep -qxF "+02:00" && grep -qxF "utc_offset = +02:00" "$AH/config.ini" && HARNESS_HOME="$AH" "$H" config get model.max_tokens | grep -qxF 32000'
cp "$AH/config.ini" "$T/aconfig.before"
check "a value that doesn't read is refused: non-zero, one line on stderr, the file untouched" '! HARNESS_HOME="$AH" "$H" config set chat.utc_offset 5 >/dev/null 2>"$T/acfg.err" && [ "$(wc -l <"$T/acfg.err" | tr -d " ")" = 1 ] && grep -qF "Not changed: config.ini line" "$T/acfg.err" && cmp -s "$T/aconfig.before" "$AH/config.ini"'
check "a provider of one's own goes in with its api and url in one call" 'HARNESS_HOME="$AH" "$H" config set provider other.api openai "provider other.url" "$URL/v1" model.provider other >/dev/null && HARNESS_HOME="$AH" "$H" config get provider other.url | grep -qxF "$URL/v1" && HARNESS_HOME="$AH" "$H" config get model.provider | grep -qxF other'

# iMessage (macOS only): the real binary against a stand-in of Messages'
# database (made with sqlite3, the subset of its schema harness reads) and
# a stand-in osascript that writes down what it was given; never the real
# database, Messages or osascript
if [ "$(uname -s)" = Darwin ] && [ -x /usr/bin/sqlite3 ]; then
	IH="$T/imsg"
	IS="$T/imsg-secrets"
	IDB="$T/imsg-chat.db"
	IOUT="$T/imsg-out"
	ILOG="$IH/log/actions.jsonl"
	HARNESS_HOME="$IH" HARNESS_STORE="$IS" "$H" init >/dev/null 2>&1
	IPORT=$(sed -n 's/^port = \([0-9]*\).*/\1/p' "$IH/config.ini")
	cat >"$IH/config.ini" <<EOF
[model]
url = $URL
[search]
url = $URL
[chat]
api = $URL
utc_offset = +00:00
[apps]
port = $IPORT
[imessage]
on = yes
owner = +15550100101
poll = 1s
db = $IDB
EOF
	chmod 600 "$IH/config.ini"
	printf '[default]\nenv = host\n' >"$IH/environments.ini"
	printf 'og-smoke-key-123\n' | HARNESS_HOME="$IH" HARNESS_STORE="$IS" "$H" secret add omnigate --stdin 2>/dev/null
	/usr/bin/sqlite3 "$IDB" "CREATE TABLE handle (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL, service TEXT NOT NULL); CREATE TABLE message (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, guid TEXT, text TEXT, attributedBody BLOB, handle_id INTEGER DEFAULT 0, service TEXT, date INTEGER DEFAULT 0, is_from_me INTEGER DEFAULT 0, item_type INTEGER DEFAULT 0, associated_message_type INTEGER DEFAULT 0, destination_caller_id TEXT, account TEXT); CREATE TABLE chat (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, chat_identifier TEXT, style INTEGER); CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER); CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, filename TEXT, mime_type TEXT); CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);"
	cat >"$T/osascript" <<'EOF'
#!/bin/sh
# osascript -e SCRIPT -- HANDLE TEXT
[ "$1" = "-e" ] && [ "$3" = "--" ] || exit 2
d="$(dirname "$0")/imsg-out"
mkdir -p "$d"
n=$(ls "$d" | grep -c '\.to$')
printf '%s' "$5" >"$d/$n.text"
printf '%s' "$4" >"$d/$n.to"
EOF
	chmod 755 "$T/osascript"
	im_n=0
	# imsg HANDLE TEXT [SERVICE] [STYLE] [SECONDS_FROM_NOW]: a message in the stand-in database
	imsg() {
		im_n=$((im_n + 1))
		isvc=${3:-iMessage}
		istyle=${4:-45}
		idate=$((($(date +%s) + ${5:-0} - 978307200) * 1000000000))
		ichat=$1
		[ "$istyle" = 45 ] || ichat=group-1
		/usr/bin/sqlite3 -cmd ".timeout 5000" "$IDB" "INSERT INTO handle(id, service) SELECT '$1', '$isvc' WHERE NOT EXISTS (SELECT 1 FROM handle WHERE id = '$1' AND service = '$isvc'); INSERT INTO chat(chat_identifier, style) SELECT '$ichat', $istyle WHERE NOT EXISTS (SELECT 1 FROM chat WHERE chat_identifier = '$ichat'); INSERT INTO message(guid, text, handle_id, service, date, destination_caller_id, account) VALUES ('g$im_n', '$2', (SELECT ROWID FROM handle WHERE id = '$1' AND service = '$isvc'), '$isvc', $idate, 'harness@example.com', 'E:harness@example.com'); INSERT INTO chat_message_join VALUES ((SELECT ROWID FROM chat WHERE chat_identifier = '$ichat'), (SELECT MAX(ROWID) FROM message));"
	}
	# imsg_sent TEXT [SECONDS]: until a message holding TEXT went out through the stand-in
	imsg_sent() {
		i=0
		while [ $i -lt $((${2:-10} * 10)) ]; do
			cat "$IOUT"/*.text 2>/dev/null | grep -qF -- "$1" && return 0
			sleep 0.1
			i=$((i + 1))
		done
		return 1
	}
	imsg_out() { ls "$IOUT" 2>/dev/null | grep -c '\.to$'; }
	imsg +15550100101 'from before the start' iMessage 45 -60
	HARNESS_HOME="$IH" HARNESS_STORE="$IS" HARNESS_IMESSAGE_SQLITE=/usr/bin/sqlite3 HARNESS_IMESSAGE_OSASCRIPT="$T/osascript" "$H" run >"$T/irun.out" 2>&1 &
	RPID=$!
	wait_for "$T/irun.out" "running on" 15
	check "run with [imessage] on names its stand-ins and reads Messages' database" 'grep -qF "imessage: stand-ins from HARNESS_IMESSAGE_SQLITE" "$T/irun.out" && wait_for "$ILOG" "\"event\":\"imessage reading\"" 5'
	reply "$(text_reply 'Hello over iMessage.')"
	imsg +15550100101 'hello harness'
	check "the owner's iMessage gets a reply through Messages, and what came before the start none" 'imsg_sent "Hello over iMessage." 15 && [ "$(cat "$IOUT/0.to")" = "+15550100101" ] && grep -qF "hello harness" "$(req)" && ! grep -qF "from before the start" "$(req)"'
	ireq=$(ls "$S/requests" | wc -l)
	iout=$(imsg_out)
	imsg +15550100101 'an SMS from the owner' SMS
	imsg +15550100199 'a stranger writes'
	imsg +15550100101 'in a group' iMessage 43
	imsg +15550100101 'two hours old' iMessage 45 -7200
	check "an SMS from the owner's number, a stranger, a group and an old message get no reply" 'wait_for "$ILOG" "\"why\":\"not sent within the last hour\"" 10 && grep -qF "\"why\":\"not iMessage\"" "$ILOG" && grep -qF "\"why\":\"not an allowed handle\"" "$ILOG" && grep -qF "\"why\":\"a group chat\"" "$ILOG" && sleep 1 && [ "$(ls "$S/requests" | wc -l)" = "$ireq" ] && [ "$(imsg_out)" = "$iout" ] && ! grep -qF "a stranger writes" "$ILOG"'
	reply "$(tool_reply tu_i1 'echo imsg-smoke')"
	reply "$(text_reply 'Ran it over iMessage.')"
	imsg +15550100101 'run it'
	check "a question comes with its choices numbered and a code" 'imsg_sent "Reply with a number (code " 15 && imsg_sent "1 Allow once" && imsg_sent "echo imsg-smoke"'
	imsg +15550100101 '2'
	check "a question answered by 2: harness says which, and the run goes on" 'imsg_sent "Ran it over iMessage." 15 && imsg_sent "Answering " && grep -qF "\"via\":\"imessage\"" "$ILOG"'
	HARNESS_HOME="$IH" "$H" stop >/dev/null 2>&1
	wait "$RPID" 2>/dev/null
	RPID=""
else
	echo "# iMessage checks skipped: not macOS"
fi

# Coming from Hermes: harness import hermes against a Hermes home of its
# own (a fake key in .env and in a memory entry), then harness skill
# against harness-fake's stand-in for GitHub's codeload
HH="$T/fromhermes"
HM="$T/hermes-home"
HARNESS_HOME="$HH" "$H" init >/dev/null 2>&1
mkdir -p "$HM/memories" "$HM/cron"
printf 'OPENROUTER_API_KEY=sk-smoke-hermes-0001\n' >"$HM/.env"
cat >"$HM/config.yaml" <<'EOF'
model:
  provider: openrouter
  default: anthropic/claude-sonnet-4
mcp_servers:
  notes:
    command: notes-mcp
    env:
      NOTES_TOKEN: ${OPENROUTER_API_KEY}
approvals:
  deny:
    - "rm -rf /*"
EOF
printf 'Prefers metric units.\n\302\247\nThe key is sk-smoke-hermes-0001.\n' >"$HM/memories/MEMORY.md"
printf '{"jobs":[{"id":"j1","name":"Morning","prompt":"Say good morning ; then the weather","schedule":{"kind":"cron","expr":"0 7 * * *"},"deliver":"origin"}]}\n' >"$HM/cron/jobs.json"
check "import hermes --dry-run prints the plan and writes nothing" 'HARNESS_HOME="$HH" "$H" import hermes --from "$HM" --dry-run >"$T/imp-dry.out" 2>&1 && grep -qF "Will import" "$T/imp-dry.out" && grep -qF "Needs you" "$T/imp-dry.out" && grep -qF "Not imported" "$T/imp-dry.out" && [ ! -e "$HH/mcp.ini" ]'
check "import hermes without a terminal or --yes exits 2" 'HARNESS_HOME="$HH" "$H" import hermes --from "$HM" </dev/null >"$T/imp-2.out" 2>&1; [ $? = 2 ] && grep -qF "add --yes" "$T/imp-2.out" && [ ! -e "$HH/mcp.ini" ]'
check "import hermes --yes writes what maps, the rest a checklist, no key copied, harness reads it" 'HARNESS_HOME="$HH" "$H" import hermes --from "$HM" --yes >"$T/imp.out" 2>&1 && grep -qF "secret = NOTES_TOKEN:openrouter_api_key" "$HH/mcp.ini" && grep -qF -- "- 1 scheduled job (cron/jobs.json): not imported" "$T/imp.out" && grep -qF -- "- 1 deny pattern (approvals.deny): not imported" "$T/imp.out" && ! grep -qF "from Hermes" "$HH/rules" "$HH/triggers.ini" "$HH/config.ini" && grep -rqF "Prefers metric units." "$HH/memory" && ! grep -rqF "sk-smoke-hermes-0001" "$HH" && ! grep -qF "sk-smoke-hermes-0001" "$T/imp.out" && HARNESS_HOME="$HH" "$H" memory list >"$T/imp-mem.out" 2>&1 && grep -qF "Prefers metric units." "$T/imp-mem.out"'
mkdir -p "$S/repos/acme/skills/skills/hello"
printf -- '---\nname: hello\ndescription: Say hello.\n---\nSay hello.\n' >"$S/repos/acme/skills/skills/hello/SKILL.md"
printf 'abcdefabcdefabcdefabcdefabcdefabcdefabcd\n' >"$S/repos/acme/skills.commit"
check "skill add OWNER/REPO/PATH installs it from GitHub's archive, pinned" 'HARNESS_HOME="$HH" HARNESS_CODELOAD_URL="$URL/codeload" "$H" skill add acme/skills/skills/hello --yes >"$T/skill.out" 2>&1 && [ -f "$HH/skills/hello/SKILL.md" ] && grep -qF "acme/skills/skills/hello" "$HH/skills/.sources" && grep -qF "abcdefabcdefabcdefabcdefabcdefabcdefabcd" "$HH/skills/.sources"'
check "skill list names each skill's source" 'HARNESS_HOME="$HH" "$H" skill list >"$T/skills.out" 2>&1 && grep -qF "hello  acme/skills/skills/hello, commit abcdefabcdef" "$T/skills.out"'
check "skill rm removes the folder and its line" 'HARNESS_HOME="$HH" "$H" skill rm hello >/dev/null 2>&1 && [ ! -e "$HH/skills/hello" ] && ! grep -qF "acme/skills" "$HH/skills/.sources"'
# the errands skill harness ships, added from a checkout's folder
ESK=$(cd "$(dirname "$0")/../examples/butler/skills/errands" && { pwd -W 2>/dev/null || pwd; })
check "skill add installs the shipped errands skill from the checkout" 'HARNESS_HOME="$HH" "$H" skill add "$ESK" --yes >"$T/skill-e.out" 2>&1 && grep -qF "name: errands" "$HH/skills/errands/SKILL.md"'
# the prompt-injection demo, in check mode: what it shows is what CI checks
sh "$(dirname "$0")/injection-demo.sh" --check "$H" "$F" >"$T/demo.tap" 2>&1
demo_n=0
while IFS= read -r line; do
	case "$line" in
	"ok "*)
		demo_n=$((demo_n + 1))
		check "injection demo: ${line#ok * - }" true
		;;
	"not ok "*)
		demo_n=$((demo_n + 1))
		check "injection demo: ${line#not ok * - }" false
		;;
	esac
done <"$T/demo.tap"
check "the injection demo ran all its checks" '[ $demo_n = 28 ]'

# The upgrade from 0.4.1: tests/upgrade-0.4.1 is a data folder the released
# 0.4.1 made and used (init, a chat turn, three things remembered, one
# pinned, /med add, /evening 21:00), with briefs.ini, tasks.ini and notes
# on people written in its formats; store/ its secrets. What it kept of
# runs and pauses is written here, as 0.4.1 writes it, with today's times.
# Its own harness-fake: no model call here takes a reply meant for another.
UP=$(cd "$(dirname "$0")/../tests/upgrade-0.4.1" && pwd)
UH="$T/up041" US="$T/up041-secrets" UF="$T/up041-fake"
mkdir -p "$UF"
"$F" --dir "$UF" >"$T/upfake.out" &
UPID=$!
wait_for "$T/upfake.out" "port " 5
UURL="http://127.0.0.1:$(sed -n 's/^port //p' "$T/upfake.out")"
cp -R "$UP/home" "$UH" && cp -R "$UP/store" "$US"
for f in config.ini briefs.ini; do sed "s|@URL@|$UURL|g" "$UP/home/$f" >"$UH/$f"; done
chmod 600 "$UH/config.ini" "$UH/rules" "$UH/briefs.ini" "$UH/tasks.ini" "$UH/triggers.ini" "$US"/*
now=$(date +%s)
day=$(((now + 3600) / 86400))
printf 'brief:morning\t%s\nbrief:Evening News\t%s\ntask:check\t%s\ntask:watch\t%s\n' "$day" "$day" "$now" "$now" >"$UH/state/ran"
printf 'watch\n' >"$UH/state/paused"
printf '%s\n' $((day - 1)) >"$UH/state/evening"
up() { HARNESS_HOME="$UH" HARNESS_STORE="$US" "$H" "$@"; }
printf '/meds\n/evening\n/memory\n' | up chat >"$T/up-chat.out" 2>&1
check "upgrade from 0.4.1: /meds and /evening at the first start answer with what 0.4.1 had" 'grep -qxF "Metformin: 08:00, 20:00." "$T/up-chat.out" && grep -qF "The evening message: at 21:00." "$T/up-chat.out" && [ -f "$UH/workflows/med-1.wf" ] && [ -f "$UH/workflows/evening.wf" ] && [ -f "$UH/state/meds.migrated" ] && [ -f "$UH/state/evening.migrated" ]'
check "upgrade from 0.4.1: briefs and tasks are in triggers.ini, what ran and what was paused kept" 'grep -qF "[evening-news]" "$UH/triggers.ini" && grep -qF "[check]" "$UH/triggers.ini" && [ -f "$UH/briefs.ini.migrated" ] && [ -f "$UH/tasks.ini.migrated" ] && grep -qF "brief:evening-news	$day" "$UH/state/ran" && up trigger list 2>/dev/null | grep -qxF "watch (schedule, triggers.ini): every 1 h, a run of main; paused"'
check "upgrade from 0.4.1: memory kept, the pinned item named" 'grep -qF "These were pinned: 20261212-0001 (I prefer short briefs)." "$T/up-chat.out" && [ -f "$UH/memory/20261212-0001.md.migrated" ] && up memory list 2>/dev/null | grep -qF "My car is a blue Skoda"'
check "upgrade from 0.4.1: notes on people in memory, birthdays kept" 'up memory list 2>/dev/null | grep -qF "About Jan Kowalski (Janek, brother): likes dark chocolate" && up people list 2>/dev/null | grep -qxF "Jan Kowalski (brother): birthday 2 June" && up people list 2>/dev/null | grep -qxF "Ola Kowalska: birthday 28 November" && [ -f "$UH/state/people/jan-kowalski.txt.migrated" ]'
check "upgrade from 0.4.1: told once in the chat, kept in state/upgrades/notices.txt" '[ "$(grep -c "^\[main\] briefs.ini is in triggers.ini now" "$T/up-chat.out")" = 1 ] && [ "$(grep -cE "^[0-9TZ:-]+ (triggers|memory|meds|evening)\$" "$UH/state/upgrades/notices.txt")" = 5 ] && printf "/meds\n" | up chat >"$T/up-chat2.out" 2>&1 && ! grep -qF "in triggers.ini now" "$T/up-chat2.out" && ! grep -qF "are workflows now" "$T/up-chat2.out" && ! grep -qF "These were pinned" "$T/up-chat2.out"'
check "upgrade from 0.4.1: the log of before still verifies, its secret still read" 'up log verify 2>/dev/null | grep -qF "chain intact" && up secret list 2>/dev/null | grep -qxF "omnigate (model key): stored"'
kill "$UPID" 2>/dev/null

# text in pictures, with no model: tesseract's stand-in is harness-fake under
# that name; a home that holds only where it is
OB="$T/ocrbin"
OH="$T/ocrhome"
mkdir -p "$OB" "$OH"
if [ $windows = 1 ]; then OX=.exe; else OX=; fi
cp "$F" "$OB/tesseract$OX"
# (pwd -W as above: a path harness, a Windows program there, can open)
OBW=$(cd "$OB" && { pwd -W 2>/dev/null || pwd; })
printf '[documents]\nocr = %s\n' "$OBW/tesseract$OX" >"$OH/config.ini"
printf '\211PNG\r\n\032\nFAKE-OCR:Invoice 12\\nTotal: 40.00 zl\\nFAKE-END' >"$T/photo.png"
printf 'plain words\n' >"$T/words.txt"
ocr() { HARNESS_HOME="$OH" "$H" ocr "$@"; }
check "harness ocr prints an image's text as this computer reads it" '[ "$(ocr "$T/photo.png" 2>/dev/null | tr -d "\r")" = "Invoice 12
Total: 40.00 zl" ]'
check "harness ocr says why where there is no text, and exits 1" 'ocr "$T/words.txt" >"$T/ocr.out" 2>&1; [ $? = 1 ] && grep -qF "not a PDF or an image" "$T/ocr.out"'
printf '[documents]\nocr = off\n' >"$OH/config.ini"
check "harness ocr with the program turned off says there is none" 'ocr "$T/photo.png" >"$T/ocr.out" 2>&1; [ $? = 1 ] && grep -qF "no program that reads pictures is on this computer" "$T/ocr.out"'
check "doctor says what reads the text in pictures" 'grep -q "^Text in pictures: " "$T/doctor.out"'

# the phone: a try call asked for on its page, placed through Twilio's
# stand-in, answered as Twilio answers one (harness-fake --phone), and the
# guest talks to the agent. No number is real and nothing leaves 127.0.0.1.
PH="$T/phone"
HARNESS_HOME="$PH" "$H" init >/dev/null 2>&1
# (made in two parts: an id written whole looks like a real one to a scanner)
PACC="AC$(printf '%032d' 0 | tr 0 a)"
cat >"$PH/config.ini" <<EOF
[model]
url = $URL
[search]
url = $URL
[chat]
api = $URL
[phone]
account = $PACC
from = +15550100002
owner = +15550100001
url = wss://calls.example.com/phone
api = $URL
listen = 127.0.0.1:0
try_calls = on
EOF
chmod 600 "$PH/config.ini"
printf 'twilio-token-for-the-smoke\n' | HARNESS_HOME="$PH" "$H" secret add twilio --stdin 2>/dev/null
printf 'try-code-for-the-smoke\n' | HARNESS_HOME="$PH" "$H" secret add phone-try --stdin 2>/dev/null
rm -f "$S/twilio/calls.jsonl"
HARNESS_HOME="$PH" "$H" run >"$T/prun.out" 2>&1 &
RPID=$!
wait_for "$T/prun.out" "running on" 15
wait_for "$PH/log/actions.jsonl" '"event":"phone listening"' 10
PPORT=$(grep -o '"event":"phone listening","address":"127[.]0[.]0[.]1:[0-9]*"' "$PH/log/actions.jsonl" | tail -n 1 | sed 's/.*://; s/"//')
ph() { "$F" --phone "$PPORT" "$@" 2>&1 | tr -d '\r'; }
check "the phone: the try page is served where calls are, with its two fields" '[ -n "$PPORT" ] && [ "$(ph page)" = "200
form" ]'
check "the phone: a wrong code rings nothing" '[ "$(ph page "+15550100177" guess)" = "200
That is not the code." ] && [ ! -s "$S/twilio/calls.jsonl" ]'
check "the phone: with the code Twilio is asked once, for the number typed, never the code" '[ "$(ph page "+1 (555) 010-0177" try-code-for-the-smoke)" = "200
Ringing the number ending 0177 now." ] && [ "$(wc -l <"$S/twilio/calls.jsonl" | tr -d " ")" = 1 ] && grep -qF "To=%2B15550100177&From=%2B15550100002&Twiml=" "$S/twilio/calls.jsonl" && ! grep -qF "try-code-for-the-smoke" "$S/twilio/calls.jsonl"'
check "the phone: a call with another key is closed with nothing said" '[ "$(ph call 0123456789abcdef0123456789abcdef)" = "(closed)" ]'
PKEY=$(sed -n 's/.*name%3D%22key%22%20value%3D%22\([0-9a-f]\{32\}\).*/\1/p' "$S/twilio/calls.jsonl" | tail -n 1)
reply "$(text_reply 'The kitchen is the room with the sink.')"
ph call "$PKEY" key:1 "say:Which room is the sink in?" "say:Goodbye." >"$T/pcall.out"
check "the phone: answered, the call reads the practice alert and takes 1 for an answer" '[ ${#PKEY} = 32 ] && sed -n 1p "$T/pcall.out" | grep -qF "Say you'"'"'re on it, or press 1" && sed -n 2p "$T/pcall.out" | grep -qF "This home is made up."'
check "the phone: the guest's question goes to the agent as a guest's, and its answer is spoken" 'sed -n 3p "$T/pcall.out" | grep -qxF "The kitchen is the room with the sink." && grep -qF "a guest, never the owner" "$(req)" && grep -qF "Which room is the sink in?" "$(req)" && ! grep -qF "15550100177" "$(req)"'
check "the phone: the log has the number's last four digits only, and still verifies" 'grep -qF "0177" "$PH/log/actions.jsonl" && ! grep -qF "15550100177" "$PH/log/actions.jsonl" && HARNESS_HOME="$PH" "$H" log verify 2>/dev/null | grep -qF "chain intact"'
kill "$RPID" 2>/dev/null
wait "$RPID" 2>/dev/null
RPID=""

if [ $fail = 0 ]; then echo "smoke: all ok"; else
	echo "smoke: FAILED"
	echo "--- injection demo"; cat "$T/demo.tap"
	echo "--- run output"; cat "$T/run.out"
	[ -f "$T/brun.out" ] && { echo "--- the butler's run output"; cat "$T/brun.out"; }
	[ -f "$T/crun.out" ] && { echo "--- the calendar's run output"; cat "$T/crun.out"; }
	[ -f "$T/erun.out" ] && { echo "--- the errands' run output"; cat "$T/erun.out"; }
	[ -f "$T/drun.out" ] && { echo "--- the desk's run output"; cat "$T/drun.out"; cat "$T/desk.out" 2>/dev/null; }
	[ -f "$T/frun.out" ] && { echo "--- the fit files' run output"; cat "$T/frun.out"; cat "$T/fit1.out" "$T/fit2.out" 2>/dev/null; }
	[ -f "$T/prun.out" ] && { echo "--- the phone's run output"; cat "$T/prun.out"; cat "$T/pcall.out" 2>/dev/null; cat "$S/twilio/calls.jsonl" 2>/dev/null; }
	[ -f "$T/irun.out" ] && { echo "--- iMessage's run output"; cat "$T/irun.out"; }
	[ -f "$T/arun.out" ] && { echo "--- the desk alone's run output"; cat "$T/arun.out"; cat "$T/ahist.out" 2>/dev/null; cat "$T/arun2.out" 2>/dev/null; }
	for x in bcheck1 bcheck2 bcheck3 bcheck4; do [ -f "$T/$x.out" ] && { echo "--- $x"; cat "$T/$x.out"; }; done
	for x in up-chat up-chat2; do [ -f "$T/$x.out" ] && { echo "--- $x"; cat "$T/$x.out"; }; done
	for x in imp-dry imp-2 imp imp-mem skill skills; do [ -f "$T/$x.out" ] && { echo "--- $x"; cat "$T/$x.out"; }; done
	echo "--- outbox"; cat "$OUT" 2>/dev/null
	exit 1
fi
