# Memory

Each item is a plain file in `memory/`. Every item is in the prompt of
your runs, up to `[memory] max_bytes` (8000) in all; past that the items
touched longest ago are left out of the prompt, with a line saying how
many (they stay on disk, and `recall` finds them). An item is touched
when it is written, said again (a repeat is not saved twice) or found by
`recall`. A correction (another number, or a "not") is a new item.

Items are written by you (`/remember TEXT`) and by the agent
(`remember`; you get one line: "Saved to memory: … (/forget ID)"). After
a run has read outside text, or any text you did not type (a file, a
command's output, a household list, a job's report), `remember` is
asked, and refused when nobody watches (Prompt injection). Commands: `/memory` (touched last first, and
which are left out), `/forget ID`, `harness memory [list|forget ID]`,
`/private on|off` (on: nothing is written to memory, and the log keeps
only sizes and hashes keyed with `state/log-key`; `[model]
private_model` gives private conversations a model of their own: Models
and providers, Private conversations). A definition with `memory: pinned`
(helpers') gets no items; a household member's runs have a memory of
their own (Household). Where others read (a family group, and a
schedule's, trigger's or workflow's run that posts there) a run gets
none of your memory: no items, no `recall`, `remember` or `history`.
Earlier versions gave a group your memory; at the first start after the
update, a home with a group or a member's chat hears it once (marked in
`state/group-memory-told`): "In group chats and members' chats I no
longer use your memory; what you told me stays in your own chat." A
long conversation is summed up and cut (Conversations).

What you tell about the people you deal with is memory too (`remember`:
"Ola likes Polish poetry"); their birthdays are the `people` tool's
(Birthdays). Your items go to the model provider with each request, up
to `[memory] max_bytes`.

**From before.** Item files with `mentions:`, `pinned:` and `terms:`
lines are read at start and written again in the new form, their text
whole: the last mention becomes `touched`, and a pinned item counts as
touched then, so it stays in the prompt. The old file is kept beside it
as `memory/ID.md.migrated` until the item is forgotten (`/forget ID`
removes both). You are told once, in main, which items were pinned and
what they say; a command's start prints only their count and ids. Gone: the ranking by mentions,
pinning, `/memory auto`, the memory writer of quiet conversations, the
keeper (`memory_ask`) and the summaries by day, week and month. Their
settings (`[memory] auto`, `top_size`, `summaries`, `summary_model`,
`keeper`, `keeper_bytes`, `keeper_asks`) are read past and named at start
and at `/reload` as no longer used; `state/summaries/` is left as it was.

**From before: people's notes.** A person's file used to keep
preferences, notes, dates, when you were last in touch and how often you
wanted to be. At the first start after the update, each person's such
lines become one memory item, dated when the file last changed (never
earlier, whatever dates memory held). Like any item it is in the prompt
by that date, newest first, and `recall` with their name finds it. "About
Ola Kowalska (sister): name day 06-24; likes Polish poetry; allergic to
nuts; last in touch 2026-08-02; wanted to keep in touch every 3 months."
(in parts past about 1,900 bytes). The item names them as you call them
too ("About Maria Nowak (Mum, mother): …"), so asking about Mum finds it.
The old file is kept whole as `state/people/NAME.txt.migrated`, and the
file keeps the facts the `people` tool notes. A line harness never read
(one you wrote yourself, without one of its keys) stays in the file, and
no model sees it, as before. That happens once (`state/people-moved`),
also while `/private` is on; you get one line in the chat at that start:
"Notes on 3 people are in memory now (/memory). The old files are kept
as state/people/NAME.txt.migrated. Keep-in-touch reminders stopped for
Marek, Celina." A stored secret in a note is masked in memory, and whole
in the kept file. If the move fails, the line says so and names the
file; what moved stays moved (nothing is doubled), and the next start
moves the rest.

**`history`.** A tool the agent has wherever it has `recall` (allowed by
default; `deny history *` in `rules` stops it). It searches every earlier
turn in the log: your messages, the agent's replies and posts, and tool
results (the first 2 KB, what the log keeps). Every word must be in the
turn (case does not matter, part of a word counts), or a phrase in double
quotes as written. It answers up to 20 turns, newest first, each with its
date (your time), conversation and run, then where the older ones start
(`before = DATE TIME`); `conversation` keeps to one; with `run` it shows
that run's steps (16 KB, as `/session` does). What a run may search:

| The run | Searches |
|---|---|
| started by you in a conversation only you read (main, the terminal, your topics) | every conversation |
| of a schedule, a trigger or a workflow | only its own (its `to`) |
| where others read (a group) | nothing: it has no `history` |

What was said with `/private on` keeps only sizes and hashes in the log,
so it is never found, and a private run's steps are not shown. You search
the same way with `/history WORDS` (one message) and `harness log search
WORDS` (every conversation; an argument with spaces is a phrase; it works
while harness runs). A `delegate` task gets `history` when it names it
(a task that names no tools keeps `helper`'s six). There are no
embeddings and no index of the log: a search reads the log from its end.
