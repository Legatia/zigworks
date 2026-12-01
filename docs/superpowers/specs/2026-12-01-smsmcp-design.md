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

## Not built, not decided

- Delivery status (the local-mode call was not in the documentation read).
- Reaching the agent by text from any phone: it needs the "is this really
  the owner" question answered first (a second factor), and its own spec.
- Calls. The rules on automated calls, on saying the caller is an AI, and
  on recording differ by country and have not been checked.
- A USB modem backend, a hosted backend, MMS.
