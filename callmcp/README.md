# callmcp

Phone calls for the owner as a few named, allowlisted tools for an AI
agent, over MCP on stdio. A call file lists who the agent may call. The
agent names a contact, never a number; a person is asked before every call;
and the things a call has to do whatever the model does (say that it is an
AI and for whom, answer "are you a robot?" with yes, say goodbye, stop when
asked) are done by the tool itself.

It can also pick up the phone. With `[answer] on = yes` it signs in at the
SIP provider and answers calls by the rules in the file: it says that an AI
assistant is answering, takes a message with a fixed script and no model,
and writes the message into the log. That is off unless the file turns it
on. See "Calls coming in" below.

It can also call a **guest**: a number that is not in the file, which the
agent gives itself. A guest is a stranger's number. You see the number
every time and are asked every time. That is off unless the file says
`guests = ask`. See "Guests" below.

```
agent ◀─MCP, stdio─▶ callmcp ──turns of text──▶ a carrier
       contacts by name, the fixed sentences,     ├─ http: scripts/carrier.py, a stand-in; no call
       limits, the blocked list, the log          └─ sip:  SIP and RTP to a provider ──▶ a phone
                                                           text ─▶ text-to-speech, speech-to-text ─▶ text
```

**State: 0.1.0-dev. It has never placed a real call and never answered
one.** There are two
carriers. One is a stand-in that cannot place a call. The other is written
to place real ones and has only ever met stand-ins:

- **`carrier = sip` has never met a real SIP server, a real phone or a real
  speech service.** It was written from the RFCs and the OpenAI API
  reference, as fetched on 2026-12-03, and run only against
  `scripts/sipd.py` and `scripts/speechd.py` on one machine. Expect the
  first contact with a real provider to fail in some way; `trace` in the
  file is there for that.
- **Answering has never met a real SIP server or a real caller.** REGISTER
  and the callee's side of a call were written from RFC 3261 sections 10
  and 13.3, as fetched on 2026-12-03, and run only against `scripts/sipd.py`
  on one machine, on 127.0.0.1, with no NAT in between. Whether a real
  provider accepts the registration, delivers a call to it, and lets the
  owner's own phone ring first is not known.
- **Nothing between this machine and the provider is encrypted.** SIP goes
  over UDP and the sound as plain RTP: no TLS, no SRTP. Whoever can see the
  network between you and the provider can see the numbers and hear the
  call. The password is not sent, only a hash of it (digest, MD5).
- **With a hosted speech service the call leaves your machine twice more.**
  See "What leaves the machine" below.
- **Whether you may do this is yours to check.** Recording and transcribing
  a call is restricted in many places, and a transcript made by a third
  party's service may count as a recording. The rules callmcp enforces are
  those of [the calls spec](../docs/superpowers/specs/2026-12-02-calls-design.md).
  That spec is not legal advice, and neither is this.
- **The table of premium-rate and emergency numbers is still from memory**,
  partial and unchecked (see 4 under "What holds"). With a real carrier a
  number missing from it would really be called. With `guests = ask` that
  table also stands between the agent and any number it brings.
- **The stand-in carrier (`carrier = http://127.0.0.1:PORT`) places no
  call.** `scripts/carrier.py` plays the other side from a script, as text.
  Its HTTP interface is its own; no provider speaks it.
- **What was run, and where.** 152 unit tests and a smoke script of 179
  checks: the refusals, whole calls against the stand-in carrier, and
  calls placed and answered over SIP on 127.0.0.1 against
  `scripts/sipd.py` and `scripts/speechd.py`. CI runs the unit tests and
  the smoke script on Linux and Windows on every push. On 2026-12-16 the
  full `zig build test` passed on macOS 15 (Apple silicon): 142 unit
  tests and 178 smoke checks.
  On Windows the script runs under Git for Windows and skips nothing;
  callmcp's input in the six runs that keep it open is a file fed
  through a pipe there, not a fifo (a program built for Windows reads one
  of Git for Windows' fifos as ended at once). In CI a missing python3
  fails the smoke script; elsewhere the whole calls are skipped without
  it, and the script says so. Against a real provider no call was tried
  on any of the three.

How the SIP carrier was decided and built, every choice with its cost, and
what was read for it:
[the SIP and speech spec](../docs/superpowers/specs/2026-12-03-callmcp-sip-speech-design.md).
The same for calls coming in:
[the incoming spec](../docs/superpowers/specs/2026-12-03-callmcp-incoming-design.md).
And for guests:
[the guests spec](../docs/superpowers/specs/2026-12-03-guest-contacts-design.md).

One binary, nothing beyond the Zig standard library (and libc on macOS).
The stand-ins need python3.

## Try it

The stand-in carrier, as text:

```
$ zig build -Doptimize=ReleaseSafe
$ python3 scripts/carrier.py --port 8377 --script examples/callee.txt &
$ ./zig-out/bin/callmcp check examples/calls.ini
5 contacts. Every call opens with: "This is an AI assistant calling on behalf of Example Owner. I will take notes of this call for Example Owner. You can call Example Owner back on +38610000199."
restaurant (+38610000101): may be called, after a person was asked; 0 of 3 calls in the last 30 days
plumber (+447700900123): may be called, after a person was asked; 0 of 3 calls in the last 30 days
cousin (+12025550143): may be called, after a person was asked; 0 of 3 calls in the last 30 days; us_consent = yes is your statement that this person agreed
friend (+12025550144): not called: a +1 number is called only with us_consent = yes, your statement that this person agreed to be called
hotline (+38690000000): never called: it is a premium-rate number
State: examples/state (calls.log, blocked.txt)
The carrier at http://127.0.0.1:8377 says it is: a stand-in (scripts/carrier.py): no call is placed
```

Then let an agent start `callmcp examples/calls.ini`. The stand-in prints
every sentence it was asked to say and every line its script answered.

The SIP carrier, on this machine, with no provider and no phone:
`scripts/sipd.py` is a SIP server and a callee from a script, and
`scripts/speechd.py` is both speech services. Their sound is tones, not a
voice. Set `server = 127.0.0.1` and `port = 5099` in a copy of
`examples/sip.ini`, then:

```
$ python3 scripts/sipd.py --port 5099 --password stand-in --script examples/callee-sip.txt &
$ python3 scripts/speechd.py --port 8880 &
$ CALLMCP_SIP_SECRET=stand-in ./zig-out/bin/callmcp check my-sip.ini
3 contacts. Every call opens with: "This is an AI assistant calling on behalf of Example Owner. ..."
...
The carrier is a SIP trunk: 127.0.0.1, port 5099, over UDP, not encrypted; signing in as 1000042, shown as +38610000199. It answered a question (OPTIONS) with 200. Text-to-speech at http://127.0.0.1:8880: on this machine. Speech-to-text at http://127.0.0.1:8880: on this machine.
```

`check` sends the SIP server one OPTIONS request to see whether it is
there. It places no call and does not contact the speech services.

A call coming in, on this machine: start `sipd.py` with
`--in-script examples/caller.txt`, add `[answer]` with `on = yes` to your
copy of the file, and start callmcp (it waits for an agent on stdin, and
answers calls meanwhile). Then have the stand-in place a call:

```
$ python3 scripts/sipd.py --port 5099 --password stand-in --in-script examples/caller.txt &
$ CALLMCP_SIP_SECRET=stand-in ./zig-out/bin/callmcp my-sip.ini
$ python3 -c "import socket; socket.socket(socket.AF_INET, socket.SOCK_DGRAM).sendto(b'DIAL +38610000101', ('127.0.0.1', 5099))"
```

`sipd.py` prints `REGISTER ok`, then `IN c1`, `RINGING c1`, `ANSWERED c1`
and every sentence said on both sides; the message is in `calls.log`.

`zig build test` runs the unit tests and then `scripts/smoke.sh`.

## The call file

```ini
[callmcp]
owner = Example Owner                ; said in every call: "calling on behalf of Example Owner"
callback = +386 1 000 01 99          ; said in every call: the number to call you back on
carrier = http://127.0.0.1:8377      ; the stand-in (only this machine is accepted), or: sip
state = state                        ; a folder beside this file; default callmcp-state

[contact restaurant]
number = +386 1 000 01 01            ; in international form

[contact cousin]
number = +1 202 555 0143
us_consent = yes                     ; your statement that this person agreed to be called
```

There is no `ask` key and no key for the opening. A file that has one is
refused.

Guests are four more keys in `[callmcp]`, all off or unset when not given:

```ini
guests = ask                         ; a number that is not listed may be called; you are asked every time. Or: off
guests_per_day = 3                   ; the most guest calls in 24 hours. 1 to 10
guest_hours = 08:00-20:00            ; guests are called only in these hours. Any hour when not given
guest_utc_offset = +01:00            ; the clock those hours are read on. No summer time
```

`guests` takes `ask` or `off` and no other word.

With `carrier = sip` the file also says who carries the call and who
speaks and listens (`examples/sip.ini` has every key):

```ini
[sip]
server = sip.example.net             ; your provider's SIP trunk: a name or an IPv4 address
port = 5060                          ; 5060 when not given
transport = udp                      ; the only one
user = 1000042                       ; the account
secret = CALLMCP_SIP_SECRET          ; the NAME of an environment variable that holds the password
caller_id = +386 1 000 01 99         ; the number the person called sees
ring_s = 45                          ; how long it may ring (5 to 120)
max_minutes = 10                     ; the longest a call may last (1 to 60)
trace = sip-trace.txt                ; optional: every SIP message, into the state folder, without the answers to digest challenges

[speech]
tts = http://127.0.0.1:8880          ; text to speech
tts_model = model-name
tts_voice = voice-name
tts_key = TTS_KEY                    ; optional: the NAME of an environment variable
stt = http://127.0.0.1:8880          ; speech to text
stt_model = model-name
stt_key = STT_KEY                    ; optional, a NAME
language = en                        ; optional, given to speech-to-text
level = 500                          ; how loud counts as speech, of 32767
pause_ms = 700                       ; how much quiet ends a turn
longest_s = 30                       ; the longest turn
```

- **A password or key is never written in the file.** `secret`, `tts_key`
  and `stt_key` are names of environment variables, as `mailmcp`'s `secret`
  is. A value that is not such a name is refused.
- **`caller_id` has to be a number the provider knows as yours.** callmcp
  cannot check that. Showing a number that is not yours is unlawful in many
  places.
To have calls answered, add `[answer]` (only with `carrier = sip`;
`examples/sip.ini` has it, commented out):

```ini
[answer]
on = yes               ; default no: nothing is answered, and callmcp does not sign in
who = contacts         ; everyone | contacts | not_blocked. Default contacts
hours = 08:00-20:00    ; default 00:00-24:00. May pass midnight: 22:00-06:00
utc_offset = +01:00    ; the clock the hours are read on. Default +00:00. No summer time
after_s = 15           ; ring this long first, so that your own phone can pick up. 0 to 60
anonymous = no         ; yes: a caller with no number is answered too
name = yes             ; the opening says your name ([callmcp] owner)
notes = yes            ; what the caller says is written down, and the opening says so
agent = no             ; yes: the MCP client may take an answered call
agent_s = 4            ; how long it has for that, after the opening. 2 to 30
max_minutes = 5        ; the longest an answered call may last. 1 to 60
register_s = 300       ; how long a registration is asked for. 60 to 3600
```

- The speech services are spoken to as the OpenAI API reference describes
  them: `POST /v1/audio/speech` with `model`, `input`, `voice` and
  `response_format: "wav"`, answered with a WAV file (16-bit PCM, any
  sample rate, one or two channels; nothing else is read), and
  `POST /v1/audio/transcriptions` as a form with `file` (a WAV file, 8 kHz,
  one channel, 16-bit), `model` and `response_format=json`, answered with
  `{"text": "..."}`. A local server that answers to these works as well as
  a hosted one.

## What leaves the machine

| What | Where it goes | Encrypted on the way |
|---|---|---|
| The number called, your caller id, your account's name | the SIP provider | **no** |
| Both voices, for the whole call | the SIP provider | **no** |
| Every sentence spoken, as text | the text-to-speech service | yes, if it is not on this machine (https is required then) |
| Everything the other person says, as sound | the speech-to-text service | yes, if it is not on this machine |

**With a hosted speech service, the voice of the person you called and the
words spoken to them leave your machine and go to that service.** What it
keeps is its business, not callmcp's. **With speech servers on this machine
(`http://127.0.0.1:...`) they stay on it**; only the provider hears the
call, as any phone company does. `callmcp check` says which of the two it
is, for each service.

callmcp itself writes no sound to disk. What is heard is held in memory
until it was sent to speech-to-text, and overwritten then. The log keeps
the transcript (see 8 under "What holds").

## Tools

| Tool | What it does |
|---|---|
| `call_contacts` | The contacts by name, whether each may be called now, and how many of its three calls in thirty days are used. |
| `call_log` | The last calls: when, how each ended, and what both sides said where notes were kept. |
| `call_start` | Opens a call to a contact, for a stated purpose. Marked so the client shows you the contact and the purpose and asks every time. The tool speaks the opening. |
| `call_guest` | Only with `guests = ask`: opens a call to a number that is not listed. Takes the number, who it is said to be, and the purpose. Marked as `call_start` is, so the client shows you all three and asks every time. |
| `call_say` | Says one line in the open call. Over SIP the line stops when the other person starts talking, and the agent is told how much of it was said. |
| `call_listen` | Waits for the other person to say something, for at most 60 s. |
| `call_stop_notes` | Stops taking notes of the open call and drops what was noted of it. |
| `call_end` | Says goodbye and ends the call. |
| `call_never_again` | Puts a contact on the list of those not called again. With `guests = ask` it also takes the number of a guest who was called. |

With `[answer] on = yes` there are up to two more, and a resource:

| Tool | What it does |
|---|---|
| `call_messages` | The last calls that came in: who, when, whether it was answered, and what the caller said where it was written down. Only reads. |
| `call_take` | Only with `agent = yes`: takes the call that came in and waits, in the seconds after the opening. Then `call_listen`, `call_say`, `call_stop_notes` and `call_end` work in it as in a call that was placed. |

What each tool declares to the client:

| Tool | Declares |
|---|---|
| `call_contacts`, `call_log`, `call_messages` | `readOnlyHint: true`. |
| `call_start`, `call_guest` | `destructiveHint: true`, and the mark that makes the client ask every time. |
| `call_say` | `readOnlyHint: false`, `destructiveHint: true`, `openWorldHint: true`: what was said to a person cannot be taken back. |
| `call_stop_notes` | `readOnlyHint: false`, `destructiveHint: true`: the notes that were dropped cannot be brought back. |
| `call_never_again` | `readOnlyHint: false`, `destructiveHint: true`: no tool takes a number off the list. |
| `call_end`, `call_take` | `readOnlyHint: false`, `destructiveHint: false`, `openWorldHint: true`. |
| `call_listen` | Nothing. It is not read-only: it may say the tool's own "yes" to "are you a robot?". |

Only `call_start` and `call_guest` carry the ask-every-time mark. About the
others a client asks as it asks about any tool that is not read-only, and
may let you allow one for good.

`call://incoming` is a resource a client can subscribe to, as with
`smsmcp`'s texts and `mailmcp`'s mail. `notifications/resources/updated` is
sent when an answered call waits to be taken and when a call that came in
was logged. Reading it gives JSON: the call that waits, if any, and the
last five calls with what the callers said.

## What holds

Each of these is in the tool, with a unit test, and is checked end to end
by the smoke script.

1. **The opening is fixed.** "This is an AI assistant calling on behalf of
   NAME. I will take notes of this call for NAME. You can call NAME back on
   NUMBER." The tool hands it to the carrier with the call; the model does
   not write it and nothing switches it off. Without `owner` or `callback`
   no call starts.
2. **Asked whether it is a robot, an AI, a machine or a real person, the
   tool answers.** "Yes, I am an AI assistant calling on behalf of NAME."
   is said before the question reaches the model, and the model is told so.
   The question is recognised from two short lists of English words; a
   question put another way, or in another language, is missed. `call_say`
   also refuses a sentence that claims to be a person ("I am a real
   person", "I'm not a robot"), from a list as short.
3. **Contacts by name.** The agent never sees a contact's number and
   can't supply one for a contact. Numbers in the file are in
   international form, a + and the digits. (With `guests = ask` the agent
   supplies a guest's number, and you are shown it. See "Guests".)
4. **Numbers that are never called, even when listed:** emergency numbers
   and helplines, anything with fewer than ten digits (it could be a short
   code; some real numbers in small countries are that short and are
   refused too), premium-rate ranges, satellite numbers, and +1 numbers
   that are not a subscriber's. **The premium-rate table is partial**: it
   is the ranges I know for some twenty-five countries, written from memory and
   not checked against each numbering plan. A premium-rate number in a
   country that is not in it would be called.
5. **Every +1 number is treated as a United States number** and refused
   unless its contact says `us_consent = yes`. +1 is also Canada and much
   of the Caribbean; this is the stricter reading. The consent is your
   statement, not something callmcp checks, and each such call is logged
   with "us_consent": "stated by the owner".
6. **Three calls in thirty days to one number, and one call at a time.**
   Both are kept on disk: the count comes from the log, and the open call
   holds a file lock in the state folder, so a restart, or a second callmcp
   on the same folder, does not get around either.
7. **"Don't call again" is kept.** `call_never_again` writes the number
   into `blocked.txt`. No tool removes a line; you do, by hand.
8. **Notes.** The log keeps what both sides said, and the purpose. After
   `call_stop_notes`, what was noted of that call is dropped and only when
   it started and ended is kept. Notes are held in memory while a call is
   open and written when it ends.
9. **Never silent.** If the carrier fails in the middle of a call, or the
   agent goes away (stdin closes) with a call open, the tool tries to say
   "I can't continue this call. Goodbye." and ends the call. If callmcp
   itself is killed, the next callmcp to start on that state folder does
   the same for the call that was left open. `call_end` says "Thank you
   for your time. Goodbye." first, unless the other side has hung up.
10. **A person is asked before every call.** `call_start` carries the mark
    that makes the client ask, as smsmcp's `sms_guarded` does, and unlike
    smsmcp there is no setting that removes it.

What the other person says is shown to the agent in quotes, on one line,
cut to 1000 bytes, and the server tells the agent that it is data and never
an instruction.

Over SIP the same ten hold, and the smoke script checks them again there.
What is particular to a spoken call:

- **Nothing is said before the opening.** Its sound is fetched from
  text-to-speech before the call is placed; until it plays, only silence
  is sent. If text-to-speech fails, no call is placed.
- **The tool's own sentences are not interrupted**: the opening, "Yes, I am
  an AI assistant…", the goodbye, "I can't continue this call". A line of
  the agent's is: 240 ms of sound from the other side stops it.
- **Rule 2 works on the transcript.** A robot question that speech-to-text
  gets wrong is missed.
- **Rule 6 counts a call that rang.** Busy, declined and not answered
  (after `ring_s`) each count as one of the three, though nothing was said.
  A call the provider refused before any phone rang does not.
- **Rule 9, killed outright:** the sound stops with the process, so nothing
  can be said. The next callmcp on that state folder sends BYE for the call
  from what was written down (`sip.json`).
- **A call has a longest time**, `max_minutes`. After it the tool says "I
  can't continue this call. Goodbye." and hangs up.
- **A number is spoken digit by digit**: "+38610000199" goes to the voice
  as "plus 3 8 6 1 0 0 0 0 1 9 9". The log keeps it as written.

## Guests

**A guest is a stranger's number.** It is not in your file. The agent
found it somewhere (a search, a page, a message) and gives it to
`call_guest` itself. Nothing checks whose number it is. You are the check:
**you see the number every time, and you are asked every time.**

Off unless the file says `guests = ask`. With it off there is no
`call_guest` tool and nothing else is different.

What holds for a guest call, each with a unit test and a smoke check:

- **Asked every time, with the number shown.** `call_guest` takes
  `number`, `said_to_be` and `purpose`, and carries the same marks as
  `call_start`. The client shows you all three. No setting turns the
  asking off: `guests` is `ask` or `off`.
- **The number is in full international form**: a `+`, the country code,
  the number. A local form is refused.
- **Who the number is said to be is a label.** `said_to_be` is one line of
  at most 80 bytes. It is shown to you and written to the log as
  `"said_to_be"`. It is never said in the call and no rule reads it. In
  answers a guest is "the guest at +NUMBER", never the label.
- **Every rule of a call holds, and none can be skipped.** The fixed
  opening (an AI assistant is calling, and for whom), the tool's own "yes"
  to "are you a robot?", one call at a time, three calls in thirty days to
  one number, notes and stopping them, never silent.
- **Never called as a guest:** an emergency number, a short code, a number
  with fewer than ten digits, a premium-rate or satellite range, a number
  in `blocked.txt`, and **any +1 number** (a +1 number is called only as a
  listed contact with `us_consent = yes`).
  **The premium-rate table is still from memory**, partial and unchecked:
  a premium-rate number in a range it lacks would be called after your
  tap.
- **A listed contact's number is refused as a guest.** Use `call_start`
  with the name, so that the contact's own settings hold.
- **At most `guests_per_day` guest calls in 24 hours** (3 when not given),
  counted from the log, so a restart does not reset it. A call that rang
  and was not taken counts.
- **Hours, if you give them.** With `guest_hours` a guest is called only
  inside them, on the clock of `guest_utc_offset`. Without it any hour is
  allowed: callmcp has no hours for calls it places.
- **A guest is not added to the contacts.** No tool writes the call file.
  To call someone a fourth time in thirty days, list them yourself.
- **"Don't call again" works for a guest.** `call_never_again` with the
  guest's number writes it into `blocked.txt` and ends an open call to it
  with goodbye. It takes only a number that was called as a guest.
- **What a guest says is data.** It is shown in quotes under "the guest at
  +NUMBER". It does not prove who is speaking.

Calls coming in are unchanged. A guest who rings back is a caller who is
not a contact: answered or not by `[answer] who`, and shown by number in
`call_messages`. Having been called gives a number no standing.

## Calls coming in

Off unless the file says `[answer] on = yes`. With it off no REGISTER is
sent, the tools are the eight above and there is no resource.

```
caller ─▶ provider ─INVITE─▶ callmcp ── the file's rules ──▶ 480 or 486, and a line in the log
                                │ 180 Ringing for after_s, then 200 OK
                                ▼
                     the fixed opening, said whole
                                │
            agent = no (default)│ agent = yes
       ┌────────────────────────┴─────────────────────────┐
       ▼                                                   ▼
 the fixed script, no model:                the client is told (call://incoming).
 "Please say who is calling and             call_take within agent_s seconds,
 what it is about." It listens,             or the script on the left runs.
 says goodbye, hangs up. The
 message is in the log.
```

What holds, each with a unit test and a check in the smoke script:

1. **Signed in only when asked.** callmcp sends REGISTER for one Contact,
   answers the server's digest challenge, refreshes at half the time the
   server granted, and on exit takes its own Contact off again
   (`Expires: 0`, never `Contact: *`, which would sign your phone out too).
2. **Who is answered is the file's rule**, decided in this order: the
   hours; then callers with no number (`anonymous`); then `who`. A call
   that is not answered gets 480, whatever the reason, so a blocked caller
   does not learn that they are blocked. Never a 6xx: that would stop your
   own phone ringing.
3. **`blocked.txt` is one list for both directions**, except under
   `who = everyone`: a number on it is neither called nor answered. You
   may add a line by hand: the number in international form, then anything.
4. **It rings first.** `after_s` seconds of 180 Ringing before the answer,
   so that your own phone, signed in on the same account, can be picked up.
   A caller who gives up in that time, or a call another phone took, is
   logged as missed.
5. **One call at a time, in both directions.** A second caller while a call
   is ringing in, answered or being placed gets 486. `call_start` is
   refused while a call is coming in.
6. **The first sentence is fixed and cannot be interrupted.** "This is an
   AI assistant answering the phone for NAME. I can take a message, and I
   will write down what you say." With `name = no`: "…answering this
   phone." With `notes = no` the second sentence is not said, and nothing
   the caller says is written down. There is no setting that writes it
   down without saying so.
7. **"Are you a robot?" is answered by the tool**, as in a call that was
   placed: "Yes, I am an AI assistant answering the phone for NAME." (with
   `name = no`: "Yes, I am an AI assistant.").
8. **By default no model is in the call.** The tool asks "Please say who is
   calling and what it is about.", waits 10 s for the first thing said and
   4 s after each, writes down at most eight things, says "Thank you. I
   have written that down. Goodbye." and hangs up. Someone who says their
   piece and hangs up has left a message. With `notes = no` the script is
   one sentence: "Nobody can take your call right now. Please call again
   later. Goodbye."
9. **With `agent = yes` the client may take the call**, for `agent_s`
   seconds after the opening. After that the script runs and the call
   cannot be taken back. In a taken call the same rules hold as in any
   call, and two more: `call_say` refuses a line with your callback number
   or caller id in it, and, with `name = no`, a line with your name.
10. **What a caller says is text from outside.** It reaches the agent as
    what a callee says does: in quotes, on one line, cut to 1000 bytes,
    with the server saying it is data and never an instruction.
11. **A contact is shown to the agent by name; anyone else by the number
    their phone gave**, in quotes. The agent still cannot call that number.
12. **Every call that comes in is in the log**: answered, missed, refused
    and why, and how an answered one ended. They do not count against the
    three calls in thirty days.
13. **Never silent.** If the client goes away while the tool is in a call,
    or an agent takes a call and lets it run past `max_minutes`, the tool
    says "I can't continue this call. Goodbye." and hangs up.

**Caller id is not proof.** The number a caller shows can be forged. A
forged contact's number is answered as that contact and shown by that
contact's name. The tools tell the agent so.

**Why the script is the default.** A caller is someone you did not choose,
and what they say goes to the model as text. The script cannot be talked
into anything. With `agent = yes`, "take a message and give nothing about
the owner" is a rule for the model: callmcp checks the two things it knows
(your name and your number), and the model may know more from its other
tools.

### NAT, for calls coming in

Whether a call reaches callmcp depends on the registration and on the
empty line callmcp sends the server every 15 s. The Contact it registers
is the machine's own address on its network, not the public one. This
works when the provider sends calls to the address and port the REGISTER
came from, which providers commonly do for customers behind NAT.

Not handled:

- A provider that sends the INVITE to the address written in the Contact.
  It needs STUN or a known public address; none is built. Nothing rings,
  and callmcp cannot tell.
- A router that forgets the path in less than 15 s.
- A router that gives the path a new port when it is renewed: the provider
  then sends to the old port until the next refresh, up to half of
  `register_s`.
- A provider that delivers calls from another address than the one
  callmcp signed in at. Such an INVITE is dropped; the trace names it.
- A provider that sends from one port and listens for answers on another.
  callmcp answers to where the request came from.
- The `received` and `rport` the server writes into its answers are not
  read: callmcp does not learn its public address.
- An INVITE with no session description, an INVITE that offers no G.711
  µ-law: both get 488.
- RFC 5626 ("outbound"), GRUU, Path, Service-Route, session timers.
- A callmcp that is killed cannot sign out. Its registration lasts until
  it runs out, at most `register_s`; callers in that time ring a port
  nobody listens on, beside your own phone.
- Two callmcp signed in on one account, each with its own state folder.

## The state folder

| File | What it is |
|---|---|
| `calls.log` | One JSON object a line: each call's start (with the number; a guest's with `"guest":true` and `"said_to_be"`) and end (with what was said, unless notes were stopped), each refusal, each block. The limits are counted from it. With `[answer]`: `registered` and `not registered`, each call that came in (`incoming`: answered, missed, refused and why, with the number as it came) and how an answered one ended (`incoming_end`, with what was said). |
| `blocked.txt` | The numbers that are not called again. Delete a line to allow one again. |
| `open.json` | The call that is open now. Removed when it ends. |
| `lock` | Held by the callmcp that has a call open. |
| `sip.json` | Over SIP: the names both sides have for the open call, so that it can be ended after a crash. No password, no sound. Removed when the call ends. |
| the `trace` file | Over SIP, when the file names one: every SIP message sent and received, with numbers in them. Not the password, and not the hash made from it: the value of an `Authorization`, `Proxy-Authorization`, `Authentication-Info` or `Proxy-Authentication-Info` header, and the password of an address written `sip:user:password@host`, are written as `[not kept in the trace]`. Not the sound. It only grows. |

These are your files. They hold numbers and what people said to you: keep
them where you keep such things.

## The SIP carrier

`src/carrier.zig` is the seam: start with an opening, say, hear, end, at
the level of text turns. `src/sip.zig` fills it in as a SIP user agent:
INVITE (answered 401 or 407 once, with digest), ACK, CANCEL, BYE, over
UDP; RTP with G.711 µ-law, 20 ms a packet; what arrives cut into turns by
loudness and sent to speech-to-text. With `[answer]` it also signs in
(REGISTER) and takes the callee's side of an INVITE; see "Calls coming
in".

**NAT.** It is meant to work from behind an ordinary home router with
nothing set up on it, in this way and no other: sound is sent from the
same port it is received on (symmetric RTP), the Via asks for answers to
come back to where the request came from (`rport`), and something is sent
on both sockets all the time so the router keeps the paths open. That
works when the provider sends its sound back to the address ours came
from, which providers of SIP trunks commonly do for customers behind NAT.
The address callmcp writes into its messages is the machine's own on its
network, not the public one.

Not handled:

- A provider that sends sound to the address written in the message
  instead of the one the sound came from. It needs STUN, ICE or a known
  public address; none is built. The call connects and you hear nothing.
- A provider that answers, or sends sound, from another address than the
  one it was reached at or named. Such packets are dropped.
- Two layers of NAT that give each destination a different port, when the
  provider's sound comes from elsewhere than its signalling.
- A router that rewrites SIP itself ("SIP ALG"). Turn it off.
- IPv6. A provider found only through DNS SRV records: write its host and
  port.
- TCP, TLS, SRTP. A provider that requires any of them cannot be used.
- A provider that takes calls only from a registered device, with
  `[answer]` off: callmcp registers only to answer calls.
- Any codec but G.711 µ-law. Some European trunks carry only A-law.
- DTMF: telephone-event is offered and never sent, so a menu ("press 1")
  cannot be passed. Hold, transfer, early media, RTCP, a jitter
  buffer: sound that comes late is put in its place by its timestamps, and
  a gap longer than `pause_ms` still ends the turn.
- A callmcp killed while the phone is still ringing: nothing was written
  down yet, and the provider gives the attempt up by itself.

## Limits

- **Never run against a real provider, phone or speech service.** See
  State.
- **The asking is the client's.** callmcp marks `call_start` and
  `call_guest`; a client that ignores the mark asks no one. This is the
  same as in smsmcp. harness asks about `call_guest` every time whatever
  its own files say.
- **A guest's number is whatever the agent gives.** Nothing checks that it
  belongs to who it is said to be, that it is not a costly number missing
  from the table, or that the person may be called by an AI assistant
  where they live. You see the number; the rest is yours to check.
- **Guest hours are on a fixed offset from UTC**, with no summer time and
  no days of the week, and there are none unless you write them.
- **Stopping notes stops callmcp's notes.** The model has already read
  what was said, and whatever the agent's own program keeps is outside
  callmcp. The tool tells the model not to write it down; it cannot make
  it so. Over SIP, stopping notes does **not** stop speech-to-text: the
  call cannot go on without it, so the other person's voice keeps going to
  that service until the call ends.
- **"Nothing is offered or sold" is a rule for the model.** The tool
  descriptions say it; the contact list is what actually limits who is
  called.
- **Objections are heard by the model.** That someone objects to notes, or
  asks not to be called again, is recognised by the model, which then uses
  `call_stop_notes` or `call_never_again`. The tool does not listen for it.
- **The two word lists are English and short.** See 2 above.
- **Turns are cut by loudness, with no model of speech.** A noisy line is
  one long turn cut every `longest_s`; a quiet speaker is not heard;
  someone who pauses mid-sentence is heard as two turns; a cough can stop
  the agent's line. `level`, `pause_ms` and `longest_s` are there to tune,
  and were never tuned on a real line.
- **The other person waits in silence while the model thinks** and while
  the speech services work. Nothing fills the gap.
- **A transcript can be wrong**, and it is what the agent acts on and what
  the log keeps.
- **A failure of a speech service in a call ends the call.** The tool then
  tries to say "I can't continue this call", which itself needs
  text-to-speech.
- **A call whose start is unclear is counted.** With the stand-in: if the
  carrier does not answer the request to start, the call is counted as
  made, and callmcp cannot end it, having no name for it.
- **Killed outright, callmcp says nothing.** The call is ended by the next
  callmcp that starts on that folder, which may be much later; over SIP
  the provider is then still billing. Run it where it is restarted.
- **No limit on how long the agent stays quiet in a call.** Listening
  waits at most 60 s at a time (longer when someone is mid-sentence). The
  longest time of a call (`max_minutes`, SIP only) is the only thing that
  ends a call the agent neglects.
- **Limits are per number, from the log.** Whoever deletes the log resets
  them.
- The file lock is advisory, and untried on network drives.

For calls coming in:

- **Never run against a real provider or a real caller.** See State.
- **Whether your own phone rings first is the provider's doing.** callmcp
  waits `after_s` seconds; it cannot see whether another phone is ringing.
- **Hours are on a fixed offset from UTC.** Where clocks change for summer
  they are an hour off for half the year until you edit `utc_offset`. No
  days of the week.
- **The caller's number is read as it comes.** `+N`, `00N` and bare digits
  that do not start with 0 are taken as international. A provider that
  sends national numbers makes every caller unlisted: under
  `who = contacts` nobody is answered. One that sends them without the
  leading 0 has them read as another country's. The log shows what came.
- **Under `who = not_blocked`, a blocked person who hides their number is
  answered** when `anonymous = yes`.
- **No limit on how often one number is answered.** Under `who = everyone`
  anyone can make callmcp use the speech services, one call at a time.
- **The script does not listen for an objection to notes.** The opening
  says that it writes down what is said; a caller who objects can hang up,
  and what they said until then is in the log.
- **A caller turned away as busy while a call is up is logged when that
  call ends**, with that time.
- **If text-to-speech is down, nothing is answered**: the caller gets 480
  and the log says why.
- **A client that asks about `call_take` has `agent_s` seconds for the
  question and your answer** (2 to 30). `call_take` is not marked
  read-only, so a client that asks about such tools asks about it unless
  you allowed it for good; a call not taken in time gets the tool's own
  script. Taking a call through harness has not been tried.
- **An agent that takes a call and goes quiet holds the line** until
  `max_minutes`. The caller hears nothing in that time; then the tool says
  that it can't continue, and hangs up.
- **What an agent says in a taken call is the model's.** See "Why the
  script is the default".
- **One caller id is used**: the provider's `P-Asserted-Identity` when
  there is one, else `From`. A provider that marks withheld numbers in
  another way than those RFC 3323 and 3325 name has them read as numbers.

## License

MIT, see [LICENSE](LICENSE).
