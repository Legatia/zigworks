# Limits

- **Same user, same machine.** An approved shell command runs as you and
  can reach the data folder, including the rules and the log. You see every
  such command before it runs (shell asks by default), and the log chain
  shows edits, but it is not a wall. A separate user or a sandbox per
  instance is the fix, and is planned for the hosted version.
- **The log is tamper-evident, not tamper-proof.** Someone who can write
  the file can rewrite the whole chain.
- **No streaming.** Answers arrive whole: the reply is posted through the
  gate once the model is done, and text streamed into the chat before
  that would reach it before the gate decides on it. While a turn runs
  longer than about 4 seconds you see what it does instead (Progress, in
  [Conversations](conversations.md)). `/stop` cuts off a model call under
  way: its request is closed within about a second, its answer is never
  read and nothing it asked for runs; a shell command under way is killed
  with what it started. `/stop` waits up to 3 seconds for things to end,
  then answers and says when something is still ending. A stopped brief
  or task waits for its next scheduled time. A model call ends by the
  turn's time limit; one that timed out is not sent again. A request the
  API refuses as invalid drops that turn, and you are told.
- **Deleting a message cancels nothing.** Telegram never tells a bot
  that a message was deleted in a private chat, so its turn goes on (or
  still comes). `/stop` stops it; editing the message changes it (see
  Conversations). Harness knows the turns of your newest 64 messages, in
  memory only: an edit of an older one, or after a restart, comes as a
  new message.
- **Feeds** are read up to 4 MiB, fetched pages up to 1 MiB, rendered
  pages up to 4 MiB.
- **MCP servers and the browser** run as you, like shell commands, unless
  a server's section names an environment (`environment =`, MCP). An MCP
  server is a program you chose to run; outside a sandbox harness limits
  its environment, not what it does. The browser gets only PATH, HOME and LANG (on Windows
  also the system's own variables), and never the macOS Keychain or a
  desktop keyring.
- **A live session on a desktop** (`/live`) lets actions in one app run
  without a question each. What is on that app's screen can steer the
  model, and inside a session what it led to is done unless it says it
  cannot be undone. Your stop is Esc twice, heard between two actions,
  not in the middle of one, and not while a password field has the
  keyboard (nothing is done then). harness learns that a session ended
  when it next asks deskmcp, so the desk's strip can stay a little
  longer than the session. Not yet run on a real Mac screen.
- **`find_tools` matches words**, not meaning: a tool is found by words
  of its name, its server's name or its description. Past
  `mcp_tools_inline` a run sees only the tools it found; what it found
  is kept per conversation in memory (not across a restart: it finds
  them again).
- **Matters are the model's to file.** One conversation carries every
  subject, and the model says which a message belongs to (`matter`). A
  model that does not make the call leaves the turn with the matter in
  front; harness does not check its filing. A turn filed wrongly stays
  where it is: there is no command to move one.
- **Lessons are proposed by the model, or typed by you.** Harness does
  not notice a correction by itself, and does not check that a later
  answer followed a lesson. Two lessons that disagree are both in the
  prompt until you drop one.
- **A promise is kept only if the agent records it.** Harness tells the
  agent to record what it says it will do later, keeps each one in front
  of it, and tells you when one is moved, dropped or past its time. It
  does not read the agent's answers for promises it did not record, does
  not check that a promise marked kept was kept, and does not run the
  agent when one falls due.
- **How the agent writes is asked for, and barely enforced.** Harness
  tells it how to write to you, counts the shape of what it wrote, and
  deletes a stock opener, a stock sign-off and heading marks by a short
  English list. It rewrites nothing else. The count goes by pattern (English openers and
  offers) and says nothing of whether a reply was right.
- **Earned is a count, not a judgement.** Harness says a call is earned
  from your answers alone (5 yeses on 3 days, no refusal since). It does
  not know whether the calls turned out well, and it adds no rule: the
  line Always would add is as wide as it always was, so read it.
- **How sure the agent is, is its word.** It is told to mark what it did
  not check; harness does not compare its answers with what it ran.
- **A review is the model's report.** `/order` gives the agent rules and
  harness's counts; harness does not check that the report covers
  everything open, or that what it says it closed was right to close.
- **Acting unasked is the model's judgement.** Harness tells the agent
  to go by actions and facts and never by a guess at what you think,
  and to keep unasked steps small. It does not check any of that; what
  it enforces is the gate, which decides an unasked step as any other.
- **Objections are the model's judgement.** Where talking back is on,
  harness tells the agent
  when and how to object, keeps what it objected to and stops a third
  saying of the same one. It does not check that an objection was
  warranted, that the agent waited for your answer, or that it stayed
  silent afterwards. Your verdicts are told to the agent as counts; they
  change nothing else.
- **Memory and `history` rank by words.** Words are made alike in a
  small way: lower case, no punctuation, English plurals; another
  language's endings only as far as a word's start finds longer words
  ("krakow" finds "krakowie"). Latin letters count without their
  accents ("kraków" and "krakow" are one word; "ß", "æ" and other
  scripts as written); the indexes are made again once after the
  update, the log's at its first search. Meaning
  counts only with `[memory] embeddings` set, and only for memory items,
  never `history`. Each turn reads `memory/index.txt` (and
  `memory/vectors.txt` with embeddings) whole, and each `history` search
  the log's index whole (smaller than the log; the first search after
  the index is gone reads the whole log, a few seconds for 50 MB): fine
  for thousands of items and a log of some hundred MB, not made for much
  more. Past `[memory] max_bytes` the items a message is about come with
  the message, so the instructions before it stay the same across turns;
  they still change when an item is written, corrected or found by
  `recall` (it moves among those touched last). No saving from a
  provider's prompt cache was measured.
- **Memory by matter and the review of the memory** are experimental
  and off unless set or asked for. Neither has run with a real model. A
  review's proposal names a run that harness checks is in the log, not
  that the run says what the proposal says.
- **Where a memory came from** is written down from 0.5.1 on. Older
  items, and items written by hand, have no source, and none is guessed.
  The items near a new one are found by shared words, so a changed fact
  said in other words is not shown beside it, and whether the old item
  is then replaced is the model's doing. No real model has been run
  against the memory test set (`scripts/memory-check.sh`) yet.
- **The Windows Credential Manager** keeps at most 2560 bytes of a value;
  `secret add` refuses longer ones. A login's passkeys (about 300 bytes
  each) and a mail sign-in's access token are kept there in parts once
  they don't fit in one (`NAME` holds `#parts N`, the parts are
  `NAME.1` … `NAME.N`); whatever reads the secret gets it whole, and
  `secret rm NAME` removes the parts with it.
- **One turn at a time in a conversation.** A conversation's messages,
  to any definition, household members' too, wait for its turn going;
  different conversations run at once up to `concurrent_runs` (a second
  turn beside the first gets a model client of its own). Background runs
  keep their own slots (`concurrent_runs` minus one), so chat turns and
  background runs together can reach almost twice `concurrent_runs`. A
  context held only in
  memory meanwhile (a private one) does not survive a restart.
- **Speech in the house is anyone in the room.** Home Assistant has no
  speaker ID: a guest, a child, the TV or someone at an open window speak
  alike, so speech gets the household's rights and never more, and
  nothing guarded is approved by voice. Its room is what Home Assistant
  says (the Instructions' `Room:` line); the token keeps out anything
  but your Home Assistant, not what its microphones hear. Home Assistant
  waits up to 10 minutes for an answer; harness answers within
  `[voice_agent] seconds`.
- **Household members** are Telegram accounts: whoever holds a member's
  phone is that member. What a member asks you for is said to them as the
  device or service answered ("done: front_door is unlocked"), without a
  model call. A member's message has no limit of its own beyond the
  queue's; each is a model call you pay for.
- **WhatsApp** needs a business number in a Meta app (a personal account
  has no API) and your own tunnel or reverse proxy for its webhook.
  Past a number's 24-hour window harness can't write to it (it sends no
  templates): its questions and posts go to main, Telegram or the desk.
  Text only, both ways; whoever holds one of your numbers' phones is you
  ([WhatsApp](whatsapp.md)).
- **iMessage** works only on the Mac that runs harness, with an Apple ID
  of harness's own signed in to Messages, Full Disk Access and Automation
  for the program that runs it. iMessage only (never SMS), one-to-one
  chats only, text only; questions are answered by number, and whoever
  holds one of your handles' devices is you ([iMessage](imessage.md)).
- **`web` drives Chrome through pipes**, never a network port: file
  descriptors 3 and 4 on macOS and Linux; on Windows two pipe handles
  Chrome inherits alone (`--remote-debugging-io-pipes`), with the browser
  and its helpers in a job object.
- **Login cookies are on disk** in `profiles/NAME`, readable by you (the
  folder is 0700; on Windows the data folder's permissions protect it),
  like any browser profile. Anyone who can read the data folder can use
  those sessions.
- **Documents.** An image is read on this computer before it is shown
  only where a program for that is there (tesseract, headsight on macOS,
  or Windows's own; `harness doctor`, "Text in pictures"). Without one an image is
  sent as it is, and a photo of a stored secret can't be held back. With
  one, the read text holds misreadings: a secret in handwriting, in an
  unusual font, small or at a slant is not found, and a value under 8
  characters is found only where it was read exactly. A picture an MCP
  server returns (a screenshot) is read first only while a secret is
  stored. A stored secret that no setting names is not looked for, in a
  picture or anywhere else (`docs/security-and-injection.md`). harness's own PDF text
  reader skips fonts without a usable encoding; a scanned PDF is read by
  its pages' pictures, JPEG pages only unless `[documents] pdftoppm` is
  set ([Documents](documents.md)). An encrypted PDF
  can't be filled. Form scripts (totals, checks) don't run when harness
  fills a copy. A file read stays in memory with its turn until the
  conversation drops that turn.
- **Site binding is by host name.** A login for `example.com` is typed on
  any name below it, and its passkeys are kept only for the site or a name
  below it; a site needs a dot (except `localhost`), but harness doesn't
  know the public suffix list, so set the site no wider than needed.
- **A cart's hand-over knows part of the public suffix list.** `web`
  `hand_over` refuses a request's domain that is one label, one of
  keygate's 56 or so public suffixes (`co.uk`, `github.io`), about a
  hundred more platforms (`webflow.io`, `s3.amazonaws.com`), or a
  country's usual second level (`com.tw`, `net.br`, `co.at`); others
  (`ac.gov.br`, a platform not listed) pass, and the cookies on that
  name would be handed over
  ([Purchases](mcp-and-connectors.md#purchases-spendmcp)).
- **The computer it runs on.** Keeping the computer awake and waking it
  for a set time work on Windows only so far, and waking has not been
  tried on a computer that is really asleep: Windows takes the timer, and
  that is all that is known. On a computer with modern standby, as most
  with Windows 11 have, Microsoft does not say that such a timer wakes a
  program at all. A laptop whose lid is closed is not kept
  awake. The reading has no temperature on Windows and only the disks on
  macOS, and a Raspberry Pi's word on its power supply is not yet tried on
  one ([This computer](computer.md)).

Not in 0.5.1: email and Slack as conversations, spoken replies in
Telegram (voice notes to it, Home Assistant's voice satellites and phone
calls are in), a reply in the room after you allow what speech asked
for, and the hosted service.
