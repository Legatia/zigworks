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

**State: 0.1.0-dev, never run with a real phone or with Messages.** 23
unit tests and a smoke script of 31 checks, run on macOS:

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
  successful one claims.

## Limits

- Never run with the real app, a real phone or Messages. See State.
- **Messages' database is not a public interface.** Apple changes it
  between systems. Reading words kept in `attributedBody`, telling
  one-to-one chats from groups, and the times are from what is generally
  known about its layout, checked only against a database I made up.
- **On a Mac, sending is as you.** The text leaves from your own number
  and appears in your Messages like any you wrote.
- **Delivery is not known.** smsmcp does not ask the phone whether a text
  arrived: how to ask in local mode was not in the documentation read.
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
- Carriers can block numbers that send many automated texts, and the rules
  on automated texting differ by country. That is the owner's to check.

## License

MIT, see [LICENSE](LICENSE).
