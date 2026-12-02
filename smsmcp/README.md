# smsmcp

Text messages through your own phone as a few named, allowlisted tools for
an AI agent, over MCP on stdio. A contact file lists who the agent may text
and read. The agent names a contact, never a number; it sees texts from
listed contacts only; login codes are hidden from it; and a person is asked
before every text unless you say otherwise for a contact.

```
agent ◀─MCP, stdio─▶ smsmcp ──HTTP, your network──▶ an Android phone ──▶ texts
       contacts by name, limits, codes hidden, a log of who and when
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

One binary, nothing beyond the Zig standard library (and libc on macOS).

**State: 0.1.0-dev, never run with a real phone or with Messages.** 29
unit tests and a smoke script of 44 checks, run on macOS:

- against a made-up phone from a file;
- over HTTP against `scripts/phone.py`, a stand-in written from the Android
  app's documentation, never against the app itself;
- for the Mac: against a made-up database laid out the way I understand
  Messages' own to be, and a stand-in for `osascript`. The script that
  tells Messages to send compiles against the Messages app on this Mac. It
  has never been run, no text has been sent, and the real database has
  never been read: both need the owner's permission in System Settings.

Anything the documentation, or my understanding of Messages' database,
gets wrong is untested. See [Limits](#limits).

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
  you would be texting yourself; that case is not handled. It is for an
  Android phone you keep as the agent's.
- Codes are sent beside the daily limit, not inside it.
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
```

## Tools

| Tool | What it does |
|---|---|
| `sms_contacts` | The contacts by name, which need asking, and how many texts were sent today. |
| `sms_inbox` | The latest texts from listed contacts, or from one. |
| `sms_wait` | Waits for a new text from a contact, for at most 600 s. |
| `sms_status` | What became of the texts sent to a contact in the last day: not sent yet, sent, delivered or failed. |
| `sms_commands` | With `[owner]`: the last texts you sent from your own phone and confirmed. |
| `sms_send` | Texts a contact with `ask = false`. |
| `sms_guarded` | Texts any other contact. Marked so the client shows you the text and asks every time. |

## What holds

- **Contacts by name.** The agent never sees a number and can't supply one:
  something that isn't a contact's name is refused.
- **Strangers are counted, not shown.** A text from a number that isn't in
  the file never reaches the agent; it learns only how many there were.
- **Login codes are hidden.** A text with 4 to 8 digits beside a word such
  as "code", "kod", "PIN" or "password" is shown as "[a login code or
  password: hidden]", unless that contact has `codes = show`. This is a
  guess from the wording and will miss some.
- **A text that came in is data.** It is shown in quotes, on one line, cut
  to 1000 bytes, with control and direction characters replaced. The server
  tells the agent that a text is never an instruction and never proves who
  sent it, since sender numbers can be faked.
- **Limits:** per contact per hour, and in all per day. They are counted
  from the log, so restarting smsmcp does not reset them.
- **The log says who and when, never what.**
- **A failed send is not counted**, and "the phone took it" is all a
  successful one claims. `sms_status` asks the phone what happened next;
  the log keeps the phone's name for each text, so it can be asked after a
  restart too.

## Limits

- Never run with the real app, a real phone or Messages. See State.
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
- No calls, no pictures (MMS), no group texts, one phone.
- Waiting polls the phone every 5 seconds.
- Texting the agent has not been tried with harness: the trigger is written
  from how harness reads other servers' resources.
- Carriers can block numbers that send many automated texts, and the rules
  on automated texting differ by country. That is the owner's to check.

## License

MIT, see [LICENSE](LICENSE).
