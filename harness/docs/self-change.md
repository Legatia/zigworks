# Self-change

The agent can change its own setup with its tools: add a trigger or a
goal, save a skill or a definition, save a workflow, an app or an
environment, write itself a tool. Each of these is asked ([The gate](gate.md)), and outside text never widens
what it may do ([Prompt injection](security-and-injection.md)). This page
is about what happens after: every such change can be seen, and where
harness can put things back exactly, taken back. It is also about the
one way to let some of them through without a question, within limits
you write ([Standing permissions](#standing-permissions)), and about
[Goals](#goals): what you want reached over days, which the agent works
on in runs of its own and keeps notes on; about
[Tools the agent writes](#tools-the-agent-writes), kept only after their
check passed in a sandbox; and about giving a whole setup to another
machine ([Setup files](#setup-files)).

## The record of changes

`state/changes` is the record of what the agent's own tools changed
about its setup: when, who (which definition, in which run), how it was
allowed, what was written, and how to take it back. It is the agent's
record: what you change yourself (`/trigger add`, `/agent rm`, a file you
edit) is not in it; only your undos of its changes are.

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
| `tool_save` | tool NAME added, or changed when it replaced one |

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
  `14  2026-12-08 14:02  main added trigger btc (you allowed it). /change undo 14 undoes it.`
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
- *A tool it saved:* while its folder holds exactly the files that save
  left (every file, by one SHA-256 over all of them), the one it replaced
  is put back from `state/tools/NAME/versions/`; one that save made new
  is removed as `/owntool rm NAME` removes it. A file changed, added or
  taken out by hand since: left alone.
- *Anything else* (a trigger or a goal removed, a workflow, an app, an
  environment): not offered. `/change N` says how to do it by hand, and
  for a removed trigger or goal or a replaced environment keeps the
  section to put back.

Versions are kept ten deep, so a much older save's replaced file may be
gone; then the undo is refused. An undo is recorded as a change of its
own and can't itself be undone; a change is undone once.

The record is never read whole: harness reads it back from its end, a
piece at a time, so however long it grows a line is still added and the
newest are still listed.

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
files: refused when other users can write it (its group too) or when it
is a link, a line that does not read is named, and it applies after
`/reload`.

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
per_day = 2                            ; tools the agent writes, after their check passed (default 2)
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
  right above it: the mark is how the agent's own are counted), and it
  fits its section, below. A section the agent proposes holds no comment
  line at all, asked or not (`;` or `#` first; your own `/trigger add`
  keeps yours), so no mark but harness's is ever above its header, and
  an undo takes the mark with the section.
- *The count.* Fewer than `per_day` changes of that kind were made under
  a standing permission since your day began (`[chat] utc_offset`; one
  you undid since still counts, it was made), and for triggers and
  goals fewer than `total` that the agent added are there now (those it
  was asked for count too: they carry its mark). If `state/changes` can't
  be read or written, nothing is covered; a change made under it that the
  record missed all the same counts until the day ends. The counts are
  read under one lock, so two runs at once never both take the last place.
- *Your rules.* No `deny` line refuses it; a folder's role and a `deny`
  are looked at first and win.

**A trigger fits `[triggers]`** when its kind is in `kinds`; it says a
line (`say`) or, with `do` in `actions`, starts a run of `main` that
names its tools (`tools =`), each one in the section's `tools`; it posts
to a conversation only you read (with `subject` and no `to` it is asked:
where a subject posts is picked when it runs); and it polls or runs no more often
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
there is main's own: as main's last recorded save left it (one another
definition saved is asked). One you
wrote, installed or changed by hand since is asked. An `ask skill_save`
line of yours still asks; your `allow` lines and grants work as before.

**A goal fits `[goals]`** when its runs are of `main`, it names its
tools, each one in the section's `tools`, and it posts to a conversation
only you read: see [Goals](#goals). A `[goals]` section without `tools`
covers no goal.

**A tool the agent wrote fits `[tools]`** when its check passed in the
sandbox (a save is not looked at before that, with or without this
file), and it is new, or the folder that is there is main's own: every
file as main's last recorded save left it. One you changed by hand
since, or put there yourself, is asked. Where no sandbox can run no tool
is saved at all, and none that is saved runs. See [Tools the agent writes](#tools-the-agent-writes).
A check that printed anything makes the rest of its run one that has
read text you did not type, as any command's output does: what that run
proposes afterwards is asked.

**What happens then.** The call runs without a question, also in a run
nobody watches (a run of a schedule or a goal of yours is offered the
`trigger` tool only when `standing.ini` has `[triggers]`, and a
schedule's run the `goal` tool only when it has `[goals]` and the
schedule posts where only you read; what the file
does not cover is refused there and listed as skipped, as ever). You get
one line in main, without a sound:

```
Added trigger btc under your standing permission. /change undo 14 undoes it.
```

The change is in the record with *your standing permission*, its mark in
the file says so (`; added by agent:main 2026-12-08 (standing
permission)`), the log's gate line says `your standing permission
(standing.ini)`, and `/change undo N` undoes it exactly as one you
allowed. A proposal the file does not cover is asked as ever; the log
says why it was not covered (`standing permission does not cover it`).

`/standing` (in a conversation only you read) shows harness's reading of
the file and today's counts; `/reach` has a short section.

**What this does not do.**

- It never covers `agent_save`, `app_save`, `env_save`, a workflow's
  save, a medicine's reminder, a trigger or a goal removed, or anything
  with money.
- `[tools]` does not judge what a tool does, only that its check passed
  and whose it is. A tool saved under it runs as every tool the agent
  wrote does: in a sandbox without the network that holds its own files
  and its input, and not at all where no sandbox can run.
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
of add, rm, pause, resume, run, test, list, show, note, done and day. The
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
`days`, once a day (one added past its hour runs at the next tick too).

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

**In your own conversations.** Where only you read, the agent's prompt
lists your goals that are not reached yet, a line each: its name and what
you want (its first 200 bytes). How each stands, paused or not, with its
last note and the note's day (the note's first 200 bytes), comes with
your message, and only when it changed since the last time the
conversation was told: the list of goals stays in the cached
instructions, so a note written while you talk does not make the next
request start over. All these lines together are at most 4 KB: past
that, the goals that do not fit (in `goals.ini`'s order) are left out,
with a line saying how many (`goal list` lists them). So when you talk
about something a goal is about, the agent knows where its last run left
it, and is told to write down what the conversation changes (`goal
note`), which the goal's next run starts from. A last note written after
text you did not type is named with its day, never shown: the
conversation would count as having read that text. `goal show NAME`
reads it, as before. A helper, a schedule's run, a conversation others
read and a private conversation get no such list: in a private one
`goal note` is refused, so nothing a private talk changes is noted for
the next run.

**The `goal` tool.** Offered in your own conversations and in a goal's
own runs (and in the run of a schedule you wrote when `standing.ini` has
`[goals]` and the schedule posts to a conversation only you read); never
to helpers, household members or rooms. A goal whose `to` is a
conversation others read gets `note` and `done` of its own goal there,
nothing else: no list, no other goal's notes. In a private conversation
`note` and `done` are refused, as `remember` is.

| action | what the gate does |
|---|---|
| `list`, `show NAME` | allowed |
| `note NAME TEXT`, `done NAME LINE` | allowed, also after outside text (the note is marked). Only the goal's own run and a run you started may write a goal's notes or end it; another goal's run, a schedule's, a trigger's or a workflow's is refused |
| `add` with the whole section | harness reads it first (a line that does not read, a name in use, twenty goals already, an undefined definition, a last day already past: back to the agent, unasked). Then it is a setup call: asked every time with harness's reading, "The first run starts at once." when it does, and the section, no "Allow 24 h", no "Always"; where nobody watches, refused and listed as skipped. A `deny` rule stops it |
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

## Tools the agent writes

The agent can write itself a tool: a small program it will want again (a
parser, a converter, a calculation). A tool is a folder in the data
folder, `tools/NAME/`, with `tool.ini` and the tool's files:

```ini
description = Sums one column of CSV text.
run = python3 main.py
check = python3 test.py
param text = The CSV text.
param column = The column's name.
seconds = 20
```

`run` is the command a call starts, `check` the command that tests the
tool, each one line; `param NAME` lines say what a call takes; `seconds`
is the longest the check or a call may take (1 to 120, 20 when it isn't
given). Harness writes `tool.ini` itself from what `tool_save` is given.
A line starting with `;` or `#` is a comment; a key harness doesn't know
is named and the tool is not offered.

**Saving one: `tool_save`.** Its input is `name`, `description`, `run`,
`check`, `params` (each param's name and a line saying what it is),
`files` (each file's path and its text) and `seconds`. Then, in this
order:

1. *The limits.* Refused with the limit named: more than 20 tools; more
   than 20 files beside `tool.ini`, a file over 256 KB, a tool over 1 MB
   in all; a name that is not 1 to 32 of a-z, 0-9 and `-` (a letter or a
   digit first); a file whose path is absolute, has a `..` part, a part
   starting or ending with ".", a name Windows keeps for a device, or
   anything but letters, digits, `.`, `_` and `-` with `/` between
   folders (so no links: a file is its text and nothing else); `seconds`
   outside 1 to 120; `description`, `run`, `check` or a param's line that
   is more than one line. `tool.ini` itself is never among the files.
2. *A sandbox.* Where no sandbox can run on this machine (Linux without
   bubblewrap, a Mac where `sandbox-exec` can't make one), nothing is
   saved, and the answer says why. A tool is never checked on the
   machine itself.
3. *The check.* `check` runs in a sandbox without the network, in a
   scratch folder that holds the tool's files and nothing else: no
   workspace, no data folder, no home of yours. A check that exits with
   anything but 0, or is still running at `seconds`, goes back to the
   agent with what it printed. You are not asked, and nothing is kept:
   no folder under `tools/`, no scratch folder.
4. *The question.* A check that passed is asked every time, with no
   "Allow 24 h" and no "Always", whatever your rules say (but for what a
   `standing.ini` you wrote covers with `[tools]`:
   [Standing permissions](#standing-permissions)). The question
   shows whether it is new or changes one, `tool.ini` whole (so `run` and
   `check` whole), each file's name and size, and the last lines of the
   check's output (20 lines, 1500 bytes at most), with stored secrets
   masked, and says: "It runs in a sandbox without the network and sees
   only its own files and what it is given." In a run nobody watches it
   is refused and listed with what the run skipped.
5. *Installing.* The files checked are the files installed. They are the
   bytes of the call's input, kept in memory from the check to the
   answer; harness takes one SHA-256 over all of them before the check,
   writes them beside `tools/NAME/`, reads them back, and puts them in
   place only when what is on the disk has that SHA-256. Anything else:
   nothing is installed, and what was there stays. A tool it replaces is
   moved to `state/tools/NAME/versions/` first (the last 10 are kept).
   The save is a line of the record above, and the tool is offered from
   the next run on.

The check's output is a program's: the run that saved a tool has read
text you did not type, as after a command's output.

**Using one.** A tool is named like an MCP server's tools: the model
calls it `own__NAME`, and a definition's `tools` name it `own/NAME`,
`own/*` for all of them, or `*` ([Agent definitions](agents.md)). `*/*`
is every MCP tool and none of these. The built-in `main` has `*`; a
definition that lists its tools gets one only when its list takes it,
and a helper only when both its own definition and the run that
delegated it hold it (and the task's `tools`, when it names some).
Household members and speech in a room never get one. Tools are read
when a run begins: one saved or removed meanwhile shows from the next.

A call:

- takes its params as one JSON object, written in one form (keys in
  order, no spaces) to the tool's standard input; each param is a string
  (`{"column":"price","text":"a,b\n1,2"}`). 256 KB at most.
- runs `run` in the same kind of sandbox as the check, in a fresh
  scratch copy of the tool's files as they are installed now. What it
  writes there is gone when it ends: the next call starts from the
  files again, and nothing reaches `tools/NAME/`, the workspace or the
  data folder.
- ends at `seconds`, or with the turn, or at `/stop`.
- answers with what it printed (standard output and standard error
  together), masked and cut at `[limits] tool_output_bytes` like a
  command's output; one that failed says its exit code first.
- marks the run: what a tool prints is text you did not type, as a
  command's output is ([Prompt injection](security-and-injection.md)).

At the gate a call is `own NAME` ([The gate](gate.md)). It is allowed by
default: it sees its own files and its input and reaches nothing.
`deny own NAME` in rules stops a tool, `ask own NAME` asks before each
call. **Where no sandbox can run** (one saved while it could, and the
sandbox can't start now) a call is refused, saying why: a tool of the
agent's own never runs on this machine itself.

**The sandbox** is the one environments use
([Folders and environments](folders-and-environments.md)), made for one
run and removed after it:

| | what a tool's run is in |
|---|---|
| Linux | bubblewrap with new namespaces and no network: the system's folders read-only, an empty `/tmp`, its scratch folder and a home made for this run. Nothing else of the disk is there. |
| macOS | `sandbox-exec` with a profile that refuses everything but the system's folders (read), its scratch folder, home and temp (read and write); no network, not the data folder, not the Keychain. |
| Windows | an AppContainer made for this run, with a name of its own: it has entries on its scratch folder and its home and on nothing else, and no network capability. In a job, so what it starts ends with it. The AppContainer goes when the run ends. |

A tool needs what it runs to be there, inside the sandbox. On Linux and
macOS that is the system's programs (`/usr`, `/bin`; on macOS Homebrew's
too), none from your home. On Windows it is what an AppContainer may
read: Windows' own programs (`cmd`, `findstr`, `cscript`) and those
installed for every user (under Program Files); one installed under your
own profile does not start there. A check whose program is not there
fails, and its output says so.

**Seeing and removing them.**

- `/owntools`: each with its description, files, size and seconds; one
  whose folder does not read as a tool says why and is not offered.
- `/owntool NAME`: `tool.ini`, each file's name and size, how many
  earlier versions are kept.
- `/owntool rm NAME`: its folder moves to `state/tools/NAME/versions/`.
- `harness tool list | show NAME | check NAME | rm NAME` at the terminal.
  `check` runs the tool's check in its sandbox, as a save does. A tool a
  setup file brought in (`harness setup import`) is not offered until
  its check passed here.
- `/reach` says how many there are and how their calls are decided on
  this machine; `/reach NAME` lists those a definition is offered.

You can edit a tool's files yourself; a call runs them as they are then,
within the same limits (a folder over a limit, or with a link in it, is
not run). `/change undo N` no longer takes the save back after that.

**What they are not.** A tool gets no secret and no network, so it
can't call a service: that is an MCP server's work
([MCP and connectors](mcp-and-connectors.md)). They are no workflow tool
step, and outside workers are not offered them. On Windows a `run` with
a `)` outside double quotes is refused (its input could not be given to
it): put such code in a file. No MCP server may be named `own`: its
tools would share these names (`own__NAME`). A section `[own]` in
`mcp.ini` is not started, and says so.

## Setup files

Everything above is files in the data folder, so a whole setup can be
given to another machine or kept as one file: `harness setup export`
writes it, `harness setup import` reads it, shows what it would change
and what it lets run, and asks. It carries `standing.ini`, `goals.ini`
and `tools/` with the rest, and never a stored secret, the record of
changes, a goal's notes or anything else under `state/`. See
[Setup files](setup.md#setup-files).
