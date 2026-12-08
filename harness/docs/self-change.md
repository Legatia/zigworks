# Self-change

The agent can change its own setup with its tools: add a trigger, save
a skill or a definition, save a workflow, an app or an environment. Each
of these is asked ([The gate](gate.md)), and outside text never widens
what it may do ([Prompt injection](security-and-injection.md)). This page
is about what happens after: every such change can be seen, and where
harness can put things back exactly, taken back. It is also about the
one way to let some of them through without a question, within limits
you write: [Standing permissions](#standing-permissions).

## The record of changes

`state/changes` is the record of what the agent's own tools changed
about its setup: when, who (which definition, in which run), how it was
allowed, what was written, and how to take it back. It is the agent's
record: what you change yourself (`/trigger add`, `/agent rm`, a file you
edit) is not in it.

A line is written after the change succeeded, for:

| tool | recorded as |
|---|---|
| `trigger` add, rm | trigger NAME added, removed |
| `skill_save` | skill NAME added, or changed when it replaced one |
| `agent_save` | definition NAME added, changed, or removed (`retire`) |
| `workflow` save | workflow NAME added or changed |
| `app_save` | app NAME added or changed |
| `env_save` | environment NAME added or changed |

**How it was allowed** is one of:

- *you allowed it*: you answered the question; `/change N` names the
  inbox item.
- *not asked*: the gate let it through without a question. That is a
  helper main manages itself ([Helpers](helpers.md)), or a call your
  rules or an earlier "Allow 24 h" cover (`skill_save`, `trigger rm`).
  The log's gate line of that run says which.
- *your standing permission*: `standing.ini` covered it, in a run that
  had read only your own words ([Standing permissions](#standing-permissions)).

**The file.** One JSON object a line, only ever added to:

```json
{"n":14,"at":1796738520,"kind":"trigger","name":"btc","action":"add","by":"agent:main","run":"chat/12","how":"asked","item":41,"sha":"…","was":"","bytes":57,"text":"; added by agent:main 2026-12-08 (item 41)\n[btc]\n…","undo":""}
```

`kind` is trigger, skill, agent, workflow, app, env, goal or tool;
`action` add, change, rm, note or undo. `text` is what was written (a
trigger's section, a file, an app's question), its first 4 KB, with
stored secrets masked as `[secret:NAME]`; `bytes` says how long it was.
`sha` is the SHA-256 of what was written, whole, and `was` of what it
replaced. `undo` says how to take it back by hand where harness does
not. An undo is a line of its own (`"action":"undo","of":14`, by
`owner`); no line is rewritten or removed, so whether a change still
stands is read from the undo lines after it.

**Seeing it.** In a conversation only you read:

- `/changes`: the newest 20, newest first:
  `14  2026-12-08 14:02  main added trigger btc (you allowed it). /change undo 14 takes it back.`
- `/change N`: one in full: its run, its item, what was written (masked
  again with the secrets stored now), and how to take it back.
- `harness changes` at the terminal lists all of them and changes
  nothing.
- The desk's Settings have a **Changes** tab ([The desk](desk.md)).

(`/changes FOLDER ID`, with a folder and a snapshot's id, is still the
snapshots' command.)

**Taking one back.** `/change undo N`, or Undo on the desk (a second
click confirms). Harness undoes a change only when that is exact, and
otherwise does nothing and says why:

- *A trigger it added:* removed, with its mark, while its section in
  `triggers.ini` is as it was added. Changed by hand since: left alone
  (`/trigger rm NAME` removes it). What `/trigger rm` refuses is refused
  here too (a workflow starts from it).
- *A skill it saved:* while `SKILL.md` is as that save left it, the file
  it replaced is put back from `state/skills/NAME/versions/`; one that
  save made new is removed, unless its folder holds other files now.
- *A definition it saved or retired:* while the file is as that save
  left it, the one it replaced is put back from
  `state/agents/NAME/versions/`; a new one goes as `/agent rm NAME` takes
  it (with its refusals: a schedule uses it); a retired one comes back
  while no file took its place. A save over harness's built-in `main`
  or `helper` (there was no file of it) is not undone: delete
  `agents/NAME.md` yourself.
- *Anything else* (a trigger removed, a workflow, an app, an
  environment): not offered. `/change N` says how to do it by hand, and
  for a removed trigger or a replaced environment keeps the section to
  put back.

Versions are kept ten deep, so a much older save's replaced file may be
gone; then the undo is refused. An undo is recorded as a change of its
own and can't itself be undone; a change is taken back once.

For other parts of harness: `changes.add`, `changes.list` and
`changes.countSince` in `src/changes.zig`.

## Standing permissions

Opt-in. Without `standing.ini` in the data folder (or without a section
in it) nothing here applies: every change the agent makes to its own
setup is asked, and in a run nobody watches it is refused and listed as
skipped, as [The gate](gate.md) says.

`standing.ini` says what the agent may change about itself without a
question, within limits you write. You write it by hand, like `rules`;
no tool or command of the agent writes it, and the data folder is not
reachable by its tools. It is guarded and read like the other settings
files: refused when other users can write it, a line that does not read
is named, and it applies after `/reload`.

```ini
; what the agent may change about itself without asking, within these limits
[triggers]
kinds = schedule, feed, page, search   ; default: none (also: file)
actions = say, do                      ; default: say
tools = search, fetch, read_file       ; a `do` run must name its tools, all within these
every = 1h                             ; never more often than this (default 1h)
per_day = 3                            ; default 3, at most 20
total = 10                             ; agent-added ones there at once (default 10)
[skills]
per_day = 3
[goals]
tools = search, fetch, read_file       ; a goal must name its tools, all within these
per_day = 2
total = 5
[tools]
per_day = 2                            ; read, not in force (see below)
```

**It covers a call only when all of this holds.**

- *The run.* The call is the definition `main`'s own, in a turn of a
  conversation only you read (for a message you typed there: not an
  editor's prompt, a forwarded message or a job's report), or in a run
  a schedule started.
  Never a helper's or a job's worker's, another definition's, a household
  member's, a room's, a client's, an app's, a trigger's or a workflow's
  run. And the run has read nothing but your own words so far: no outside
  text (a page, a search's results, mail, an MCP server's results) and no
  other text you did not type (a file, a command's output, a list).
  These conditions are one function, `standingMayCover` in
  `src/agent.zig`.
- *The proposal.* It passed harness's own checks (what `/trigger add`
  checks), and it fits its section, below.
- *The count.* Fewer than `per_day` changes of that kind were made under
  a standing permission since your day began (`[chat] utc_offset`; one
  you took back since still counts, it was made), and for triggers
  fewer than `total` that the agent added are there now (those it was
  asked for count too: they carry its mark). If `state/changes` can't
  be read, nothing is covered.
- *Your rules.* No `deny` line refuses it; a folder's role and a `deny`
  are looked at first and win.

**A trigger fits `[triggers]`** when its kind is in `kinds`; it says a
line (`say`) or, with `do` in `actions`, starts a run of `main` that
names its tools (`tools =`), each one in the section's `tools`; it posts
to a conversation only you read; and it polls or runs no more often
than `every` (a trigger with `at` runs once a day). It never fits when
it is urgent, announces on the speakers, escalates, starts a workflow,
only feeds waiting workflows, has `from` (a website's card), polls an
MCP source, is a brief, posts without its name in front (`tag = no`),
raises `max_runs`, `max_events` or `checks_per_day`, runs another
definition, or names a tool that moves money, a server's tool harness
does not know now (it can't tell whether it moves money), or every tool
of a server that has a money tool. `tools` in `standing.ini` takes tool
names, `SERVER/TOOL` and `SERVER/*`; never `*`, and never `agent_save`,
`app_save`, `env_save`, `workflow`, `trigger`, `goal`, `skill_save`,
`tool_save`, `web`, `login` or `money`.

So that a schedule's run can fit, a schedule in `triggers.ini` takes
`tools =` beside `do` now, as the event kinds do: its run may use those
alone.

**A skill fits `[skills]`** when it is new, or when the file that is
there is the agent's own: as its last recorded save left it. One you
wrote, installed or changed by hand since is asked. An `ask skill_save`
line of yours still asks; your `allow` lines and grants work as before.

`[goals]` is read and shown; it is for goals the agent adds itself, and
nothing uses it yet.

**What happens then.** The call runs without a question, also in a run
nobody watches (a schedule's run is offered the `trigger` tool only when
`standing.ini` has `[triggers]`; what the file does not cover is refused
there and listed as skipped, as ever). You get one line in main, without
a sound:

```
Added trigger btc under your standing permission. /change undo 14 takes it back.
```

The change is in the record with *your standing permission*, its mark in
the file says so (`; added by agent:main 2026-12-08 (standing
permission)`), the log's gate line says `your standing permission
(standing.ini)`, and `/change undo N` takes it back exactly as one you
allowed. A proposal the file does not cover is asked as ever; the log
says why it was not covered (`standing permission does not cover it`).

`/standing` (in a conversation only you read) shows harness's reading of
the file and today's counts; `/reach` has a short section.

**What this does not do.**

- It never covers `agent_save`, `app_save`, `env_save`, a workflow's
  save, a medicine's reminder, a trigger removed, or anything with money.
- `[tools]` is read and shown, and nothing more: a tool the agent writes
  (`tool_save`) is asked every time.
- It does not follow a change afterwards. A trigger added under it runs
  as any trigger does: its `do` runs have nobody to ask, and a run that
  has read what its trigger found is no clean run, so it adds nothing
  under a standing permission itself.
- A schedule the agent added under it can, in its own clean runs, add
  more: `per_day` and `total` are what bounds that. Set them low.
- The counts are per kind, not per run or per conversation.
- It does not judge what a trigger says or does, only its shape. A `do`
  instruction the agent wrote runs with the tools you listed. List tools
  whose calls you would allow unseen.
- It is not checked against the file as you last looked at it: what
  `/reload` read is in force until the next `/reload`.
