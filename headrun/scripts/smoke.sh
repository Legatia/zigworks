#!/bin/sh
# headrun end to end, against two stand-ins: standin_model.py (a model server
# that answers from a script file, in both APIs) and standin_desk.py (a
# desktop MCP server with deskmcp's tool shapes). Each scenario has its own
# temporary HEADRUN_HOME. The key is a fixed test value, never a real one.
# Needs python3 (or python).
# Usage: smoke.sh HEADRUN
set -u
B=$1
cd "$(dirname "$0")/.." || exit 1
# the binary is run from other folders: make a relative path absolute first
case "$B" in /* | [A-Za-z]:*) ;; *) B="$PWD/$B" ;; esac
HERE=$PWD/scripts
T=$(mktemp -d)
WIN=0
# native Windows binaries need C:/... paths, not MSYS's /tmp/...
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*)
	WIN=1
	T=$(cd "$T" && pwd -W)
	HERE=$(cygpath -m "$HERE")
	;;
esac
: >"$T/pids"
cleanup() {
	for p in $(cat "$T/pids" 2>/dev/null); do
		{ kill "$p" && wait "$p"; } 2>/dev/null
	done
	rm -rf "$T"
}
trap cleanup EXIT
n=0
fail=0
check() {
	n=$((n + 1))
	if eval "$2"; then echo "ok $n - $1"; else
		echo "not ok $n - $1"
		fail=1
	fi
}
PY=
for c in python3 python; do
	if command -v "$c" >/dev/null && "$c" -c 'import sys' >/dev/null 2>&1; then
		PY=$c
		break
	fi
done
if [ -z "$PY" ]; then
	# on a CI machine a skipped script would read as a passed one
	if [ -n "${CI:-}" ]; then
		echo "not ok - python3 is needed for these checks and was not found (CI is set)"
		exit 1
	fi
	echo "# python3 missing: skipped"
	exit 0
fi

KEY=test-key-not-real
export HR_TEST_KEY=$KEY
# every desk_look says whether the desk's environment holds the key's variable
export STANDIN_DESK_REPORT_ENV=HR_TEST_KEY
ALL=$T/all-output.txt
: >"$ALL"

# jf JSON PATH: one field of a JSON text (a.b.0.c); null, true and false as words
cat >"$T/jf.py" <<'EOF'
import json, sys
sys.stdout.reconfigure(newline="\n")
v = json.loads(sys.stdin.read())
for k in sys.argv[1].split("."):
    if v is None:
        break
    v = v[int(k)] if isinstance(v, list) else v.get(k)
if v is None:
    print("null")
elif isinstance(v, bool):
    print("true" if v else "false")
elif isinstance(v, (dict, list)):
    print(json.dumps(v))
else:
    print(v)
EOF
jf() { printf '%s' "$1" | "$PY" -I "$T/jf.py" "$2" | tr -d '\r'; }

# gen API OUT ITEM...: a model script (JSON lines), one reply per item
#   plan | planfence      a one-step plan, plain or in a ```json fence
#   call:NAME:JSON        a tool call (ids c1, c2, ... by position)
#   finish:OBS            finish_step, citing OBS
#   verdict:OBS           the assessor's verdict, citing OBS for r1
#   busy                  a 503 with Retry-After: 0
cat >"$T/gen.py" <<'EOF'
import json, sys
api, out, items = sys.argv[1], sys.argv[2], sys.argv[3:]
PLAN = {"requirements": [{"id": "r1", "text": "the file menu is open"}],
        "steps": [{"id": "s1", "description": "open the file menu", "profile": "desktop"}]}

def text(t):
    if api == "anthropic":
        return {"content": [{"type": "text", "text": t}], "stop_reason": "end_turn",
                "usage": {"input_tokens": 1, "output_tokens": 1}}
    return {"choices": [{"message": {"role": "assistant", "content": t}, "finish_reason": "stop"}],
            "usage": {"prompt_tokens": 1, "completion_tokens": 1}}

def call(cid, name, args):
    if api == "anthropic":
        return {"content": [{"type": "tool_use", "id": cid, "name": name, "input": args}],
                "stop_reason": "tool_use", "usage": {"input_tokens": 1, "output_tokens": 1}}
    return {"choices": [{"message": {"role": "assistant", "content": None, "tool_calls": [
        {"id": cid, "type": "function", "function": {"name": name, "arguments": json.dumps(args)}}]},
        "finish_reason": "tool_calls"}], "usage": {"prompt_tokens": 1, "completion_tokens": 1}}

lines = []
for i, it in enumerate(items, 1):
    kind, _, rest = it.partition(":")
    if kind == "plan":
        r = text(json.dumps(PLAN))
    elif kind == "planfence":
        r = text("Here is the plan:\n```json\n" + json.dumps(PLAN) + "\n```")
    elif kind == "call":
        name, _, js = rest.partition(":")
        r = call("c%d" % i, name, json.loads(js))
    elif kind == "finish":
        r = call("c%d" % i, "finish_step", {"outcome": "done", "state": "the file menu is open",
                 "facts": [{"text": "seen", "evidence": [rest]}]})
    elif kind == "verdict":
        r = text(json.dumps({"conclusion": "the file menu is open", "requirements": [
            {"id": "r1", "status": "satisfied", "reason": "seen",
             "evidence": [{"step_id": "s1", "observation_id": rest}]}]}))
    elif kind == "busy":
        lines.append({"api_reply": {"error": "busy"}, "status": 503, "retry_after": 0})
        continue
    else:
        sys.exit("bad item " + it)
    lines.append({"api_reply": r})
with open(out, "w") as f:
    for l in lines:
        f.write(json.dumps(l) + "\n")
EOF

waitfor() { # waitfor SECONDS COMMAND: until the command succeeds
	i=0
	while ! eval "$2"; do
		i=$((i + 1))
		[ "$i" -gt $(($1 * 10)) ] && return 1
		sleep 0.1
	done
}

# scn NAME API ITEM...: a folder for the scenario, a model stand-in on a port
# of its own, headrun.ini for the target lab, the desk's log
scn() {
	NAME=$1
	API=$2
	shift 2
	HEADRUN_HOME=$T/home-$NAME
	export HEADRUN_HOME
	mkdir -p "$HEADRUN_HOME"
	DL=$T/desk-$NAME.log
	export STANDIN_DESK_LOG=$DL
	MLOG=$T/model-$NAME.log
	"$PY" -I "$T/gen.py" "$API" "$T/script-$NAME.jsonl" "$@" || exit 1
	"$PY" -I "$HERE/standin_model.py" --script "$T/script-$NAME.jsonl" --log "$MLOG" --key "$KEY" >"$T/port-$NAME.txt" 2>/dev/null &
	echo $! >>"$T/pids"
	waitfor 20 'grep -q "^PORT" "$T/port-$NAME.txt"' || {
		echo "not ok - the model stand-in did not start"
		exit 1
	}
	PORT=$(awk '{print $2}' "$T/port-$NAME.txt" | tr -d '\r')
	INI=$HEADRUN_HOME/headrun.ini
	printf '[model planner]\napi = %s\nurl = http://127.0.0.1:%s\nmodel = standin\nkey_env = HR_TEST_KEY\n\n[target lab]\ndesktop = %s -I %s/standin_desk.py\ndesk = lab\n' \
		"$API" "$PORT" "$PY" "$HERE" >"$INI"
}

# hr ARGS...: runs headrun; its output in OUT, its exit code in RC
hr() {
	OUT=$("$B" "$@" 2>"$T/err.txt")
	RC=$?
	printf '%s\n' "$OUT" >>"$ALL"
	cat "$T/err.txt" >>"$ALL"
}
calls() { # calls TOOL: how many times the desk was called with it
	c=$(grep -c "\"name\": \"$1\"" "$DL" 2>/dev/null)
	echo "${c:-0}"
}
state() { jf "$OUT" state; }
# nowhere TEXT PATH...: every PATH exists and none holds TEXT (grep's exit 1;
# a missing path or a grep error fails)
nowhere() {
	t=$1
	shift
	for p in "$@"; do [ -e "$p" ] || return 1; done
	grep -rq -- "$t" "$@"
	[ $? = 1 ]
}
REQ="Open the file menu"

# --- the small commands ---
scn misc anthropic plan
hr version
check "version" '[ $RC = 0 ] && [ "$(jf "$OUT" version)" != null ]'
hr
check "no command: exit 1" '[ $RC = 1 ]'
hr status ../x
check "a bad task id: exit 2" '[ $RC = 2 ]'
hr list
check "list of no tasks" '[ $RC = 0 ] && [ "$(jf "$OUT" tasks)" = "[]" ]'

# --- 1. a run to succeeded, with each API ---
scn ok-a anthropic planfence call:desk_look:'{"desk":"lab"}' finish:obs-1 verdict:obs-1
hr run --target lab --id ok-a -- "$REQ"
OKA=$HEADRUN_HOME
check "anthropic: succeeded, exit 0, the result cites obs-1" '[ $RC = 0 ] && [ "$(state)" = succeeded ] && [ "$(jf "$OUT" result.requirements.0.evidence.0.observation_id)" = obs-1 ]'
hr result ok-a
check "result: the same verdict from the saved task" '[ $RC = 0 ] && [ "$(jf "$OUT" result.requirements.0.status)" = satisfied ]'
scn ok-o openai plan call:desk_look:'{"desk":"lab"}' finish:obs-1 verdict:obs-1
# max_tokens in the ini goes into every request (planner, executor, assessor)
awk '{print} /^key_env/{print "max_tokens = 777"}' "$INI" >"$T/ini.new" && cp "$T/ini.new" "$INI"
hr run --target lab --id ok-o -- "$REQ"
check "openai: succeeded, exit 0, the result cites obs-1" '[ $RC = 0 ] && [ "$(state)" = succeeded ] && [ "$(jf "$OUT" result.requirements.0.evidence.0.observation_id)" = obs-1 ]'
check "max_tokens = 777 in the ini: every request asks for 777" '[ "$(grep -c "\"max_tokens\":777" "$MLOG")" = 4 ] && ! grep -q "\"max_tokens\":8192" "$MLOG"'
hr list
check "list shows the task" '[ $RC = 0 ] && [ "$(jf "$OUT" tasks.0.id)" = ok-o ]'

# --- 2. an approval round: the act is sent once ---
scn appr anthropic plan call:desk_look:'{"desk":"lab"}' call:desk_click:'{"desk":"lab","frame":"F1","intent":"open the file menu","name":"File"}' finish:obs-2 verdict:obs-2
hr run --target lab --id appr -- "$REQ"
check "approval: the run stops, awaiting_input, exit 0, nothing sent yet" '[ $RC = 0 ] && [ "$(state)" = awaiting_input ] && [ "$(jf "$OUT" open_request.kind)" = approval ] && [ "$(calls desk_click)" = 0 ]'
hr resume appr
check "resume with no answer: exit 2" '[ $RC = 2 ]'
hr respond appr --request req-1 --approve
APPR_RC=$RC
# --- 6. another model in the ini: resume is refused ---
cp "$INI" "$T/ini.saved"
sed 's/^model = standin/model = other/' "$T/ini.saved" >"$T/ini.new" && cp "$T/ini.new" "$INI"
hr resume appr
check "a changed model in the ini: resume exit 2, nothing sent" '[ $RC = 2 ] && [ "$(calls desk_click)" = 0 ]'
cp "$T/ini.saved" "$INI"
hr resume appr
check "approved: resume succeeds and the desk got the click exactly once" '[ $APPR_RC = 0 ] && [ $RC = 0 ] && [ "$(state)" = succeeded ] && [ "$(calls desk_click)" = 1 ]'

# --- 3. an assessment that cites what is not there ---
scn badcite anthropic plan call:desk_look:'{"desk":"lab"}' finish:obs-1 verdict:obs-99 verdict:obs-99 verdict:obs-99
hr run --target lab --id badcite -- "$REQ"
check "a missing citation, again and again: awaiting_input, assessment_invalid" '[ $RC = 0 ] && [ "$(state)" = awaiting_input ] && [ "$(jf "$OUT" open_request.kind)" = assessment_invalid ] && [ "$(jf "$OUT" result)" = null ]'

# --- 4. a crash of the desk on the click ---
scn crash anthropic plan call:desk_look:'{"desk":"lab"}' call:desk_click:'{"desk":"lab","frame":"F1","intent":"open the file menu"}' plan call:desk_look:'{"desk":"lab"}' finish:obs-3 verdict:obs-3
export STANDIN_DESK_DIE_ON=desk_click
hr run --target lab --id crash --approve-tools -- "$REQ"
unset STANDIN_DESK_DIE_ON
check "the desk dies on the click: the call is uncertain and the task asks" '[ $RC = 0 ] && [ "$(state)" = awaiting_input ] && [ "$(jf "$OUT" open_request.kind)" = recovery ]'
hr respond crash --request req-1 --answer "the menu opened"
hr resume crash
check "answered: replanned, succeeded, and the click was sent once" '[ $RC = 0 ] && [ "$(state)" = succeeded ] && [ "$(calls desk_click)" = 1 ]'
hr events crash --limit 100
check "events: the act is recorded uncertain" 'printf "%s" "$OUT" | grep -q act_uncertain'

# unattended: the same crash, with no question; it replans to verify
scn unat anthropic plan call:desk_look:'{"desk":"lab"}' call:desk_click:'{"desk":"lab","frame":"F1","intent":"open the file menu"}' plan call:desk_look:'{"desk":"lab"}' finish:obs-3 verdict:obs-3
export STANDIN_DESK_DIE_ON=desk_click
hr run --target lab --id unat --approve-tools --unattended -- "$REQ"
unset STANDIN_DESK_DIE_ON
check "--unattended, the desk dies on the click: succeeded, the click sent once" '[ $RC = 0 ] && [ "$(state)" = succeeded ] && [ "$(calls desk_click)" = 1 ]'

# kill -9 of the runner while the desk waits (the stand-in sleeps 5 s)
if [ "$WIN" = 1 ]; then
	n=$((n + 1))
	echo "ok $n - # skip kill -9 of a runner (no portable kill for a native Windows process)"
else
	scn kill anthropic plan call:desk_wait:'{"desk":"lab","text":"File"}' call:desk_look:'{"desk":"lab"}' finish:obs-2 verdict:obs-2
	export STANDIN_DESK_SLOW_WAIT_S=5
	"$B" run --target lab --id kill --approve-tools -- "$REQ" >"$T/kill.out" 2>"$T/kill.err" &
	RP=$!
	echo $RP >>"$T/pids"
	waitfor 20 '[ "$(calls desk_wait)" = 1 ]'
	kill -9 "$RP" 2>/dev/null
	wait "$RP" 2>/dev/null
	unset STANDIN_DESK_SLOW_WAIT_S
	hr status kill
	check "kill -9 of the runner: the task is left running" '[ $RC = 0 ] && [ "$(state)" = running ]'
	hr resume kill
	check "resume: the interrupted task is recovered and succeeds" '[ $RC = 0 ] && [ "$(state)" = succeeded ]'
	hr events kill --limit 100
	check "events: interrupted is recorded" 'printf "%s" "$OUT" | grep -q interrupted'

	# kill -9 of the runner while the click is in flight (the desk sleeps 5 s
	# before it answers): resume asks what happened, and the click is not resent
	scn killact anthropic plan call:desk_look:'{"desk":"lab"}' call:desk_click:'{"desk":"lab","frame":"F1","intent":"open the file menu"}' plan call:desk_look:'{"desk":"lab"}' finish:obs-3 verdict:obs-3
	export STANDIN_DESK_SLOW_ON=desk_click STANDIN_DESK_SLOW_S=5
	"$B" run --target lab --id killact --approve-tools -- "$REQ" >"$T/killact.out" 2>"$T/killact.err" &
	RP=$!
	echo $RP >>"$T/pids"
	waitfor 20 '[ "$(calls desk_click)" = 1 ]'
	kill -9 "$RP" 2>/dev/null
	wait "$RP" 2>/dev/null
	unset STANDIN_DESK_SLOW_ON STANDIN_DESK_SLOW_S
	hr status killact
	check "kill -9 during the click: the task is left running" '[ $RC = 0 ] && [ "$(state)" = running ]'
	hr resume killact
	check "resume: the click in flight is asked about (recovery)" '[ $RC = 0 ] && [ "$(state)" = awaiting_input ] && [ "$(jf "$OUT" open_request.kind)" = recovery ]'
	hr respond killact --request "$(jf "$OUT" open_request.id)" --answer "the menu opened"
	hr resume killact
	check "answered: succeeded, and the desk got the click exactly once" '[ $RC = 0 ] && [ "$(state)" = succeeded ] && [ "$(calls desk_click)" = 1 ]'
fi

# --- 5. pause, resume, stop ---
scn pause anthropic plan call:desk_wait:'{"desk":"lab","text":"File"}' call:desk_look:'{"desk":"lab"}' finish:obs-2 verdict:obs-2
export STANDIN_DESK_SLOW_WAIT_S=2
"$B" run --target lab --id pause --approve-tools -- "$REQ" >"$T/pause.out" 2>"$T/pause.err" &
RP=$!
echo $RP >>"$T/pids"
waitfor 20 '[ "$(calls desk_wait)" = 1 ]'
hr pause pause
PAUSE_RC=$RC
wait "$RP" 2>/dev/null
unset STANDIN_DESK_SLOW_WAIT_S
hr status pause
check "pause while it runs: the runner stops, paused" '[ $PAUSE_RC = 0 ] && [ "$(state)" = paused ]'
hr resume pause
check "resume of a paused task: succeeded" '[ $RC = 0 ] && [ "$(state)" = succeeded ]'

# --- 9, 10. typed text is kept nowhere; a stop during an approval wait ---
SECRET=secret-typed-text
scn typed anthropic plan call:desk_look:'{"desk":"lab"}' call:desk_type:'{"desk":"lab","frame":"F1","intent":"type the name","text":"'$SECRET'"}' finish:obs-2 verdict:obs-2
TYPED=$HEADRUN_HOME
hr run --target lab --id typed --approve-tools -- "$REQ"
check "typing: succeeded, and the text reached the desk" '[ $RC = 0 ] && [ "$(state)" = succeeded ] && grep -q "$SECRET" "$DL"'
check "the typed text is nowhere in the task folder" 'nowhere "$SECRET" "$TYPED/tasks"'
scn stop anthropic plan call:desk_look:'{"desk":"lab"}' call:desk_type:'{"desk":"lab","frame":"F1","intent":"type the name","text":"'$SECRET'"}'
STOP=$HEADRUN_HOME
hr run --target lab --id stop -- "$REQ"
check "typing waits for approval" '[ $RC = 0 ] && [ "$(state)" = awaiting_input ] && [ "$(calls desk_type)" = 0 ]'
hr stop stop
check "stop: stopped" '[ $RC = 0 ] && [ "$(state)" = stopped ]'
hr resume stop
check "resume of a stopped task: exit 2" '[ $RC = 2 ]'
check "stopped in the approval wait: the text is nowhere in the task folder" 'nowhere "$SECRET" "$STOP/tasks" "$ALL"'

# --- 7. verify, and a changed event line ---
HEADRUN_HOME=$OKA
hr verify ok-a
check "verify: ok" '[ $RC = 0 ] && [ "$(jf "$OUT" ok)" = true ]'
EV=$OKA/tasks/ok-a/events.jsonl
sed '2s/"seq":2/"seq":2 /' "$EV" >"$T/ev.new" && cp "$T/ev.new" "$EV"
hr verify ok-a
check "verify after an edit of line 2: not ok, exit 3, names seq 2" '[ $RC = 3 ] && [ "$(jf "$OUT" ok)" = false ] && [ "$(jf "$OUT" bad_seq)" = 2 ]'

# --- a model that is down for a while: the task pauses; no key: refused ---
scn outage anthropic busy busy busy busy busy plan call:desk_look:'{"desk":"lab"}' finish:obs-1 verdict:obs-1
hr run --target lab --id outage -- "$REQ"
check "503 after every retry: the task is paused, not failed" '[ $RC = 0 ] && [ "$(state)" = paused ] && [ "$(jf "$OUT" failure)" = null ]'
hr events outage --limit 100
check "events: model_unavailable is recorded" 'printf "%s" "$OUT" | grep -q model_unavailable'
hr status outage
REV=$(jf "$OUT" revision)
unset HR_TEST_KEY
hr resume outage
RESUME_RC=$RC
hr status outage
check "resume with the key's variable unset: exit 2, the task untouched" '[ $RESUME_RC = 2 ] && [ "$(state)" = paused ] && [ "$(jf "$OUT" revision)" = "$REV" ]'
hr run --target lab --id nokey -- "$REQ"
NOKEY_RC=$RC
export HR_TEST_KEY=
hr run --target lab --id nokey -- "$REQ"
EMPTY_RC=$RC
export HR_TEST_KEY=$KEY
hr status nokey
check "run with the key's variable unset or empty: exit 2, no task made" '[ $NOKEY_RC = 2 ] && [ $EMPTY_RC = 2 ] && [ $RC = 2 ] && [ "$(jf "$OUT" error)" = "no such task" ]'
hr resume outage
check "resume once the model answers: succeeded" '[ $RC = 0 ] && [ "$(state)" = succeeded ]'

# --- 8. the key is nowhere ---
check "the key is in no output" 'nowhere "$KEY" "$ALL"'
check "the key is in no task folder or ini" 'nowhere "$KEY" "$T"/home-*'
check "the target's servers do not get the key's variable (desk_look reports it)" 'grep -q "env HR_TEST_KEY: absent" "$T/model-unat.log" && nowhere "env HR_TEST_KEY: present" "$T"/model-*.log'

if [ "$fail" = 0 ]; then
	echo "smoke: all ok"
else
	exit 1
fi
