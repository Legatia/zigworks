# harness: iMessage as a way in, through this Mac's Messages app

2026-12-09. The owner looked at Photon (photon.codes, a hosted messaging
API for agents) and chose to build the channel ourselves. Choices made
without asking are marked **Call**.

## What it is

The owner texts harness from their iPhone over iMessage, the way they
write to it on Telegram or WhatsApp: one conversation per owner handle,
the same gate, log, queue and questions. Nothing goes through a service:
harness reads the Mac's own Messages database and tells the Messages app
to send. smsmcp already does both halves for texting contacts
(`smsmcp/src/messages.zig`); this is the same technique as a channel.

```
owner's iPhone ──iMessage (Apple)──▶ this Mac's Messages app
                                       │ writes ~/Library/Messages/chat.db
harness ◀── sqlite3 -readonly, polled ─┘
harness ──osascript (number and text as arguments)──▶ Messages ──▶ iPhone
```

## Calls

- **Call: macOS only, the Mac harness runs on.** Messages and its
  database exist only there. On other systems `[imessage]` set on is a
  config error naming why.
- **Call: harness has an Apple ID of its own.** The Mac's Messages app
  is signed in to an Apple ID made for harness (the butler's), and the
  owner writes to that address from their own. With the owner's own Apple
  ID on the Mac, the owner's texts to "themselves" can't be told apart
  from harness's own replies, and every other chat of theirs sits in the
  same database. A message whose handle is one of this Mac's own accounts
  is never taken. The docs say how to make the account and sign in;
  making it is the owner's.
- **Call: iMessage only, never SMS.** An SMS sender is easy to fake; an
  iMessage handle is Apple's. Rows whose `service` is not `iMessage`
  (SMS, RCS) are dropped and counted, never read to the agent.
- **Call: owners and members by handle.** `[imessage] owner = +48…,
  name@example.com` (phone numbers in E.164, or Apple ID emails; at most
  16), `members =` the same for household members, joined the way a
  WhatsApp member is. Anyone else's message is dropped unread and logged
  with the handle's last four characters and its length, as WhatsApp's
  unknown numbers are.
- **Call: one-to-one chats only** (`chat.style = 45`). A group chat is
  never a way in.
- **Call: polling.** `sqlite3 -readonly -json` every 2 s (`poll = 2s`,
  1 to 60) for rows with `ROWID` above the last taken. The last ROWID is
  kept in `state/imessage-seen` (written with writeReplace). On the first
  start the mark is set to the newest row, so no backlog is read. A
  message older than one hour (`date` is Apple time: nanoseconds since
  2001-01-01) or over 5 minutes ahead is not taken, as with WhatsApp.
  Newer systems keep the words in `attributedBody`: smsmcp's `bodyText`
  reads them.
- **Call: only plain messages.** `item_type = 0` and no
  `associated_message_type` (tapbacks, edits, unsends, stickers are
  skipped). An edited message is not an edit of the turn.
- **Call: sending as smsmcp does.** `osascript` with the script fixed and
  the handle and text as arguments, never inside the script. Long replies
  are split at 4,000 bytes on a line or word boundary. A send that fails
  or times out (30 s) is logged and retried once; the owner's next turn
  isn't blocked by it.
- **Call: questions by number.** iMessage has no buttons. A question
  ends with its choices numbered, `1 Allow once  2 Allow 24 h  3 Deny`,
  and a short code. A reply that is only a choice's number (optionally
  with the code) answers the newest open question of that conversation,
  and harness says which question it answered; anything else is a message.
  With no open question a bare number is a message.
- **Call: pictures and files later.** A message with an attachment is
  taken for its words, and the owner is told the attachment was not read
  ("A picture came with it: harness doesn't read iMessage attachments
  yet").
- **Call: permissions are the owner's.** Reading chat.db needs Full Disk
  Access for the program that runs harness; sending needs Automation
  permission for Messages. harness never asks for them by itself or works
  around a refusal: `harness doctor` says which one is missing and where
  in System Settings it is given, and `[imessage]` stays off until both
  work.
- **Call: the log holds who and when**, the same fields as WhatsApp; the
  words go where a Telegram message's go.

## Config

```
[imessage]                ; iMessage through this Mac's Messages app (docs/imessage.md)
; on = yes
; owner = +15550100001, owner@example.com
; members =
; poll = 2s
; db = ~/Library/Messages/chat.db      ; for tests and unusual setups
```

`sqlite3` and `osascript` are `/usr/bin/sqlite3` and `/usr/bin/osascript`;
tests set them with `HARNESS_IMESSAGE_SQLITE` and
`HARNESS_IMESSAGE_OSASCRIPT` (test builds only).

## Where it goes

- `harness/src/imessage.zig`: `Poller` (the database half), `Sender`
  (the osascript half), `Bridge` (the glue with `Core`, modelled on
  `whatsapp.Bridge`: `imessageConv`, `imessageText`, `imessageOthers`).
- `conversations.zig`: an `imessage` channel; one conversation per owner
  handle.
- `config.zig`: `[imessage]` with its error text.
- `main.zig`: start and stop beside WhatsApp; `doctor` lines.
- `docs/imessage.md`, a row in the README's ways in (experimental), the
  CHANGELOG.

## Tests

- Unit: the SQL row parser (text and attributedBody), the age and SMS
  and group and own-account filters, the mark, splitting, numbered
  answers (one open question, two, none, a number with the wrong code).
- A stand-in database: the test makes one with `sqlite3` holding the
  subset of Messages' schema the queries read (`message`, `handle`,
  `chat`, `chat_message_join`, `attachment`, `message_attachment_join`),
  and adds rows while harness runs.
- A stand-in `osascript`: a script that appends its arguments to a file,
  and one that fails.
- smoke.sh: an owner's iMessage gets a reply; an SMS from the owner's
  number, a stranger's message, a group message and an old one get none;
  a question answered by `2`.
- The real Messages app and the real database are never touched by
  tests. A run against them needs the Apple ID and the two permissions,
  so it is the owner's, at the end.

## Not in this

Attachments, typing indicators, read receipts, group chats, SMS as a way
in, other Macs (harness reads only the Mac it runs on).
