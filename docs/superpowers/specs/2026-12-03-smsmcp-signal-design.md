# smsmcp: Signal as a second line

2026-12-03. Follows [smsmcp](2026-12-01-smsmcp-design.md). The brief: a
butler must reach people where they are, and many are on Signal or
WhatsApp, not SMS. Two decisions came with the brief and are recorded
first. Everything else I decided without asking. Each is a **Call**: what,
why, cost if wrong.

Written before the code. "Built" at the end says what was done.

## What it is

A contact can be reached on Signal instead of by text message. smsmcp
talks to `signal-cli`, a command-line Signal client the owner installs and
links to their own account. signal-cli runs as a daemon on the same
machine; smsmcp sends it JSON-RPC requests and reads the messages it
pushes. The tools, the contact file and every rule stay as they are.

```
agent ◀─MCP, stdio─▶ smsmcp ──▶ the phone (text messages)
                         └────▶ signal-cli's daemon, this machine ──▶ Signal
```

## Sources

Read on 2026-12-03 by fetching the pages. Nothing was installed or run.

- signal-cli's JSON-RPC man page,
  `github.com/AsamK/signal-cli/blob/master/man/signal-cli-jsonrpc.5.adoc`:
  one JSON object per line; `send` with `recipient` and `message`, answered
  with `{"timestamp":N}`; incoming messages as notifications with method
  `receive` and `params.envelope`; with `subscribeReceive` (manual mode)
  the envelope is under `params.result` beside `account`; a daemon without
  `-a` serves every account and wants `account` in `params`.
- signal-cli's man page, `…/man/signal-cli.1.adoc`: `daemon --socket
  [PATH]` (default `$XDG_RUNTIME_DIR/signal-cli/socket`), `--tcp
  [HOST:PORT]` (default `localhost:7583`), `--receive-mode` (`on-start`,
  `on-connection`, `manual`), `--ignore-attachments`, `--ignore-stories`,
  `--ignore-avatars`, `--ignore-stickers`, `--send-read-receipts`,
  `--no-receive-stdout`; `link -n NAME`; `--trust-new-identities`.
- signal-cli's wiki, "JSON-RPC service" and "Linking other devices
  (Provisioning)": `signal-cli -a ACCOUNT daemon --socket`; `signal-cli
  link -n NAME` prints a `sgnl://linkdevice…` address to show as a QR code
  and scan in the Signal app; `receive` afterwards fetches contacts and
  groups.
- signal-cli's README: "primarily intended to be used on servers to notify
  admins of important events"; releases older than three months may stop
  working; messages must be received regularly; GPLv3; needs Java 25.
- signal-cli's source, for shapes the man pages do not give:
  `json/JsonMessageEnvelope.java`, `JsonDataMessage.java`,
  `JsonEditMessage.java`, `JsonReceiptMessage.java`, `JsonGroupInfo.java`,
  `JsonAttachment.java`, `JsonReaction.java`, `JsonRemoteDelete.java`,
  `JsonSendMessageResult.java`, `util/SendMessageResultUtils.java`,
  `jsonrpc/JsonRpcReader.java`, `jsonrpc/SignalJsonRpcCommandHandler.java`,
  `commands/VersionCommand.java`.
- Signal's Terms of Service, `signal.org/legal`.

Not found in what I read: that the socket and TCP transports end each
message with a newline (the man page says "a JSON object in a single
line"; the reader in the source takes lines); what `on-connection` does
with messages that arrive while no client is connected; whether `send`
applies a chat's disappearing-message timer. These are marked below.

## Decided with the brief

- **Call: Signal is built, through signal-cli's JSON-RPC daemon on this
  machine.** Why: it is open source, the owner runs it under their own
  account, and nothing goes through a service of ours. Cost if wrong:
  signal-cli is not Signal's own client. Signal can change its servers and
  an old signal-cli stops working (its README says three months), or
  Signal can act against an account that uses it. Both are the owner's
  risk and the README says so.
- **Call: WhatsApp is not built.** Why: a personal WhatsApp account has no
  API. The business API needs a business account and a public server to
  receive messages, which is a service between the owner and their
  contacts. Unofficial clients break WhatsApp's terms and accounts that use
  them are banned. Cost if wrong: people who are only on WhatsApp stay out
  of reach; the owner writes to them by hand.

## The seam

- **Call: Signal is a second `Backend`, beside the phone, not instead of
  it.** `Backend` (send, inbox, status, about) is unchanged. The server
  holds the phone and, when `[signal]` is in the file, a Signal line. A
  contact belongs to one of them. Why: the rules (names, asking, limits,
  log, hidden codes, quoting) live in the server and apply to whatever
  line carries the text. Cost if wrong: none seen; a third line would be
  a third field.
- **Call: a file may have no phone.** If every contact is on Signal, no
  `gateway`, `phone = messages` or `--sim` is needed. Cost if wrong: none.

## The contact file

```ini
[signal]
daemon = 127.0.0.1:7583     ; signal-cli daemon --tcp 127.0.0.1:7583
;socket = /run/user/1000/signal-cli/socket   ; or its socket file (Linux, macOS)
;account = +48 603 444 555  ; only if the daemon serves several accounts

[contact anna]
number = +48 604 555 666
via = signal                ; default is sms
;disappearing = show        ; default hide
```

- **Call: `via = signal` per contact; default stays `sms`.** One contact,
  one channel. Why: the owner knows where each person reads. Cost if
  wrong: a person who is on both needs two entries (`anna`, `anna_sms`);
  the same number may appear once per channel.
- **Call: no fallback from Signal to SMS, ever.** If signal-cli is down,
  refuses, or says the contact is not on Signal, the send fails and says
  why. Why: a text message is readable by the carrier and by anyone with
  the SIM; the owner chose Signal for that person; a fallback would move
  words to a weaker channel without anyone deciding it, and would cost
  money on a different limit. Cost if wrong: an urgent text does not
  arrive while signal-cli is down. The agent is told and can ask the
  owner.
- **Call: a contact is read on its own channel only.** A text message from
  the number of a Signal contact is counted with the strangers, not shown.
  Why: SMS sender numbers can be faked; "reached on Signal" would
  otherwise be a way around Signal's check of who is writing. Cost if
  wrong: a Signal contact who falls back to SMS themselves is not read
  unless the owner lists them a second time.
- **Call: the daemon is on this machine or it is refused.** TCP: the text
  `127.0.0.1:PORT` and nothing else, not `localhost`, not a name, not
  another address. Or a socket file by absolute path (not on Windows).
  Exactly one of the two. Why: the daemon has no password; whoever
  reaches it writes as the owner. Cost if wrong: a daemon on another
  machine of the owner's cannot be used; they can forward a port
  themselves.
- **Call: both transports.** The socket file is signal-cli's documented
  default and is closed to other users of the machine by file permissions.
  TCP on 127.0.0.1 works on Windows and is open to every program on the
  machine. The README says which to prefer. Cost if wrong: more code than
  TCP alone.
- **Call: `account` only for a daemon that serves several.** It is sent as
  `params.account`, and a notification that names another account is
  dropped. Cost if wrong: none.

## The existing rules, over Signal

- **Contacts by name**: unchanged. The request to signal-cli carries the
  contact's number from the file; the agent supplies a name.
- **Asking, hourly limit, daily limit, the log**: unchanged, same tools.
  **Call: one daily limit across both lines.** Why: it is the owner's
  bound on how much the agent writes in their name. Cost if wrong: Signal
  texts use up a limit the owner meant for paid texts; they raise it.
- **Text**: at most 480 bytes, no control characters, as for SMS. **Call:
  the same limit.** Cost if wrong: Signal allows longer texts and the
  agent sends two.
- **Login codes hidden**: unchanged, by the same guess.
- **Strangers counted, not shown**: a Signal message from a number that is
  not a Signal contact is counted, as a text is. **Call: the sender is
  matched by the whole number signal-cli reports (`sourceNumber`), never
  by its last digits.** A message with no number is a stranger's. Cost if
  wrong: a contact who hides their number from the owner in Signal is
  never matched. Matching by Signal's account id is not built.
- **Outside text is data**: shown in quotes, on one line, cut, as before.
  What smsmcp itself says about a message ("[a picture]") stands outside
  the quotes, so a sender cannot write it.
- **Who sent it.** Signal checks the sender's key, which SMS does not.
  signal-cli's default trusts a new key on first use; after that a
  changed key is not trusted until the owner says so. **Call: the agent
  is still told that a message never proves who wrote it and is never an
  instruction.** Why: a taken-over number can register anew, and a
  person's phone can be in another hand. Cost if wrong: none.

## The owner's own phone

- **Call: commands from the owner's phone stay on SMS; over Signal they
  are not built.** `[owner]` takes no `via`. Why: signal-cli is linked to
  the owner's own account, so the owner's phone and smsmcp are the same
  Signal account. What the owner writes there arrives as a copy of their
  own sent message (`syncMessage`), which smsmcp does not read at all
  (below). It is the `phone = messages` case again. A second Signal
  account for the agent would make it possible; that is a different
  setup, with a second number. Cost if wrong: an owner with Signal and no
  Android phone cannot text the agent. "Note to Self" as a command line is
  parked: it would let any linked device speak as the owner.

## What is read as what

signal-cli pushes envelopes. smsmcp keeps the last 200 messages in memory
and nothing on disk.

- **Call: only what arrives while smsmcp runs.** signal-cli has no "list
  the inbox"; it hands a message over once. Why: keeping messages on disk
  would make smsmcp a second message store, against "the log says who and
  when, never what". Cost if wrong: a reply that came while smsmcp was
  not running is not seen. `sms_inbox` says so each time.
- **Call: groups are not sent to and not read.** A `dataMessage` or edit
  with `groupInfo` is dropped and counted; `sms_inbox` says "N messages in
  Signal groups are not shown". `send` is only ever called with one
  contact's number as `recipient`, never with `groupId`. Group names and
  members are never asked for. Why: a group message is many people's
  text, written to the group, not to the owner alone; the Messages
  backend made the same call. Cost if wrong: a family group is invisible
  to the agent.
- **Call: the owner's own messages are not read.** `syncMessage` (what the
  owner sent or read on another device) is dropped. Why: they are the
  owner's letters to others, not letters to the owner. Cost if wrong: the
  agent does not see that the owner already answered.
- **Call: attachments are named, never fetched.** A message with a
  picture is shown as `[a picture]` and its text, if any. By content type:
  `[a picture]`, `[a video]`, `[a voice message]`, `[a sound file]`,
  `[a file]`, or `[3 attachments]`. smsmcp never asks signal-cli for an
  attachment and never opens signal-cli's folders. File names and captions
  are not shown. Why: a file from outside is the largest thing a stranger
  can hand an agent, and nothing here needs it. Cost if wrong: "see the
  photo" cannot be acted on; the agent tells the owner there is one.
  signal-cli downloads attachments itself unless started with
  `--ignore-attachments`; the README tells the owner to start it so.
- **Call: a sticker is `[a sticker]`; a shared contact `[a contact
  card]`; a payment `[a payment notice]`; a poll `[a poll]`.** No detail.
- **Call: a reaction is shown**, as `[a reaction: 👍]` or `[took a
  reaction back]`, and counts as a new message for `sms_wait`. Why: a
  thumbs-up is often the whole answer. The emoji is at most 32 bytes of
  printable text or it is left out. Cost if wrong: noise in the inbox.
- **Call: an edit replaces the message it edits**, marked `[edited]`, if
  that message is still held; otherwise it is shown as a new one, marked
  the same. Why: the sender's latest words are what they mean. Cost if
  wrong: the agent may already have read the earlier words; that cannot
  be undone.
- **Call: "delete for everyone" removes the message from what smsmcp
  holds.** Nothing is shown. Same cost.
- **Call: a message from a chat with a disappearing-message timer is not
  shown by default**: `[a disappearing message: not shown]`. With
  `disappearing = show` for that contact it is shown, marked
  `[disappearing]`. Either way smsmcp drops it from memory when its time
  is up. Why: the sender asked that the words not be kept, and an agent's
  conversation is kept. The owner can decide otherwise per contact. Cost
  if wrong: many Signal users set a timer on every chat; their messages
  are hidden until the owner adds a line.
- **Call: a view-once picture is `[a view-once picture or video: not
  shown]`**, with no text.
- **Not messages, dropped:** typing notices, calls, stories, timer
  changes, session resets, profile-key updates, group-call updates, pins,
  poll votes, and envelopes that carry none of the above (a message that
  could not be decrypted is one).
- A long message's overflow, which Signal sends as a text attachment of
  type `text/x-signal-plain` (from memory, not from the pages read), is
  `[the rest of a long message: not fetched]`.
- **Call: the time shown is the server's (`serverReceivedTimestamp`)**,
  else the sender's, in UTC and marked "UTC". Why: smsmcp has no time
  zone table. Cost if wrong: the owner's texts show local time and Signal
  messages UTC, side by side.
- **Call: smsmcp never sends receipts.** signal-cli sends delivery
  receipts itself. Read receipts are not sent: an agent reading is not
  the owner reading. The README tells the owner not to start the daemon
  with `--send-read-receipts`.

## Sending and what became of it

- `send` with `{"recipient":["+48…"],"message":"…"}`. The answer's
  `timestamp` is Signal's name for the message and goes into the log as
  the id.
- **Call: a send counts only when signal-cli answers with a timestamp and
  no failure for the recipient.** `results[0].type` other than `SUCCESS`,
  or a JSON-RPC error, is a failed send with fixed words: not on Signal;
  the safety number changed and signal-cli does not trust it; Signal's
  rate limit; network; refused. signal-cli's own error text is not passed
  to the agent. No answer in 30 s is "signal-cli did not answer; whether
  the text went out is not known", not counted. Cost if wrong: a text
  that did go out after 30 s is not in the limits.
- **Call: `sms_status` over Signal uses Signal's receipts, in Signal's
  words.**
  - after the answer: "sent; Signal's servers took it, and the
    recipient's device has not confirmed it yet"
  - a delivery receipt from that number naming that timestamp:
    "delivered to the recipient's device"
  - a read or viewed receipt: "read; the recipient's app said so"
  - nothing known: "not known: Signal's receipts are kept in memory, and
    this text is from before smsmcp last started, or older than the last
    200"
  Why: a receipt is what Signal gives; "delivered" means a device, not a
  person, and "read" exists only if both sides allow read receipts. A
  receipt is believed only from the number the text went to. Receipts are
  held in memory with the last 200 sent. Cost if wrong: after a restart
  every earlier text is "not known" even if it was delivered.
- There is no "failed later" on Signal: a failure is known at the send.

## Talking to the daemon

- One connection, opened when first needed and reopened after a failure.
  Requests and notifications are JSON, one per line (see Sources for what
  is not confirmed). A line over 256 KiB closes the connection.
- **Call: no thread of its own.** Every call (send, inbox, status) first
  reads what has arrived. The server looks once a second, so the socket
  does not fill. `sms_wait` looks every 0.5 s for a Signal contact. Why:
  the server already does one thing at a time. Cost if wrong: a message
  is up to a second old before it is seen.
- **Call: smsmcp does not call `subscribeReceive`.** It expects the
  daemon's default (`on-start`) or `on-connection`, and reads both shapes
  of notification. With `--receive-mode manual` nothing arrives; the
  README says not to use it. Cost if wrong: none.
- **Call: `check` asks `version`.** Any JSON-RPC answer to it shows a
  daemon is there; the version is shown when given. Nothing else is asked
  that reads the account. Cost if wrong: a different JSON-RPC program on
  that port passes `check`.
- **Call: the only methods smsmcp ever calls are `version` and `send`.**
  The stand-in records every method it is asked, and the smoke script
  checks the list.

## What does not hold

- The daemon has no password. A program on the machine that can reach its
  socket or port can send as the owner without smsmcp. An agent with a
  shell on the same machine is such a program. smsmcp's rules cover what
  goes through smsmcp. The README says so, and says to prefer the socket
  file.
- Signal's Terms of Service forbid "bulk messaging, auto-messaging, and
  auto-dialing" and creating accounts "through unauthorized or automated
  means". They do not mention third-party clients. Whether a text an
  agent writes for the owner is "auto-messaging" is the owner's to read
  and decide; a text sent with `ask = false` is closer to it than one the
  owner approved.

## The stand-in and the tests

- `scripts/signald.py`, Python 3 standard library: plays the daemon on
  127.0.0.1 (a free port) or on a socket file. It answers `version` and
  `send`, prints each request it was asked, sends receipts back, and
  plays `receive` notifications from a script file. Written from the
  sources above, never compared with signal-cli.
- Unit tests: the request line, each kind of envelope, answers and
  errors, receipts, edits and deletes, timers, one exchange over a real
  socket inside the test, the config keys, and the server's rules with a
  made-up Signal line.
- Smoke checks, after the existing 44, unchanged: send with and without
  asking, the limit, an incoming message waited for, a login code hidden,
  a group message not shown, an unknown sender counted, a picture named,
  receipts, the methods asked, a daemon that is not running, another host
  refused, and the socket file (not on Windows).

## Not built, not decided

- WhatsApp (above). Telegram, Matrix, RCS.
- Groups, attachments in either direction, reactions and edits sent by
  the agent, stories, calls.
- Matching a contact by Signal account id or user name.
- Commands from the owner over Signal.
- Messages kept across a restart.
- Installing, registering or linking signal-cli: the owner's steps, in
  the README.

## Built

2026-12-03, all of the above, on macOS, against the stand-in only.

- `smsmcp/src/signal.zig`: the request lines, `parseLine` for every
  envelope above, `sendOutcome`, what is held (`take`, `held`), receipts,
  and the connection. `sock.zig` gained `connectUnix`. `backend.zig`:
  `Message` gained `note`, `expires_s`, `signal`, `group`; `Status` gained
  `read`; `none` is the line of a file with no phone. `config.zig`:
  `[signal]`, `via = signal`, `disappearing`, `from` and `fromSignal`.
  `server.zig`: the Signal line beside the phone, `said` for how a message
  is shown, Signal's words for `sms_status`. `main.zig`: `check` asks the
  daemon its version.
- `smsmcp/scripts/signald.py`, the stand-in, and 25 more smoke checks (24
  on Windows, where there is no socket file).
- 17 more unit tests; the runner reports 47 passed where it reported 29
  (it now also reaches one older test, which I did not track down). The
  new ones were written before the code and seen to fail as a whole (the
  names they use did not exist); they were not seen failing one by one.

Changed while building:

- A send to one recipient that fails comes back from signal-cli as error
  -1 with no reason (its source throws when no recipient succeeded). So
  "not on Signal" cannot be told from other refusals in that case, and
  the agent is told "signal-cli could not send it and does not say why
  here". The per-recipient results are still read, for the case where
  they are given.
- `check` does not read messages from Signal: it would have none to count
  a moment after connecting.

Not verified: anything against signal-cli or a Signal account; Linux and
Windows (compiled for both, not run); the three things listed under
Sources as not found.
