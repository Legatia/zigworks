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
- *Anything else* (a trigger removed, a workflow, an app, an
  environment): not offered. `/change N` says how to do it by hand, and
  for a removed trigger or a replaced environment keeps the section to
  put back.

Versions are kept ten deep, so a much older save's replaced file may be
gone; then the undo is refused. An undo is recorded as a change of its
own and can't itself be undone; a change is taken back once.

For other parts of harness: `changes.add`, `changes.list` and
`changes.countSince` in `src/changes.zig`.
