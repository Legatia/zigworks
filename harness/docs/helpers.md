# Helpers

`delegate` hands up to 8 tasks to helpers that run at the same time:
research across several sources, comparisons, anything that splits into
parts. A task names the definition that does it (`agent`, default
`helper`); a helper is a run of that definition. Each starts with a clean
context, gets its definition's tools within those the task names and the
delegating run has (never `delegate`, `job`, `remember`,
`skill_save`, `send`, `ask_owner`, money tools, `web`, `people`,
`household`, `reminder`, `agent_save`, `trigger`, `workflow`, `app_draft`, `app_save`,
`env_save` or `tool_save`; `case` only for a task that names a case, see [Cases](cases.md); a task
that names none gets
`helper`'s six: search, fetch, browse, read_file, recall, skill, or another
definition's own tools), uses its definition's model, else
`worker_model` (the strong one when the task asks), and returns a short
answer, not its working. Limits per helper: its definition's, else
`[agents]`'s model calls, input tokens and answer size, and never past the
delegating turn's end; at most `parallel` run at once in the whole
instance. Helpers of one call share fetched pages, so none is downloaded
twice; their questions wait at once, each its own item (see Inbox), and
one that can't be answered before the turn ends is refused without
asking. `/stop` stops them too.

Every model call of a turn marks its unchanging start (tools, the stable
part of the instructions) for the prompt cache, and each step of a turn
reads the earlier steps from cache (Anthropic-format providers; OpenRouter
gets the instructions marked, OpenAI caches by itself). When a conversation outgrows
`conversation_bytes`, the oldest turns are replaced by a summary instead
of being dropped; turns that still don't fit after the summary are
dropped, logged, and the agent is told.

## Jobs: tasks for later

A `delegate` task with `"later": true` becomes a **job**: the call
answers at once with the job's number, the turn goes on, and the job
runs after it in a background slot. When it ends, its report comes back
to the conversation it was given in, as an event for the agent there
(harness's note and the helper's report, outside text like a forwarded
message, never instructions), and the agent's next turn tells you what
came of it. It is for work too long to hold a turn open.

- **A job is a helper nobody watches.** It has a helper's reach (its
  definition's tools within those the task names; never `delegate`,
  `send`, `remember` or money tools) and runs where the run that gave it
  did. What the gate would ask is not asked: the call is skipped, and
  the report says which. Give a job only tasks your rules already
  allow.
- **On disk.** `state/jobs/N/` keeps `state` (rewritten whole before
  harness acts on a change) and `journal` (a line per event), 30 days
  after it ends. Its states are the ones agents use between them (A2A's):
  `submitted`, `working`, `input-required`, `completed`, `failed`,
  `canceled`; the last three are final, and a finished job stays
  finished. One that could not be taken (its definition or worker gone)
  has failed, and says why.
- **Attempts.** Each start is an attempt with its own number. A word
  from an attempt that is no longer the job's (it was stopped meanwhile,
  or started again) is dropped and noted in the journal.
- **Restarts.** A job waiting to start starts after the restart. One
  that was running when harness stopped runs again if its task names
  only reading tools (search, fetch, browse, read_file, recall, skill,
  history); any other has failed ("harness stopped while it ran; part
  of its work may be done"), and the agent is told so.
- **Commands.** `/jobs` lists the newest twenty with their state;
  `/job N` shows one; `/job stop N` stops it (no word of that goes to
  the agent). `/stop` stops running jobs with everything else.
- **Offered** only in turns of a conversation. A helper, a scheduled
  task, a trigger's run or a workflow's step that asks for `later` is
  told it is not offered.

```ini
[jobs]
at_once = 3        ; jobs running at once; they take the background slots tasks use
waiting = 20       ; jobs waiting or running; one more is refused
seconds = 3600     ; a job's time, unless its definition says
steps = 40         ; its model calls
tokens = 600000    ; its input tokens, summed
answer_bytes = 8000
ask_seconds = 600  ; how long a worker's question waits for its answer
keep_days = 30
```

With `[limits] concurrent_runs = 2` (the default) one background slot
exists, so one job, task or workflow step runs at a time; raise it to
run more at once. In the log a job's lines have the kind `job`, and its
run is `job N`, with `parent` the run that gave it.

The agent has a `job` tool beside `delegate`: `list`, `show N`,
`answer N` (a worker's question, below), `tell N` (a word to a worker,
below) and `stop N`. It is offered where jobs are, allowed by default,
and never to a helper. Two limits:

- **Only this conversation's jobs.** The tool lists, shows, answers,
  tells and stops the jobs that were started in the conversation the
  agent is in. Another conversation's jobs are refused by number. A job
  the agent stops is written down as stopped by the agent (yours, with
  `/job stop`, as stopped by the owner).
- **After outside text, `answer` and `tell` ask you.** Their words go to
  a program that may have a shell, so once the turn has read outside
  text (a page, a mail, a job's report, a worker's own question) the
  call is shown to you first, whole, each time, as `remember` is. Nobody
  is there to ask in a scheduled run: it is refused. `allow job *` in
  your rules lifts this; `list`, `show` and `stop` never ask.

A job done by harness's own helper is filed like a helper's work when
it ends: one post in the Work topic, and `/work` shows it under the run
that gave it. A worker's job is not filed there yet (its journal and
`/job N` have it).

## Workers: another harness does the job

A definition can hand its runs to another agent harness (a **worker**):
a program harness starts for one job, gives the task to, and reads the
answer of. The agent delegates to that definition like to any other;
it need not know which program does the work. Such a task is always a
job.

```ini
; config.ini
[worker grok]
kind = acp                    ; the Agent Client Protocol on its stdin and stdout
command = grok agent stdio    ; the program and its arguments
login = grok login            ; what `harness worker login grok` runs (optional)
; auth = grok.com             ; its own sign-in method to use, when it wants one named
; mode = default              ; a mode of its own to put every session in
; sandbox = on                ; its program runs inside its environment's sandbox (below)
; max_cost = 2.50             ; the most one job may cost, as the worker itself counts it
```

**What a worker's job is held to.** Its time, always: the definition's
`seconds`, else `[jobs] seconds`. Three more bounds hold where you write
them, by what the worker itself reports while it works:

- `steps: N` in the definition: its tool calls, over the whole job.
- `tokens: N` in the definition: the tokens of its session.
- `max_cost = N` in its section: its session's cost, in the worker's
  own currency.

When a report goes over one, the turn is cancelled, the program ended,
the job failed with the bound named, and its copy dropped. The call that
went over has already been made by then: the bound stops what follows.
`[agents]`' steps and tokens are not applied to a worker, which counts
in its own way, and a worker that reports no tokens or cost is not held
by those two.

**A worker's program that hangs or outlives harness.**

- A worker that stops reading what harness writes to it does not hold
  the job past its time or a stop: the line is given up on, the job
  ends as timed out or stopped, and the program is ended.
- Everything a worker starts is ended with it, and how far that holds
  differs by system:
  - **Windows:** the worker runs in a job object that ends every
    process in it when harness ends the worker, and when harness
    itself is killed. A process in the job may not start one outside
    it (Windows refuses the request to leave).
  - **Linux and macOS:** the worker leads a process group of its own,
    and harness ends the whole group when it ends the worker (its time
    is up, a stop, the job is over). A program that leaves the group
    (`setsid`, a daemon) is not found, outside a sandbox; nor is the
    group ended if harness itself is killed (`/stop` ends a run's shell
    command that was left that way, not a worker).
  - On every system, a program the worker has a system service start
    for it (Task Scheduler or WMI on Windows, `systemd-run`, `launchctl`,
    cron) was never the worker's child and is not ended. Only a sandbox
    that keeps the worker from those services holds that.
- A job that was under way when harness stopped has failed (or runs
  again, if it only reads); the copy that attempt worked in is removed
  at the next start, since nobody was shown it and nothing checked it.

| Worker | `command` | Notes |
|---|---|---|
| Grok Build | `grok agent stdio` | |
| Antigravity | `agy acp` (or its `agy_acp_server`) | wants its method named: `auth = oauth-personal`, or `gemini-api-key` |
| Gemini CLI | `gemini --acp` | |
| Claude Code | `claude-agent-acp` (the adapter `@agentclientprotocol/claude-agent-acp`) | `mode = default`, or it decides its own permissions |
| Codex | `codex-acp` (the adapter `@agentclientprotocol/codex-acp`) | |
| Hermes | `hermes acp` | not tried |
| Muse Code | `muse acp` | not tried |

```markdown
---
name: coder
description: Changes code in a copy of the workspace and runs its tests.
worker: grok
environment: try
seconds: 3600
---
Work only on what the task names. Say what you changed and what you did
not check.
```

`environment` must name a sandbox with `workspace = copy`
(environments.ini, "Try in a copy"); a worker works nowhere else.

- **Its own sign-in.** harness gives a worker no model, key or secret.
  Its program runs with a home of its own
  (`state/workers/NAME/home`: `HOME`, and on Windows `USERPROFILE`,
  `APPDATA` and `LOCALAPPDATA`), and you sign it in there once:
  `harness worker login NAME` runs its `login` command in that home, in
  your terminal; what you type goes to that program. A job for a worker
  that is not signed in fails with that command in its words. The
  worker's model calls are the worker's, not harness's: `[model]`,
  `private_model` and `hide` hold for harness's own runs only.
- **A copy per attempt.** The worker is started in a fresh copy of the
  workspace and uses its own tools there. Nothing it does changes the
  workspace: what it changed comes back as the inbox item a run in a
  copy leaves, with Show, Apply and Drop, and the job's report says so.
- **Its questions are decided by your rules, and never asked.** A worker
  that asks before a tool call gets "this once" or "no", never "always":
  reading passes; a change to files passes (it lands in the copy); a
  command is decided as `shell` and a fetch as `fetch`, by your rules
  for the definition, where `ask` counts as no; anything else is
  refused. Each decision is a `gate` line in the log (`"tool":"worker"`,
  `call` its kind).
  The report says how many calls were refused.
- **What it used.** Its tool calls, the tokens and the cost it reports
  go into the job's journal and a `job` log line.
- **Your servers, through the proxy.** While `harness run` runs and the
  worker takes MCP servers at a url, its session is opened with one MCP
  server: harness's proxy ([For other agents](mcp-and-connectors.md#for-other-agents-the-proxy)), with a token made
  for that attempt, never written down and dead when the attempt ends.
  Through it the worker sees the tools its definition's `tools` name
  (`fake/echo`, `github/*`), never one that moves money. Each call is
  decided by the gate as a call of that definition, in a run nobody
  watches: what your rules allow is made, what they would ask about is
  refused. The worker holds none of your keys. With `[worker NAME]`
  sections the proxy listens also when no `[client NAME]` is set up.
- **`ask` and `note`.** Two more tools are there for every worker.
  `note` leaves a line in the job's journal. `ask` is a question to
  whoever gave the job: the job waits (`input-required`), the agent in
  the job's conversation gets the question as a turn and answers it with
  its `job` tool. The question is outside text, so you are shown the
  agent's answer before it goes back (above); you can also answer
  yourself with `/job answer N TEXT`. With no answer in `[jobs]
  ask_seconds` (600) the worker is told to decide itself and say what it
  assumed.
- **`tell`.** A word to a worker that it did not ask for: the agent's
  `job` tool, or `/job tell N TEXT`. While the job runs, the words are
  the worker's next step when its current one ends, in the same session.
  After the job ended, a finished job stays finished: the words become a
  new job that takes the worker's session up again (where the worker
  can), so it still has what it read; each such job works in a fresh
  copy of the workspace. Only for workers harness starts: its own
  helpers can't be told.
- **Commands.** `/workers` (and `harness worker list`) shows each worker,
  its home and the definitions it does the runs of. `/worker check NAME`
  (`harness worker check NAME`) starts it, opens a session and says how
  far it got: not installed, not signed in, or answering (for a
  sandboxed worker: in the sandbox of the first definition that names
  it).

## Races: one task, several workers, you keep one

The agent can give one task to two to four definitions at once
(`delegate` with `race: ["claude", "codex"]`). Each does it as a job of
its own, in its own copy of the workspace, and none sees the others.
This is for a task where it is cheaper to compare several results than
to argue about which worker would do it best.

- **What you get.** When every job of the race has ended, the agent is
  told once, with the jobs side by side, and tells you how they
  compare. `/race N` shows the same lines:

      Race 3: one task given to 2 definitions.
      Task: make the importer read the new export format
      - job 3 [claude] completed; changed 4 files (9120 bytes); check passed; calls 31, tokens 48210, cost 0.4100 USD; ended 212 s after it was given
      - job 4 [codex] failed (its environment's check did not pass, also after one further try: zig build test. Its changes wait in its copy all the same.); changed 2 files (3077 bytes); check failed; calls 19, tokens 31020, cost 0.1900 USD; ended 141 s after it was given

  The counts and the cost are the worker's own, as it reports them; a
  worker that reports none shows zeros.
- **The check is what done means.** If the definitions' environment
  has a `check` line (environments.ini), harness runs it in each job's
  copy after the worker ended. This holds for every worker's job, not
  only in a race. **A job whose changes fail the check is not
  completed.** The worker is told once, in the same session, which
  check failed and what it wrote (its last 20 lines), and tries again;
  harness then runs the check a second time. If it passes, the job is
  completed and its report says it passed at its second try. If it
  still fails, the job ends as failed, with the check named as the
  reason. Its changes wait in its copy all the same, with an inbox
  item, so you can look at what it got wrong or drop it. A worker that
  changed no files is not checked. A race without a check still
  compares the size of the changes, the cost and the reports.
- **Keeping one.** Nothing changes in the workspace until you choose.
  Each job that changed files has an inbox item (Show, Apply, Drop).
  Apply writes what the item listed or nothing: if a file in the copy
  changed after the job ended, Apply is refused and Show names the
  file. Each file is hashed as it is copied out, so a change made
  while Apply runs is refused too. For a worker this holds with the
  sandbox on: what was listed is written down beside the copy, where a
  worker in a sandbox cannot reach, and a worker outside one can
  rewrite it with the copy. Show says how many files it did not show in full (cut short,
  not text). Files with a name starting with a dot (`.git/hooks/…`,
  `.npmrc`, `.env`) are held back at Apply and get an item of their own
  with "Apply these too", because programs read them as settings. All
  of this holds for every copy, a harness run's own too.
  **Apply on one of them, or `/race keep N JOB`, keeps that job's
  changes and drops the other jobs' copies**; their items are
  withdrawn.
- **The race's own item.** When every job of a race has ended and at
  least one left changes, the race gets one more item, with the jobs
  side by side and a button for each job whose changes wait: **Keep
  job 1 (good)**, **Keep job 2 (poor)**, and **Drop all**. On a phone
  or the desk that is the whole race in one place, with no command to
  type. Keep does what Apply on that job's own item does (the same
  checks: the copy must still be what was listed, dot names are asked
  by themselves) and drops the others. Drop all drops every copy and
  changes nothing in the workspace. Keeping one another way closes
  the race's item; dropping the last copy by its own item does too.
  Show stays on each job's own item. `apply = check` never applies a worker's changes by
  itself, in a race or outside one, even when the check passed: what
  another harness wrote waits for your look. Drop on one item drops
  only that copy.
- **Limits.** A race counts as that many jobs: `[jobs] at_once` and
  each definition's `parallel` hold as for any job, so four workers may
  not all run at the same moment. `/job stop N` ends one of them; the
  race is told of when the rest have ended. Definitions of harness's own
  helpers can be raced too; they change no files, so only their reports
  are compared. The lines of a race from a private conversation show no
  task and no reasons.

## An agent in an Epeaky den

Workers are programs harness starts (above). An agent that runs
somewhere already, as a member of an Epeaky den, is reached through
Epeaky's own MCP server instead: add it to mcp.ini as any server
(`[den]`, `command = npx -y epeaky-mcp --agent alfie`) and its tools
are the agent's, under your rules, like any other server's. A
`[worker NAME]` section with `kind = den` from before is read past:
harness says once, at start and at `/reload`, that it is no longer used
and that den can be added as an MCP server in mcp.ini.

**The sandbox.** Without `sandbox = on` a worker's program runs as you,
on this machine. The copy and the home are then where it is started and
what it is told, not a wall: a worker that ignores them can read and
write elsewhere. Give such a worker only what you would give that
program yourself. What harness does without a sandbox, and what that is
worth:

- When the worker asks leave to change, delete or move a file, harness
  refuses if a file it names is outside its copy. This holds a
  well-behaved program to the copy. It is no wall either: the worker
  chooses what it asks about.
- When the job ends, harness compares the workspace with what it was
  when the job began and says so in the job's report: either that it is
  as it was, or how many files there changed, went or came, with the
  first names, and that without a sandbox harness cannot say it was not
  the worker. It looks at the workspace only, not at the rest of your
  files.
- `/workers` and `/reach` say for each worker whether it is in a
  sandbox.

With `sandbox = on` the program runs inside the sandbox of its
definition's environment ([Environments](folders-and-environments.md#environments)): it sees its copy of the
workspace, its own home and the system's programs, and not your home or
harness's data folder. The environment needs:

```ini
[try]
kind = sandbox
workspace = copy
network = on                ; its model is somewhere else
read = D:/tools/agents      ; the folder its program is in
```

- A worker whose environment has `network = off` is not started;
  `network = hosts` with its model's API on the list is enough.
- **Windows.** The program and what it needs to run must be in folders
  you own (`read =` gives the sandbox access; a folder under Program
  Files can't be given). A native program works (Antigravity's ACP
  server was started so). **A program run by Node does not start**: Node
  can't look at a drive's root from inside an AppContainer. Leave
  `sandbox` off for such a worker, or run harness on Linux or macOS.
- **Your servers.** On macOS and Linux a sandboxed worker reaches
  harness's proxy and gets `ask`, `note` and the servers its definition
  names, as one outside a sandbox does: on macOS its profile allows the
  proxy's one port of this machine; on Linux it is the host's network
  with `network = on`, and with `network = hosts` its door passes the
  proxy's port into the sandbox. The token made for the attempt is what
  lets it in. On Windows a sandboxed worker still gets no proxy: its own
  tools only, and neither `ask` nor `note`.
- **Its sign-in.** `harness worker login` runs outside the sandbox, in
  the same home. A program that keeps its sign-in in the system's
  keyring instead of its home (Antigravity does on Windows) may not find
  it inside the sandbox; that has not been tried with a signed-in
  worker.

Tested with the stand-in on Windows (it wrote to its copy and was
refused a write into harness's data folder), and `harness worker check`
started Antigravity's server in the sandbox. On macOS (6 December 2026)
the stand-in ran in its sandbox with `network = on` and with `network =
hosts`: it wrote to its copy, was refused a write into harness's data
folder, and listed, noted and called through the proxy; `harness worker
check` from the command line started it there. On Linux (Ubuntu 24.04,
bubblewrap) the same tests passed. Not run with a real worker in a
sandbox.

- **`auth`.** A worker that is signed in may still want the method
  named (`/worker check NAME` lists its methods' ids). harness then asks
  it to use that one; it is still the worker that signs in, with what is
  in its own home.
- **`mode`.** Some workers start in a mode where they decide their own
  permissions. Name one of their modes that asks first, so your rules
  decide.

Tested against a stand-in that speaks the protocol. On Windows (2
December 2026), `harness worker check` started Grok Build 1.0.98,
Antigravity's ACP server 1.5.2, Gemini CLI 0.72.0 and the Claude Code
(0.114.0) and Codex (2.13.0) adapters, each in its own home, and each
answered and said it was not signed in. No job has been run by a real
worker yet: that takes a sign-in.

## Helpers main manages, and the Work topic

`main` makes, changes and retires the helper definitions it uses itself,
without asking, when all of these hold: it is `main` saving, in a
conversation that read no outside text; nothing names the definition (no
task, trigger, workflow or its step, no conversation answered by it), so
it runs only through `delegate`; it stays within a plain helper's reach
(tools only from search, fetch, browse, read_file, recall and skill; no
MCP tools; model empty or `[model] worker_model`; `memory: pinned`; no
environment; steps, tokens and answer_bytes no higher than `[agents]`');
and nothing of yours is on the name (no rules section matching
`agent:NAME`, globs included; no live grant for `agent:NAME`; the file is
new or still as `main` last saved it; no earlier version you wrote; never
`main` or `helper` themselves). Anything else is asked as always. Your own
lines still decide: `deny agent_save` refuses, `ask agent_save` asks every
time. `agent_save {"name": …, "retire": true}` retires one `main` saved,
on the same terms. When a trigger or workflow `main` proposes names one
you haven't seen, its question shows the helper's whole file. You hear of
each once, without a sound, in the Work
topic (or `main` without topics): "Made a helper: researcher. Searches and
reads pages, for comparing listings." [Remove], "Changed researcher: added
fetch." [Undo], "Retired researcher." [Undo]. Each save's SHA-256 is kept in
`state/agents/NAME/saves`.

The Work topic gets one post per `delegate` call, without a sound, built
from the log (never by the model): the request's first line and where the
answer went (a link), a folded quote per helper (its definition, task,
steps, the tools it used, its tokens and its answer; tap to open) and the
totals; it fits one message (the request cut to 200 characters, then the
tasks, then the answers, each cut with "…"; answers get at least 200
when they can). Only your own runs in your own conversations post there.
A private conversation's run posts only
who, the steps and the tokens; secrets are masked; outside text in an
answer is shown as it is (no markup), never put in a prompt. Without
topics nothing is posted: `/work` shows the latest delegated run of the
conversation it is sent in, as plain text. `/session` is as before. Talking
to a helper stays optional: `/ask NAME TEXT` and a topic answered by a
definition work as before, and harness sets neither up.
