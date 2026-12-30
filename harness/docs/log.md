# The log

One JSON line per action: messages, model calls (tokens), gate decisions
with the reason, tool calls with their input and output (up to 2 KB each),
memory changes, briefs, tasks, settings changes, posts. Each line of a
run (a chat turn, a task, a brief, a helper's task) carries `rid`, the
run's id (the `seq` of its first line), `conversation`, where it reports
(a helper's is its parent's), and `run`, its label (`chat`, `task NAME`,
`brief NAME`, `chat/h1`); where runs are listed a `chat` is called by the
first words of its message, or by the case it goes on with. Its first line also names who started it,
`by` (`owner`, or `schedule:NAME` for a task or brief; a helper has its
parent's), its definition, `agent` (`main`, `helper` or another), and for a
helper `parent`, the rid of the run that delegated it; gate and tool
lines carry `agent` too, a `shell` call that names `dir` carries it on
both, and tool lines carry the output's whole size, `bytes`.
A command that a run of a killed harness left has a line of kind `chat` once
`/stop` tried to end it: `command ended`, or `command not ended` with `why`
(both with the `run` that left it and its `conversation`). The `stop` line
of that `/stop` counts them: `earlier_ended` and `earlier_left` (not there
when no such command was). It also has, where there were any, `app_acts` (what
apps were doing), `other_calls` (harness's own, such as a trigger's poll) and
`live_session`. `harness log
session` gives it with that run, as it does an undo of its changes.
A message that waits in line has a line of kind `chat` of its own,
`queued` (`conversation`, `text`; none in a private conversation): the
first line of its turn has its words again and names that line's `seq` as
`queued`, as does the line it is changed in, and `dropped`, written when
you stop it first, or `turn failed` (`why`), when its turn could not begin.
A message of yours that didn't come from the desk has `via` (`telegram`,
`whatsapp`, `imessage`, `terminal`) in the first of these lines. A
forwarded one has `forwarded` in `queued`, and its turn's first line has
`forwarded` in `outside`.
A message that answered a question has no turn of its own: it is a line
`answered in words` (`item`, `text`) of the run that asked, and `/history`
finds it with that run. In a private conversation the gate's line says that
the owner denied the call, without their words, and `answered in words` has
their size and hash, also when the question was asked before `/private on`.
Said in a private conversation about another conversation's call, those words
are in no line either: every field that would hold them (`why`, a tool line's
`output`) ends at "denied by the owner (item N)". In a field other than `why`
"(N bytes withheld)" follows: the words, and what stood after them.
Words that harness took for neither, as several questions waited, are a line
of kind `chat`, `words not taken` (`conversation`, `text`, `via`, and `said`,
what harness said to them; in a private conversation sizes and hashes).
A turn's last line has its `answer`, `steps` and, where the model did not
end it itself, `ended_by` (`limit_s`: the time limit it reached, in
seconds). `ended_by` says who stopped a run: "Stopped." is your `/stop`,
"Stopped: harness stopped." harness's own stopping (`harness stop`, a
logout, an update), and a command it ended has the output "[stopped by the
owner]" or "[harness stopped]". A turn that ends in an error has a last line `failed` (`why`) in
place of its answer. `harness log tail` and the Log app then show the later
line only; the file keeps both.
A goal's lines are of kind `task`, with its `name`: `goal run started` and
`goal run done` (`sent`, `why`) for each of its runs, `goal run failed`
(`why`, and `sent` where it ran) for one that ended in an error or at a limit,
could not run or found the model budget used up;
`goal note`, and `goal done` when it is reached; `goal paused` and `goal
resumed`. (Before 0.5.2 its runs had `start` and `done`, as a schedule's
have.)
A post is a line of kind `send`: `to`, `event` (`sent`, `refused`,
`held`, `kept`, `failed`), `bytes`, `tag` (what stands in front of the
text, "[check]"), `text` (what the agent wrote; where a schedule or trigger
had nothing to say but skipped calls, the list of them), `after` (harness's
own lines behind it: what a schedule skipped, what the run changed, the
limit it ended at, a reply that was cut; `null` when there are none; up to
2,048 bytes, as every field), `files` (their names, one string; where one of
them failed, `files_sent` of `files_total` arrived), `buttons`, `final`,
`implicit`, `delivered` (`null`, with `later`, when its channel asked to wait:
a line of kind `chat`, `rate limited` with `conversation` and `wait_s`, says
how long; it goes once that is over, and a line `not delivered` says so if it
doesn't get through), the first message's id, the number of messages that
arrived (`parts`), `rest` (how many bytes of the text did not, where its first
messages did; else `null`), the item a
post that did not get through is kept as, and `changed` (how many files the
run changed, where the post says so; else `null`). Harness's own line at a run's end
(a limit, an error) is a line `sent` of that run with `after` and without
`text`, once it got through; it is not `final`. Once a kept post got
through, sent again by harness or by you, it has a line of its own, `sent`
with its `text`, `after` and `item`, of no run; harness's own line, kept, is
its `text` there. A definition
saved or removed is a line of kind `agent`: `saved` (`name`, `by`,
`agent`, `item`, `widens`, `sha256` of the new file) or `removed`
(`name`, `by`). Lines of kind `config` with `event` `signal` (`signal`) or
`ending` come before the runs that harness's own stop ends; `start` and
`stop` are its first and last. A `model` line has the `provider` and its `model`. Inbox
items are lines of kind `inbox`, each with the `item` and its `title`:
`open` (`type`, `conversation`, `rid`), `shown`, `answered` (`key`, `via`,
`answer` in words, as "allowed once" or "denied with your reason", and the
size of a text typed for it, but `null` for a password or a code), `expired`,
`void` (the pages say "cancelled"), `withdrawn`, `done` (one that closes with a
message of which only the first part arrived has `rest`, as a post does); and
`remind`; gate lines name the item ("allowed once by the owner
(item 41)"). Triggers are lines of kind `trigger` (`name`, `event`):
`poll` (status, bytes, new, queued, why), `check` (events, yes, tokens),
`start` (the run, event ids), `done`, `dropped`, `paused`, `resumed`,
`failed`, `saved` (`by`, `agent`, `item`, `sha256` of the section) and
`removed` (`by`); no event content but ids. Speech in the house is runs
labelled `speech` in the conversation `home`, by `room:NAME`, and lines
of kind `chat`: `speech` (`by`, `room`, `language`, `stream`, `ms`,
`bytes`), `voice agent listening`, `voice agent refused` (`why`,
`status`; once a minute), `voice agent stopped`; a call you allowed is a
run labelled `speech call`. A `history` call is a tool line like any other (its argument the
words, or `run N`). A poll's reads are lines of a
run labelled `poll NAME`, by `trigger:NAME`, with no definition. Workflows
are lines of kind `workflow` (`instance` NAME#N, `event`): `start` (by,
agent, input), `step` (step, try, ok, 200 bytes of result, the step run's
`rid`, `by`, `conversation`), `wait` (step, `waits_on`: `timer`,
`event`, `item`, `retry` or `day`), `event`, `inbox` (item, answer),
`retry`, `resume` (why), `paused`, `end` (status, why), `stopped`, and
by `name`: `queued` (a start waits in line), `dropped` (a start in line
its `start` no longer names), `saved` (`by`, `agent`, `item`, `sha256`)
and `removed` (`by`); a step's calls are lines of a run labelled
`workflow NAME#N/STEP`, by `workflow:NAME/STEP`, with no definition (an
agent step's: its definition's). The lines of a workflow whose `to` is
private are private too. A private run's lines, and a post into a private
conversation, keep sizes and keyed hashes of what was said, while their
labels (`run`, `conversation`, `by`, `agent`, `to`, `event`, `tool`,
`decision`, `why`, `instance`, `step`) stay readable; `why` holds none of
your words there. Snapshots are `files` lines: `snapshot` (folder, id, why
it was taken, label, files, changed, bytes stored, and the run's rid,
definition and who started it), `snapshot skipped` (folder, why, when
and the run's rid; both have the run's `conversation`, and a helper's the
`parent`, the run it worked for),
`restore begun` (before a restore's first file) and `restore` (at its end:
folder, id, the id that undoes it, files written and
deleted; in both, in `going`, the runs of a killed harness that had a command
going there), `undo` (the `run`, its `folders`, and how many files were put back:
`undone`; were changed since: `left`; have content no snapshot keeps: `kept`;
were as before the run `already`; were what a run undone before had made of
them, and left: `theirs`; could not be put back or removed: `failed`, and
of those the ones that were to be removed: `unremoved`; `why` names
the folders nothing was undone in, each with the reason, and `refused` counts
them; what is 0 isn't there), `cut off` (one line at the next start for each
run that harness's stop left without a last line of its own, a helper's run
too: the run's rid, conversation and `run`, `why` "harness stopped", and what
could be seen of its files: the `folders`, the run's "before" snapshot of
each, whether its `files` there `differ` from it, are the `same`, or are
`unknown`, and in `way` the `/restore` that puts them back, where one does),
`folder looked at` (the same at a later start, of a folder that wasn't there
at the first, was empty, or had a command of the run going) and `prune`
(snapshots and objects deleted; in `unread` the snapshots and folders of them
that can't be read, for which no object is deleted, and in `why` that the store
is over its size limit for that reason). Each line carries the
SHA-256 of the line before it; `harness log verify` finds the first line
that was changed, removed or reordered, and also lines cut from the end,
by the last line named in `state/status`; the Log app's "Verify the log"
goes by the last line the running harness wrote. Where part of the file is
damaged so that no line ends in it, both name the line before that part.
If the log no longer has the line named in `state/status` when harness
starts, because its end was cut off or never reached the disk, the first
line of that start is a `config` line `lines missing before this one`
(`why`, `expected`: the hash of the line named), and harness says it in
`main`: "Lines of the log are missing before line 813 (2026-12-04
09:30:12): it ended before the last line harness noted." Where that start
has no chat (`harness memory list`), or the message doesn't get through, it
is said later. A start that fails writes its line too, but leaves the message
to the next one, so each loss is said once. A log that has grown past that line is as it should be.
Stored secrets are masked in every field, what you type included.
`harness receipt N` signs one tool call's lines so they can be handed to someone else ([Receipts](security-and-injection.md#receipts-harness-receipt)).
