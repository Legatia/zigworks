# callmcp: the part of calls that does not depend on the carrier

2026-12-03. Third piece of the "Reach" line, after
[blemcp](2026-12-01-blemcp-design.md) and
[smsmcp](2026-12-01-smsmcp-design.md). The rules are those of
[the calls spec](2026-12-02-calls-design.md), section "What follows"; they
are not reopened here. How a call is carried (the owner's phone, or a
provider) is still the owner's decision and nothing here leans either way.
Choices I made without asking are marked **Call**.

## What it is

An MCP server on stdio, `callmcp`, with the rules, the contact list, the
limits, the log and the tools, tested against a stand-in for the carrier.
It has never placed a call and cannot: there is no telephony, no speech and
no audio in it.

## The seam

`src/carrier.zig`: start(number, opening) gives a call id; say(id, text);
hear(id, wait) gives what was said, nothing, or "hung up"; end(id);
about(). Text turns, because speech is a later piece and belongs on the
carrier's side.

- **Call: one backend, `http`, to `scripts/carrier.py`.** The interface is
  made up for the stand-in (`POST /calls`, `/calls/ID/say`, `/hear`,
  `/end`). It is not modelled on any provider.
- **Call: the carrier's address must be this machine** (127.0.0.1,
  localhost, ::1). The stand-in's interface has no password and no
  encryption, and a file that points it elsewhere is refused.
- **Call: the opening goes to the carrier with the call**, in the same
  request, so that no call exists without it.
- **Call: start errors are split in two.** "Could not connect" and a
  refusal mean no call was placed and nothing is counted. Anything else
  (a timeout, a broken answer) is counted as a call, because it may have
  been placed.

## Calls on the rules

1. Opening. **Call: `owner` and `callback` may be missing from a file that
   still loads**; the server then refuses every `call_start`, and `check`
   says so. The other tools (contacts, log) keep working.
2. "Are you a robot?" **Call: two word lists, one phrase from each** (a cue
   such as "are you", "is this"; a thing such as "robot", "ai", "real
   person"), whole words, case ignored, English only. It errs towards
   answering: a wrong match costs one true sentence. **Call: `call_say`
   also refuses a sentence that claims to be a person or denies being an
   AI**, from a short list. This was not asked for; without it the model
   could take the tool's answer back.
3. Contacts by name. **Call: tools that act on the open call take no call
   id**: there is only one. The agent sees names; numbers appear only in
   `check` and in the state folder, which are the owner's.
4. Never called. **Call: fewer than ten digits after the + is refused** as
   possibly a short code, which also refuses some real numbers in small
   countries. Emergency numbers are matched after a country code of one to
   three digits. **Call: premium-rate ranges are a table by leading
   digits**, about forty rows, from memory, unverified, partial. Satellite
   and international-network codes are refused as costly. In +1: ten
   digits, area code and exchange from 2 to 9 and not N11, not area 900,
   not exchange 976. **Call: a listed number that is never called does not
   make the file invalid**; it is refused when a call is asked for.
5. +1. As the calls spec says. **Call: the log line reads
   `"us_consent":"stated by the owner"`**, so nobody reads it as checked.
6. Limits. **Call: the count comes from the log** (`start` lines for that
   number in the last thirty days), read again at every `call_start`.
   **Call: one call at a time is a file lock** in the state folder, held
   while a call is open, plus `open.json` naming the call. A second callmcp
   on the folder is refused while the lock is held. **Call: a callmcp that
   finds `open.json` and can take the lock ends that call** (it says the
   "can't continue" sentence, ends it, writes "left open") at start-up and
   before any new call.
7. Blocked. **Call: by number, in `blocked.txt`**, one line each, appended.
   Renaming the contact does not lift it. **Call: `call_never_again` on
   the contact of the open call also says goodbye and ends that call.**
8. Notes. **Call: notes live in memory until the call ends** and are
   written then, in the `end` line. So stopping notes drops what was noted
   before the stop as well, and a callmcp that is killed loses the notes
   of that call but not the fact of it. **Call: the purpose counts as
   notes.** **Call: the tool says nothing to the other person when notes
   stop**; "I have stopped taking notes" would be a claim about the model
   and its host that callmcp cannot stand behind.
9. Never silent. Fixed sentences: "I can't continue this call. Goodbye."
   and "Thank you for your time. Goodbye." (**Call:** the wording of the
   second). When they hang up, the tool still tells the carrier to end.
10. Asking. As smsmcp: `anthropic/requiresUserInteraction` and
    `destructiveHint` on `call_start`. **Call: `ask` in the file is an
    error**, not ignored, so that a file carried over from smsmcp is not
    read as agreeing.

Other:

- **Call: the state folder is required**, default `callmcp-state` beside
  the file. `check` does not create it.
- **Call: a `check` command**, as smsmcp has: the owner's screen, with
  numbers, the opening as it will be said, and what the carrier says it is.
- **Call: `call_listen` waits 20 s by default, 60 s at most.**
- **Call: refusals are logged**, with the contact and the reason.

## What the tool cannot enforce

- That a person is really asked: the client does that.
- That nothing is sold: a rule for the model.
- That the model keeps nothing after notes are stopped.
- That the model notices an objection to notes, or "don't call me again".
- Anything about audio: there is none here. "No audio is kept" becomes a
  rule for the carrier and speech pieces.

## Built

2026-12-03: all of the above. 41 unit tests; a smoke script of 59 checks
against the stand-in, on macOS. Compiles for x86_64 Linux and Windows; not
run there.

## Not in this piece

Later the same day a carrier over SIP and speech were added:
[the SIP and speech spec](2026-12-03-callmcp-sip-speech-design.md), and
then calls coming in:
[the incoming spec](2026-12-03-callmcp-incoming-design.md). The list below
is as it stood before both.

- A real carrier, either route. Speech in either direction. A voice.
- A limit on a call's length or on the agent's silence in it, and anything
  that ends a call when callmcp is killed, short of the next start.
- Recognising objections or "don't call again" in what was heard.
- Other languages for the two word lists.
- A checked premium-rate table, or line-type lookup for +1.
- Calls coming in.

Later still the same day: a guest, a number that is not a listed contact,
called once-off and asked every time
([the guests spec](2026-12-03-guest-contacts-design.md)). Rule 3 above
("the agent sees names") holds for contacts; a guest's number is the
agent's own argument and is shown to the owner.
