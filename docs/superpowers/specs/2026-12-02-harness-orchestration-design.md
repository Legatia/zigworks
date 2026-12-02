# harness: orchestration under `delegate` (draft)

2026-12-02. Status: design, nothing built. Builds on the README's
"Helpers", "Agent definitions", "Environments" (Try in a copy), "Inbox",
"Workflows" (state on disk) and "For other agents (the proxy)".

The owner's calls so far:

- Orchestration happens under `delegate`, one layer below what the owner
  talks to. The owner talks to the agent (Alfie); the agent decides how
  work is split.
- harness should be able to use other harnesses (Claude Code, Codex) as
  the ones it delegates to.
- An outside harness uses its own valid sign-in. harness doesn't lend it
  a model, a key or a gateway.
- harness is the one agent above all the others: they work for it, and
  none of them is talked to directly.

Every other choice below is the builder's and is marked **Call**. Open
questions for the owner are at the end.

## Intent

Today `delegate` hands up to 8 tasks to helpers. A helper is a run of
harness's own loop, ends with the turn that started it, and can't be
asked or told anything on the way. That is enough for research across a
few sources. It is not enough for work that takes an hour, that should
survive a restart, or that a model does best in its own harness (a
coding model in Claude Code or Codex).

This adds two things to `delegate`, and nothing above it:

1. **Jobs:** a delegated task that outlives its turn, is kept on disk,
   and reports back to the conversation when it is done.
2. **Outside harnesses as helpers:** an agent definition can say that
   its runs are done by another harness. harness starts that program,
   watches it, keeps it in a box, and reads its answer.

The owner still sees one agent. The gate, the limits, the log, the
inbox and the Work topic apply to a job as they do to a helper.

## Should harness get connectors for other harnesses?

Yes, but they are a third kind of thing, beside MCP servers and
environments:

| | What it gives the agent | File |
|---|---|---|
| MCP server | tools: one call, one answer | mcp.ini |
| environment | a place where commands run | environments.ini |
| **harness** (new) | a worker: a task goes in, it works for minutes with its own tools and model, an answer comes out | harnesses.ini |

An MCP connector can't do this job. A tool call is one request and one
answer; a worker is a session that runs many steps, may ask something on
the way, can be resumed, and changes files. (Codex once offered itself
as an MCP server; its documentation says that command was removed.)

**Call:** two built-in connectors and one general one, picked by `kind`:

- `claude-code`: the `claude -p` command line with
  `--output-format stream-json`. Its lines give the session's id, each
  step, and a result with the answer, the turns, the tokens and the
  cost.
- `codex`: `codex exec --json`. Its lines give the thread's id, each
  item (a command, a file change, a message) and the tokens.
- `acp`: the Agent Client Protocol (JSON-RPC over the program's stdin
  and stdout), which Gemini CLI speaks and for which adapters for
  Claude Code and Codex exist. One connector for every harness that
  speaks it, and the only one of the three where the worker asks
  permission for each tool call in a way harness can answer.

```ini
; harnesses.ini
[claude-code]
kind = claude-code
command = claude

[codex]
kind = codex
command = codex

[gemini]
kind = acp
command = gemini --acp
```

A definition names the harness that does its runs:

```markdown
---
name: coder
description: Changes code in a copy of the workspace and runs its tests.
harness: claude-code
environment: try
seconds: 3600
---
Work only on what the task names. Run the tests before you answer. Say
what you changed and what you did not check.
```

The agent delegates as it does now: `{"task": "...", "agent": "coder"}`.
It doesn't need to know which program does the work.

## The agents the owner named (read 2026-12-02)

From each project's own documentation and repository. None of them was
run; names of flags and fields are as the pages gave them.

| Named | What it is | Speaks ACP | One task from the command line | A running service to call | Answering its permission questions |
|---|---|---|---|---|---|
| Claude Code | Anthropic's coding harness | through an adapter | `claude -p --output-format stream-json`, `--resume ID` | no | a permission tool, or ACP |
| Codex | OpenAI's coding harness | through an adapter | `codex exec --json`, `codex exec resume ID` | `codex app-server` | not in `exec`; ACP |
| "grokbot" | **Grok Build** (`grok`), xAI's coding harness. **Grok Bot**, xAI's cloud agent, has no documented way in. | yes: `grok agent stdio` | `grok -p --output-format streaming-json`, `--resume ID` | `grok agent serve` (WebSocket) | ACP |
| "muse" | **Muse Code** (`muse`), Meta's coding harness | yes, marked experimental: `muse acp` | `muse exec --json`, `--session-id ID` | `muse serve` (its own protocol over stdin and stdout) | its own protocol (`approval/decide`), or ACP |
| Hermes | Nous Research's personal agent | yes: `hermes acp` | `hermes chat -q ... --format stream-json`, `--resume ID` | an HTTP API (`/v1/runs`, its events, `.../approval`, `.../clarify`) | ACP, or the HTTP API |
| OpenClaw | a personal agent with its own gateway | yes: `openclaw acp`, but only beside its running gateway, and it refuses MCP servers given for one session | `openclaw agent exec --json` (one answer, no events) | its gateway (WebSocket; an HTTP API when switched on) | the gateway (`exec.approval.resolve`), or ACP |
| "openbot" | not certain. Most likely **OpenBot** by CopilotKit, a self-hosted workspace of bots; another project of the same name is itself an orchestrator of other harnesses. | not mentioned | none | a REST API, with approvals and questions as endpoints | its REST API |

Three things follow:

- **ACP reaches six of the seven** with one connector, and it is the one
  way in where the worker asks before each tool call and harness
  answers. Over ACP the MCP servers of a session are given when the
  session starts, so the proxy and its token for one attempt go in
  there, with nothing written into the worker's own settings (OpenClaw
  is the exception).
- **They are two kinds of worker.** A coding harness (Claude Code,
  Codex, Grok Build, Muse Code) is a program harness starts for one
  task, in a box. A personal agent (Hermes, OpenClaw, OpenBot) is
  somebody's whole agent: it has its own memory, channels, schedule and
  gateway, and is already running. harness can start Hermes and
  OpenClaw for one task too, but then they are only another model loop;
  what makes them worth calling is what they already hold.
- **Every one has a folder that holds its sign-in** and can be pointed
  elsewhere (`GROK_HOME`, `HERMES_HOME`, `OPENCLAW_STATE_DIR`, a `HOME`
  of its own for Muse Code), so "its own sign-in in its own home" works
  for all of them. Claude Code's and Codex's are still to be checked.

**Call, replacing the three kinds above:**

| `kind` | For | How harness talks to it |
|---|---|---|
| `acp` | the default: Grok Build, Hermes, Muse Code, and Claude Code and Codex through their adapters | starts the program, speaks ACP on its stdin and stdout |
| `claude-code`, `codex` | the same two without an adapter (the adapters are separate programs that need Node) | their command lines, as described above |
| `service` | a personal agent that is already running: Hermes's HTTP API, OpenClaw's gateway, OpenBot's REST API | calls its address with a token from a stored secret; a small reader per service |

A `service` worker is not in a box: harness didn't start it and can't
see what it does. For such a worker:

- harness controls only what it sends (the task, and nothing of the
  owner's that the task doesn't name);
- it gets no proxy token, so it reaches none of the owner's servers
  through harness (it has its own);
- its answer is outside text, as for every worker;
- the gate decides the hand-over itself: `delegate` to a `service`
  worker asks by default, and the question shows the task as it will be
  sent.

```ini
[grok]
kind = acp
command = grok agent stdio

[hermes]
kind = acp
command = hermes acp

[house-hermes]              ; a Hermes that is already running
kind = service
speaks = hermes
url = http://127.0.0.1:8642
secret = house-hermes       ; its API key, a stored secret
```

## Jobs

`delegate` gets one more field on a task: `"later": true`.

- Without it, nothing changes: the helper runs inside the turn and its
  answer is the tool's result.
- With it, the task becomes a job. The tool answers at once with the
  job's number, and the turn goes on or ends.
- A definition with `harness:` is always a job (**Call**: an outside
  harness's run is too long to hold a turn open).

**On disk**, in the workflows' pattern: `state/jobs/N/` keeps `task` (the
task as given, who delegated it, the conversation), `state` (rewritten
whole before harness acts on a change) and `journal` (a line per event).

**Attempts.** Each start of a job is an attempt with its own number
(`12.1`, `12.2`). Everything a worker sends carries its attempt's
number, in the token it is given. A result or a question from an attempt
that is no longer the job's current one is dropped and logged. So a
worker that hangs, is replaced, and wakes up later can't overwrite the
newer attempt's work.

**Start is written before it happens.** `state` says "attempt 2 to
start" before the program is started, and "started, session ID" after.
After a crash or a restart:

- an attempt that was to start is started;
- an attempt that had started and works in a copy (see The box) is
  taken up again in its own session (`--resume ID`, `codex exec resume
  ID`), because nothing it did has left the copy yet;
- a job of harness's own loop that only reads runs again; any other
  asks first, an `interrupted` item, as a workflow's step does.

**When it ends,** the answer goes to the conversation the job belongs
to, as an event for the agent ("Job 12 (coder) finished: …", as data
from outside, never as instructions). The agent's next turn there
starts with it, at once if nothing else is running. **Call:** the agent
gets it, not the owner directly, so the owner hears one voice; a job
that ends when the conversation is private or gone posts one line to
`main` instead.

**Limits** (config.ini `[jobs]`): at once (3), a job's seconds (3600
unless its definition says), its cost where the harness reports one,
jobs a day (20), and how long a finished job is kept (30 days). A
definition's `parallel` still counts.

**Commands.** `/jobs` lists them with what each waits on; `/job N` shows
one and its journal; `/job stop N`; `/stop` in the conversation stops its
jobs too, asking first when one has run over a minute (**Call**).

## The box an outside harness runs in

An outside harness has its own tools: it reads and writes files and runs
commands without asking harness. The gate can't decide those calls one
by one, in general. So the first wall is where the program runs:

- **Its files are a copy.** A definition with `harness:` must name an
  environment with `workspace = copy` (README, "Try in a copy"), or
  `workspace = ro` for a worker that only reads. Each attempt gets its
  own copy, so several workers never write the same files. What it
  changed comes back as the inbox item harness already has: the list of
  files, the check's result, and Show, Apply, Drop. `apply = check`
  applies at once when the check passes.
- **It runs in a sandbox**: no home folder of the owner's, no data
  folder, no stored secret but the ones its section names. It needs the
  network for its model, so the sandbox has `network = on`; on macOS and
  Windows it then still can't reach this machine, except the proxy (see
  below), which harness opens to it alone.
- **It has its own sign-in** (the owner's call). Its home is a folder
  of its own (`state/env/NAME/home`), and the owner signs the program in
  there once: `harness worker login NAME` starts the program in that
  home, in the terminal, and the owner does what the program asks.
  harness never sees, stores or types that sign-in, and gives the
  program no key of its own. So "models only through omnigate" holds for
  harness's own runs; a worker's model calls are the worker's.
- **A sign-in that isn't valid stops the job before it starts.** `harness
  worker check NAME` runs the program's own status command (or a
  one-line task) in its home; `harness doctor` and `/status` show each
  worker as signed in, not signed in, or not installed. A job for a
  worker that isn't signed in is refused with one line naming the
  command above, and a sign-in that runs out mid-job ends the attempt
  with the same line and an inbox item, never a silent retry.

The second wall, where the harness offers one, is its own permission
question, answered by the gate:

| Connector | Each tool call of the worker |
|---|---|
| `acp` | asked of harness (`session/request_permission`): the gate decides as for a helper's call, and what it asks is an inbox item |
| `claude-code` | its `--permission-prompt-tool` names a tool of harness's proxy, which the gate answers the same way; until that is checked, it runs with edits allowed and commands as its sandbox allows |
| `codex` | no way to answer from outside in `exec`: it runs with `--sandbox workspace-write`, inside the box |

**Call:** the box is what the design relies on. The second wall is added
where it works and is never the only one.

## What the worker may reach of the owner's

Nothing but through the proxy. Each attempt gets harness's MCP proxy as
its only MCP server (`--strict-mcp-config --mcp-config` for Claude Code;
its config's `mcp_servers` for Codex), with a token made for that
attempt, kept only in memory and in the worker's environment, and dead
when the attempt ends.

- A call through it is decided as a call of the definition
  (`agent:coder`), delegated by whoever delegated the job, so
  `[agent:coder]` rules, grants and folder roles apply as they do to a
  helper.
- It sees the servers its definition's `tools` name, and never money
  tools (as for helpers).
- It also sees three tools of harness's own, for talking:

| Tool | What it does |
|---|---|
| `ask` | a question to whoever delegated the job; the worker waits for the answer |
| `note` | a line of progress for the journal and the Work topic; no answer |
| `done` | (optional) the answer in a form harness reads, when the harness's own last message is not enough |

## Talking to a worker

Orchestration tools let agents talk in one of two ways: the caller
waits for a return value, or every agent has a mailbox. Jobs are
the second, with the agent as the post office. **Call:** workers don't
write to each other in the first version.

- **Worker to agent:** `ask`. The question goes to the conversation as an
  event ("Job 12 asks: which branch?"), and the agent's turn answers it
  with the `job` tool, or asks the owner with `ask_owner` and passes the
  answer on. With no answer in the job's `ask_seconds` (600), the worker
  is told so and decides itself.
- **Agent to worker:** the `job` tool: `answer N TEXT`, `tell N TEXT`
  (kept in the job's `inbox` file and given to the worker when its
  current step ends: a new message in the same session), `stop N`,
  `list`, `show N`.
- **After the job ended:** `tell N` starts a new attempt in the same
  session, so the worker still has what it read and its provider's
  prompt cache.

## The log, the Work topic and what things cost

- Every job, attempt, question and answer is a line in the hash-chained
  log, with the job's number, its definition, the harness and the
  delegating run (`parent`), as helpers' lines have.
- A worker's own steps are kept as their kinds and sizes (a command, a
  file change, a search), not their text, in the journal: enough to see
  what it did, without copying a whole session into the log.
- The Work topic gets one post when a job starts and one when it ends,
  built from the log, as for `delegate` today.
- Tokens and cost come from the harness's own result (`total_cost_usd`
  and `usage` from Claude Code, `usage` from Codex) and count toward the
  day's limits.

## What a worker says is outside text

A worker read files and pages nobody checked. Its answer, its questions
and its notes enter the agent's context as data from outside, under the
existing rule (README, "Prompt injection"): shown as they are, never
followed. A job's answer can't start a call the gate would ask about
without that call being asked.

## Build order

1. **Jobs for harness's own helpers.** `later`, `state/jobs`, attempts,
   the event back to the conversation, `/jobs`, the `job` tool. No
   outside program. This is "helpers that report back later" from the
   README's not-yet list.
2. **The `acp` connector, in a copy.** harnesses.ini, the definition's
   `harness:`, `harness worker login` and `check`, starting the program,
   the gate answering its permission questions, resume after a restart,
   the changes as an Apply/Drop item. First with one program that speaks
   ACP itself, then the others.
3. **The proxy for workers:** the token per attempt given when the
   session starts, `ask`, `note`, the definition's servers.
4. **`service` workers:** Hermes's HTTP API first (it has runs, events,
   approvals and questions as endpoints), then OpenClaw's gateway.
5. **`claude-code` and `codex` without adapters,** if the adapters turn
   out to be a burden.

Later, when the first four show the need: workers writing to each other,
one job moving between harnesses, workers on a remote environment.

## Not checked yet

- What Claude Code's `--permission-prompt-tool` expects back, and the
  form of messages on its `stream-json` input.
- Codex's full list of `exec` flags, and how its MCP servers are set for
  one run.
- The command lines of the ACP adapters for Claude Code and Codex, and
  where those two keep their sign-in.
- Everything in the table of named agents: read, not run. In
  particular each program's ACP as it really behaves (Muse Code calls
  its own experimental), and OpenBot's API, of which only part was read.
- Whether each program runs inside harness's sandboxes on all three
  systems (an AppContainer on Windows, `sandbox-exec` on macOS,
  bubblewrap on Linux), with a home that is not the owner's.

## Open questions for the owner

1. **Which programs were meant?** "grokbot": Grok Build (the terminal
   harness, which can be driven) or Grok Bot (the cloud agent, which has
   no documented way in). "openbot": CopilotKit's OpenBot, or another.
   "muse": taken as Muse Code.
2. **Which worker first?** The build order starts with one that speaks
   ACP itself (Grok Build or Hermes), then Claude Code through its
   adapter.
3. **Each provider's terms** say what an automated program may do with a
   subscription sign-in. That is the owner's to read for each worker
   they sign in.
