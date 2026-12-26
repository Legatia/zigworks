# Memory

Each item is a plain file in `memory/`. Lessons (below) are in every
prompt of your own runs, whole, outside the cap. The other items go into
the prompt up to `[memory] max_bytes` (8000) in all. While they all fit,
they are all there, in the part of the prompt that no message changes.
Past that, that part holds the items touched last, up to the first that
does not fit in three quarters of the cap, and the last quarter is for
the items your message is about (by its words: Finding by words), best
first, each that fits: they come with the message, under "From your
memory, for this message". The others are left out, with a line saying
how many (they stay on disk, and `recall` finds them). So memory can
grow far past 8000 bytes and a message still brings in what it is about,
and the instructions before the message stay the same from one message
to the next (a provider's prompt cache then holds; before, each
message's items changed them). Each item is shown with the day its text
was written (`[saved 2026-11-30]`), so the model can weigh its age. An
item is touched when it is written, said again (a repeat is not
saved twice), corrected or found by `recall`. A text that only differs
from an item by a number or a "not" is not taken for a repeat: said with
plain `remember` it becomes a second item, so a change is made with a
correction (Correcting an item, below).

Items are written by you (`/remember TEXT`) and by the agent
(`remember`; you get one line: "Saved to memory: … (/forget ID)"). After
a run has read outside text, or any text you did not type (a file, a
command's output, a household list, a job's report), `remember` is
asked, and refused when nobody watches (Prompt injection). Commands: `/memory` (touched last first, and
which are left out), `/correct ID TEXT`, `/lesson TEXT`, `/forget ID`,
`harness memory [list|forget ID|correct ID TEXT|lesson TEXT]`,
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

**What the model is told.** Harness's own lines say what memory is for:
later conversations start from the items and see nothing else of this
one, so what is worth an item is what a later conversation will need and
could not see for itself. What to save is the model's call; no list of
kinds is given (Anthropic's tests of November 2026 found that telling a
strong model the purpose worked better than rules; that is one maker's
result on its own models). Above each list of items one line says how
to use them: only where an item bears on what is asked, that your
believing a thing does not make it true, that a fact about another
person is that person's, and that an old item may be out of date. Where
the run has `history`, it is told to look there before leaning on a
remembered detail that matters. `[memory] read_first = on` adds a line
that tells the model to read its memory and `recall` before it answers
about you: for smaller models, which often do not by themselves. None of
this has been measured with a real model here (the test set:
`scripts/memory-check.sh`).

**Where an item came from.** Harness writes it into the item's file when
the item is saved; the model cannot set it. `by:` (owner, agent or
import), `run:` and `conversation:` (the run that saved it, as the log
names it), `matter:` (the matter in front then), `outside:` (the sources
of the text you did not type that the run had read, up to three; "text
the owner did not type" where no mark names it), `asked: yes` (you were
asked about this item and said yes) and `written:` (when its text of now
was written, where that is later than `created`). `/memory ID` shows one
item whole with these in words. An item saved by a run that had read
such text is marked for the model too, in the prompt and in `recall`
("from text the owner did not type"). The log's memory line names the
run (`from_run`). An item from before this, or one written by hand, has
none of these lines, and `/memory ID` says its source is not known;
nothing is guessed for it. What this does not do: it does not check
that an item is true, and an item you typed yourself after reading
something elsewhere is yours as far as harness knows.

**A fact that changed.** A new text that differs from an item by a
number or a "not" is saved as an item of its own, as before; the answer
the model gets now lists the items nearest to the new one (those that
share a third or more of their first words), with their ids, and says
to call again with the same text and `replaces` when the new item brings
one of them up to date. That item then says it, and the one saved a
moment ago is dropped, so one item is left. This costs no model call
and depends on the model taking the hint. With `[memory] history = on`
(off unless set) the model can say that the old text was right until now
(`changed`): the item then keeps what it said, with the day by your
clock, as a `was:` line in its file (the newest three, 300 bytes each),
shown after the item ("until 2026-12-01: …") and in `/memory ID`; these
lines are not searched. Off, and for a text that was wrong, the old text
is gone as below. `/forget ID` drops the item with everything it said before, and a
plain correction (`/correct`, or `replaces` without `changed`) drops the
`was:` lines too.

**By matter (experimental, off unless set).** A conversation keeps its
subjects apart as matters ([Conversations](conversations.md)); with
`[memory] by_matter = prefer` the items follow them. An item the agent
saves is kept with the matter the turn is filed in (the `matter:` line
of its file). While a matter is in front, the items saved on other
matters are not in the prompt, and a line says how many; `recall` still
finds them and names each one's matter. Items with no matter (yours
from `/remember`, older ones, and those the agent saved with `general`,
for a fact that holds whatever the subject) count everywhere, and so do
lessons. With no matter in front, in a new conversation too, every item
counts as before. A matter is known by its title, letters' case aside,
so a matter of the same title in a later conversation has the items
again. `by_matter = apart` is the hard wall: with a matter in front,
`recall` does not find another matter's items either, and the items
near a new one that are shown after a save leave them out.
`/memory ID matter TITLE` files an item with a matter, and
`/memory ID matter none` with none, when the agent filed it wrongly.
What this does not do: an item recalled from another matter stays in
that conversation's turns; a turn already filed can't be moved; the
agent has to file turns and choose `general` well, and no real model has
been measured on it. The test set has a case for it
(`06-matter-leak`): run it with the setting off and on to see what it
changes with your model. It stays off until such a run shows fewer
leaks.

**Going over the memory (experimental).** `/memory review` has the agent
check what it keeps against the log and propose changes: two items that
say the same, two that contradict each other, an item the record no
longer supports, a fact from recent conversations that no item holds.
Harness gives it the items with their ids, what it counts (items with no
source, items saved after text you did not type) and the pairs that
share most of their words. In that turn nothing is written to memory:
every `remember` call becomes a proposal, and the gate is not asked
because nothing changes. A proposal must name the run in the log it
rests on (`history` shows run numbers); harness checks that the run is
there and not private, and refuses the proposal otherwise. A review
makes at most 10 proposals, 40 wait in all, and it removes nothing: what
should go it says in its report, and `/forget` is yours.
`/memory proposals` lists them with what each rests on and whether the
review had read text you did not type; `/memory accept N` (or `all`)
writes one, as the agent's item from that review with you asked;
`/memory drop N` (or `all`) drops it. `/order` counts the proposals
that wait. Regular, if you set it: `harness config set
memory.review_days 14` runs one in `main` every 14 days, between 9:00
and 20:00 your time, never while `main` is private; `0` (the default):
only when you ask. It runs on the conversation's model, as a turn of
it, so it costs what a long turn costs, and it reads your history: that
is why it is off unless you set it. Harness checks that the run a
proposal names exists; it does not check that the run says what the
proposal says. That is for you to see before you accept (`/session`,
or ask the agent to show the run). No real model has run a review here.

**Correcting an item.** When a fact has changed or was wrong, the item
itself is changed: it keeps its id and its file, says the new text, and
what it said before is gone from memory: from the item's file, from the
word index (`memory/index.txt`), from `vectors.txt`, and from the old
file kept beside it (`ID.md.migrated`), so no prompt, `recall` or
`/memory` shows it again. It is not wiped from everything else: it may
still be in the conversation it was said in (its turns, and their file
on disk, until they are summed up or dropped), in the question you were
asked (the inbox keeps it), in the chat's messages (the line below, the
answer to `/correct`), and in the log's record of those turns, which
`history` searches. You do it with `/correct ID TEXT` (or `harness
memory correct ID TEXT`); the answer shows what it said, once. The agent
does it with `remember` and `replaces` (the item's id, or its exact text
as the prompt shows it); you get one line: "Corrected in memory: … (it
said: …) (/forget ID)". It is decided by the gate like `remember`:
unasked in a run with only your words. After outside text, or any text
you did not type, it is asked every time, whatever your rules and grants
say (an `allow remember *` lets a new item in, never a change to one you
have), and refused where nobody watches; the question shows the item it
would replace, whole. `replaces` and `lesson` do not go together: the
agent is told to change a lesson with `replaces` alone. In a private
conversation nothing is changed. The log's memory line keeps that an
item was corrected and by whom, never its text.

**Lessons.** A lesson is one sentence on how you want the agent to work
("Give prices in zloty first", "Answer in two sentences unless I ask for
more"). It is a memory item marked `kind: lesson`, and it is in every
prompt of your own runs, before what is known about you, under "How the
owner wants you to work": every lesson, whole, in the order they were
written (by id; a lesson said again or found by `recall` does not move),
whatever the message is about. They are outside `[memory] max_bytes`,
which the other items keep for themselves; at most 30 lessons of 400
bytes, so about 12 KB. This is how a correction of yours lasts past the
conversation it was made in:

- You write one with `/lesson TEXT` (or `harness memory lesson TEXT`).
- When you correct the agent, or say how you want something done from
  now on, it proposes one (`remember` with `lesson`). You are asked every
  time, with the sentence: no rule, grant, "Allow 24 h" or "Always" lets
  a lesson in unasked, and where nobody can be asked (a schedule, a goal,
  a trigger) it is refused. Kept, you get one line: "Kept as a lesson, in
  every later conversation: … (/forget ID)". Changing what a lesson says
  (`replaces`) is asked the same way.
- `/memory` marks them `(lesson)`, `/correct ID TEXT` changes one,
  `/forget ID` drops one.

A lesson is at most 400 bytes, and 30 are kept: one more is refused until
you drop one. Its text is the sentence you approved, nothing else: a
fact that nearly says the same (its first words, then more of its own)
stays a fact beside the new lesson; a fact that says it word for word
becomes the lesson. A file in `memory/` marked `kind: lesson` that is
over 400 bytes, or past the 30th (by id), is read as a fact and written
so at the next start, and you are told once which ones. A helper, a household member, a room and a conversation
others read get none (they get none of your memory). What this does not
do: it does not notice a correction by itself (the model proposes, or you
type `/lesson`), it does not check that an answer followed a lesson, and
it does not weigh lessons against each other: two that disagree are both
in the prompt until you drop one.

**Finding by words.** The prompt's pick, `recall` and `history` rank by
words (BM25): a word counts more the rarer it is and the more often it
comes up in a short text. Words are read in lower case, without
punctuation, English plurals made singular ("flights" is "flight");
letters beyond ASCII are letters, and Latin ones count without their
accents ("ŁÓDŹ", "łódź" and "lodz" are one word, "kraków" finds
"krakow"); words like "the", and single letters (not digits), are left out.
A word of 4 letters or more also finds the words it begins ("krakow"
finds "krakowie"). Chinese, Japanese kana, Thai, Lao, Myanmar and Khmer
are written without spaces: a run of their letters is read as its pairs
of letters ("東京タワー": 東京, 京タ, タワ, ワー), in an item and in what
is searched alike, so "長城" finds a long sentence that has it; one such
letter alone finds the pairs that have it ("猫" finds "猫が好き"). The
word indexes of earlier versions read these differently and are made
again at the first search after the update.
`recall` answers up to 8 items, the most relevant
first, each with its id and the day it was saved. Each item's words are
kept in `memory/index.txt` with a hash of its text: a line that no longer
matches its item makes the file again, and so does a missing file, so
deleting it is always safe; the items stay the only source of truth. A
forgotten item's line goes from it (and from `vectors.txt`) at once.
`/memory` (and `harness memory`) ends with what the last prompt had and
why: touched lately (the part that stays), or with the message for the
words of it an item has (a private turn
writes none of it, in `memory/last-prompt.txt`). A member's memory is a
folder of its own with an index of its own, and a run where others read
has none, so one's items never come up in another's search or prompt.

**Embeddings.** Off unless set: `[memory] embeddings = URL MODEL`, an
OpenAI-compatible `/v1/embeddings` service and its model
(`http://127.0.0.1:11434/v1 nomic-embed-text` for Ollama on this
computer, which needs no key; a service that needs one: `harness secret
add embeddings`, read at start). Then each item gets a vector (up to 64
items a turn), kept as plain lines in `memory/vectors.txt` with the
model's name and the item's hash, so a changed item gets a new one and
another model starts over; the message gets one at each turn, `recall`'s
words at each call. An item's score is then half its words' (against the
best) and half how close it is in meaning (cosine); of the 8 closest,
those at least 0.35 close count as relevant with no word in common. The
service gets your items and your messages, never those of a run the
model of private conversations answers or would: a private one, one
`[model] private_for` names (members, rooms, unattended, owner, whether
or not `private_model` is set), or with `private_for = outside` one that
has read text you did not type (decided before the turn starts, and
again at each `recall`). An item such a run saves is never sent either
(its file has an `embeddings: no` line); words still find it. With
`[model] hide` (or `hide_people`) the values are sent as their labels
(`[hidden-1]`), as to a model, before a text is cut to 8000 bytes; the
vectors file names a hash of the list, so a changed list makes every
vector again. Nothing goes unencrypted to another computer: with an
`http://` address that is not this computer (localhost, 127.x, ::1),
nothing is sent, with a key or without, and the words alone rank. An
item forgotten while a call is under way may have been sent in it; its
vector is not kept. A call ends when the turn is stopped and after 15 s
at most; when it fails, the words alone rank, and the service is not
asked again for 5 minutes. Without the setting nothing is called.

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
results (the first 2 KB, what the log keeps). Turns are ranked by their
words (Finding by words; a run is one text), the most relevant first, the
newer among equals; a phrase in double quotes must be in the turn as
written. When no turn has the words, every word must be in the turn, part
of a word counting, newest first. It answers up to 20 turns, each with
its date (your time), conversation and run, then how to get the next
ones: for ranked turns `skip = N` (the N most relevant are passed over:
those shown), for newest-first turns `before = DATE TIME` (where the
older ones start); `conversation` keeps to one; with `run` it shows
that run's steps (16 KB, as `/session` does). What a run may search:

| The run | Searches |
|---|---|
| started by you in a conversation only you read (main, the terminal, your topics) | every conversation |
| of a schedule, a trigger or a workflow | only its own (its `to`) |
| where others read (a group) | nothing: it has no `history` |

What was said with `/private on` keeps only sizes and hashes in the log,
so it is never found, and a private run's steps are not shown. (The
switch holds for what is sent after it: a message sent before it, even one
that still waits in line, is in the log with its words.) You search
the same way with `/history WORDS` (one message) and `harness log search
WORDS` (every conversation; an argument with spaces is a phrase; it works
while harness runs). A `delegate` task gets `history` when it names it
(a task that names no tools keeps `helper`'s six). The log's words are
kept in `log/actions.jsonl.index` next to it: plain lines, each log line
with words, its run, conversation and time. A search first adds the lines
written since; a log whose first line changed (another log) is read again
from the start, and a missing file is made again, so deleting it is
always safe. A write cut off (a crash) counts up to its last whole `@ N`
line. One process writes the file at a time (`harness run` and `harness
log search` hold `log/actions.jsonl.index.lock` while they do; one that
can't get it within a moment searches without writing). Past 512 MB it
is made again from the log's newest part, so it stays within about that
size; after the last ranked turn the answer says where that part starts
("Turns before DATE TIME are not in the word index: for them, before =
DATE TIME"), and `before` then reads the older turns newest first.
`skip` given for newest-first turns passes over that many of them. It holds only what the log holds: nothing said with
`/private on`. `history` uses no embeddings.
