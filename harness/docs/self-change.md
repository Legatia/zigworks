# Self-change

The agent can change its own setup with its tools: add a trigger or a
goal, save a skill or a definition, save a workflow, an app or an
environment. Each of these is asked ([The gate](gate.md)), and outside text never widens
what it may do ([Prompt injection](security-and-injection.md)). This page
is about what happens after: every such change can be seen, and where
harness can put things back exactly, taken back. It is also about the
one way to let some of them through without a question, within limits
you write ([Standing permissions](#standing-permissions)), and about
[Goals](#goals): what you want reached over days, which the agent works
on in runs of its own and keeps notes on.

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
| `goal` add, rm | goal NAME added, removed (a goal's notes are not here: `state/goals/NAME/notes` is their record) |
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
- *A goal it added:* removed, with its notes, while its section in
  `goals.ini` is as it was added. Changed by hand since: left alone
  (`/goal rm NAME` removes it).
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
- *Anything else* (a trigger or a goal removed, a workflow, an app, an
  environment): not offered. `/change N` says how to do it by hand, and
  for a removed trigger or goal or a replaced environment keeps the
  section to put back.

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
  of a schedule or a goal that is yours: one you wrote yourself, or one
  added under a standing permission. A schedule or a goal the agent
  added by asking you is not: its instruction is the agent's words,
  whatever the run that proposed it had read, so its runs are offered
  nothing here (the record of changes says which those are; when it
  can't be read, none is yours). Never a helper's or a job's worker's,
  another definition's, a household member's, a room's, a client's, an
  app's, a trigger's or a workflow's run. And the run has read nothing
  but your own words so far: no outside text (a page, a search's
  results, mail, an MCP server's results) and no other text you did not
  type (a file, a command's output, a list, a note a goal's run wrote
  after such text). What a run must be is one function,
  `standingMayCover` in `src/agent.zig`; which runs are asked at all
  (your own conversations, your own schedules and goals) is
  `Standing.ownWords` and the chat turn's line in `src/core.zig`.
- *The proposal.* It passed harness's own checks (what `/trigger add`
  checks), its section starts with its header (harness's mark goes
  right above it, and no line of the agent's between: the mark is how
  the agent's own are counted), and it fits its section, below.
- *The count.* Fewer than `per_day` changes of that kind were made under
  a standing permission since your day began (`[chat] utc_offset`; one
  you took back since still counts, it was made), and for triggers and
  goals fewer than `total` that the agent added are there now (those it
  was asked for count too: they carry its mark). If `state/changes` can't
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

**A goal fits `[goals]`** when its runs are of `main`, it names its
tools, each one in the section's `tools`, and it posts to a conversation
only you read: see [Goals](#goals). A `[goals]` section without `tools`
covers no goal.

**What happens then.** The call runs without a question, also in a run
nobody watches (a run of a schedule or a goal of yours is offered the
`trigger` tool only when `standing.ini` has `[triggers]`, and a
schedule's run the `goal` tool only when it has `[goals]`; what the file
does not cover is refused there and listed as skipped, as ever). You get
one line in main, without a sound:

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
  save, a medicine's reminder, a trigger or a goal removed, or anything
  with money.
- `[tools]` is read and shown, and nothing more: a tool the agent writes
  (`tool_save`) is asked every time.
- It does not follow a change afterwards. A trigger added under it runs
  as any trigger does: its `do` runs have nobody to ask, and a run that
  has read what its trigger found is no clean run, so it adds nothing
  under a standing permission itself.
- What it added does not add more: a schedule or a goal added under it
  is held to the tools it names, and `trigger`, `goal` and `skill_save`
  are never among those. A schedule or a goal you wrote yourself, with
  no `tools` line or with those tools in it, can add under it in every
  clean run: `per_day` and `total` are what bounds that. Set them low.
- The counts are per kind, not per run or per conversation.
- It does not judge what a trigger says or does, only its shape. A `do`
  instruction the agent wrote runs with the tools you listed. List tools
  whose calls you would allow unseen.
- It is not checked against the file as you last looked at it: what
  `/reload` read is in force until the next `/reload`.

## Goals

A goal is something you want reached over days. Harness runs the agent
on it on a schedule, nobody watching, and the agent keeps notes between
the runs: each run gets the goal and its notes, does the next step, and
writes down what it did and what comes next.

`goals.ini` in the data folder, a section a goal:

```ini
[zig-018]
goal = Keep me current on Zig 0.18: what changes and what breaks my code.
; at least 1h; or at = 09:00, with days = mon, fri if not every day
every = 1d
; optional: its last day. After it the goal is paused and you are told.
until = 2027-01-31
; optional: the definition its runs are of (default main)
agent = main
; optional: what its runs may use, within the definition's tools
tools = search, fetch, read_file
; where it posts (default main)
to = main
```

A comment is a whole line starting with `;` or `#`, as in
`triggers.ini`, so a goal's words keep both. `goal` is at most 2000
bytes. With neither `every` nor `at` a goal runs once a day. Names
follow the triggers' rule (a-z, 0-9, `-` and `_`, up to 64) and are none
of add, rm, pause, resume, run, test, list, show, note and done. The
file holds at most 20 goals. It is guarded and read like the other
settings files (refused when other users can write it, a line that does
not read is named, a definition it names must exist); a change you make
by hand applies after `/reload`, and `/goal add`, `/goal rm` and the
tool's `add` and `rm` change it at once.

**A run.** A goal's run is a schedule's `do` run: by `goal:NAME`
(so `[goal:NAME]` and `[goal]` sections in `rules` name it, see
[The gate](gate.md)), nobody watching, in the environment routines run
in, holding a place of its definition, posting to `to` with `[NAME]` in
front, NOTHING silent. A call that needs your answer is refused and
listed ("Skipped (needs approval): …"), with "Allow for this goal" where
a grant could let it run. Its input is the goal, then "Your notes from
earlier runs" (all that is kept), then fixed instructions: do the next
step; `goal note` what you did and what comes next; `goal done` with one
line when it is reached; answer NOTHING unless you should hear
something. With `every`, a new goal runs at the next tick and then that
long after its last run started; with `at`, from that minute on, on its
`days`, once a day.

**Notes.** `state/goals/NAME/notes`, one JSON object a line, oldest
first: its time, the run that wrote it (`goal zig-018/12`), `outside`,
and the text (masked like anything harness keeps). A note is at most
2000 bytes (a longer one is refused, saying so). The file keeps 16 KB:
when a new note would pass that, the oldest go, whole, and the tool's
answer says how many. Notes are not in the record of changes; the file
is their record.

`outside` is true when the run that wrote the note had read outside
text or other text you did not type. A note is kept all the same (a
goal that reads pages could not work otherwise), and marked. A run whose
input carries such a note starts as a run that has read text you did not
type, the way a file trigger's run does: a page read asks, so in a
goal's run it is refused and listed, until a line of yours allows it
(`[goal:zig-018]` with `allow fetch https://ziglang.org/*`, or "Allow
for this goal" on the skipped item); a memory is not written; no
standing permission covers anything in it. So a goal that reads the web
will, from its second run on, need its hosts allowed by you. That is the
price of notes that outside text may have shaped.

**The `goal` tool.** Offered in your own conversations and in a goal's
own runs (and in the run of a schedule you wrote when `standing.ini` has
`[goals]`); never to helpers, household members or rooms.

| action | what the gate does |
|---|---|
| `list`, `show NAME` | allowed |
| `note NAME TEXT`, `done NAME LINE` | allowed, also after outside text (the note is marked). Only the goal's own run and a run you started may write a goal's notes or end it; another goal's run, a schedule's, a trigger's or a workflow's is refused |
| `add` with the whole section | harness reads it first (a line that does not read, a name in use, twenty goals already, an undefined definition, a last day already past: back to the agent, unasked). Then it is a setup call: asked every time with harness's reading and the section, no "Allow 24 h", no "Always"; where nobody watches, refused and listed as skipped. A `deny` rule stops it |
| `rm NAME`, `pause NAME` | asked (an `allow goal rm *` line of yours lifts that); where nobody watches, refused |

A goal the agent added is marked in the file (`; added by agent:main
2026-12-08 (item 41)`) and in `/goals`, and recorded in the record of
changes; `/change undo N` removes it, with its notes, while its section
is as it was added. One it removed is recorded with its section, to put
back by hand.

`done` sets the goal's state to done and tells you once, where the goal
posts: "Goal zig-018 is reached, its run says: …". Nothing is removed;
`/goal resume NAME` runs it on.

**A goal fits `[goals]`** of `standing.ini` (see Standing permissions
above for the run it must be made in, the counts and the rest) when its
runs are of `main`, it names its tools (`tools =`), each one in
`[goals] tools`, none of them a money tool or one harness can't tell of,
and it posts to a conversation only you read. A `[goals]` section
without `tools` covers no goal. Then `goal add` runs without a question,
also in the clean run of a goal or a schedule of yours, you get the one
line, and it is recorded and undoable like any other. The runs of a goal
the agent added by asking you are offered no standing permission: its
words are the agent's.

**Paused.** A goal pauses, and you are told once in main, when its
`until` day has passed, when five runs in a row failed (ended on a
limit or an error; a run that works in between starts the count anew),
and when the model's budget is used up (as a schedule does). `/goal
pause NAME` pauses one yourself. `/goal resume NAME` starts a paused or
done one again.

**Limits.** 20 goals; `every` at least 1h; `[goals] runs_per_day` in
`config.ini` (default 24) over all goals, your day: past it the rest
wait for tomorrow and you are told once that day (`/goal run NAME` is
not counted). Goal runs take the background slots schedules and
triggers take (`[limits] concurrent_runs`) and a place of their
definition; they do not count toward `[triggers] runs_per_hour` and
`runs_per_day`, which are the triggers' own.

**Commands.** In a conversation only you read: `/goals` lists them with
how each stands; `/goal NAME` shows one with harness's reading and its
notes; `/goal add` with the section on the next lines adds one of yours
(not asked, not in the record of changes); `/goal rm NAME` removes one
with its notes; `/goal pause|resume|run NAME`. At the terminal: `harness
goal list` and `harness goal run NAME` (one run now, here).

**What this does not do.**

- It does not know whether a goal is reached: the agent says so with
  `done`, and you can run it on.
- It does not carry anything from run to run but the goal and the
  notes: no conversation, no memory of the run before. What the agent
  did not note is gone.
- It does not make a run's calls safe by itself. A goal's run is an
  unattended run of its definition: without `tools` it may use all of
  them, and your rules decide each call as for any schedule.
- It does not un-mark notes. Once one note in the kept 16 KB was
  written after text you did not type, every run reads it and starts
  marked, until that note has aged out or you remove the goal's notes
  (`state/goals/NAME/notes`; `/goal rm` and adding it again starts
  clean).
- A note's text is the agent's own summary: what a page told it to
  write can be in it. The mark and what it switches off are the guard,
  not the text.
- `until` is a day, checked when the goal would next run: a run that
  started on its last day finishes.
- Five failures pause a goal; they do not say why beyond the last
  run's reason. `/goal NAME` and the log have the rest.
