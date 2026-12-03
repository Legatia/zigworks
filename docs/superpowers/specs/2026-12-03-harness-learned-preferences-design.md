# harness: learning the owner from their own decisions

2026-12-03. Status: design, written before the code. Builds on the
README's "The gate" (rules, sections, grants), "Inbox" (approvals,
`ask_owner` and its drafts), "Prompt injection" and "Memory".

The brief: harness remembers what it is told and suggests habits only
from smart-home use. The next honest step, with no model training: count
the owner's own answers to the gate's questions and offer a rule when
they repeat; keep a dated note when the owner corrects a draft. Every
choice below is the builder's and is marked **Call**: what, why, cost if
wrong.

## What this is, and is not

It is counting, by fixed rules, of answers the owner gave with their own
hand, kept in two small files the owner can read. It is not a trained
model, not a classifier, not a guess about what the owner would say: a
rule is written only on the owner's Yes to the exact line, and nothing
is inferred from what the agent, a page, a mail or another person said.

## Part 1: repeats become an offered rule

### Calls

1. **Call: answers are counted when they are given, into
   `state/answers`.** The place that asks a gate question and writes its
   log line also tells the counter: the tool, what the gate matched, who
   asked, and the answer. Why: the log is hash-chained and large, and
   `state/inbox` keeps closed items only 7 days; one small file is the
   record the owner can read and delete. Cost if wrong: answers given
   before this build do not count.

2. **Call: a kind is the tool, what a grant for it would cover, and the
   principal.** `gate.grantKey` already says what "the same call" is: a
   shell command word for word (in its environment), a host for `fetch`,
   `browse`, `download` and `web`, `server/tool` for an MCP tool
   whatever its input, a path for a file. The principal is who started
   the run. Why: it is the gate's own notion, so the rule written later
   covers what was counted and no more. Cost: an MCP tool approved five
   times with harmless inputs is offered for every input; the offer says
   "whatever its input".

3. **Call: only the owner's own runs and the owner's own hand.** Counted
   only when the run was started by the owner (`by` is `owner`), the
   question was answered through Telegram, the terminal or the desk by
   the owner (the inbox item's `via`), and the answer was Allow once,
   Allow 24 h or Deny. Not counted: a timeout, a withdrawn or unsent
   question, harness's own fallback answer, a household member's or a
   room's call (asked of the owner on someone else's behalf), a
   client's, an app's, a schedule's, a trigger's, a workflow's, and
   anything in a private conversation. Why: the brief ("never from
   answers given by anyone but the owner"). A helper's questions are not
   counted either (only the turn's own). Cost: a member's repeated
   request never becomes a rule; the owner writes that by hand.

4. **Call: N same answers in a row, none the other way; N is `[learned]
   repeats`, 5 by default, 3 at least.** Allow once and Allow 24 h are
   both yes. One answer the other way starts the count again from 1 for
   the new answer. Why: the brief. Cost: five quick taps on a call the
   owner never thought about produce an offer; it is still only an
   offer.

5. **Call: offered once.** At the Nth answer harness asks, in the
   conversation the answer came from: "You have allowed this 5 times in
   a row. Always allow it?", the call, and the exact lines it would add
   to `rules`, with **Always allow** (or **Always deny**) and **No**.
   Whatever the answer, that kind and direction is not offered again
   (`/learned rm N` forgets a No, so it can be offered after N more).
   No answer in 7 days is a No. Cost: an owner who said No by mistake
   has to find `/learned`.

6. **Call: the rule goes in an `[owner]` section, between a comment and
   `[all]`.**

   ```
   # learned 3: 2026-12-03, from 5 answers; /learned rm 3 removes it
   [owner]
   allow shell git status
   [all]
   ```

   Why `[owner]`: the answers were counted in runs the owner started, so
   the rule holds for those and not for schedules, triggers or
   workflows, where nobody watched what was approved. Why `[all]` after:
   lines the owner adds below by hand stay shared. An allow for an
   address is written as the gate requires (`allow fetch
   https://host/*`, `allow web host`). Cost: `[owner]` also covers
   helpers in runs the owner started; the offer says "in runs you
   start".

7. **Call: never for what the gate will not let a rule or a grant
   lift.** The list is the gate's own, found in three places: a decision
   with `allow_day` false (money tools, setup calls: `agent_save`,
   `app_save`, `env_save`, `trigger add`, `workflow save`; a post others
   read; a member's call; `remember`, `people note`, `job answer|tell`,
   `errand start` and `workflow start` after outside text); a shell
   command asked because the agent wrote files; a file asked because a
   post carries a dot file (the skipped item's `grantable` is false for
   the same ones). On top of that only these tools are learned at all:
   `shell`, `fetch`, `browse`, `download`, `web`, `mcp`, `read_file`,
   `write_file`. Not `login`, `skill_save`, `send`, `workflow`,
   `trigger`, `job`, `errand`. A subject with `*`, `?`, a line break or
   over 300 bytes is not offered (a rule's pattern would read it as a
   wildcard). Before writing, the new file must parse and hold exactly
   one more rule than before: the offered line, in `[owner]`, for a tool
   of the list; else nothing is written and the owner is told. Why: the brief. Cost: a narrower
   feature; `skill_save` repeats are never offered.

8. **Call: deny works the same way** ("You have denied this 5 times in a
   row. Always deny it?", `deny …` under `[owner]`). A deny rule is
   never refused for a kind in the tool list above; for money and setup
   calls nothing is offered either way, to keep one list.

9. **Call: undo is `/learned rm N`.** It takes exactly that block out of
   `rules` (the comment, `[owner]`, the line, `[all]`), reloads, and
   resets that kind's count. If the block was edited by hand it is not
   found: harness says so and changes nothing. The record keeps the
   entry as removed.

## Part 2: a correction becomes a dated note in memory

10. **Call: a correction is the owner replacing an `ask_owner` draft
    with their own version.** That is the one place harness knows for
    certain that a draft (a message, a diary time, a list) was changed
    before it was approved. A workflow's `review` step is not used: its
    drafts are built from events, which are outside text. Cost: a
    correction typed as a plain chat message ("no, make it 7") is not
    seen here; the memory writer may still pick it up as before.

11. **Call: the note is made by rule, not by a model.** harness compares
    the two texts word by word, drops what they share at the start and
    the end, and writes: `Corrected a draft on 2026-12-03 ("Send this
    reply to Anna?"): "at 6" became "at 7".` Each side is cut to 80
    bytes, the question to 60; with nothing in common it says `the draft
    was replaced with: "…"` (120 bytes). Why: no model call, and the
    owner can see how the note came about. Cost: a note of words, not of
    meaning; a rewrite is noted as a rewrite.

12. **Call: through the `remember` rules.** The gate decides it as a
    `remember` call of that run: a `deny remember` rule stops it, an
    `ask` skips it (no question is asked about harness's own note), an
    allow saves it with the store's own duplicate check, the memory log
    line and the "Saved to memory: … (/forget ID)" line. It is an item
    like any other: `/memory`, `/pin`, `/forget`.

13. **Call: never from outside text, never in private, at most
    `[learned] notes_per_day` (3).** A turn that has read outside text
    makes no note (its draft may repeat a page's or a mail's words), nor
    does a private conversation, a helper, or any run not started by the
    owner. Cost: corrections in research turns are lost.

## The command

`/learned` lists everything, newest last, with a number and a date: each
rule (the line, from how many answers), each offer declined, each note
(with its memory id), and the kinds now being counted with their counts.
`/learned rm N` removes one: a rule from `rules`, a note from memory, a
No from the record. `[learned] offers = off` in config.ini stops the
counting, the offers and the notes (no chat switch: one setting, in one
place). Only in the owner's own conversations.

## Files

`state/answers`: the counts, a JSON line a kind. `state/learned`: what
was offered and written, a JSON line an entry. Both rewritten whole.
Deleting either loses only counts and the list; rules and memory stay.

## Not built

A model of any kind. Patterns across different calls ("every git
command"). Learning from the log's history. Corrections of a workflow's
review, of a diary event moved by hand, or said in plain chat. Rules for
members, rooms, schedules. Offers by time of day.

## Tests

`learned.zig`: the streak (N in a row, a break, the other way), the
kinds that are never offered, the rule block and its removal, the
correction note. `core.zig`: five allows make one offer, Yes writes the
line and the next call is not asked, `/learned rm` takes it out and the
call is asked again; a No is kept and not repeated; money is never
offered; a corrected draft is noted once, not after outside text, not in
private.
