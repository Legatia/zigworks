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
; secret = ANTHROPIC_API_KEY:anthropic   ; without it, the program's own sign-in
; base_url = http://127.0.0.1:4000       ; a gateway its model calls go through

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
- **It gets a home of its own** (`state/env/NAME/home`), where its
  sign-in or its key lives. The owner signs it in there once (`harness
  harness login NAME` opens the program in that home), or gives it a
  key through `secret =`.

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
2. **`claude-code` in a copy.** harnesses.ini, the definition's
   `harness:`, starting and reading the program, resume after a restart,
   the changes as an Apply/Drop item. No MCP for the worker yet.
3. **The proxy for workers:** the token per attempt, `ask`, `note`, the
   definition's servers.
4. **`codex`, then `acp`,** and the gate answering a worker's permission
   questions.

Later, when the first four show the need: workers writing to each other,
one job moving between harnesses, workers on a remote environment.

## Not checked yet

- What Claude Code's `--permission-prompt-tool` expects back, and the
  form of messages on its `stream-json` input.
- Codex's full list of `exec` flags, and how its MCP servers are set for
  one run.
- The command lines of the ACP adapters for Claude Code and Codex.
- Whether each program runs inside harness's sandboxes on all three
  systems (an AppContainer on Windows, `sandbox-exec` on macOS,
  bubblewrap on Linux), with a home that is not the owner's.
- Whether omnigate can serve these programs' model calls (`base_url`).

## Open questions for the owner

1. **Models only through omnigate?** An outside harness calls its own
   provider with its own sign-in or key. Either that rule gets an
   exception for workers, or workers are pointed at omnigate with
   `base_url` (if it can serve them), or both are allowed per harness.
2. **Sign-in or key?** A subscription sign-in is cheaper per task than a
   key, but each provider's terms say what an automated program may do
   with one. That is the owner's to read and decide; harness supports
   both.
3. **Which harness first?** The order above starts with Claude Code.
