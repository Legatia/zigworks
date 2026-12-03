# callmcp

Phone calls for the owner as a few named, allowlisted tools for an AI
agent, over MCP on stdio. A call file lists who the agent may call. The
agent names a contact, never a number; a person is asked before every call;
and the things a call has to do whatever the model does (say that it is an
AI and for whom, answer "are you a robot?" with yes, say goodbye, stop when
asked) are done by the tool itself.

```
agent ◀─MCP, stdio─▶ callmcp ──turns of text──▶ a carrier ──▶ (a phone call, later)
       contacts by name, the fixed sentences, limits, the blocked list, the log
```

**State: 0.1.0-dev. It has never placed a real call, and it cannot.** This
is the part that does not depend on how a call is carried:

- **The carrier is a stand-in.** `scripts/carrier.py` plays the other side
  from a script on this machine. Its HTTP interface is its own; no
  telephony provider and no phone speaks it. How a real call will be
  carried (through the owner's phone, or through a provider) is not
  decided, and nothing for either is built.
- **There is no speech.** A call here is turns of text. No voice is
  synthesised, nothing is recognised, and there is no audio anywhere in
  this code, so there is none to keep or to drop.
- 41 unit tests and a smoke script of 59 checks, run on macOS. It also
  compiles for Linux and Windows; it has not been run there.

The rules it enforces are those of
[the calls spec](../docs/superpowers/specs/2026-12-02-calls-design.md).
That spec is not legal advice, and neither is this.

One binary, nothing beyond the Zig standard library (and libc on macOS).
The stand-in needs python3.

## Try it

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

`zig build test` runs the unit tests and then `scripts/smoke.sh`.

## The call file

```ini
[callmcp]
owner = Example Owner                ; said in every call: "calling on behalf of Example Owner"
callback = +386 1 000 01 99          ; said in every call: the number to call you back on
carrier = http://127.0.0.1:8377      ; the stand-in; only this machine is accepted
state = state                        ; a folder beside this file; default callmcp-state

[contact restaurant]
number = +386 1 000 01 01            ; in international form

[contact cousin]
number = +1 202 555 0143
us_consent = yes                     ; your statement that this person agreed to be called
```

There is no `ask` key and no key for the opening. A file that has one is
refused.

## Tools

| Tool | What it does |
|---|---|
| `call_contacts` | The contacts by name, whether each may be called now, and how many of its three calls in thirty days are used. |
| `call_log` | The last calls: when, how each ended, and what both sides said where notes were kept. |
| `call_start` | Opens a call to a contact, for a stated purpose. Marked so the client shows you the contact and the purpose and asks every time. The tool speaks the opening. |
| `call_say` | Says one line in the open call. |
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

## The state folder

| File | What it is |
|---|---|
| `calls.log` | One JSON object a line: each call's start (with the number) and end (with what was said, unless notes were stopped), each refusal, each block. The limits are counted from it. |
| `blocked.txt` | The numbers that are not called again. Delete a line to allow one again. |
| `open.json` | The call that is open now. Removed when it ends. |
| `lock` | Held by the callmcp that has a call open. |

These are your files. They hold numbers and what people said to you: keep
them where you keep such things.

## Adding a real carrier

`src/carrier.zig` is the seam: five functions (start with an opening, say,
hear, end, about) at the level of text turns. A real backend fills them in,
with speech on its side of the seam; nothing above it changes. The rules
callmcp cannot keep for a carrier are in Limits.

## Limits

- No real call, no provider, no speech, no audio. See State.
- **The asking is the client's.** callmcp marks `call_start`; a client
  that ignores the mark asks no one. This is the same as in smsmcp.
- **Stopping notes stops callmcp's notes.** The model has already read
  what was said, and whatever the agent's own program keeps is outside
  callmcp. The tool tells the model not to write it down; it cannot make
  it so. A real carrier that transcribes speech will need its own answer.
- **"Nothing is offered or sold" is a rule for the model.** The tool
  descriptions say it; the contact list is what actually limits who is
  called.
- **Objections are heard by the model.** That someone objects to notes, or
  asks not to be called again, is recognised by the model, which then uses
  `call_stop_notes` or `call_never_again`. The tool does not listen for it.
- **The two word lists are English and short.** See 2 above.
- **A call whose start is unclear is counted.** If the carrier does not
  answer the request to start, the call is counted as made, and callmcp
  cannot end it, having no name for it.
- **Killed outright, callmcp says nothing.** The call is ended by the next
  callmcp that starts on that folder, which may be much later. A real
  carrier needs its own limit on a call that nobody drives.
- **No limit on how long a call lasts or how long the agent stays quiet in
  it.** Listening waits at most 60 s at a time; nothing ends a call because
  the agent took too long.
- **The callback number is said as written**, "+38610000199". How a voice
  reads a number out is the speech piece's.
- **Limits are per number, from the log.** Whoever deletes the log resets
  them.
- The file lock is advisory, and untried on network drives.

## License

MIT, see [LICENSE](LICENSE).
