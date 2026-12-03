# callmcp: a call carried over SIP, with speech

2026-12-03. Follows [callmcp's first piece](2026-12-03-callmcp-design.md),
which built the rules against a stand-in for the carrier, and
[the calls spec](2026-12-02-calls-design.md), whose rules are not reopened
here. This piece is the thing that carries a call, and the voice.

Every decision is a **Call**: what, why, and what it costs if it is wrong.
The first one is the owner's, made before this was written. The rest are
mine.

**Nothing here has met a real SIP server, a real phone or a real speech
service.** It was built and tested against stand-ins on one machine. The
wire formats were read from the documents listed under Sources, not taken
from memory, but no provider has checked my reading.

## The decision already made

- **Call (the owner's): calls are carried over SIP to a provider's trunk,
  from the owner's own machine; speech goes through two HTTP services the
  owner names.** Why: SIP from the owner's machine needs no public address
  and no webhook, so the owner rents no server, and SIP trunks are sold in
  every country. Text-to-speech and speech-to-text are spoken to in the
  OpenAI-compatible shapes (`POST /v1/audio/speech`,
  `POST /v1/audio/transcriptions`), which a local server can serve, so that
  nothing leaves the machine, or a hosted one. Cost if wrong: a provider
  that only sells a webhook API, or the owner's own phone as the carrier,
  needs a different backend behind the same seam; the rules above the seam
  do not change.

## Shape

```
agent ◀─MCP─▶ callmcp rules ──text turns──▶ sip carrier ──SIP, UDP──▶ provider ──▶ a phone
                                             │  ▲        ══RTP, G.711 µ-law══▶
                                    text ─▶ TTS  STT ─▶ text      (two HTTP services)
```

The seam (`src/carrier.zig`) stays at text turns. `carrier = sip` in the
call file selects the new backend. The `http` backend and its localhost
limit are untouched.

New files in `callmcp/src`: `ulaw.zig` (G.711 µ-law), `wav.zig` (WAV in
and out, resampling), `rtp.zig`, `sdp.zig`, `digest.zig`, `sipmsg.zig`
(building and parsing SIP messages), `turns.zig` (cutting what is heard
into turns), `speech.zig` (the two HTTP services), `sip.zig` (the call).
`sock.zig` gains UDP.

## The call file

```ini
[callmcp]
owner = Example Owner
callback = +386 1 000 01 99
carrier = sip
state = state

[sip]
server = sip.example.net          ; the provider's trunk
port = 5060                       ; default 5060
transport = udp                   ; only udp
user = 1000042                    ; the account
secret = CALLMCP_SIP_SECRET       ; the NAME of an environment variable
caller_id = +386 1 000 01 99      ; the number shown to the person called
ring_s = 45                       ; default 45, 5 to 120
max_minutes = 10                  ; default 10, 1 to 60
trace = sip-trace.txt             ; optional: every SIP message, in the state folder

[speech]
tts = http://127.0.0.1:8880       ; text to speech
tts_model = some-model
tts_voice = some-voice
tts_key = TTS_KEY                 ; optional, the NAME of an environment variable
stt = http://127.0.0.1:8881       ; speech to text
stt_model = some-model
stt_key = STT_KEY                 ; optional, a NAME
language = en                     ; optional, given to speech-to-text
level = 500                       ; default 500: louder than this is speech
pause_ms = 700                    ; default 700: this much quiet ends a turn
longest_s = 30                    ; default 30: the longest turn
```

- **Call: secrets are named, never written**, as `mailmcp` does it:
  `secret = NAME` is the name of an environment variable (A-Z, 0-9, _). A
  value that is not such a name is refused with "never the password
  itself". Why: one way across the sibling tools; the harness already fills
  such variables from its keychain. Cost if wrong: an owner without the
  harness sets the variable by hand; a password that happens to look like a
  variable name is taken for one and the call fails for a missing variable.
- **Call: speech over plain `http://` only on this machine; any other host
  must be `https://`.** Why: the request carries the callee's voice and,
  for a hosted service, a key. Cost if wrong: an owner with a speech server
  elsewhere on the home network needs TLS in front of it, or a tunnel.
- **Call: `caller_id` is required and is the user part of From.** The
  account (`user`) is used only to sign in. Why: the opening gives a number
  to call back, and the number shown should be the owner's too. Cost if
  wrong: a provider that sets the shown number itself ignores it; one that
  refuses a From it does not know answers 403 and no call is placed.
  callmcp cannot check that the number is the owner's; the README says so.
- **Call: the number is dialled as `sip:+DIGITS@server`.** Why: E.164 with
  the plus is what the file already holds. Cost if wrong: a provider that
  wants another form answers 404 and no call is placed. No setting for it
  yet.

## SIP

Written from RFC 3261. One call at a time, as a user agent client.

- **Call: UDP only. No TCP, no TLS, no SRTP.** Why: the rule was UDP first
  and TLS only if small, and it is not small: TLS for SIP also means SRTP
  for the audio to be worth anything, and key exchange in the SDP. Cost if
  wrong: this is the largest gap. Signalling (the numbers) and audio (both
  voices) cross the network to the provider unencrypted, as on most SIP
  trunks; a provider that accepts only TLS cannot be used. The password
  itself is not sent (digest), but its hash can be attacked by whoever sees
  the exchange. README, State.
- **Call: no REGISTER.** The INVITE is sent and answers a 401 or 407. Why:
  only outgoing calls are made, and registration is for being found. Cost
  if wrong: a provider that takes calls only from a registered device
  refuses (403); no call is placed.
- **Call: every request goes to the address of `server`**, the first IPv4
  address its name has, on `port`. The Request-URI and Route headers of
  requests inside the dialog follow RFC 3261 section 12.2.1.1 (remote
  target from Contact, route set from Record-Route in reverse), but the
  datagram always goes to the server. Why: behind NAT the only path known
  to work is the one the INVITE opened; and callmcp then never sends to an
  address that a message from the network named. Cost if wrong: a provider
  that expects ACK and BYE at another address than its trunk does not get
  them: the call would drop some 32 s after the answer. No DNS SRV or
  NAPTR lookup (RFC 3263): a provider that publishes only SRV records needs
  its host and port written out.
- **Call: IPv4 only**, for signalling and audio. Cost if wrong: a provider
  reachable only over IPv6 cannot be used.
- **Call: digest authentication with MD5 and MD5-sess, `qop=auth` or
  none** (RFC 2617; RFC 7616 keeps MD5 for old servers and calls it not
  recommended; RFC 3261 section 22.4 puts the uri in quotes). One retry:
  the INVITE is sent again once with credentials, CSeq one higher, the same
  Call-ID and From tag (section 8.1.3.5). A second 401 or 407 is "the SIP
  server did not accept the password". Cost if wrong: a provider that asks
  only for SHA-256 cannot be used; it is said plainly.
- **Call: the INVITE client transaction as in section 17.1.1 for UDP**: the
  INVITE is sent again after 500 ms, 1 s, 2 s and so on until any answer,
  and given up after 32 s (64 times T1) as "the SIP server did not answer".
  A non-2xx final answer is acknowledged with the INVITE's own branch
  (17.1.1.3); a 2xx with a new one, the same CSeq number and the same
  credentials (13.2.2.4), and again whenever the 2xx is repeated.
- **Call: ringing has a limit, `ring_s`, 45 s.** Then CANCEL (section 9.1:
  only after a provisional answer, same branch and CSeq number), and the
  call is "not answered". If the answer crosses the CANCEL, the call is
  acknowledged and ended with BYE at once, without a word. Cost if wrong:
  that crossed case is a call that says nothing, against rule 9; it is
  less bad than speaking to someone after giving up. It counts as a call.
- **Call: what counts as a call placed.** Not placed and not counted: the
  speech service failing before the INVITE, no answer from the server, 401
  or 407 twice, 403, 404, 484, 604, and any other failure before the phone
  rang (before a 180 or 183). Counted as one of the three calls in thirty
  days: busy (486, 600), declined (603), anything that fails after ringing
  started, a CANCEL after `ring_s`, and an answer whose audio cannot be
  used. Why: the limit exists for the person called, and their phone rang.
  Cost if wrong: a call the provider rejected after sending 183 from its
  own announcement is counted though no phone rang.
- **Call: the SDP offer** (RFC 8866, RFC 3264) is one audio stream,
  `RTP/AVP 0 101`, PCMU/8000 and telephone-event/8000 (events 0-15),
  `ptime:20`, `sendrecv`. The answer must keep PCMU, a port that is not 0
  and an IPv4 address. Early media in a 183 is not played or listened to.
- **Call: telephone-event is offered and not used.** No DTMF is sent;
  received events are dropped. Why: the task asked for the offer; menus
  ("press 1") are not part of a call to a person. Cost if wrong: a number
  behind a menu cannot be passed.
- **Call: inside the call, a BYE from the other side is answered 200 and is
  "hung up"; OPTIONS is answered 200; a re-INVITE is answered 200 with the
  same session** (and the address its SDP names is taken as the new place
  to send audio); anything else gets 501. Cost if wrong: hold, transfer and
  session timers that need UPDATE are not handled.
- **Call: BYE is sent again up to four times over 3.5 s, then given up**,
  where section 17.1.2 would go on for 32 s. Why: `call_end` should not
  hang for half a minute. Cost if wrong: on a very lossy link the provider
  may not hear the BYE and bills until its own timeout.
- **Call: the dialog is written to `sip.json` in the state folder while a
  call is open** (Call-ID, tags, target, routes, CSeq, the server's
  address; no password, no audio). A callmcp that finds a call left open by
  one that was killed sends BYE from it. Why: a dead process stops sending
  audio but the provider may keep the call up, and billing it. Cost if
  wrong: the BYE comes from a new port, and a strict provider answers 481;
  the call then ends by the provider's own timeout. The sentence "I can't
  continue this call" cannot be said in that case: the audio path died with
  the process.
- **Call: a call has a longest time, `max_minutes`, 10.** After it,
  `call_say` and `call_listen` fail, so the server says "I can't continue
  this call. Goodbye." and ends it. Thirty seconds later, if nothing did,
  the carrier sends BYE by itself. Why: a real call costs money by the
  minute, and the first piece had no limit. Cost if wrong: a long call the
  owner wanted is cut; the setting goes to 60.
- **Call: the dialog file is acted on whether or not the server knows the
  call's name.** The seam gains `sweep`: the server, holding the state
  folder's lock, asks the carrier to end whatever an earlier process left
  open. Why: a callmcp killed while the opening is being spoken has not yet
  written the carrier's name for the call into `open.json`, and the call is
  up. Cost if wrong: none seen; the lock means no live callmcp has a call.
  Not covered: a callmcp killed while the phone still rings. Nothing is
  written before the answer; the provider gives the attempt up when its
  answer is never acknowledged (some 32 s).
- **Call: BYE is sent 300 ms after the last sound.** Why: the other side
  plays sound a little after it arrives, and a BYE that overtakes the end
  of "Goodbye." would cut it. Cost: every `call_end` takes 300 ms longer.
- **Call: `callmcp check` sends the server one OPTIONS request** and says
  what status came back, or that nothing did. Nothing came back is not an
  error: some providers do not answer OPTIONS from an account. Why: it is
  the one question that costs nothing and shows whether the address is
  right. It places no call and does not contact the speech services, where
  a hosted one would bill for the question. Cost if wrong: `check` is not a
  proof that a call will work; the README says so.
- **Call: `trace` writes every SIP message sent and received to a file in
  the state folder.** Why: the first contact with a real provider will go
  wrong in some way, and this is how one sees which. Cost if wrong: the
  file holds numbers and digest hashes; it is off unless named.

### NAT

- **Call: symmetric RTP (RFC 4961) and `rport` (RFC 3581), nothing more.**
  Audio is sent from the port it is received on, and the Via asks for
  answers to come back to the port the request came from. A little is sent
  on both sockets all the time (silence as RTP every 20 ms; an empty line
  on the SIP socket every 15 s, while it rings too) so that the NAT's
  bindings stay.
  This works when the provider sends its audio back to wherever ours came
  from ("comedia", "far-end NAT traversal"), which trunk providers
  commonly do. The address in our SDP and Contact is the machine's own
  address on its network, not the public one.
- Not handled: a provider that sends audio to the address written in the
  SDP (it needs STUN, ICE or a known public address: none is built); two
  layers of NAT with different mappings per destination when the provider
  sends audio from another address than the one in its SDP; SIP ALGs in
  routers that rewrite messages; IPv6.
- **Call: audio is accepted only from the IP address the SDP answer
  named**, any port. Why: nothing else has a reason to send to that port.
  Cost if wrong: a provider whose audio comes from another address than
  its SDP says is not heard; the call would be silent on our side.

## Audio

- **Call: G.711 µ-law only (PCMU, payload type 0).** Why: every provider
  carries it and it needs no library. Cost if wrong: none seen for PCMU
  itself; a trunk limited to A-law (some European ones) answers 488.
- RTP as in RFC 3550 section 5.1: 12 bytes, version 2, a random first
  sequence number, timestamp and SSRC; 160 samples a packet, one packet
  every 20 ms (RFC 3551 section 4.2). The marker bit is 0: silence is sent,
  not suppressed.
- **Call: no jitter buffer, no RTCP.** Packets are taken in the order they
  come; one that is older than the last is dropped; a gap is filled with
  silence. Why: what is heard goes to speech-to-text, not to an ear. Cost
  if wrong: on a bad link words are damaged before recognition; a provider
  that ends calls without RTCP reports would end ours.
- **Call: text-to-speech is asked for `wav`, and 16-bit PCM WAV is the one
  format read**, mono or stereo, any rate. Why: of the six formats the
  endpoint lists, wav and pcm need no decoder, and only wav says its own
  sample rate (the reference does not state the rate of either), so a
  local server with another rate still works. A data chunk whose length
  says more than the file holds is read to the end of the file (streamed
  WAV). Cost if wrong: a server that ignores `response_format` and sends
  mp3 is refused as "not audio callmcp reads".
- A sentence that comes back from text-to-speech as no sound at all is a
  failure, not a sentence said.
- **Call: resampling to 8 kHz is a windowed sinc** (Hann window, cutoff at
  0.45 of the lower rate, 16 zero crossings each side), computed directly
  for each output sample. Why: dropping samples would fold everything above
  4 kHz into the voice. Cost if wrong: about a hundred multiplications a
  sample; a tenth of a second for a sentence.
- **Call: a number in a sentence is spoken digit by digit.** "+38610000199"
  is given to text-to-speech as "plus 3 8 6 1 0 0 0 0 1 9 9". The log keeps
  the sentence as written. Why: the callback number is in the opening, and
  a voice would otherwise read it as a quantity. Cost if wrong: in another
  language than English "plus" is the wrong word.

## Turns

- **Call: what is heard is cut into turns by loudness.** µ-law is decoded
  to 16-bit samples; a 20 ms frame whose RMS is above `level` (500 of
  32767, about -36 dB) is loud. Three loud frames in a row start a turn,
  which also takes the 200 ms before them. `pause_ms` of quiet (700) ends
  it. A turn longer than `longest_s` (30) is cut there and the rest is the
  next turn. A turn with less than 100 ms of loud frames is dropped. Why:
  it is the least that works and has no model in it. Cost if wrong: a
  noisy line is one endless turn, cut every 30 s; a quiet speaker is not
  heard; someone who pauses mid-sentence is cut in two. The three numbers
  are settings because they will need tuning on a real line.
- Each turn goes to speech-to-text as a WAV file (8 kHz, mono, 16-bit) in
  a multipart form; the `text` of the JSON answer is what `hear` returns.
  An empty text is "nothing was said". Turns wait in a queue of eight
  while the agent is busy; a ninth drops the oldest.
- **Call: `hear` waits past its time for a turn that has started.** Why:
  returning "said nothing" while the person is mid-sentence would have the
  agent talk over them. Cost: `call_listen` can take up to `longest_s`
  longer than asked.
- **Call: barge-in.** While a line of the agent's is playing, 240 ms of
  loud frames from the other side stop it. `say` then reports how much was
  played. The agent is told ("they started talking after 1.2 s of 3.4 s;
  the rest was not said"), and the log's line for that turn says so. Why:
  talking over a person is the mark of a machine that does not listen.
  Cost if wrong: a cough or line noise cuts a sentence; the agent has to
  say it again.
- **Call: the fixed sentences are not interrupted**: the opening, "Yes, I
  am an AI assistant…", the goodbye and "I can't continue this call". The
  seam gains `sayWhole` for them. Why: the opening is the disclosure the
  law asks for; "Hello? Hello?" from the person called must not cut it.
  What they say meanwhile is still heard and becomes a turn. Cost if
  wrong: the tool talks over the person for the ten seconds of the
  opening.
- **Call: the opening's audio is fetched before the INVITE is sent.** Why:
  a call must not be answered into silence while a speech service thinks,
  and a speech service that is down then costs no call. Nothing is sent
  as audio before the opening but silence. Cost: starting a call takes one
  text-to-speech request longer.
- **Call: a failure of either speech service in a call ends the call**, by
  the existing path: the tool tries to say "I can't continue this call"
  (which needs text-to-speech, so it may not be said) and hangs up. Why: a
  call must not go on deaf or mute. Cost if wrong: one bad answer from a
  speech server ends a call that could have gone on.
- **Call: `call_stop_notes` does not stop speech-to-text.** It stops the
  log, as before. Why: without recognition the call cannot go on at all.
  Cost if wrong: this is the weak point against the calls spec's rule that
  an objection stops the notes. Someone who objects to being transcribed,
  and not only to notes being kept, is still transcribed until the call
  ends; with a hosted service, by a third party. The README says so under
  Limits. The honest answer to such an objection is to end the call, which
  the tool descriptions already offer.
- No audio is written to disk anywhere. A turn's samples are zeroed after
  they were sent to speech-to-text.

## What leaves the machine

Signalling and both voices go to the SIP provider, unencrypted. Every
sentence spoken goes to the text-to-speech service as text; everything the
other person says goes to the speech-to-text service as audio. With local
speech servers those two stay on the machine. With hosted ones they do
not, and the calls spec's warning applies: live transcription by a third
party is treated as recording in some places, and the household exemption
does not cover whoever runs it. The README says this where the settings
are.

## Stand-ins and tests

Python 3, standard library only, in `callmcp/scripts`:

- `tonecode.py`: text as sound. Each byte is two tones of 20 ms, one of
  sixteen between 600 and 2850 Hz for each half byte, between marker tones
  at 3100 Hz. It survives µ-law, resampling and being cut by silence, and
  is decoded with the Goertzel algorithm. It also holds its own µ-law,
  written apart from the Zig one, so each checks the other.
- `speechd.py`: both speech endpoints. Text-to-speech answers a 24 kHz WAV
  of the tone code (so the resampler is in the loop); speech-to-text
  decodes one. It can demand a key.
- `sipd.py`: a SIP server and a callee from a script. It challenges every
  INVITE with digest and checks the answer with Python's own MD5, sends
  100, 180 and 200, plays its lines as RTP, decodes what it is sent, and
  prints one line for everything that happens.

`scripts/smoke.sh` gains a SIP part: a whole call (a lost INVITE sent
again, the opening first and not cut by someone talking over it, a reply
heard, a barge-in, the robot question, goodbye, a BYE that is challenged,
the log), busy, not answered, declined, an unknown number, the other side
hanging up, a wrong password, a wrong key, no text-to-speech, a call left
open by a killed callmcp. Unit tests: SIP messages, digest (the examples of RFC 2617 and
RFC 7616), SDP, RTP, µ-law, the cutter, WAV, resampling, the speech
requests, the settings.

- **Call: the whole calls over SIP in the smoke script are skipped on
  Windows.** The code compiles there and the unit tests run, one of them a
  UDP round trip on 127.0.0.1; the five checks of the file run too. Why: I
  had no Windows machine, and a first run of forty checks that depend on
  timing should not happen in CI. Cost if wrong: a fault in the Windows
  socket calls that the one round trip does not show. On Linux the smoke
  script runs whole; I had no Linux machine either, so its first run there
  is CI's.

## Sources

Fetched on 2026-12-03 and read for the details used:

- RFC 3261, SIP: sections 8.1.1 (the header fields of a request, the
  `z9hG4bK` branch, Max-Forwards 70), 8.1.3.5 and 22 (retry after 401 and
  407, digest in SIP), 9.1 (CANCEL), 12.1.2 and 12.2.1.1 (the dialog,
  requests in it), 13.2.2.4 (ACK for 2xx), 15 (BYE), 17.1.1 to 17.1.3 (the
  client transactions, timers, ACK for non-2xx), 18.3 (framing), 20
  (compact header names), 21 (status codes).
  https://www.rfc-editor.org/rfc/rfc3261.txt
- RFC 2617, digest: 3.2.1, 3.2.2, and the example in 3.5.
  https://www.rfc-editor.org/rfc/rfc2617.txt
- RFC 7616, digest again: 3.2 to 3.4 (MD5 kept, not recommended; which
  values are quoted), the MD5 example in 3.9.1.
  https://www.rfc-editor.org/rfc/rfc7616.txt
- RFC 3581, rport. https://www.rfc-editor.org/rfc/rfc3581.txt
- RFC 8866, SDP: section 5. https://www.rfc-editor.org/rfc/rfc8866.txt
- RFC 3264, offer and answer: sections 5.1, 6, 7.
  https://www.rfc-editor.org/rfc/rfc3264.txt
- RFC 3550, RTP: section 5.1. https://www.rfc-editor.org/rfc/rfc3550.txt
- RFC 3551, the audio profile: 4.1, 4.2, 4.5.14, table 4.
  https://www.rfc-editor.org/rfc/rfc3551.txt
- RFC 4733, telephone-event: 2.3, 2.4.1, 2.5.1.1.
  https://www.rfc-editor.org/rfc/rfc4733.txt
- RFC 4961, symmetric RTP: sections 3 and 4.
  https://www.rfc-editor.org/rfc/rfc4961.txt
- G.711 µ-law: the tables on https://en.wikipedia.org/wiki/G.711 (the
  ITU's own text was not fetched).
- The OpenAI API reference, "Create speech" and "Create transcription":
  https://developers.openai.com/api/reference/resources/audio/subresources/speech/methods/create
  and
  https://developers.openai.com/api/reference/resources/audio/subresources/transcriptions/methods/create
  (the old `platform.openai.com/docs/api-reference/audio` address
  redirects there). Used: the JSON fields `model`, `input`, `voice`,
  `response_format`; the form fields `file`, `model`, `language`,
  `response_format`; the `text` field of the answer. The speech page lists
  the model families as due to shut down on 2027-01-06 and does not state
  the sample rate of `wav`.

Not read: RFC 3263 (finding a SIP server by DNS), RFC 3711 (SRTP), RFC
5626 (keeping a flow open), RFC 4028 (session timers). None is built.
The WAV layout (RIFF, `fmt `, `data`) is from memory.

## What the tool still cannot enforce

Everything in the first piece's list, and:

- That the shown number is the owner's.
- What a hosted speech service keeps.
- That speech-to-text heard right. A wrong transcript is what the agent
  acts on and what the log keeps.
- That the robot question is caught: it is matched on the transcript, in
  English.

## Built

2026-12-03, on macOS (arm64), Zig 0.17.1: all of the above. 101 unit tests
(41 before) and a smoke script of 109 checks (59 before); the 59 and the 41
are unchanged and pass. The smoke script was run five times in a row
without a failed check. The program and its tests compile for x86_64 Linux,
arm64 Linux and x86_64 Windows; they were not run there.

Changed outside the new files: `carrier.zig` (the seam gained `sayWhole`,
`cutShort`, `sweep` and the mark `spoken`, all optional, so the stand-in
carrier and the carrier in memory are as they were; failed starts are
sorted into not placed, counted, unknown), `server.zig` (uses them; says
when a line was cut short; logs busy, declined, no answer, no audio; tells
the agent whether calls are real), `config.zig` (`carrier = sip`, `[sip]`,
`[speech]`), `main.zig`, `http.zig` (a request can name its content type),
`sock.zig` (UDP).

## Not verified

- Anything against a real SIP server, a real phone, a real speech service,
  or a real voice. Not one of the wire formats has been accepted by
  software other than my own stand-ins. `sipd.py` checks the digest answer
  with Python's MD5 and the two RFC examples are unit tests; everything
  else about SIP is my reading against my reading.
- NAT. Every test ran on 127.0.0.1.
- Linux and Windows, beyond compiling.
- The longest time of a call (`max_minutes`): the code is there, the least
  setting is one minute, and no test waits that long.
- A re-INVITE, a 407 from a proxy, MD5-sess in a real exchange, a strict
  route, packet loss, packets out of order, a stereo or 44.1 kHz voice in
  a call: unit tests or code only.
- How a real voice reads "plus 3 8 6 …", and whether 240 ms, 700 ms and a
  level of 500 suit a real line.
- The laws. See the calls spec.

## Not in this piece

Later the same day REGISTER and calls coming in were built:
[the incoming spec](2026-12-03-callmcp-incoming-design.md). The list below
is as it stood before that.

TCP, TLS, SRTP, REGISTER, IPv6, STUN, ICE, DNS SRV, RTCP, DTMF, A-law or
any other codec, a jitter buffer, early media, hold and transfer, calls
coming in, comfort sound while the model thinks, recognising objections in
what was heard, other languages for the fixed sentences and the word
lists, a checked premium-rate table.
