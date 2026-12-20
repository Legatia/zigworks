# headrun: computer-use tasks run to a verified finish (design)

2026-12-20. Owner's request: "match NVIDIA NOCA and build better with Zig".

## Why

NVIDIA's NOCA (github.com/NVIDIA/NOCA, Apache-2.0, public December 2026)
is a research toolkit for computer-use agents: a Go CLI, a Python agent in
an OpenShell sandbox, and three Python HTTPS services on a separate target
machine. Its blog (2026-12-18) names five controls that keep such an agent
in scope: separation of authority, observation-bound actions,
reconciliation instead of replay, exact-call approvals, evidence-gated
completion. It reports Claude Opus 5.5 at 88.1% on OSWorld 1.0.

This repository already has the target side, in Zig:
- **headdesk**: a headless Wayland desktop, one static binary, with a box
  that keeps what apps write. NOCA's Linux controller is X11 only.
- **headsight**: sight and hands on macOS, Linux and Windows.
- **deskmcp**: desktops as MCP tools; every action names the frame it was
  decided on, and desktops it starts are frozen, so nothing is drawn
  between a look and an action. NOCA's equivalent is optimistic
  concurrency with a 30-second lease and a live preflight.
- **headterm**: terminals as MCP tools.
- **kvmmcp**: a machine through a hardware keyboard, mouse and capture
  card, which NOCA has no equivalent of.

What is missing is NOCA's task runtime: a typed plan with requirements,
steps run with tools, approvals bound to the exact call, reconciliation of
uncertain actions after a crash, completion only on cited evidence,
budgets, and pause/resume/stop that survive a process exit. headrun is that
runtime, as one Zig binary that drives deskmcp and headterm over MCP.

## Goals

1. `headrun run` takes a request and a target, plans it, runs it and stops
   at a verified result, a failure, or a question.
2. The five controls, each with a test that fails without it.
3. Everything a task needs to continue is on disk; a killed runner loses
   only the call in flight, and that call is reconciled, never replayed.
4. One static binary, no Python, no Docker, no database library.
5. Better than NOCA where Zig and this repo allow it (below).

Non-goals for phase 1: browser profile (a browser runs on the desktop and
is used through it), parallel steps, provisioning VMs, the OSWorld runner,
harness integration. They are later phases.

Anti-goals: headrun never holds a model key in a file it writes, never
sends a key to a target, never marks a task succeeded because a model said
so, never replays an action whose outcome is unknown.

## Where headrun is better than NOCA

- **Exact observations.** deskmcp's frozen desktops make the frame an
  action names the frame on screen when it runs; there is no lease to
  expire and no race to preflight.
- **A tamper-evident record.** Each event line carries the SHA-256 of the
  line before it; `headrun verify ID` checks the chain and every artifact's
  hash. NOCA's SQLite event log can be edited without a trace.
- **One binary.** NOCA needs Go, Python, uv, Docker and OpenShell. headrun
  is one Zig binary plus the existing deskmcp, headdesk and headterm.
- **Wayland and hardware targets** through headdesk and kvmmcp (kvmmcp
  targets come in a later phase).

## How it works

```
headrun run ──▶ planner (model) ──▶ plan: requirements + steps
     │
     ├─ for each step: executor (model) ◀─▶ tools of its profile
     │        desktop: deskmcp over MCP stdio     terminal: headterm over MCP stdio
     │        every tool result is an observation obs-N, kept with its picture
     │
     ├─ acting call ─▶ approval? ─▶ recorded in_flight ─▶ call ─▶ done/failed
     │
     └─ assessor (model) ─▶ each requirement: satisfied/unmet/unknown + cited observations
              └─ headrun checks the citations; only then "succeeded"
```

### Configuration (`$HEADRUN_HOME/headrun.ini`, default `~/.config/headrun`)

```ini
[model planner]
api = anthropic            ; anthropic | openai (OpenAI-compatible chat completions)
url = https://api.anthropic.com
model = claude-opus-5-5
key_env = ANTHROPIC_API_KEY ; the key is read from this environment variable, never from a file

[model executor]           ; optional: the planner's when absent
...

[target lab]
desktop = deskmcp          ; command line of an MCP server with deskmcp's tools
desk = lab                 ; the desktop's name in deskmcp's desks.ini
terminal = headterm mcp    ; optional: command line of headterm's MCP server
```

The assessor uses the planner's model. Task state lives in
`$HEADRUN_HOME/tasks/ID/`.

### Commands (each prints one JSON object; exit 0 ok, 1 usage, 2 refused, 3 failed)

| Command | Does |
|---|---|
| `run --target T [--id ID] [--approve-tools] [--max-steps N] [--max-turns N] [--max-requests N] -- REQUEST` | Creates and runs a task in the foreground until it ends, pauses or asks. |
| `status ID`, `result ID`, `list` | Saved state; no model call. |
| `events ID [--after SEQ] [--limit N]` | The event log, paged. |
| `respond ID --request R (--approve \| --deny \| --answer TEXT)` | Answers the open request. |
| `resume ID` | Continues a paused, awaiting or interrupted task. |
| `pause ID`, `stop ID` | Written as a control file; the runner acts on it before its next model request. |
| `replan ID -- TEXT` | Adds instructions; the plan is replaced once a valid one exists. |
| `verify ID` | Checks the event chain and the artifacts' hashes. |

### Task state

States: `planning`, `running`, `paused`, `awaiting_input`, `interrupted`,
`succeeded`, `failed`, `stopped`; the last three are final. Allowed moves
are a table; anything else is refused and changes nothing.

`task.json` is rewritten whole, atomically (temp file, fsync, rename,
fsync of the folder), with a `revision` that must match the one read.
`events.jsonl` is appended and fsynced; each line has `seq`, `time`,
`kind`, its data, and `prev`: the SHA-256 of the previous line (the first:
of the task ID). Pictures go to `artifacts/SHA256.png`. A runner holds an
exclusive lock on `lock` for its whole life; a second runner on the same
task is refused.

### The plan

The planner answers one JSON object:
`{"requirements":[{"id":"r1","text":...}],"steps":[{"id":"s1","description":...,"profile":"desktop"|"terminal","depends_on":["s0"]}]}`.
headrun checks: ids unique and `[a-z0-9_-]{1,32}`, dependencies known and
acyclic, profiles available on the target, at least one requirement, at
most `max_steps` steps. A bad plan is sent back with the reasons, twice at
most; then the task fails with `plan_invalid`. Steps run one at a time in
dependency order.

### A step

The executor gets the request, its step, the requirements, and a ledger of
earlier steps (outcome, the state they left, their facts with cited
observation ids; full observations only through `step_details`). Its tools
are the profile's server tools plus:

- `finish_step {outcome: "done"|"failed", state, facts:[{text, evidence:[obs ids]}]}`
- `ask_person {question}`: pauses the task as `awaiting_input`.
- `step_details {step_id, page}`: earlier observations, read only.

Each tool result becomes an observation `obs-N` with the step, the tool,
its arguments (typed text kept as its length only), the result text, its
pictures as artifacts, and a status: `read`, `in_flight`, `done`, `failed`,
`denied`, `uncertain`. A model turn that ends without `finish_step` is
asked to finish; `max_turns` turns per step, then the step fails with
`turn_budget_exhausted`.

### Reads and acts

A call is a read when its server marks the tool `readOnlyHint: true` and
not destructive (deskmcp's looks, finds, waits; headterm's screen, list,
wait). Every other call is an act. Unknown tools are acts.

### Approvals bound to the exact call

An act needs approval unless the task runs with `--approve-tools`. The
task pauses as `awaiting_input` with a request
`{id, call_id, step_id, tool, args_sha256, args (typed text as length), frame, plan_version}`.
`respond --approve` approves that request only. On resume the call runs
only if the model's pending call still has the same tool and the SHA-256
of the same canonical arguments, the plan version is unchanged, and (for
deskmcp) the frame it names is still the desktop's frame (deskmcp refuses
it otherwise; headrun records the refusal and re-asks the model). A deny
returns "the person did not allow this" to the model. A response to a
request that isn't open, or a second identical response, changes nothing.

Always asked, even with `--approve-tools`: a deskmcp call that says
`irreversible: true`. `--approve-tools` is saved with the task and dropped
when a task is recovered from `interrupted`.

### Reconciliation instead of replay

Before an act is sent, its observation is written with status `in_flight`
and fsynced; after, `done` or `failed`. A transport error after sending
makes it `uncertain`. When a runner finds its task `planning` or
`running` with no live runner (the lock is free), the task becomes
`interrupted`; on `resume`, every `in_flight` observation becomes
`uncertain` and the task asks the person what took effect (a request with
the call, its intent and the frames before). The answer goes to a replan
with "verify the target first". Nothing uncertain is sent again by
headrun. With `--unattended`, no question: it replans to verify, at most
3 times, then fails with `reconcile_exhausted`.

### Completion only on evidence

When every step is done, the assessor gets the requirements, the steps'
outcomes and facts, the observations of the current plan (text, and up to
8 pictures, the latest first) and answers
`{"conclusion":..., "requirements":[{"id":"r1","status":"satisfied"|"unmet"|"unknown","reason":...,"evidence":[{"step_id":"s1","observation_id":"obs-7"}]}]}`.

headrun accepts it only if every requirement appears once, and every
`satisfied` one cites at least one eligible observation. Eligible: it
exists, belongs to a step of the current plan that is done, its status is
`read` or `done`, and its artifacts still hash to their names. Citation
errors go back to the assessor twice at most; then the task pauses with
`assessment_invalid`. An `unmet` or `unknown` requirement makes a replan
(at most 3 per task, then `failed` with `requirements_unmet`). The task is
`succeeded` only when all are `satisfied` and no observation is `uncertain`
or `in_flight`.

### Budgets

`max_steps` (default 50), `max_turns` per step (default 40),
`max_requests` per task (default none). Counts are saved and carry over a
resume; a resume with other limits takes the stricter.

### Configuration is part of a task

The task records a SHA-256 of its models (api, url, model) and target
(commands, desk). `resume` with a different one is refused. Keys are not
part of it.

### Models

Anthropic Messages API (`x-api-key`, tools, base64 PNG images) and
OpenAI-compatible chat completions (`Authorization: Bearer`, tools, image
data URLs). One request at a time; retries on 429, 5xx and connection
errors, 4 at most, within 120 s, honouring a numeric `Retry-After`; each
try counts against `max_requests`.

## Tests (no real model, no real key, ever)

- Unit tests with a scripted model and a scripted MCP server in process.
- `scripts/smoke.sh`: the built binary against a stand-in model server
  (Python, both APIs, answers from a script file) and a stand-in MCP
  desktop server (Python, deskmcp's tool shapes, frames). It covers a
  success with citations, a refused citation, an approval round, a crash
  (kill -9 between in_flight and done) and its reconciliation, pause,
  stop, a changed configuration refused, and `verify` finding a changed
  line.
- CI: a row for headrun on Linux, macOS and Windows.

## Later phases

2. Targets: deskmcp over SSH (bring your own machine), `headrun target`
   to make a Lima VM with headdesk, many tasks over many targets from one
   command (`headrun batch`).
3. kvmmcp and headsight targets; a browser profile through CDP.
4. A runner for OSWorld-style task files and evaluators; the owner runs it
   with real keys.
5. harness: headrun as an MCP server (`task_start`, `task_status`,
   `task_respond`), its requests shown where harness asks.

## Calls made without the owner (state them, they can be changed)

- The name `headrun`.
- A new program rather than a part of harness: it is a research and
  automation runner like NOCA, and harness can drive it later over MCP.
- Files and a hash chain instead of SQLite.
- Steps run one at a time in phase 1.
