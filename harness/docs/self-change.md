# Self-change

The agent can change its own setup with its tools: add a trigger, save
a skill or a definition, save a workflow, an app or an environment. Each
of these is asked ([The gate](gate.md)), and outside text never widens
what it may do ([Prompt injection](security-and-injection.md)). This page
is about what happens after: every such change can be seen, and where
harness can put things back exactly, taken back.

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
| `tool_save` | tool NAME added, or changed when it replaced one |

**How it was allowed** is one of:

- *you allowed it*: you answered the question; `/change N` names the
  inbox item.
- *not asked*: the gate let it through without a question. That is a
  helper main manages itself ([Helpers](helpers.md)), or a call your
  rules or an earlier "Allow 24 h" cover (`skill_save`, `trigger rm`).
  The log's gate line of that run says which.
- *your standing permission*: reserved for standing permissions.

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
- *A tool it saved:* while its folder holds exactly the files that save
  left (every file, by one SHA-256 over all of them), the one it replaced
  is put back from `state/tools/NAME/versions/`; one that save made new
  is removed as `/owntool rm NAME` removes it. A file changed, added or
  taken out by hand since: left alone.
- *Anything else* (a trigger removed, a workflow, an app, an
  environment): not offered. `/change N` says how to do it by hand, and
  for a removed trigger or a replaced environment keeps the section to
  put back.

Versions are kept ten deep, so a much older save's replaced file may be
gone; then the undo is refused. An undo is recorded as a change of its
own and can't itself be undone; a change is taken back once.

For other parts of harness: `changes.add`, `changes.list` and
`changes.countSince` in `src/changes.zig`.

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
   "Allow 24 h" and no "Always", whatever your rules say. The question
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
call. **Where no sandbox can run** a call is asked every time, saying
that it would run on this machine and can reach what you can (no
"Allow 24 h", no "Always", and no grant from before covers it; in a run
nobody watches it is refused and kept for you); allowed, it runs here in
a scratch copy of its files. Only your own `allow own NAME` line makes
that unasked.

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
- `harness tool list | show NAME | rm NAME` at the terminal.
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
it): put such code in a file. If an MCP server is named `own`, its tools
keep their names, and a tool of the agent's with the same name is not
offered.
