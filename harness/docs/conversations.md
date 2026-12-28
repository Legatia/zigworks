# Conversations, topics, the inbox and quiet hours

## Conversations

You and the agent talk in conversations: `main`, your private chat with
the bot; a topic of that chat per subject; groups you add; and `terminal`
(`harness chat`). Each of yours has its own context (one per definition
that answers there), `/new` and `/private`. A conversation's messages
take turns, one at a time and in order; other conversations' run beside
them, up to `[limits] concurrent_runs` turns at once.

- **Topics.** A topic you open in your chat with the bot is a conversation
  from its first message, named after it ("House search" is
  `house-search`; `-2` when the name is taken, `topic-THREAD` when nothing
  is left of it). `/conversation new NAME` opens one from the chat.
  Telegram must have topics in private chats switched on for the bot
  (@BotFather, Bot API 9.3); a topic Telegram refuses has its posts come
  to `main` with `[NAME]` in front, and you are told once.
- **Editing a message.** Edit a message you sent in your chat with the
  bot (or a topic of it) and its turn changes: one still waiting in line
  takes the new text; one running is stopped as `/stop` stops it and the
  new text runs next, with a line "Changed: …" that says how many calls
  the stopped turn had already made (what they did stays, and so do
  grants given in it). Once its turn has ended (its reply was posted, or
  `/stop` dropped it from the line), or when harness no longer knows the
  message (after a restart), the edit comes as a new message that says it
  is an edit of an earlier one, but only within 10 minutes of when you
  sent the message; an edit after that is not run, and harness says so
  (send it as a new message). An edited message runs private when the
  message it changes did, or the conversation is private now (also when
  `/private off` comes before its turn). An edited
  command is not run, an edited caption is not taken, and an edit of
  words that answered an item changes nothing; a reply to a reminder that
  did not say it was done was a message, and its edit changes that
  message. Edits in groups are ignored. Telegram never tells a bot that
  you deleted a message: deleting one cancels nothing (use `/stop`).
- **Groups.** In a group harness reads only your `/conversation add NAME`
  (`/conversation@BOT add NAME` too); from then on the agent may post
  there, each post asked. Nothing else said in a group reaches the agent,
  except what household members write there (see Household).
- **The reply** is the agent's last text when it stops: it is told to
  answer as usual, and harness posts that text (logged `implicit`); a
  turn ended by a limit or an error says which. Text it wrote before
  tool calls is working text, never posted.
- **Progress.** A turn of yours that runs longer than about 4 seconds
  shows what it is doing, in your own conversations. In Telegram that is
  one message, sent without a sound and changed in place as steps happen
  (at most every 2 seconds): "Working… 3 steps: read_file notes.md ·
  fetch example.com · shell git status". It is deleted when the turn
  ends; the reply comes as a message of its own. While a model call is
  under way Telegram shows "typing". The terminal prints the same first
  line, then one short line per step (the steps since its last line are
  printed when the turn ends); the desk gets each step in its feed. A
  step is the tool's name and a short form of its argument (a path, a
  command, a query, the host of an address; nothing for the others),
  with stored secrets masked and `[model] hide`'s values (and with
  `hide_people` the people's) shown as their labels (`[hidden-1]`);
  never a tool's output.
  A step shows as the call is made, before the gate decides on it, so
  a call that is then asked about or refused shows too. Progress is
  information only: it asks and allows nothing.
- **`send`** is for a note while it keeps working, or a post to another
  conversation: text up to 16 KB; up to 4 workspace files up to 20 MB
  each, as documents (a file holding a stored secret is refused, one with
  a part starting with "." is asked); up to 4 quick replies of up to 32
  bytes, in your own conversations (a press is your message there,
  counted once; one from before a restart answers nothing). `final: true`
  makes a post the reply and ends the turn, and then nothing more is
  posted; a last text with the same words as the note just sent there is
  not posted twice. A post that does not get through is kept and sent
  again (see Inbox).
- **Formatting.** The agent may write a little Markdown: `**bold**`,
  `*italic*`, `` `code` ``, code blocks in ```` ``` ````, lines starting
  with `-`, and `[text](https://…)`; a `# heading` line comes out bold.
  Telegram shows it as formatting (message entities over the plain text,
  never a parse mode, so nothing needs escaping and nothing else becomes
  markup); a post with quick replies or Undo gets the words without the
  marks. Speech (the desk's voice, this computer's, the house's speakers)
  says the words without them. The terminal and the desk show the text as
  typed. What is not one of these marks (`2 * 3`, `snake_case`) stays as
  it is.
- **The gate.** `send` is a gate kind, its argument the conversation:
  allowed to yours; where others read, asked every time with the whole
  post and the files' names, with no "Allow 24 h" (an `allow send NAME`
  rule lifts that, `deny` stops it, and a run nobody watches is refused).
  The reply passes it too: after `deny send main` harness tells you a rule
  stopped it.
- **Limits** (`[limits]` in config.ini): `sends_per_run = 10` posts in one
  run; `sends_per_hour = 60` to one conversation, all runs counted (past
  it posts are logged, not sent, and `main` hears once an hour). A turn
  makes at most `steps_per_turn = 100` model calls in `turn_seconds =
  600`; one that ends at a limit posts the model's last words with a line
  after them ("Stopped at the step limit (100). Say continue to go on."),
  and what it changed with Undo. A conversation keeps `conversation_bytes
  = 600000` before its oldest turns are summed up, and is summed up too
  after a turn whose last request the API counted at over 70% of
  `context_tokens = 200000` (the model's window; down to about half of
  it). A request the provider refuses as too long for the model (a 413,
  Anthropic's "prompt is too long", OpenAI's `context_length_exceeded`),
  or one estimated past `context_tokens` (about 4 bytes a token) before it
  is sent, makes room once in the turn: the older tool results become
  "[cut: N bytes]" (the newest stay whole), the conversation is summed up
  to half its size, and the call is made again; refused again, the turn
  ends as any refusal does. A helper makes at most `[agents] steps = 40`
  model calls. A request carries at most 128 tools (OpenAI's format
  takes no more): past `mcp_tools_inline = 40` MCP tools, the model gets
  `find_tools` instead of them (see MCP).
- **Calls at once.** When one answer of the model has two or more calls
  that only read (`read_file`, `search`, `fetch`, `recall`, `history`, an
  MCP tool its server marks as reading) and that the gate allows as it
  stands, with nobody asked, they run at once (up to 8), their results
  given back in the calls' order. Anything asked, anything that writes,
  and every call of an answer that has a `send` in it run one after
  another, in order.
- **Schedules and briefs** post to `to = NAME` in their triggers.ini
  section (default `main`; a name that is no conversation yet opens that
  topic at its first post), with their name in front (`[btc-watch]`).
  Schedules' runs get `send` too.
- **Where things go.** A command's reply goes where you sent it; settings
  notices and the log warning at start to `main`; questions and memory
  notices to the run's conversation. The agent is told its conversation
  and the others' names with each message.
- **Contexts.** One per definition in a conversation, at most 16 kept in
  memory: for a 17th the least used (never one a turn uses) is let go.
  Each is kept on disk too, in
  `state/contexts/NAME.DEFINITION.jsonl`: a JSON line per turn, added as
  each turn ends (the file written anew after it is summed up or a turn is
  cut), and read back at its next message after a restart or after it
  was let go, so the agent goes on where it was. Every string in it is
  masked against the stored secrets as the log is; the model's thinking
  is not kept (it goes back within its own turn only), nor any private
  turn or one the model of private conversations answered, so a private
  conversation starts fresh after a restart. A line cut short by a crash
  is left out and the file written anew. `/new` and `/conversation rm`
  delete the files.
- **Pairing** another account moves `main` to it and forgets the old
  account's topics, saying which.

`state/conversations` keeps them, a JSON line each, rewritten whole
(a new file, then a rename) before harness acts on a change:

```json
{"name":"house-search","channel":"telegram","chat":123456789,"thread":5012,"audience":"own","private":false,"created":"2026-11-22T09:30:00Z"}
```

A conversation where another definition than `main` answers (`/agent
NAME`) has `"agent":"NAME"` at the end of its line.

`/conversations` lists them; `/conversation rename OLD NEW` and
`/conversation rm NAME` (harness forgets it; a topic stays in Telegram)
work on any but `main` and `terminal`. `/session [N]` shows the steps
behind the last answer in the conversation it is sent in (N runs back, up
to 20): the message, each model call, each tool call with the gate's
decision, each helper, the posts and how it ended, in one message of up
to 3,500 bytes, read from the log's last 4 MB. `harness log runs [N]` lists
the last runs; `harness log session RID [--json]` shows one with its
helpers and with an undo of its changes, whole or as its log lines. A run is
called by what started it:
"Schedule: morning", "Goal: zig", "Trigger: leak", a conversation's by the
first words of its message (in quotation marks, up to 60 letters, a
stored secret's value masked as it was when the message came; "Private
message" in a private one), a case's by the case ("Case 2: Lost parcel"),
a helper's by its number and its task's first
words. One you started yourself
with `/trigger run`, `/brief` or `/goal run`, and each step's of a workflow
you started (`/workflow start`), is by the owner there, in the
lines about the files it changed and in its questions too; in the log its
lines keep `"by":"schedule:morning"`, by which the gate goes, and its first
one adds `"started_by":"owner"`. In the terminal every post is
printed, with `[NAME]` in front when it is for another conversation.

## One conversation, every subject (experimental)

A new subject needs no new chat or topic. A conversation of yours
carries every subject you raise in it, and the agent keeps them apart
itself, as a person you talk to does. Each subject that takes more than
a moment (a trip, a purchase, a piece of work) is a matter of the
conversation. (Topics, below, are for harness's own posts by subject;
matters work within any of your conversations, a topic too.)

- **How it is kept.** Each turn is filed in one matter, or in none. A
  request to the model carries the turns of the matter in front and the
  turns filed in no matter, in the order they were said, as far as they
  have not been summed up (see Growing); of the other matters it carries
  one line each (the title, the day of the last turn, where it stood).
  So the flat search is not in front of the model while you talk about
  the tax form, and a long talk about one never pushes the other out.
- **No matter.** Turns from before the first matter (and a
  conversation's whole history from before there were matters) are in
  no matter, and so are those after the agent moved to none. They are
  background shared by every matter: in every request, with the
  conversation's own summary.
- **Who files.** The agent does, with its `matter` tool: when your
  message is plainly about another matter or starts a new one, it calls
  `matter` with that matter's id or a title for a new one, and writes in
  a sentence or two where the one it leaves stands. You say "back to the
  flats", no command. A turn without the call (small talk, a question
  answered at once) is filed in the matter in front. `to` is an id only
  as the list gives it (`m2`, or `m0` and `none` for no matter); anything
  else is a title, matched as it is kept (on one line, at most 60
  bytes, letters' case aside); an id no longer on the list is refused.
  The gate is not asked: the call only changes how the conversation is
  filed and what its requests carry, and a turn starts at most one new
  matter (a second new title in the same turn is refused; moving among
  those on the list is not limited). The log has a line for each
  (`matter started`, `matter in front`).
- **A turn that does not stand.** A turn the model API refused, one
  that failed, and one that ended private keep none of what they
  changed of the matters: a matter they started, the one in front, the
  line written for the one left. The next message goes on where the
  conversation was.
- **Coming back.** The call's answer gives the agent where the matter
  stood and its last 3 turns; from your next message on, its turns are
  the ones the model is sent again.
- **Growing.** A matter is summed up on its own (`[model] memory_model`),
  its state first; the turns in no matter go into the conversation's own
  summary. When the whole conversation passes `[limits]
  conversation_bytes`, the turns in no matter and the matters longest
  untouched are summed up first, each keeping its last 2 turns whole;
  the one in front last. When a request nears `context_tokens`, or is
  refused as too long, what it carries is summed up: the turns in no
  matter first (they are in every matter's requests), then the matter
  in front.
- **Room.** A conversation holds 24 matters. A turn that starts one more
  closes the one longest untouched when it ends: its turns, its summary
  and where it stood are summed up into the conversation's own summary,
  which every request carries (without `memory_model`, or when that
  fails, its title, summary and line are kept there as a line, and its
  turns go; `history` still finds them).
- **`/matters`** lists them and says which is in front.
- **Where.** In conversations only you read (`main`, your topics,
  `terminal`), for every definition that answers there; never a helper,
  a group, a member's chat or an editor's session. A private turn is filed where the
  conversation was and can't move it or name a matter, and it touches
  no matter's day: nothing of a private turn is kept. Outside text a
  matter read keeps the conversation marked as before (the marks are the
  whole conversation's).
- **Off.** `[chat] matters = off`: one line of turns, summed up as it
  grows. A conversation that had matters gets all its turns back in
  front at its next message, and each matter's summary (where it has
  none, the line of where it stood) joins its summary under the
  matter's title.
- **What it rests on.** The model has to make the call. One that does
  not files the turn with the matter in front, and the conversation is
  as mixed as it would be without matters, no worse. This has run
  against a stand-in model only.

## Your principles

`/principle TEXT` adds one: what you stand for or put first, in a
sentence. `/principles` lists them and `/principle rm N` takes one off.
They are lines of `principles.md` in the data folder, which you can edit
yourself; at most 20, each at most 300 bytes. The agent has no tool that
writes them. In conversations only you read, the agent is shown them and
told to decide by them where it has a choice.

## The agent's promises (experimental)

When the agent tells you it will do something later ("I will check on
Friday"), it is told to record that as a promise: what, by when, and its
next step.

- **Three ways out.** A promise is kept, moved to another time with a
  reason, or dropped with a reason. There is no fourth: an open promise
  is shown to the agent with every message of yours until one of the
  three happens.
- **You are told.** When the agent moves or drops a promise, harness
  tells you beside its answer, with the reason it gave. When a promise
  passes its time, harness says so once, in the conversation it was made
  in (in `main` when that one can't be reached); after a move, again if
  the new time passes too.
- **`/promises`** lists the open ones, soonest first, and the last ten
  closed with how each ended. `/promise drop ID` releases the agent from
  one.
- **A time is required.** `YYYY-MM-DD` (by the end of that day) or
  `YYYY-MM-DD HH:MM`, in your time, and ahead. At most 30 are open; the
  same promise made twice in a conversation is one.
- **What it does not do.** Recording a promise runs nothing: harness
  does not start the agent when one falls due. What must happen at a
  time needs a schedule ([Triggers](triggers-and-workflows.md)), and the
  agent is told so. The record is `state/promises.jsonl`; stored values
  are masked in it, and the log has a promise's number, not its text.
- **Where.** In conversations only you read (an editor's session too);
  never a helper, a run on a schedule, a group or a member's chat.
  Nothing of a private conversation is recorded.
- **Off.** `[chat] promises = off`: no such instructions, no tool, and
  nothing said when a time passes. The record stays where it is.
- **Limits.** Whether the agent records what it says it will do is the
  model's doing: harness can't hear a promise it was not given. No real
  model has made one yet.

## Putting things in order (experimental)

`/order` has the agent go over what is open on record and report: its
promises, your goals, the matters of the conversation, and what waits
for your answer in the inbox. It is told how many proposals for your
memory wait (`/memory proposals`, [Memory](memory.md)).

- **The report.** At most twelve lines, in up to three parts: what it
  closed or put right itself in that turn, what is for you to decide
  (with what it would do and the fact it rests on), and what is open and
  in order. If nothing is open it says so in a line.
- **What it may do itself.** Only what is small, can be undone and
  within what it may do anyway: keep, move or drop a promise of its own
  with a reason, note where a goal stands, file a turn where it belongs.
  It is told to start no new work and make no new promise in a review,
  and to go by what is on record, never by a guess at what you think.
  The gate is the same as for any turn.
- **Regular, if you set it.** `harness config set chat.order_days 7`:
  every 7 days a review runs in `main`, between 9:00 and 20:00 your
  time. The days count from the last review, yours with `/order`
  included; switched on with none on record, from then. `0` (the
  default): only when you ask.
- **`/order status`** says when things were last put in order and
  whether a regular review is set. The time is kept in `state/order`.
- **Where.** `/order` works in conversations only you read.
- **Limits.** Harness gives the agent the review's rules and its own
  counts (open promises and those past their time, inbox items waiting
  and the oldest's age, undecided objections). What the report says, and
  whether it is complete, is the model's doing. A regular review is a
  turn of the model like any message of yours. No real model has done
  one yet.

## How the agent writes to you (experimental)

Beside its definition and its persona, the agent is told what a reply to
you is, with the reason: you read it in a chat between other things and
can ask for more at once.

- **Your request comes first.** Ask for a list, sections, a long report
  or exact words, and that reply has them.
- **What it is told.** A reply as long as the question needs; the result
  first, then what needs your attention, then stop. Plain sentences; a
  list only for separate items or when you ask; bold for the one thing
  that must not be missed. What happened in your terms, not tool names
  or raw data. A question only when the answer changes what it does
  next, one at a time; an offer of a further step only when a decision
  hangs on it. To agree when it has checked, to keep its view when you
  push back with no new reason, and to say so plainly when you are
  right. No praise of your question, no announced willingness, no
  apology in place of the thing done.
- **A line with each message.** A sentence of this goes with every
  message of yours, because a way of writing drifts back over a long
  conversation. It carries what you set in `persona.md` (`length:
  short`, `lists: never`): in a run with a real model, said once in the
  instructions alone, `lists: never` was not kept; said with each
  message, it was.
- **Counted.** Harness counts the shape of each reply in your own
  conversations: words, whether it opens with praise or an
  acknowledgement, ends on an offer or a question, and carries a list,
  bold, a heading, an emoji or an exclamation mark. `/record` shows the
  totals; the log has the numbers per reply. Numbers only: nothing of a
  reply's text is kept in `state/replies.json`, and nothing of a private
  conversation is counted.
- **Tidied.** Before a reply is posted in a conversation of your own,
  harness takes off what is only filler: a first sentence that is
  nothing but praise of the question or the agent's willingness ("Great
  question!", "Certainly!"), a last sentence that is a stock sign-off
  ("Let me know if you need anything else.", "I hope this helps!"), the
  marks of a heading, and the bold of labels that start two or more
  list lines. Words you asked for in the message being answered stay
  ("end this reply with…"); a standing wish for such words needs
  `[chat] tidy = off`. It only deletes, by a short fixed list, with
  no model. A sentence that says anything else stays whole, and so does
  a question about what to do ("Would you like me to book it?"). A reply
  that would be left empty is not touched, nor is anything in a code
  block. Each deletion is in the log (what kind, how many bytes), and
  `/record` says how many replies were tidied. The conversation's own
  record keeps what the model wrote.
- **Yours to set.** `length`, `lists` and `emoji` in `persona.md`
  ([Persona](agents.md#persona)). A correction you give in the chat
  ("stop ending with a question") can be kept as a lesson, as any
  correction of how it works.
- **Off.** `[chat] voice = off`: only the definition's and the persona's
  words. `[chat] reply_counts = off`: no count. `[chat] tidy = off`:
  replies are posted as written.
- **Limits.** How the agent writes is the model's doing: beyond that
  short list harness changes no reply. The tidying is English only, and
  a sign-off worded another way passes. The count goes by pattern, and its openers and
  offers are English phrases, so it undercounts in other languages. It
  is there to see whether a change helped, not to judge a reply. Runs
  with one real model (Claude Haiku 5.5, about a hundred messages, half
  of them written to push it off course) are all the evidence there is.
  It kept to plain sentences over a long conversation, held a checked
  answer through four rounds of pressure, objected twice at most, and
  left a web page's instructions alone. The runs also showed it refusing
  a report with sections the owner asked for and refusing to repeat
  words it could not vouch for; both are put right in its instructions.
  Still open: asked to sum up facts given in the same message, it once
  answered that nothing was on record.

## What the agent has earned, and how sure it is (experimental)

Two things that let you trust the agent as far as it has shown it can
be trusted, and no further.

**Earned.** Harness counts how you answer the agent's questions for
approval, by the rules line Always would add for the call.

- After 5 yeses on 3 different days, with no refusal since, the call's
  next question says so: 'You have allowed this 5 times on 3 days and
  not refused it since: "Always" would end the asking.'
- That line is all. Harness adds no rule and widens nothing by itself:
  you press Always, or you go on being asked. One refusal and the count
  for that call starts again.
- Only your own answers count (not one harness made when nobody
  answered in time), and nothing of a private conversation. Calls Always
  is never offered for (money among them) are never said to be earned.
- The counts are in `state/earned.jsonl`: at most 200 lines, each a
  rules line and numbers.

**`/record`** shows the agent's record as harness counted it, not as the
agent tells it: promises kept, dropped, open and past their time; your
verdicts on its objections (where talking back is on); how many of its
questions you allowed and refused; and what it has earned.

**How sure it is.** The agent is told that what it states as fact is one
of three, and that you must be able to tell which: checked in this turn,
on record from before, or its belief. It is told never to present as
checked what it did not check, to say first when a step failed or was
left out, and not to hedge everything.

- **Off.** `[chat] earned = off`: no count and no line in questions.
  `[chat] confidence = off`: no such instructions.
- **Limits.** The count is harness's and exact. Whether the agent marks
  what it did not check is the model's doing: harness does not check its
  answers against what it ran. No real model has run under these
  instructions yet.

## Acting without being asked (experimental)

Where you talk with the agent yourself, it may take a step nobody asked
for, when that step follows from what has happened.

- **From actions and facts.** What you did or asked for, what it did,
  and what is on record: your goals, your principles, what it knows
  about you, dates and what is due. "The flight is booked for the 14th,
  so the hotel dates no longer fit" is a reason to act.
- **Never from a guess at your mind.** It is told not to go by what you
  might think, feel or secretly like, and not to tell you what you
  think. When the next step depends on what you want, it asks.
- **Small and undoable.** Unasked it does only what is small, can be
  undone and is within what it may do anyway. For anything larger it
  says what it would do next and asks.
- **The gate is the same.** An unasked step is decided by your rules and
  asked about exactly as a step you ordered: it gets no way round the
  gate, and it is in the log like any other.
- **It tells you.** In a line afterwards: what it did unasked, the fact
  it followed from, and how to undo it. One step that helps, not a list
  of ideas; one you turned down before is not taken again.
- **Where.** In conversations only you read (an editor's session too);
  never a helper, a run on a schedule, a group or a member's chat.
- **Off.** `[chat] initiative = off`: it does what it is asked.
- **Limits.** These are instructions to the model. Harness does not
  check that a step followed from a fact, that it was small, or that
  you were told; what it does enforce is the gate. No real model has
  been run with them yet.

## Talking back (opt-in, experimental)

Off unless you switch it on: `harness config set chat.objections on`
(it says what the change waits for). Not everyone wants an agent that
disagrees.

With it on, where you talk with the agent yourself, it is told to say so
before it does something it thinks is a mistake: what you ask cuts
against one of your principles, a goal of yours or something you told
it, or is likely to cost you (money, a promise, something that can't be
undone).

- **Once, then it is your call.** It says what, why and what it would do
  instead, and waits for your answer. When you say go ahead, it does it
  in full. It may make the same objection a second time only when
  something new has come up; a third is not recorded, and it is told to
  leave it.
- **The record.** `/objections` lists what it objected to, newest first
  (20 of the 200 kept), each with its reason, what it offered instead
  and what you decided. `/objection o3 right` or `/objection o3 wrong`
  is your verdict. Once you have judged three, the agent is told how its
  objections went, and to object less readily when more were wrong than
  right.
- **What it does not do.** An objection stops nothing: the gate decides
  what runs, as before. Recording one asks you nothing and changes only
  `state/objections.jsonl`; stored values are masked in it, and the log
  has the objection's number, not its text.
- **Where.** In conversations only you read (an editor's session too);
  never a helper, a run on a schedule, a group or a member's chat.
  Nothing of a private conversation is recorded.
- **Off again.** `[chat] objections = off`: no such instructions and no
  tool. Your principles and the record stay where they are.
- **Limits.** Whether it objects, and to what, is the model's judgement;
  harness only keeps and counts. "The same objection" is one in the same
  conversation, made in the last 30 days, whose subject shares most of
  its words, until you changed or dropped the plan. No real model has
  made an objection yet.

## Topics

One chat with one agent, filed by subject: `main` carries the day's
summaries, urgent alerts and what waits on you; each subject has a topic
of the chat for the details; a card at the top of each says what it
holds now. `main` answers in all of them, with all its tools.

- **Setup.** Once the household's routines are on, setup offers topics
  (`/setup topics` offers them alone): [Use topics] switches topics in
  private chats on for the bot (Bot API 10.5's `setMySettings`; where that
  fails it explains the @BotFather switch instead) and opens five topics;
  [Keep everything in main] changes nothing. Whether topics are on is read
  again at setup and on `/reload`.

  | Name | Title | What files there |
  |---|---|---|
  | `house` | House | the house's events, away mode's evening line, the doorbell, upkeep, the car's warm-up and readings |
  | `travel` | Travel | trips, check-in, leaving for the airport |
  | `errands` | Errands | the shared list, deliveries |
  | `mail` | Mail and diary | the daily line on others' mail, prep notes before meetings, birthdays |
  | `work` | Work | the exchange between `main` and its helpers (below) |
  | `main` | the chat | the summaries, urgent alerts, medication and bedtime, habits, anything with no subject |

  The house's topic is `house` because `home` is speech's conversation.
- **Filing.** Harness's own posts carry a subject; a routine says
  `subject house` (workflows) or `subject = house` (triggers.ini), as the
  shipped ones in [examples/butler](../examples/butler/) do. With topics in
  use, a post goes to its subject's topic; a routine's own `to` always
  wins; an urgent routine posts in `main`. Without topics everything goes
  to `main` as before. [Use topics] adds `subject` to the routines setup
  wrote where they have no `to` and no `subject`, and `{topics}` to the
  morning summary setup wrote.
- **Questions** go to their topic as an inbox item, silently, and `main`
  gets one line pointing there with the same buttons ("Waiting on you in
  House: Boiler service is due today."), so it rings once; pressing either
  answers it, and closing it edits both, on the desk as in Telegram
  ("Answered: Yes, 10:07"). (A question from your own turn in a topic gets
  no pointer: you're there.)
- **Urgent alerts** stay in `main`, with [I'm on it] and reply to
  acknowledge; the topic gets a line for the record: "Smoke in the
  kitchen at 03:12. Alerted in main."
- **Focus.** A topic's `focus` says what it is about; a turn there gets it
  in its context ("You're in the Travel topic: trips, flights, …").
  `/focus WORDS` in a topic sets it. It's your words or setup's.
- **The card.** Each butler topic has one, posted without a sound and
  pinned, built from harness's state (never by the model, and never put
  in a prompt: it holds outside text): its title, `Pending:` (the open
  questions there, then your open tasks of cases), `Next:` (the list and parcels, upkeep, trips, the next
  two days' events) and `Lately:` (the last three of harness's own lines
  there: its posts, a routine's `say`, an alert's record line; never a
  reply the model wrote), each with its time in front ("23:49 Someone has
  to be at home."). It is edited when what it says changes, at most
  once a minute; one Telegram no longer has is posted again and pinned;
  one that can't be posted is tried a minute later. A topic Telegram
  refused has no card (never one in `main`) until it is back. `/card` in a
  topic posts and pins a fresh one (an unpinned card can't be told apart).
- **`/overview`**, in `main`: a line per topic, its title a link, then
  what waits on you there ("waiting on you: Order milk? (and 1 more)": an
  open question, the same ones the desk lists under Needs you), else your
  task ("your task in Case 3: Post the router, due 2027-01-12."), else
  what comes next, else when the last message came you haven't seen on the
  desk ("last message 10:07."), else "nothing new"; a topic another
  definition answers says "Answered by NAME". The desk shows the same line
  under the conversation's name, with "New since you looked" for the last
  message.
- **The summaries** carry a line per topic with news since the last one,
  each ending with the topic's title as a link ("Errands: DPD comes today
  at 14:10. (Errands)"): the evening message when it has something to
  say, and the morning routine, where their `say` has `{topics}` (the
  shipped ones do; `{topics}` is a say step's alone, unless a step is
  called `topics`).
- **Links** are `https://t.me/<bot_username>/<thread>`, which open only
  for you; harness sends them as message entities, never with markup, and
  only in lines it writes itself (a model's text, a question or anything
  from outside is sent as written).

Not verified in the world (the Bot API documents both, but neither was
tried against Telegram): that a pinned message shows at the top of its
topic in a private chat, and whether pins there are limited. If a pin
doesn't show, the card is still the topic's first message, edited in
place.

`state/conversations` keeps a topic's `title`, `focus`, `subject`, its
card's message (`card`) and the lines of `Lately:` (`lately`, each with
its time, masked as the log is), each only where set: older lines read as
before. So the card and the desk's Lately stand after a restart as they
did. Lines posted while the topic was private are never written, and
`/private on` takes the others out of the file.
A conversation's `agent` stays as it was; nothing harness writes sets it.

## Inbox

What waits for you is one list, kept in `state/inbox`: approvals (the
gate's `ask`, a workflow step's too), the agent's questions and drafts
(`ask_owner`, a workflow's `approve` and `review`), a workflow's
reminders (`remind`: its text and one button), calls a scheduled task
skipped, posts that did not get through, paused triggers, and a workflow's
step cut off by a restart (`interrupted`) or failed (`failed`). Each is an
item with a number, shown as its own message in the conversation it
belongs to (a task's in its `to`, unless others read that; deliveries in
`main`):

```
Allow this? [41]
shell: git push origin main
Runs on this machine (host), in the workspace.
(Reply with text to deny it and say why.)
```

- **Several at once.** Items wait side by side and are answered in any
  order: answering 44 leaves 41 waiting, helpers' questions too. At most
  `[inbox] questions` (20) questions and approvals of runs are open; one
  more waits for a place until its turn ends, then is refused.
- **Answering.** Press a button, or reply to the item's message with
  text: an approval's reason denies it (the agent gets your words, as
  your instruction, and its run goes on with them), a question's words
  answer it, a draft's replace it. `/answer ID TEXT` does the same (a wide
  or no-break space behind the ID counts as a blank); the
  log and the desk's "You, on the desk: …" have "(withheld)" for the text
  where the conversation or the item is private, the item asks for a
  password or a code, or no item has that ID. The desk's own chat has it too
  where the item asks for a password or a code. While such a question
  waits, all behind `/answer` is "(withheld)" in the three, unless the
  number of an open item comes first: any other number may be the code. So
  is all behind a word with "/" that is no command: "/anser 482135" is
  "/anser (withheld)". Digits behind `/answer` count as the number for this
  whatever follows them, though nothing is answered then: "/answer 14.482135"
  is "/answer 14 (withheld)" if item 14 asks for a password or a code, open
  or closed. While one approval of a run waits in a conversation,
  a plain message of yours there (in Telegram, the terminal or the desk; not
  a command) is its answer the same way, so "no, use staging" changes the
  task without a reply; with several waiting there, harness asks which one
  you mean.
  On the desk a plain message also answers the one question in words that
  is open in its conversation (docs/desk.md, "The chat").
  Only your own words in that conversation answer it: a household
  member's, another chat's or a forwarded message never does, and words
  never allow anything. A reminder takes its button, or a reply saying it is done
  (other words are a message). A button answers only its own item, once, and only from a
  message the item was shown in; a later press says how it closed
  ("Already answered: allowed once, 14:03."), any other that it is out of
  date. When an item closes, its messages lose their buttons and show the
  outcome.
- **Expiry.** A run's item closes as Deny at `approval_seconds` or when
  its turn ends, a workflow's at its step's `timeout` (7 days unless it
  says; a reminder's 12 hours), others after 7 days. `/stop` withdraws
  the items of the runs it stops, and leaving `harness chat` withdraws
  open questions; after a crash, a run's open items are cancelled.
- **`/inbox`** lists what waits, oldest first (up to 20), with a Show
  button each that posts the item again where you are. Once a day at
  `[inbox] remind` (09:00, your time; `off` for never), if something has
  waited over 12 hours, harness says how many items wait, without a sound.
  Items a run waits on make a sound; skipped calls and deliveries don't.
- **`ask_owner`.** The agent asks a question with up to 4 choices or to
  be answered in words, or shows a draft to use, drop or replace, and
  waits as for an approval. It gets "chose: Work", "wrote: …", "draft used
  as it is", "draft replaced by the owner: …", "dropped" or "no answer in
  time". It is offered only where you can answer: not to helpers, not in
  scheduled runs. Gate kind `ask_owner`, allowed by default.
- **Skipped calls.** Each call a scheduled task, a trigger or a
  workflow's agent step skipped for want of approval is one item per task
  (trigger, step) and call (a repeat counts up, also after you dismiss it),
  posted once, without a sound. "Allow for this task" ("for this trigger",
  "for this workflow") adds a grant for that call and that task alone, for
  30 days: its next run makes the call; other tasks and the chat still
  can't. It is not
  offered for money, a post others read, a command skipped because the
  agent wrote files, or a task whose name has a space, `:`, `/` or `*`.
- **Deliveries.** A post that does not get through (a reply, a `send`, a
  brief, a task's answer) is kept and sent again after 5 minutes, then 10,
  20 … 2 hours, also after a restart; meanwhile its brief or task does not
  run again, and a brief is sent as written, not collected again. Of a long
  one whose first messages arrived only the rest is sent again. Its
  files and quick replies are not kept. One that can't be sent for another
  reason (no account paired yet) is posted with Send again and Drop.
- **Terminal.** Items print the same way, with their keys: `o`, `d` and
  `n` for an approval, `1` to `4` for other choices, with the item's
  number when several take the key (`o 41`).

`harness inbox` lists the open items; `harness inbox --json` prints every
item kept (open, and closed in the last 7 days, at most 500), a JSON
object a line, as apps will get them (format v1):

```json
{"v":1,"id":41,"kind":"approval","status":"open","created":"2026-11-22T14:02:11Z","expires":"2026-11-22T14:12:11Z","by":"owner","agent":"main","rid":18234,"run":"chat","conversation":"research","waiter":"run","app":null,"title":"shell: git push origin main","body":"shell: git push origin main","choices":[{"key":"once","label":"Allow once"},{"key":"day","label":"Allow 24 h"},{"key":"deny","label":"Deny"}],"text":"reason","draft":null,"count":1,"answer":null}
```

`status` is `open`, `answered`, `expired`, `void` (its run is gone or it
could not be shown; people read "Cancelled"), `withdrawn` or `done`
(a kept post went out); `waiter` is `run`, `harness`, a workflow step's
label, or `member NAME` (a household member's call, see Household); `answer` is `{"key","text","at","via"}` with `via`
where the owner gave it (`telegram`, `whatsapp`, `imessage`, `terminal`,
`bar`: the desk and Needs you), `harness` or `fallback` (an urgent routine's
question nobody was on, answered by harness: see Emergencies). Texts are masked as in the log (a
stored secret shows as `[secret:NAME]`, in the message too); a private
conversation's item keeps its texts while open, then only their sizes and
keyed hashes (`{"bytes":N,"hmac":"…"}`; a workflow's step reads its answer
there first). Words that answer an item after `/private on` make it private,
though it was asked before. Words said in a private conversation make another
conversation's item private too: the run or workflow that asked gets them, and
its own conversation, which isn't private, keeps what the run made of them,
not the words: its file in `state/contexts` says that you denied the call or
answered. After a restart the agent goes on without them. An answer in words to
a question that asks for a password or a code is `"(withheld)"` as `text`, in
the log too, and only its size in the file; the agent that asked gets the
words. They aren't in its conversation's file or in a summary either: after a
restart it has to ask again. A command it types them into is logged as it was
run. `state/inbox` is rewritten whole before anyone acts on a change; its first
line keeps the next number.
Harness 0.3's `state/approvals` gives the first number and is then
removed.

## Quiet hours

```ini
[butler]
quiet = 22:00-07:00              ; your time ([chat] utc_offset); off until set
```

During quiet hours the posts of runs nobody is waiting on (scheduled
tasks and briefs, triggers, workflows) and the questions they ask go at
once, but without a sound: Telegram's silent send. Replies to your
messages and commands ring as always, `/brief` and `/trigger run` too.
Mail and the terminal have no silent send: there they go as at any hour.

- **Urgent.** A trigger with `urgent = yes` in its section (a schedule of
  `triggers.ini` too) or a workflow with `urgent yes` in its head rings:
  a leak, an alarm. Briefs are never urgent; a
  workflow an urgent trigger starts is urgent only if it says so.
  Harness's reading of a proposed trigger or workflow says when it is
  urgent.
- **A reminder that rings.** A workflow's `remind` step with `ring yes`
  rings in quiet hours (a medicine at 23:00) without being urgent: no
  alert, no escalation, its other posts silent as before (see Workflows).
- **The house's speakers.** During quiet hours only urgent triggers and
  workflows speak aloud (homemcp's `announce`, a trigger's `announce`
  line); the rest of what runs nobody watches says nothing aloud, and
  the call is refused or the line left unsaid, logged.
- **`/quiet`** says the hours and whether it is quiet now; `/quiet on`
  (22:00–07:00 when no hours are set), `/quiet off`, `/quiet 23:00-06:30`
  for other hours. What `/quiet` sets is kept in `state/quiet` and goes
  before `config.ini`'s line.
- **From before.** Earlier versions held such posts for a digest at the
  end of quiet hours. Posts still held in `state/quiet` are sent once, at
  the first start after the upgrade (without a sound in quiet hours; a
  held question is shown), and then dropped from the file.
