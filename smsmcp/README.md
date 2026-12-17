# smsmcp

Text messages through your own phone, and Signal messages through your
own Signal account, as a few named, allowlisted tools for an AI agent, over
MCP on stdio. A contact file lists who the agent may text and read. The
agent names a contact, never a number; it sees texts from listed contacts
only; login codes are hidden from it; and a person is asked before every
text unless you say otherwise for a contact.

It can also text a **guest**: a number that is not in the file, which the
agent gives itself. A guest is a stranger's number. You see the number and
the whole text every time and are asked every time. That is off unless the
file says `guests = ask`. See [Guests](#guests).

```
agent ◀─MCP, stdio─▶ smsmcp ──HTTP, your network──▶ an Android phone ──▶ texts
       contacts by name,   └──a socket, this machine──▶ signal-cli ──▶ Signal
       limits, codes hidden, a log of who and when
```

The phone is one you already have, reached in one of two ways:

- **An iPhone, through this Mac.** The Mac's Messages app sends and
  receives the iPhone's text messages once Text Message Forwarding is on.
  smsmcp tells Messages to send, and reads Messages' own database.
- **An Android phone**, running the open-source app
  [SMS Gateway for Android](https://github.com/capcom6/android-sms-gateway)
  (Apache-2.0, not ours) with its local server started. smsmcp talks to it
  directly over your own network.

Either way nothing goes through a service.

People who are on Signal can be reached there instead, through
[signal-cli](https://github.com/AsamK/signal-cli) (GPLv3, not ours), which
you install and link to your own Signal account. See
[With Signal](#with-signal). WhatsApp is not offered; see
[Why not WhatsApp](#why-not-whatsapp).

One binary, nothing beyond the Zig standard library (and libc on macOS).

**State: 0.1.0-dev, never run with a real phone, with Messages, with
signal-cli or with a Signal account.** 64 unit tests and a smoke script of
95 checks. On 2026-12-16 the full `zig build test` passed on macOS 15
(Apple silicon): all 64 unit tests and all 95 smoke checks. Ten of the 95
are the Messages checks, which run only on a Mac. CI runs the unit tests
and the smoke script on Linux and Windows on every push, without those ten
and, on Windows, without the check of signal-cli's socket file. In CI a
missing python3 fails the smoke script; elsewhere the checks that need it
are skipped and the script says so. The tests run:

- against a made-up phone from a file;
- over HTTP against `scripts/phone.py`, a stand-in written from the Android
  app's documentation, never against the app itself;
- for the Mac: against a made-up database laid out the way I understand
  Messages' own to be, and a stand-in for `osascript`. The script that
  tells Messages to send compiles against the Messages app on this Mac. It
  has never been run, no text has been sent, and the real database has
  never been read: both need the owner's permission in System Settings.

- for Signal: against `scripts/signald.py`, a stand-in written from
  signal-cli's man pages and source, never against signal-cli itself. No
  Signal account was used and no message was sent.

Anything the documentation, or my understanding of Messages' database or
of signal-cli, gets wrong is untested. See [Limits](#limits).

## Try it, without a phone

```
$ zig build -Doptimize=ReleaseSafe
$ ./zig-out/bin/smsmcp check examples/contacts.ini --sim examples/sim.ini
3 contacts, at most 20 texts a day. The phone: a made-up phone (--sim).
mum (+48600100200): asks a person first, at most 6 an hour, login codes hidden; 1 of the phone's latest 4 texts
plumber (+48601222333): no asking, at most 2 an hour, login codes hidden; 1 of the phone's latest 4 texts
bank (+48225550011): asks a person first, at most 6 an hour, login codes shown; 1 of the phone's latest 4 texts
1 of the latest 4 are from numbers not in the file; the agent is told how many, nothing else.
Log: examples/sms.log
```

## With an iPhone, on a Mac

1. On the iPhone: Settings, Messages, Text Message Forwarding, and turn
   this Mac on. Without it Messages on the Mac can only send iMessages.
2. In the contact file: `phone = messages` in `[smsmcp]`, and no `gateway`.
3. Two permissions for the program that starts smsmcp (your terminal, or
   the agent's app), both under System Settings, Privacy & Security:
   - **Automation, Messages**, to send. macOS asks the first time.
   - **Full Disk Access**, to read incoming texts. This is a broad
     permission: it opens far more than texts to that program. Without it
     sending still works and reading says why it can't.
4. `smsmcp check contacts.ini`.

A contact with `via = imessage` is sent an iMessage instead of a text
message. Only one-to-one conversations are read: what a contact wrote in a
group is not shown.

## With an Android phone

1. Install SMS Gateway for Android on the phone, turn on Local Server and
   start it. The app shows an address, a user name and a password.
2. Put the address in the contact file as `gateway`, and the other two in
   the environment: `SMS_GATEWAY_USER`, `SMS_GATEWAY_PASSWORD`.
3. `smsmcp check contacts.ini`, then let an agent start `smsmcp contacts.ini`.

## With Signal

A contact marked `via = signal` is written to and read on Signal, not by
text message. smsmcp talks to signal-cli's daemon on this machine. You set
signal-cli up yourself; smsmcp installs nothing and links nothing. The
steps below are from signal-cli's own man pages and wiki. I have not run
them.

1. Install signal-cli from its
   [releases](https://github.com/AsamK/signal-cli). Its README says it
   needs Java 25, and that a release older than three months may stop
   working because Signal's servers change. Keep it up to date.
2. Link it to your Signal account as one more device:
   `signal-cli link -n "smsmcp"`. It prints an address that starts with
   `sgnl://linkdevice`. Show that as a QR code (the wiki uses `qrencode`)
   and scan it with the Signal app on your phone, where linked devices are
   added. Leave the command running until it finishes.
3. Run `signal-cli -a +YOUR_NUMBER receive` once. The wiki says this
   fetches your contacts and groups from the phone.
4. Start the daemon and leave it running:

   ```
   signal-cli -a +YOUR_NUMBER daemon --socket \
     --ignore-attachments --ignore-stories --ignore-avatars --ignore-stickers \
     --no-receive-stdout
   ```

   `--socket` with no path makes the socket file
   `$XDG_RUNTIME_DIR/signal-cli/socket`. On Windows, or if you prefer a
   port, use `--tcp 127.0.0.1:7583` in its place. The `--ignore` options
   stop signal-cli from saving pictures and files that people send you;
   smsmcp never asks for them. `--no-receive-stdout` keeps messages out of
   the daemon's own output. Do not add `--send-read-receipts`: the agent
   reading a message is not you reading it. Do not use
   `--receive-mode manual`: nothing would arrive.
5. In the contact file:

   ```ini
   [signal]
   socket = /run/user/1000/signal-cli/socket   ; the daemon's socket file
   ;daemon = 127.0.0.1:7583                    ; or its port; one of the two
   ;account = +48 603 444 555                  ; only if the daemon was started without -a

   [contact anna]
   number = +48 604 555 666
   via = signal
   ;disappearing = show                        ; default hide, see below
   ```

6. `smsmcp check contacts.ini`. It asks the daemon for its version and
   nothing else.

If every contact is on Signal, the file needs no `gateway` and no phone.

**The daemon is on this machine or the file is refused.** `daemon` is
`127.0.0.1:PORT` and nothing else, not `localhost`, not another address.
signal-cli's daemon has no password: any program that can reach it can
write as you. The socket file is closed to other users of the machine; a
port on 127.0.0.1 is open to every program on it. Prefer the socket file.
**A program on the same machine that can reach the daemon does not need
smsmcp**, and an agent with a shell is such a program. smsmcp's rules cover
what goes through smsmcp.

What is the same as for text messages: contacts by name, asking, the
limits (one daily limit for both), the log, hidden login codes, strangers
counted and not shown, 480 bytes a text, and that what came in is data.

What is particular to Signal:

- **One contact, one channel, no fallback.** If signal-cli is not running,
  or cannot send, the text fails and the agent is told. It is never sent
  as a text message instead: that would move words you put on Signal onto
  a channel your operator can read, without anyone deciding it. A person
  you reach both ways is two entries (`anna` and `anna_sms`); the same
  number may be listed once for each channel.
- **A contact is read on its own channel only.** A text message from the
  number of a Signal contact is counted with the strangers. A text
  message's sender can be faked; Signal checks the sender's key.
- **Only what comes in while smsmcp runs.** signal-cli hands a message
  over once and smsmcp keeps the last 200 in memory, nothing on disk. What
  came in before smsmcp started is not there, and `sms_inbox` says so.
- **Groups are not read and not written to.** A message in a group is
  many people's text. It is counted ("2 messages in Signal groups are not
  shown"), and its words are not kept. smsmcp sends to one number at a
  time and never asks for your groups.
- **Your own messages are not read.** What you send from your phone
  reaches signal-cli as a copy; smsmcp drops it.
- **Pictures and files are named, never fetched.** A message is shown as
  `[a picture]`, `[a video]`, `[a voice message]`, `[a sound file]`,
  `[a file]` or `[3 attachments]`, with its text if it has any. File names
  and captions are not shown. A sticker is `[a sticker]`, a shared contact
  `[a contact card]`, a poll `[a poll]`. These words stand outside the
  quotes, so a sender cannot write them.
- **A reaction is shown** as `[a reaction: 👍]`, since it is often the
  whole answer.
- **An edit replaces the message it edits**, marked `[edited]`. A message
  deleted for everyone is dropped from what smsmcp holds. Neither undoes
  what the agent already read.
- **Disappearing messages are not shown by default.** A message from a
  chat with a timer is `[a disappearing message: not shown]`: the sender
  asked that the words not be kept, and an agent's conversation is kept.
  `disappearing = show` for a contact shows them, marked
  `[disappearing]`. Either way smsmcp forgets the message when its time is
  up. A view-once picture is never shown.
- **`sms_status` says what Signal's receipts say**: "sent; Signal's
  servers took it", then "delivered to the recipient's device", then
  "read; the recipient's app said so" if both of you have read receipts
  on. Receipts are kept in memory; after a restart an earlier text is "not
  known".
- **Times are UTC** and marked so.
- **Texting the agent from your own phone stays on text messages.**
  signal-cli is linked to your own account, so what you write there is
  your own sent message, which smsmcp does not read.
- **Sending is as you.** The message leaves from your account and appears
  in Signal on your phone like any you wrote.

**Signal's terms are yours to read.** Signal's
[Terms of Service](https://signal.org/legal/) say you must not use the
service in ways that "involve sending illegal or impermissible
communications such as bulk messaging, auto-messaging, and auto-dialing",
and must not "create accounts for our Services through unauthorized or
automated means". They do not mention other clients such as signal-cli,
and they say Signal may end your access "anytime for any reason". Whether
a message an agent writes for you is "auto-messaging" is your call; one
sent with `ask = false` is closer to it than one you approved. signal-cli's
README describes it as meant for servers that notify admins.

## Why not WhatsApp

A personal WhatsApp account has no API. The WhatsApp Business API needs a
business account and a public server that receives your messages, which
puts a service between you and the people you write to. The unofficial
clients that log in as your phone break WhatsApp's terms, and accounts
that use them are banned. So there is nothing here to build on that is
yours and allowed. People who are only on WhatsApp stay yours to write to.

## Texting the agent from your phone

Add your own number to the file and the agent can be reached by text:

```ini
[owner]
number = +386 40 123 456
commands_per_hour = 6        ; how many texts are answered with a code; default 6
max_per_hour = 6             ; how many texts the agent may send you; default 6
```

1. You text the phone smsmcp uses: "Turn the heating on, I am home at 6".
2. smsmcp texts your number back: `Reply 482913 to confirm: "Turn the
   heating on, I am home at 6"`.
3. You reply `482913`. Only then is your text passed on: it appears in
   `sms_commands` and in the resource `sms://owner/commands`, and a
   subscribed client is told. In harness that is a trigger on
   `mcp = sms resource sms://owner/commands`.

**What the code shows, and what it does not.** A sender's number can be
faked, so a text that claims to be from you shows nothing. The code goes to
your real number: whoever sends it back can read your texts. That stops
someone who only fakes your number. It does not stop someone who has your
phone, has taken over your number at the operator (SIM swap), or can read
texts in the network. So a confirmed text is passed on as your request, and
whatever it asks for still needs the approvals it would need if you had
typed it: smsmcp grants nothing.

- If you get a "Reply … to confirm" text you did not ask for, do not reply.
  The text quoted in it is what someone tried to send as you.
- A code is good for 5 minutes and for one text. Three wrong codes drop the
  text. A new text replaces one that is still waiting.
- What your phone texts is never shown through `sms_inbox` or `sms_wait`:
  the agent sees only texts whose code came back.
- The agent may text you without asking (`sms_send`, contact `owner`), so
  that it can answer.
- **This needs a phone with a number other than your own.** With an iPhone
  through the Mac (`phone = messages`), the phone is your own number and
  you would be texting yourself. A file with both `[owner]` and
  `phone = messages` is refused when smsmcp starts. It is for an Android
  phone you keep as the agent's.
- Codes are sent beside the daily limit, not inside it. `commands_per_hour`
  is counted from the log, as the other limits are.
- The phone is asked for new texts every 10 seconds.

## The contact file
```ini
[smsmcp]
gateway = http://192.168.1.50:8080   ; the address the phone's app shows
log = sms.log                        ; who and when, never what
max_per_day = 20                     ; texts in all; default 20

[contact mum]
number = +48 600 100 200             ; with the country code

[contact plumber]
number = +48 601 222 333
ask = false                          ; texted without asking you; default true
max_per_hour = 2                     ; default 6

[contact bank]
number = +48 22 555 00 11
codes = show                         ; its login codes are shown; default hide

[signal]                             ; only for contacts with via = signal
socket = /run/user/1000/signal-cli/socket

[contact anna]
number = +48 604 555 666
via = signal                         ; sms (default), imessage, or signal
```

Guests are four more keys in `[smsmcp]`, all off or unset when not given:

```ini
guests = ask                         ; a number that is not listed may be texted; you are asked every time. Or: off
guests_per_day = 3                   ; the most guest texts in 24 hours. 1 to 10
guest_reply_hours = 48               ; a guest's replies are read for this long after a text. 1 to 168
blocked = blocked.txt                ; numbers never texted as guests, one a line. smsmcp only reads it
```

`log` has to be there. A file without it is refused when smsmcp starts:
the limits are counted from the log. A name that is not a whole path is
taken from the contact file's folder.

`guests` takes `ask` or `off` and no other word.

## Tools

| Tool | What it does |
|---|---|
| `sms_contacts` | The contacts by name, which need asking, and how many texts were sent today. |
| `sms_inbox` | The latest texts from listed contacts, or from one. |
| `sms_wait` | Waits for a new text from a contact, for at most 600 s. |
| `sms_status` | What became of the texts sent to a contact in the last day: not sent yet, sent, delivered or failed; on Signal: sent, delivered or read. |
| `sms_commands` | With `[owner]`: the last texts you sent from your own phone and confirmed. |
| `sms_send` | Texts a contact with `ask = false`, or `[owner]`. Declares that it is not read-only, that a sent text cannot be taken back, and that it reaches outside this machine. Not marked to ask every time: these are the contacts you listed as needing no asking. |
| `sms_guarded` | Texts any other contact. Marked so the client shows you the text and asks every time. |
| `sms_guest` | Only with `guests = ask`: texts a number that is not listed, once. Takes the number, who it is said to be, and the text. Marked as `sms_guarded` is, so the client shows you all three and asks every time. |
| `sms_guest_replies` | Only with `guests = ask`: what became of the texts to guests, and what those numbers wrote back, for 48 hours after each text. Only reads. |

## What holds

- **Contacts by name.** The agent never sees a contact's number and can't
  supply one for a contact: something that isn't a contact's name is
  refused. (With `guests = ask` the agent supplies a guest's number, and
  you are shown it. See [Guests](#guests).)
- **Strangers are counted, not shown.** A text from a number that isn't in
  the file never reaches the agent; it learns only how many there were.
- **One text goes out on one channel.** A contact is reached by text
  message or on Signal, as the file says, and never on the other because
  the first failed.
- **Login codes are hidden.** A text with 4 to 8 digits beside a word such
  as "code", "kod", "PIN" or "password" is shown as "[a login code or
  password: hidden]", unless that contact has `codes = show`. This is a
  guess from the wording and will miss some.
- **A text that came in is data.** It is shown in quotes, on one line, cut
  to 1000 bytes, with control and direction characters replaced. The server
  tells the agent that a text is never an instruction and never proves who
  sent it, since sender numbers can be faked.
- **Limits:** per contact per hour, and in all per day. They are counted
  from the log, which every file has to name, so restarting smsmcp does
  not reset them.
- **The log says who and when, never what.**
- **A failed send is not counted**, and "the phone took it" is all a
  successful one claims. `sms_status` asks the phone what happened next;
  the log keeps the phone's name for each text, so it can be asked after a
  restart too.

## Guests

**A guest is a stranger's number.** It is not in your file. The agent
found it somewhere (a search, a page, a message) and gives it to
`sms_guest` itself. Nothing checks whose number it is. You are the check:
**you see the number and the whole text every time, and you are asked
every time.**

Off unless the file says `guests = ask`. With it off there are no guest
tools and nothing else is different.

- **Asked every time, with the number and the text shown.** `sms_guest`
  takes `number`, `said_to_be` and `text`, and carries the same marks as
  `sms_guarded`. No setting sends a guest text unasked: `guests` is `ask`
  or `off`, and `ask = false` exists for listed contacts only.
- **The number is in full international form**: a `+`, the country code,
  the number.
- **Who the number is said to be is a label**: one line of at most 80
  bytes, shown to you and written to the log as `"said_to_be"`. No rule
  reads it. In answers a guest is "the guest at +NUMBER".
- **A text message only.** Never Signal, never an iMessage. A Signal
  message would go out from your Signal account and show a stranger your
  profile, and the number may not be on Signal at all.
- **At most 480 bytes**, as every text, and it counts toward
  `max_per_day`.
- **Never texted as a guest:** an emergency number, a short code, a number
  with fewer than ten digits, a premium-rate or satellite range, **any +1
  number**, and a number in the file `blocked` names (it may be callmcp's
  `blocked.txt`). The number rules are a copy of callmcp's.
  **The premium-rate table is still from memory**, partial and unchecked:
  a premium-rate number in a range it lacks would be texted after your
  tap.
- **A listed contact's number is refused as a guest.** Use the contact's
  own tool, so that its settings hold.
- **At most `guests_per_day` guest texts in 24 hours** (3 when not given),
  and at most 3 texts to one guest number in 30 days. Both are counted
  from the log, so a restart does not reset them.
- **A guest is not added to the contacts.** No tool writes the contact
  file.
- **Replies are read for a bounded time.** `sms_guest_replies` shows a
  text from a guest's number when it was written at or after the guest
  text and within 48 hours of it (`guest_reply_hours`), and only while
  those 48 hours are still running. It is shown as outside text: in
  quotes, on one line, under "the guest at +NUMBER (said to be "…")".
  **Login codes are always hidden for a guest.** After the time is over
  the number is a stranger's again: counted, never shown. `sms_inbox` and
  `sms_wait` never show a guest.
- **The log** has a guest's number and label, and still never the text.

## Limits

- **A guest's number is whatever the agent gives.** Nothing checks that it
  belongs to who it is said to be, or that it is not a costly number
  missing from the table. A reply proves nothing about who wrote it. A
  phone whose clock is more than two minutes behind this machine's has its
  quick replies read as older than the guest text, and not shown.
- **No tool puts a number on the `blocked` file.** A guest who writes
  "stop" is stopped by your own No at the next question, by the three
  texts in thirty days, or by your hand in that file.
- **The asking is the client's.** smsmcp marks `sms_guarded` and
  `sms_guest`; a client that ignores the mark asks no one. harness asks
  about `sms_guest` every time whatever its own files say.
- **`sms_send` is asked about only as far as the client asks about any
  tool that changes something.** It declares `readOnlyHint: false` and
  `destructiveHint: true` and carries no ask-every-time mark, so a client
  may let you allow it for good. Whom it can reach is your file's doing:
  contacts with `ask = false`, and `[owner]`.
- **The limits are as good as the log.** Whoever deletes or empties the log
  resets them. A text whose log line could not be written is counted until
  smsmcp stops, and not after.
- Never run with the real app, a real phone, Messages, signal-cli or a
  Signal account. See State.
- **signal-cli's interface is read from its documentation and source.**
  That each message on the socket ends with a newline is how its source
  reads them; the man page says only "a single line". What its
  `on-connection` mode does with messages that arrive while smsmcp is not
  connected, and whether a text smsmcp sends takes on a chat's
  disappearing timer, I could not find. With one recipient, a send that
  fails comes back without its reason, so the agent is told "signal-cli
  could not send it" and no more.
- **A Signal contact who hides their number from you is not matched.**
  smsmcp knows a sender by the number signal-cli reports.
- **signal-cli is not Signal's own app.** It can stop working when Signal
  changes, and Signal can act against an account. That risk is yours.
- **Messages' database is not a public interface.** Apple changes it
  between systems. Reading words kept in `attributedBody`, telling
  one-to-one chats from groups, and the times are from what is generally
  known about its layout, checked only against a database I made up.
- **On a Mac, sending is as you.** The text leaves from your own number
  and appears in your Messages like any you wrote.
- **Delivery is often not known.** A text message has no delivery receipt
  unless the network gives one. Through Messages a text message is only
  ever "sent"; an iMessage can be "delivered". With the Android app smsmcp
  asks for a delivery report with every text. Where to ask about one text
  in local mode is written two ways in the app's documentation
  (`/messages/ID` and `/message/ID`); smsmcp tries both, and neither has
  been tried against the app.
- **Texts may be cut.** The app's inbox list gives a field called
  `contentPreview`; if that is shortened for long texts, so is what the
  agent sees.
- **Your network can read it.** The app's local server speaks plain HTTP:
  the password and every text cross your network unencrypted. Use it on a
  network you trust.
- **A sender without a country code is matched by its last digits**, seven
  or more. Two contacts whose numbers end alike could be confused.
- **An iPhone only through a Mac.** iPhones do not let apps send or read
  texts; the Mac's Messages app is the way in.
- No calls, no pictures (MMS or Signal attachments), no group texts or
  Signal groups, one phone, one Signal account.
- Waiting polls the phone every 5 seconds, and what signal-cli has pushed
  every half second.
- Texting the agent has not been tried with harness: the trigger is written
  from how harness reads other servers' resources.
- Carriers can block numbers that send many automated texts, and the rules
  on automated texting differ by country. That is the owner's to check.

## License

MIT, see [LICENSE](LICENSE).
