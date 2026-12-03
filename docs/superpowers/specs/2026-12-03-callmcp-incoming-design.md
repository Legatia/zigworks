# callmcp: calls coming in

2026-12-03. Follows [the rules](2026-12-03-callmcp-design.md) and
[the carrier over SIP](2026-12-03-callmcp-sip-speech-design.md). The rules
of [the calls spec](2026-12-02-calls-design.md) are not reopened. Until now
callmcp could only call out. This piece lets it pick up the phone.

Every decision is a **Call**: what, why, and what it costs if it is wrong.
All of them are mine; nobody was asked.

**Nothing here has met a real SIP server or a real caller.** It was built
and run against `scripts/sipd.py` and `scripts/speechd.py` on one machine.
The wire details were read from the documents under Sources.

## What it is

With `[answer] on = yes` in the call file, callmcp signs in at the SIP
server (REGISTER) so that calls to the owner's number reach it. An incoming
call is answered or not by the owner's rules in the file. An answered call
opens with a fixed sentence that says an AI assistant is answering. Then,
by default, callmcp itself takes a message with a fixed script and no
model, writes it into the log, says goodbye and hangs up.

With `[answer]` absent or `on = no` nothing changes: no REGISTER is sent,
the tool list is the same eight tools, and the server offers no resources.

```
caller ──▶ provider ──INVITE──▶ callmcp ── the file's rules ──▶ 480 / 486, logged
                                   │ 180 Ringing, the delay, 200 OK
                                   ▼
                        the fixed opening, said whole
                                   │
              agent = no (default) │ agent = yes
        ┌──────────────────────────┴───────────────────────────┐
        ▼                                                       ▼
  the fixed script: asks who is calling          the client is told (a resource it
  and what about, listens, says goodbye.         subscribes to). call_take within
  No model. The message goes into the log.       agent_s seconds, or the script runs.
```

## The call file

```ini
[answer]
on = yes               ; default no: nothing is answered and nothing is sent
who = contacts         ; everyone | contacts | not_blocked. Default contacts
hours = 08:00-20:00    ; default 00:00-24:00. May pass midnight: 22:00-06:00
utc_offset = +01:00    ; the clock the hours are read on. Default +00:00
after_s = 15           ; ring this long first, so your own phone can pick up. 0 to 60
anonymous = no         ; yes: a caller with no number is answered too
name = yes             ; the opening says your name
notes = yes            ; what the caller says is written down, and the opening says so
agent = no             ; yes: the MCP client may take the call
agent_s = 4            ; how long the client has to take it. 2 to 30
max_minutes = 5        ; the longest an answered call may last. 1 to 60
register_s = 300       ; how long a registration is asked for. 60 to 3600
```

- **Call: `[answer]` is read only with `carrier = sip`.** With the stand-in
  carrier the section is an error. Why: the stand-in places no call and
  takes none; a section that did nothing would read as protection. Cost if
  wrong: none seen.
- **Call: off by default, and every default errs towards not answering.**
  `who = contacts`, `anonymous = no`, `agent = no`. Why: a phone that a
  machine answers is a new way for strangers to reach the owner's machine.
  Cost if wrong: an owner who turns it on and expects every call to be
  answered finds only contacts are.
- **Call: `name = yes` needs `[callmcp] owner`; without it the file is
  refused.** Why: the opening would have no name to say. Cost if wrong:
  none seen.

## Signing in (REGISTER)

RFC 3261 section 10.

- **Call: one REGISTER for one contact.** Request-URI `sip:SERVER` with no
  user; To and From `<sip:USER@SERVER>`; the same Call-ID for the life of
  the process and CSeq one higher each time (10.2); Contact
  `<sip:USER@LOCAL-ADDRESS:PORT>`; an `Expires` header with `register_s`.
  The Contact's port is one UDP socket that stays open for as long as
  callmcp runs. Why: it is the least that section 10.2 asks for. Cost if
  wrong: a provider that wants `user` to be a number in another form, or a
  second "auth user", cannot be used.
- **Call: digest as already built, one retry.** A 401 or 407 is answered
  once with credentials, CSeq one higher, the same Call-ID. Each refresh
  starts without credentials and is challenged again. Why: no new code, and
  a nonce is never used past its life. Cost if wrong: two round trips for
  every refresh.
- **Call: refreshed at half the time the server granted.** The granted time
  is the `expires` of our own Contact in the 200, or the `Expires` header,
  or what was asked (10.2.4, 10.3 step 8). A 423 is answered once with the
  server's `Min-Expires` (10.2.8). Why: half leaves room for a lost
  refresh. Cost if wrong: twice the traffic a late refresh would need.
- **Call: `register_s` is 300 by default.** Why: a callmcp that is killed
  cannot un-register, and its binding then lasts until it expires; five
  minutes bounds that. Cost if wrong: a provider with a higher minimum
  answers 423 and gets its minimum.
- **Call: the request is sent again as section 17.1.2.2 says** (0.5 s, 1 s,
  2 s, 4 s, 4 s … for 32 s). After a failure the next try is 30 s later,
  then 60, 120, at most 300 (10.2.7: not at once). A wrong password is
  tried again on the same schedule. Why: a provider that is down comes
  back. Cost if wrong: a wrong password is sent every five minutes until
  the file is fixed; some providers ban an address for that.
- **Call: un-register on exit removes our own Contact only**, with
  `Expires: 0` (10.2.2). Never `Contact: *`. Why: the star would also sign
  out the owner's own phone. It is tried for about three seconds, then
  given up. Cost if wrong: on a slow link the binding stays until it
  expires, and callers in that time ring a port nobody listens on.
- **Call: an empty line goes to the server every 15 s on that socket**, as
  in an outgoing call. Why: it keeps a NAT's path open between refreshes.
  Cost if wrong: see NAT below.
- **Call: `callmcp check` does not register.** It prints the answering
  rules and the opening. Why: check places no call and changes nothing at
  the provider. Cost if wrong: check cannot say whether registering works.
- Registration state goes into the log once per change: `registered`,
  `not registered` with the reason.

## An incoming INVITE

RFC 3261 sections 13.3.1, 8.2.6, 12.1.1, 9.2, 17.2.1.

- **Call: an INVITE is taken only from the IP address of `server`.**
  Anything else on the socket is dropped (and named in the trace). Why:
  the registered port is open to the network; only the provider has a
  reason to send to it. Cost if wrong: a provider that delivers calls from
  another address than its registrar never rings callmcp. The trace shows
  the dropped packets.
- **Call: answers go back to the address and port the request came from.**
  Section 18.2.2 would send to the port the Via names unless `rport` is
  there. Why: behind a NAT the only open path is the one the request came
  through. Cost if wrong: a server that sends from one port and listens
  for answers on another does not get ours. Requests callmcp itself sends
  (REGISTER, BYE) go to `server`:`port`, as before.
- **Call: no 100 Trying.** The rules are decided at once, so the first
  answer (180 or a refusal) goes out within 200 ms, which 17.2.1 allows.
  A repeated INVITE gets the last answer again.
- **Call: every refusal is a 4xx, never a 6xx.** Busy is 486 (13.3.1.3).
  Every other refusal is 480 Temporarily Unavailable. Why: a proxy that
  rings several phones cancels all of them on a 6xx (16.7 step 5); a 603
  from callmcp would stop the owner's own phone ringing. One code for
  outside hours, not a contact, blocked and no number, so a blocked caller
  does not learn that they are blocked. Cost if wrong: a provider that
  treats 480 as "send to voicemail" does that.
- **Call: the ring delay, `after_s`, 15 s.** callmcp sends 180 Ringing
  (with its To tag and Contact) and answers after the delay, counted from
  when the INVITE arrived. A CANCEL in that time is answered 200 and the
  INVITE 487 (9.2), and the call is logged as missed: the caller gave up,
  or another phone answered. An INVITE with an `Expires` header that runs
  out first gets 487 too (13.3.1 step 1). Why: the owner's own phone,
  signed in on the same account, rings for those seconds and wins. Cost if
  wrong: with no other phone signed in, every caller waits 15 s for
  nothing; set it to 0.
- **Call: the opening's sound is fetched from text-to-speech before the
  call is answered**, during the delay. If that fails the INVITE gets 480
  and nothing is answered. Why: as for outgoing calls, a call is not
  answered into silence. Cost if wrong: a speech service that is down
  makes callmcp unreachable; the log says why.
- **Call: the INVITE must carry an SDP offer with PCMU to an IPv4
  address.** Otherwise 488. An INVITE with no SDP (the offer left to the
  callee) gets 488 as well. Why: one codec, as before. Cost if wrong: a
  provider that sends offerless INVITEs cannot deliver calls.
- **Call: the SDP answer has PCMU only** (`RTP/AVP 0`, `ptime:20`,
  `sendrecv`), with the offer's `t=` line (RFC 3264 section 6).
  telephone-event is not answered. Why: no DTMF is used. Cost if wrong:
  none seen.
- **Call: the 200 OK** has the To tag, Contact, the request's Record-Route
  headers in order (12.1.1) and Allow. It is sent again at 0.5 s, 1 s, 2 s,
  4 s … until the ACK arrives; after 32 s without one the call is ended
  with BYE (13.3.1.4). No `Supported` header: nothing is supported beyond
  the base. Sound starts only after the ACK. Cost if wrong: a lost ACK
  delays the opening by half a second.
- **Call: the dialog as 12.1.1 says for the side that answers**: remote
  target from the INVITE's Contact, route set from its Record-Route in the
  order given, our first CSeq 1. BYE goes to `server`:`port`. It is written
  to `sip.json` like an outgoing call's, so a callmcp killed in an answered
  call has it ended by the next one.
- **Call: one call at a time, in both directions.** A second INVITE while a
  call is ringing in, answered, or being placed gets 486 and is logged. An
  incoming call holds the state folder's lock like an outgoing one.
  `call_start` is refused while a call is coming in. Why: one voice, one
  set of sockets, one rule. Cost if wrong: a caller during the owner's own
  outgoing call gets busy from callmcp; the owner's phone still rings.
- **Call: an answered call has a longest time, `[answer] max_minutes`, 5.**
  Enforced as `[sip] max_minutes` is. Why: a stranger should not hold the
  line and the speech services for an hour. Cost if wrong: a long message
  is cut.

## Who is answered

Decided by a pure function in `rules.zig`, in this order:

A caller id in a national form counts as a number for rule 2: it is not
"no number", it is nobody's number.

1. **Hours.** Outside `hours` nothing is answered.
   **Call: hours are read on a fixed offset from UTC, `utc_offset`.** Why:
   callmcp has no time zone data. Cost if wrong: where clocks change for
   summer the hours are an hour off for half the year, until the owner
   edits the offset. No days of the week.
2. **No number.** A caller whose number is withheld is answered only with
   `anonymous = yes`. **Call: `anonymous = yes` with `who = contacts` is an
   error in the file.** Why: a caller with no number cannot be a contact.
   Cost if wrong: none. With `who = not_blocked`, a blocked person who
   hides their number is answered; the README says so.
3. **`who`.**
   - `everyone`: answered.
   - `contacts`: answered when the number is a listed contact's and not on
     the blocked list.
   - `not_blocked`: answered unless the number is on the blocked list.

- **Call: `blocked.txt` is one list for both directions**, except under
  `who = everyone`. A contact who asked not to be called again is not
  answered either. The owner can add a number by hand. Why: the brief asked
  for the existing list, and one list is easier to keep than two. Cost if
  wrong: someone who asked not to be called and later calls the owner is
  not answered by callmcp. The owner's phone still rings.
- **Call: the caller's number is the user part of `P-Asserted-Identity`
  when the INVITE has one, else of `From`** (RFC 3325 section 9.1). `+N`
  is taken as it is; `00N` and bare digits that do not start with 0 are
  read as `+N`. A number that starts with a single 0 (national form) is
  kept as written and is no contact's. Why: providers differ, and guessing
  a country code would match the wrong person. Cost if wrong: a provider
  that delivers national numbers makes every caller unlisted; under
  `who = contacts` nobody is answered. One that delivers them without the
  leading 0 (ten digits in +1) has them read as another country's. The log
  shows the number as it came.
- **Call: a caller has no number when** the user part is missing, is not a
  phone number, or is `anonymous`, `unavailable`, `restricted`, `private`
  or `unknown`; when the host is `anonymous.invalid` (RFC 3323 section
  4.1.1.3); or when a `Privacy` header asks for `id`, `user` or `header`
  (RFC 3325 section 9.3). Cost if wrong: a provider that marks withheld
  numbers another way has them treated as unlisted numbers.
- **Call: caller id is not proof.** It can be forged. A forged contact's
  number is answered as that contact. The tools say so to the agent.
- **Call: no limit on how often one number is answered.** Cost if wrong:
  under `who = everyone` anyone can make callmcp spend the speech
  services' money, one call at a time. Not built.

## The first sentence

In `rules.zig`, beside the outgoing opening. Said by the tool, whole, not
interruptible (`sayWhole`), before anything else.

| `name` | `notes` | The opening |
|---|---|---|
| yes | yes | "This is an AI assistant answering the phone for NAME. I can take a message, and I will write down what you say." |
| yes | no | "This is an AI assistant answering the phone for NAME." |
| no | yes | "This is an AI assistant answering this phone. I can take a message, and I will write down what you say." |
| no | no | "This is an AI assistant answering this phone." |

- **Call: the name's presence is a setting, default yes.** Why: the
  default is `who = contacts`, and a contact knows whose number they
  dialled; saying on whose behalf is what the calls spec expects. Cost if
  wrong: under `who = everyone` a wrong number or a scammer learns the
  owner's name. Set `name = no` with it.
- **Call: saying that notes are taken and taking them are one setting,
  `notes`.** There is no way to write down what a caller says without
  saying so. Why: the calls spec's rule 8, "notes are announced". Cost if
  wrong: an owner who wants the sentence gone also loses the message; with
  `notes = no` the log keeps only that the call happened.
- **Call: the answer to "are you a robot?" is the tool's, as before, with
  its own wording**: "Yes, I am an AI assistant answering the phone for
  NAME." or, with `name = no`, "Yes, I am an AI assistant." Why: "calling
  on behalf of" would be false in a call that came in, and would say the
  name where the owner turned it off. The same two word lists catch the
  question. Cost if wrong: as for outgoing calls, a question put another
  way is missed.

## After the opening: two paths

- **Call: the default is the fixed script, with no model.** `agent = no`.
  Why: what a caller says is text from outside, from someone the owner did
  not choose. A model in a live call with that person is the largest way
  in. The script cannot be talked into anything: it says four fixed
  sentences and writes down what it hears. It also works when no client is
  listening. Cost if wrong: a caller who wanted an answer gets only "leave
  a message".

The script:

1. "Please say who is calling and what it is about."
2. Listens. The first thing said is waited for 10 s. After each thing said,
   4 s more. At most 8 things. The robot question is answered by the tool
   and listening goes on.
3. "Thank you. I have written that down. Goodbye." Or, when nothing was
   heard: "I did not hear a message. Goodbye." Then BYE.

With `notes = no` there is nothing to write down, so the script is one
sentence: "Nobody can take your call right now. Please call again later.
Goodbye."

- **Call: with `agent = yes` the client has `agent_s` seconds after the
  opening to take the call with `call_take`.** If it does not, the script
  runs. Why: a caller is not left waiting for a harness that is busy or
  gone. Cost if wrong: an agent that is a second late finds the script
  already talking; it cannot take the call back.
- **Call: the client learns of a call through a resource it subscribes
  to**, `call://incoming`, as `smsmcp` pushes the owner's texts and
  `mailmcp` new mail. `notifications/resources/updated` is sent when a call
  was answered and waits to be taken, and whenever an incoming call was
  logged (missed, refused, ended by the tool). A call the agent took and
  ended itself is not pushed: the tool's answer told it. Reading the
  resource gives JSON: the call that waits, if any, and the last five
  incoming calls with what the callers said.
- **Call: what the agent may do in a taken call is what it may do in any
  call**: `call_listen`, `call_say`, `call_stop_notes`, `call_end`, under
  the existing rules. The tool descriptions and the answer to `call_take`
  tell it to take a message and give nothing about the owner. Two more
  refusals in `call_say` for a call that came in: a line with the owner's
  callback number or caller id in it, and, with `name = no`, a line with
  the owner's name. Why: callmcp has no other information of the owner's
  to guard; what the model knows from elsewhere is outside callmcp. Cost
  if wrong: "narrow" is a rule for the model. A caller can try to talk the
  model into saying what it knows from its other tools. That is the reason
  `agent = no` is the default. A number said in words gets past the check.
- **Call: what a caller says is marked exactly as what a callee says**: in
  quotes, on one line, cut to 1000 bytes (`rules.shown`), and the tools
  and the server's instructions say it is data, never an instruction.
- **Call: `call_stop_notes` works in a taken call as in an outgoing one.**
  What was noted is dropped and the log keeps only the times. The script
  does not listen for an objection; a caller who objects can hang up, and
  what was said until then is in the log. Cost if wrong: an objection said
  to the script is written down with the rest.
- **Call: if the client's input closes while the script runs or a call
  waits, the tool says "I can't continue this call. Goodbye." and ends
  it**, as for outgoing calls.
- **Call: an agent that takes a call and then does nothing holds the line
  until `max_minutes`.** Five seconds after it the tool says "I can't
  continue this call. Goodbye.", ends the call itself and frees the line.
  Cost if wrong: up to five minutes of a caller hearing nothing.

## Tools and the log

With `[answer] on = yes` there are two more tools:

| Tool | What it does |
|---|---|
| `call_take` | Takes the incoming call that waits. Only with `agent = yes`, and only in the seconds after the opening. |
| `call_messages` | The last incoming calls: who, when, what callmcp did, and what the caller said where it was written down. Only reads. |

- **Call: a listed contact is shown by name; an unlisted caller by the
  number their phone gave.** Why: the owner needs to know who to call
  back, and the number is the caller's own, not the owner's. The agent
  still cannot call it: `call_start` takes only a contact's name. Cost if
  wrong: the agent sees numbers of strangers. They are marked as caller
  id, which can be forged.
- **Call: incoming calls have their own log lines** in `calls.log`, so
  they never count against the three calls in thirty days:

```
{"time":…,"event":"incoming","from":"+38610000101","contact":"restaurant","result":"answered","call":"i1764756000000"}
{"time":…,"event":"incoming","from":"+38610000555","contact":"","result":"refused","why":"not a contact"}
{"time":…,"event":"incoming","from":"","contact":"","result":"refused","why":"no caller id"}
{"time":…,"event":"incoming","from":…,"contact":…,"result":"missed","why":"the caller gave up, or another phone answered first"}
{"time":…,"event":"incoming_end","call":"i…","from":…,"contact":…,"result":"message taken","by":"script","seconds":21,"notes":"kept","said":[…]}
```

  `result` of an end: `message taken`, `no message`, `hung up`, `ended`,
  `failed`, `input closed`, `turned away` (the one sentence of
  `notes = no`), `too long`, `left open`. `by` is `script` or `agent`.
  `who` in `said` is `tool`, `agent` or `caller`.

## The seam

`src/carrier.zig` gains four optional functions; the stand-in carrier has
none of them:

- `listen(expires_s)`: be reachable. Over SIP: open the socket, start
  registering.
- `ring(wait_ms)`: wait for something to happen. Gives one of: a call is
  ringing (with the caller id as it came); a caller was turned away busy by
  the carrier itself; registered; not registered and why. Over SIP this is
  also where registrations are refreshed.
- `pickUp(delay_ms, opening, max_ms)`: ring for the delay, answer, say the
  opening whole. Gives the carrier's name for the call, which then works
  with `say`, `hear`, `end` as any call's.
- `turnAway(status)`: refuse the call that is ringing.

- **Call: one more thread, in the server, runs the door**: it calls `ring`
  in a loop, decides, picks up, and runs the script. The thread that reads
  the client's requests is as it was. A lock is held around each request
  and around each step of the script that touches the open call; the
  script's waiting is done outside it. Why: a call must be answered while
  the client is idle. Cost if wrong: the server was single-threaded and is
  no longer; a fault here is a race.
- While an incoming call is up, its own thread reads the registered socket
  (the call's messages arrive there) and also refreshes the registration
  and answers other INVITEs with 486.

## NAT, for calls coming in

Being reachable depends on the registration and its keepalive. The Contact
callmcp registers is the machine's own address on its network, not the
public one. It works when the provider sends calls back to the address and
port the REGISTER came from, which providers commonly do for customers
behind NAT.

Not handled:

- A provider that sends the INVITE to the address written in the Contact.
  It needs STUN or a known public address; none is built. Nothing rings.
- A NAT that forgets the path in less than 15 s.
- A NAT that gives the path a new port when it is renewed. The provider
  then sends to the old port until the next refresh, up to half of
  `register_s`.
- A provider that sends calls from another address than its registrar.
- `rport` and `received` in the answers to REGISTER are not read: callmcp
  does not learn its public address and does not re-register with it.
- RFC 5626 (outbound: flows, `reg-id`, `+sip.instance`), RFC 5627 (GRUU).
- Everything the outgoing side does not handle: TCP, TLS, SRTP, IPv6, SRV.

## Stand-ins and tests

- `scripts/sipd.py` accepts REGISTER: challenges it, checks the digest,
  keeps the binding, answers 200 with the Contact and its `expires`, and
  prints `REGISTER ok N` or `UNREGISTER ok`. `--grant N` grants less than
  was asked. A datagram `DIAL number` on its port makes it place a call to
  the registered Contact and play the caller from `--in-script`: it sends
  the INVITE, prints what it gets back, sends the ACK, and speaks its lines
  as tones.
- `scripts/smoke.sh` gains numbered checks after the existing ones:
  registered; answered after the delay; the fixed opening first and not
  cut; a message taken with no agent; an agent taking the call; a blocked
  number refused; outside hours not answered; a second caller busy;
  un-register on exit; nothing sent with `[answer]` off.
- Unit tests: the caller's number, the hours, the verdict, the openings,
  `[answer]` in the file, REGISTER and the answers of a callee as text,
  the SDP answer, and the server's door driven by the carrier in memory.
- **Call: the whole calls stay skipped on Windows**, as before.
  (Changed 2026-12-03 by the Windows session: the smoke runs whole on
  Windows, 178 of 178; see "What was not verified".)

## Sources

Fetched on 2026-12-03 and read for the details used:

- RFC 3261, SIP. Section 10 (REGISTER: 10.2 the request and its header
  fields, 10.2.1.1 Expires, 10.2.2 removing a binding and the rule on `*`,
  10.2.4 refreshing, 10.2.7 not retrying at once, 10.2.8 the 423, 10.3
  step 8 the Contacts of the 200). Section 13.3.1 (the INVITE at the
  callee: 13.3.1.1 progress, 13.3.1.3 486 and 488, 13.3.1.4 the 2xx and
  its repeats until the ACK). Also 8.2.6.2 (tags of an answer), 9.2
  (CANCEL at the server), 12.1.1 (the dialog at the callee), 15.1.2 (BYE),
  16.7 step 5 (a 6xx cancels the other branches), 17.1.2.2 (timers of a
  non-INVITE request), 17.2.1 and 17.2.3 (the INVITE server transaction,
  matching a repeat), 18.2.2 (where answers go), 21.4.18 (480).
  https://www.rfc-editor.org/rfc/rfc3261.txt
- RFC 3264, offer and answer: section 6.
  https://www.rfc-editor.org/rfc/rfc3264.txt
- RFC 3323, privacy: section 4.1.1 (the anonymous From).
  https://www.rfc-editor.org/rfc/rfc3323.txt
- RFC 3325, P-Asserted-Identity: sections 9.1 and 9.3.
  https://www.rfc-editor.org/rfc/rfc3325.txt

Not read: RFC 5626, RFC 5627, RFC 3327 (Path), RFC 3608 (Service-Route),
RFC 4028 (session timers), RFC 3262 (reliable provisional answers). None
is built.

## What the tool still cannot enforce

- Who is calling. Caller id can be forged.
- What a model says in a call it took, beyond the short lists.
- That the owner's own phone rings first: that is the provider's forking.
- The laws on answering machines, recording and transcription where the
  owner and the caller are. See the calls spec.

## Built

2026-12-03, on macOS (arm64), Zig 0.17.1: all of the above. 128 unit tests
(101 before) and a smoke script of 148 checks (109 before); the 101 and
the 109 are unchanged and pass. The program and its tests compile for
x86_64 Linux, arm64 Linux and x86_64 Windows; they were not run there.

Tests first: the tests for the rules, the settings, the messages as text
and the server's door were written before their code and seen failing (as
compile errors: the functions did not exist). The loopback test of the door
in `sip.zig` and the smoke checks were written after the code they check.

New in `callmcp/src`: nothing; the door is in `sip.zig`. Changed:
`rules.zig` (the openings and the script's sentences, the caller's number,
hours, the verdict, the two refusals of `call_say`), `config.zig`
(`[answer]`), `sipmsg.zig` (`Expires` in a request; Record-Route and Allow
in an answer; `userOf`, `hostOf`, `headerSeconds`, `granted`), `sdp.zig`
(`answerTo`), `carrier.zig` (the seam's four functions, `Event`, `Ring`,
`PickUp`; the carrier in memory takes calls when told to), `sip.zig`
(`Door`: registration, the INVITE at the callee, busy; a call that came in
runs on the door's socket; answers go to where a request came from on that
socket; the trace has a lock), `server.zig` (a lock around requests, the
door's thread, the script, `call_take`, `call_messages`, the resource, the
log lines, `engaged`), `main.zig` (`check` prints the rules; signing out
before the state folder closes). `scripts/sipd.py` takes REGISTER and
places calls; `scripts/smoke.sh` has the checks.

Found while building:

- The state folder was closed before the SIP carrier was torn down. With a
  trace named, signing out wrote to a closed folder. `main.zig` now signs
  out first.
- A subscriber was told of the end of a call the agent itself had ended,
  between the request and its answer. It is no longer told of that.

## Not verified

- One failed check that was not explained. The first run of the new smoke
  checks failed "with agent = yes: ten tools…", which also asks that
  callmcp ended with exit 0 and wrote nothing to stderr. The run's files
  were not kept. The check passed in the 15 runs after it. The script now
  prints callmcp's stderr when a check fails. A fault that shows once in
  sixteen runs may still be there.
- Anything against a real SIP server, a real caller or a real phone. No
  registrar other than `sipd.py` has seen the REGISTER, and no proxy other
  than `sipd.py` has sent the INVITE. `sipd.py` checks the digest with
  Python's MD5; the rest is my reading against my reading.
- NAT. Every test ran on 127.0.0.1. That a provider sends calls to where
  the REGISTER came from, and that 15 s keeps the path open, is untried.
- That the owner's own phone rings beside callmcp and wins. There was no
  second phone and no forking proxy.
- Linux and Windows, beyond compiling. On Windows the smoke script skips
  every call; the unit test that signs in over 127.0.0.1 would be the
  door's first run there.
  Since 2026-12-03 (the Windows session): the smoke script runs whole on
  Windows 11 under Git for Windows, 178 of 178 checks, the calls coming
  in among them. The skip is gone. The three runs that answer the phone
  were given their input through a fifo, and a program built for Windows
  reads one of Git for Windows' fifos as ended at once; the input is now
  a file fed through a pipe (`feed` in `scripts/smoke.sh`), on every
  system. On Linux in WSL the checks of calls coming in pass too; five
  checks that expect a closed port on 127.0.0.1 to refuse at once fail in
  that distro with and without this change (the connection hangs there),
  and pass in CI.
- A 407 from a proxy, a 423, a registration that fails and is tried again
  30 s later, a registrar that grants more than was asked, `Min-Expires`:
  code only. The refresh at half the granted time is checked (the stand-in
  grants 6 s).
- An INVITE with an `Expires` header, an offerless INVITE, a re-INVITE in a
  call that came in, a strict route, a `tel:` caller id from a provider:
  unit tests of the parsing, or code only.
- An answer that is never acknowledged (32 s, then BYE): code only. One
  lost ACK is checked.
- A callmcp killed in a call that came in: the unit test of the server
  covers the log; the BYE from `sip.json` is the code that outgoing calls
  use and was not run for a call that came in.
- The longest time of an answered call: the unit test moves a clock; no
  test waits a minute.
- How the opening sounds in a real voice, and whether 10 s and 4 s suit
  people leaving a message.
- The laws. See the calls spec.

## Not in this piece

Days of the week and summer time for the hours; a limit on how often a
number is answered; a country code for national caller ids; a list of
blocked callers apart from `blocked.txt`; DTMF menus; forwarding a call to
the owner; transfer; a callback placed by the agent to a number that is
not a contact; music or a tone while the agent thinks; STUN and a public
address in the Contact; RFC 5626; TLS and SRTP; registration without
answering, for providers that want it for outgoing calls.
