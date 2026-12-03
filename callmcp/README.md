# callmcp

Phone calls for the owner as a few named, allowlisted tools for an AI
agent, over MCP on stdio. A call file lists who the agent may call. The
agent names a contact, never a number; a person is asked before every call;
and the things a call has to do whatever the model does (say that it is an
AI and for whom, answer "are you a robot?" with yes, say goodbye, stop when
asked) are done by the tool itself.

```
agent ◀─MCP, stdio─▶ callmcp ──turns of text──▶ a carrier
       contacts by name, the fixed sentences,     ├─ http: scripts/carrier.py, a stand-in; no call
       limits, the blocked list, the log          └─ sip:  SIP and RTP to a provider ──▶ a phone
                                                           text ─▶ text-to-speech, speech-to-text ─▶ text
```

**State: 0.1.0-dev. It has never placed a real call.** There are two
carriers. One is a stand-in that cannot place a call. The other is written
to place real ones and has only ever met stand-ins:

- **`carrier = sip` has never met a real SIP server, a real phone or a real
  speech service.** It was written from the RFCs and the OpenAI API
  reference, as fetched on 2026-12-03, and run only against
  `scripts/sipd.py` and `scripts/speechd.py` on one machine. Expect the
  first contact with a real provider to fail in some way; `trace` in the
  file is there for that.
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
  number missing from it would really be called.
- **The stand-in carrier (`carrier = http://127.0.0.1:PORT`) places no
  call.** `scripts/carrier.py` plays the other side from a script, as text.
  Its HTTP interface is its own; no provider speaks it.
- 101 unit tests and a smoke script of 109 checks, run on macOS (arm64).
  The program and its tests compile for Linux and Windows; neither was run
  there by me. On Windows the smoke script skips the checks of whole calls
  over SIP: the sockets for it are written and compiled, and one unit test
  sends a datagram over them, but no call was ever tried there.

How the SIP carrier was decided and built, every choice with its cost, and
what was read for it:
[the SIP and speech spec](../docs/superpowers/specs/2026-12-03-callmcp-sip-speech-design.md).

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
trace = sip-trace.txt                ; optional: every SIP message, into the state folder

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
| `call_say` | Says one line in the open call. Over SIP the line stops when the other person starts talking, and the agent is told how much of it was said. |
| `call_listen` | Waits for the other person to say something, for at most 60 s. |
| `call_stop_notes` | Stops taking notes of the open call and drops what was noted of it. |
| `call_end` | Says goodbye and ends the call. |
| `call_never_again` | Puts a contact on the list of those not called again. |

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
3. **Contacts by name.** The agent never sees a number and can't supply
   one. Numbers in the file are in international form, a + and the digits.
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

## The state folder

| File | What it is |
|---|---|
| `calls.log` | One JSON object a line: each call's start (with the number) and end (with what was said, unless notes were stopped), each refusal, each block. The limits are counted from it. |
| `blocked.txt` | The numbers that are not called again. Delete a line to allow one again. |
| `open.json` | The call that is open now. Removed when it ends. |
| `lock` | Held by the callmcp that has a call open. |
| `sip.json` | Over SIP: the names both sides have for the open call, so that it can be ended after a crash. No password, no sound. Removed when the call ends. |
| the `trace` file | Over SIP, when the file names one: every SIP message sent and received, with numbers in them. Not the password, not the sound. It only grows. |

These are your files. They hold numbers and what people said to you: keep
them where you keep such things.

## The SIP carrier

`src/carrier.zig` is the seam: start with an opening, say, hear, end, at
the level of text turns. `src/sip.zig` fills it in as a SIP user agent that
only calls out: INVITE (answered 401 or 407 once, with digest), ACK,
CANCEL, BYE, over UDP; RTP with G.711 µ-law, 20 ms a packet; what arrives
cut into turns by loudness and sent to speech-to-text.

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
- A provider that takes calls only from a registered device: there is no
  REGISTER.
- Any codec but G.711 µ-law. Some European trunks carry only A-law.
- DTMF: telephone-event is offered and never sent, so a menu ("press 1")
  cannot be passed. Hold, transfer, early media, RTCP, a jitter buffer.
- A callmcp killed while the phone is still ringing: nothing was written
  down yet, and the provider gives the attempt up by itself.

## Limits

- **Never run against a real provider, phone or speech service.** See
  State.
- **The asking is the client's.** callmcp marks `call_start`; a client
  that ignores the mark asks no one. This is the same as in smsmcp.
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

## License

MIT, see [LICENSE](LICENSE).
