# smsmcp: texts through the owner's phone as tools for an agent

2026-12-01. Second piece of the "Reach" line, after
[blemcp](2026-12-01-blemcp-design.md). Choices I made without asking are
marked **Call**.

## What it is

Text messages as a few named, allowlisted tools over MCP on stdio, through
an Android phone the owner already has.

## Calls

- **Call: an existing app is the phone side.** Writing our own Android app
  could not be built or tested here. "SMS Gateway for Android"
  (capcom6/android-sms-gateway, Apache-2.0) has a local-server mode with
  `POST /message` and `GET /inbox` behind basic auth, on the owner's own
  network. smsmcp is the careful half in front of it. A USB modem (AT
  commands) and a hosted service are possible later backends.
- **Call: polling, not webhooks.** The app's webhooks need HTTPS with a
  valid certificate for anything but 127.0.0.1. `GET /inbox` exists in
  local mode, so smsmcp asks every 5 seconds while waiting.
- **Call: contacts by name only.** The agent never sees or supplies a
  number. Texting an arbitrary number is not possible.
- **Call: asking is the default.** Every send goes through a tool the
  client asks a person about, unless the contact has `ask = false`.
- **Call: strangers' texts never reach the agent**, only their count. An
  incoming text is the cheapest way to put words in front of an agent.
- **Call: login codes are hidden by default**, by a guess from the wording
  (digits beside "code", "kod", "PIN" and the like). Handing codes to an
  agent is handing it keys.
- **Call: the log holds who and when, never what.** It is also what the
  limits are counted from, so a restart does not reset them.
- **Call: an incoming text is never the owner's command.** Sender numbers
  can be faked. Nothing in smsmcp acts on what a text says, and the server
  tells the agent so.

## Built

2026-12-01: all of the above, against a made-up phone from a file and
against a stand-in for the app's HTTP interface written from its
documentation. Never run with the app or a phone.

## Added the same day: the Mac's Messages app as the phone

The owner has an iPhone. `phone = messages`: sending is `osascript` with a
fixed script (number and text as arguments, never in the script), reading
is `sqlite3 -readonly -json` on `~/Library/Messages/chat.db`.

- **Call: one-to-one chats only** (`chat.style = 45`). A contact's words in
  a group are not a text to the owner.
- **Call: `via = imessage` per contact**, text message by default.
- **Call: the two programs are the system's own** (`/usr/bin/osascript`,
  `/usr/bin/sqlite3`); nothing is linked in.
- Built against a made-up database and a stand-in for `osascript`. Not run
  against Messages: reading needs Full Disk Access and sending sends as
  the owner, and both are the owner's to allow.

## Added 2026-12-02: delivery status

`sms_status CONTACT`: what became of the texts sent to a contact in the
last day. The backend's `send` now gives back the phone's name for the
text, the log keeps it, and `status(id)` asks.

- Android app: the text is sent with an id of ours and
  `withDeliveryReport: true`; status is `GET /messages/ID`, then
  `GET /message/ID` if that is not there. The app's local-mode
  documentation writes the path both ways and I could confirm neither.
  States map as: Pending, Processed and Cancelling to "not sent yet"; Sent;
  Delivered; Failed and Cancelled to "failed".
- Messages: the row Messages writes for the text is found by number and
  words among the owner's latest, and its `is_sent`, `is_delivered` and
  `error` are read. Needs Full Disk Access; without it sending still works
  and status says why it can't be read.
- **Call:** four words and "the phone no longer says". No timestamps of
  each state, no per-recipient detail (a text goes to one number).

## Added 2026-12-02: the owner texts the agent

`[owner] number = …`. Sender numbers can be faked, so a text from that
number proves nothing. What is built:

1. A new text from the owner's number is answered with a six-digit code
   sent to that number, quoting the text.
2. When the code comes back within 5 minutes, the text is passed on:
   `sms_commands`, the resource `sms://owner/commands`, and an update to a
   subscribed client.

- **Call: reply-with-a-code, every time.** It shows that whoever sent the
  text can also read texts at the owner's number. A one-time-code app
  (TOTP) would be stronger against a taken-over number and costs the owner
  an app and a secret to set up; it can be added as a second way later.
  There is no "trust me for an hour" window.
- **Call: smsmcp grants nothing.** A confirmed text is the owner's request
  as far as a text can show. Whatever it asks for goes through the client's
  own approvals. The note inside the resource says so.
- **Call: the owner's texts are invisible until confirmed.** `sms_inbox`
  and `sms_wait` never show them, so an unconfirmed text cannot reach the
  agent labelled "owner".
- **Call: the quoted text in the code message** is the first 100 bytes, so
  the owner sees what they are confirming, and sees a forgery for what it
  is.
- **Call: limits.** Codes an hour (default 6), beside the daily limit for
  texts to contacts; three wrong codes drop the text; a new text replaces a
  waiting one; texts already on the phone when smsmcp starts are not
  commands.
- **Call: not for `phone = messages` with the owner's own iPhone**, where
  the phone's number is the owner's. Not handled, and the README says so.
- Not tried with harness. The trigger line is from how harness reads
  homemcp's resources.

## Added 2026-12-03: Signal as a second line

Its own spec: [2026-12-03-smsmcp-signal-design.md](2026-12-03-smsmcp-signal-design.md).
A contact with `via = signal` is reached through signal-cli's daemon on
this machine. WhatsApp is not built, and that spec says why.

## Added 2026-12-03: guests

Its own spec: [2026-12-03-guest-contacts-design.md](2026-12-03-guest-contacts-design.md).
With `guests = ask` a number that is not listed may be texted with
`sms_guest`, asked every time with the number and the text shown; its
replies are read for 48 hours with `sms_guest_replies`. "The agent names a
contact, never a number" holds for contacts.

## Not built, not decided

- Calls: their own spec, `2026-12-02-calls-design.md`. The rules are
  checked there; nothing is built.
- A USB modem backend, a hosted backend, MMS.
