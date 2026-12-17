# Your phone

harness can ring your own phone when an urgent alert has had no answer.
The call goes through [Twilio](https://www.twilio.com/): harness asks
Twilio to place it, Twilio does the hearing and the speaking
(ConversationRelay), and what crosses to harness is text.

**State: experimental.** It is tested against a stand-in of Twilio's API
and a stand-in for the call's WebSocket only. It has not placed a real
call yet, so expect the first real setup to turn something up, and
please report it.

It is off until you set it up, and even then nothing rings unless an
urgent trigger or workflow has a `call` step in its `escalate` line.

## What a call is

```
03:12  Butler, in your chat:  Water leak: Sink leak, Kitchen.   [Close the water main] [Ignore]
03:15  Your phone rings.
       "Hello, this is your assistant, an AI. I'm calling because
        something urgent has had no answer."
       "Water leak: Sink leak, Kitchen. Say yes, or press 1, for: Close
        the water main. Say no, or press 2, for: Ignore."
       You: "Yes."
       "All right, I'm going ahead. Goodbye."
03:15  Butler, in your chat:  Water main closed (it reports closed).
```

- **Who is called.** The one number `[phone] owner` names. No other
  number is ever called: not a member's, not one a message, a page or
  the model names. The one exception is yours to switch on, for a
  made-up home: [try calls](#try-calls-for-showing-it).
- **The first sentence** always says an AI is on the line. It is fixed
  in the program.
- **One alert, one call.** A call is about the alert that placed it and
  nothing else. It takes no other request.
- **What counts as an answer.** A short, plain yes or no, or a key: 1
  for yes, 2 for no, 9 to hear it again. A question, a long sentence, or
  a sentence with both a yes and a no in it is asked again, up to three
  times; then the call ends and the alert stays open in your chat. A
  call is a poor place to guess an approval.
- **What an answer does.** Exactly what a tap on the question's button
  does, and it is logged as yours, with `via: phone`. For a post with no
  question ("The smoke alarm in the hall went off.") you say you're on
  it, or press 1, and it stops being passed on. An approval's yes is
  "allow once": "always" can't be said on a call.
- **What is not read out.** An alert marked private is not read on the
  phone: the call says it waits in your chat, and ends. A question that
  wants an answer in your own words is read out and left in your chat.
- **Silence.** After about nine seconds of nothing the call asks whether
  you are there; after nine more it ends. Nobody picking up, or a call
  that brought no answer, is said in your chat. The escalation's later
  steps still come.
- **Why your yes on this call is taken.** harness placed the call
  itself, to your own number, and the call carries a key made for that
  one call. A call that doesn't carry it is ended without a word. Calls
  *to* harness are not answered at all for now: a caller's number is no
  proof of who is calling.

No audio is kept by harness, and no transcript of what you say: the log
has that a call was placed, whether it was answered, and the answer
taken. The alert's text is sent to Twilio so that it can be spoken; see
Twilio's own terms for what it keeps.

## What it needs

These are yours to do; harness does none of them.

1. **A Twilio account** with a voice number, and ConversationRelay
   allowed on it (Twilio asks you to accept its terms for AI features in
   the Console first). Calls cost what Twilio charges for them.
2. **The account's auth token**, stored on this machine:

   ```
   harness secret add twilio
   ```

3. **A public `wss://` address** that reaches harness. Twilio dials only
   `wss://`, and harness listens plainly on this machine
   (`127.0.0.1:8772`), so your own tunnel or reverse proxy stands in
   front and gives it its TLS, as for WhatsApp.

## Settings

```ini
[phone]
account = ACxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx   ; the Twilio account's id; not set: off
from = +15550100002                             ; your Twilio number
owner = +15550100001                            ; your own number
url = wss://calls.example.com/phone             ; the public address Twilio dials
; listen = 127.0.0.1:8772                       ; where a call's WebSocket listens
; language = en-US                              ; spoken and heard (pl-PL for Polish)
; ring_seconds = 30                             ; how long it rings
; max_seconds = 120                             ; a call's longest
; token = twilio                                ; the stored secret's name
```

Then name the call as a step of an escalation
([Emergencies](butler.md#emergencies)), for everything urgent or for one
trigger or workflow:

```ini
[butler]
escalate = 3m call, 10m anna       ; your phone after 3 minutes, then Anna after 10
```

`/setup escalate 3m call, 10m anna` does the same from the chat. `call`
may come once in a line, anywhere in it. In an `escalate` line `call` is
always your phone, so a household member named `call` can't be a step.

A setup file (`harness setup export`) leaves the account's id and both
numbers out, as it does your WhatsApp numbers.

`/status` has a line for it: "Phone: an urgent alert's call step rings
the number ending 0001; calls are served on 127.0.0.1:8772." or why it
doesn't run. Calls are served by `harness run` only.

## Calls to your number

Off until you ask for it:

```ini
[phone]
dial_in = on
dial_seconds = 300    ; the longest such a call may last
```

With it on, a call to your Twilio number is answered. The first sentence
says an AI answers. Then one of two things happens.

**Anyone can leave a message.** What the caller says is kept as the
phone heard it, up to 1,500 characters, and when they hang up it goes to
your chat: "Someone called from a number ending 0077 and left a message.
As the phone heard it:" and their words in quotes. No model reads a
message, so nothing a stranger says can make harness do anything. The
caller's number is shown by its last four digits only, and it proves
nothing: a caller can show any number.

**A caller who keys the PIN talks to the agent.** They key the PIN and
then the hash key (a star starts over). harness says how many questions
wait for your answer in the chat, and from then on what the caller says
is answered by the agent, the way a voice in the house is
([Home Assistant](homeassistant.md)): the main agent's tools, your
permissions as they are, no memory, nothing of your files or
conversations. A PIN is no proof of who is calling, so:

- anything guarded (a lock, the alarm, money, a tool you keep) still
  becomes a question in your chat, and a yes said on the call approves
  nothing;
- three wrong PINs end the call; five in a row, over any calls, and no
  PIN is taken for an hour (your chat says so). Messages are still
  taken.

"Goodbye" or "that's all" ends the call. So do two silences, and
`dial_seconds`.

Two secrets, both yours to store:

```
harness secret add twilio-dial-in    # a long random text of your choice
harness secret add phone-pin         # 6 to 8 digits
```

Without the first, calls are not answered. Without the second, only
messages are taken. Then point your Twilio number at this TwiML (a TwiML
Bin will do), with your address and the first secret in it:

```xml
<Response>
  <Connect>
    <ConversationRelay url="wss://calls.example.com/phone" dtmfDetection="true">
      <Parameter name="key" value="THE-TEXT-YOU-STORED-AS-twilio-dial-in"/>
    </ConversationRelay>
  </Connect>
</Response>
```

harness says the greeting itself, so the TwiML needs none. One call at a
time: while one is going, another caller is turned away, and a call step
of an alert says so in your chat and goes on to its next step.

## Try calls, for showing it

`[phone] try_calls = on` is for a home made up to show harness to someone
else: a hackathon's judges, a friend. It is off as harness comes, and it
does not belong in the data folder you live in. With it on, whoever has
the code can make harness ring a phone number they type, and then talks
to the agent of that data folder as a guest.

```ini
[phone]
; ... the lines from "Settings" above ...
try_calls = on
; try_prefixes = +1          ; numbers that may be rung begin with one of these (+1, +48)
; try_per_day = 20           ; try calls a day at most
; try_seconds = 180          ; a try call's longest
; try_alert = Water under the kitchen sink.
```

```
harness secret add phone-try       # the code the page asks for; give it with the link
```

The page is at the calls' address with `/try` added: for
`url = wss://calls.example.com/phone` it is
`https://calls.example.com/phone/try`. Your tunnel or proxy already
passes that path to `listen`.

What happens:

1. The page asks for a phone number and the code, and says what the call
   is: one call, by an AI, about a practice alert in a made-up home.
2. With the right code, harness asks Twilio to ring that number. The
   greeting says it is a demonstration call from an AI, and that someone
   asked for it on the web for this number.
3. The call reads the practice alert (`try_alert`) and asks as a real
   alert's call does: "Say you're on it, or press 1". No alert is raised
   and nobody else is told: it is said only on this call.
4. After the answer the guest can ask the agent things until they say
   goodbye or `try_seconds` are over. The agent is told the caller is a
   guest in a made-up home. It has the agent's tools and no memory, files
   or conversations, as after a PIN. A guarded action (a lock, a valve,
   money) still becomes your question in the chat, titled "A guest on a
   try call asked to ...", and nothing said on the call approves it.

What keeps it from being misused:

- **The code.** Nothing is rung without it. Ten wrong codes in a row
  stop try calls for an hour, the right code included, and your chat
  says so.
- **Which numbers.** Only numbers that begin with one of `try_prefixes`,
  and never +1 900 or +1 976. Set your Twilio account's own geographic
  permissions to the same countries: that is the limit Twilio enforces.
- **How many.** `try_per_day` calls a day, two a day to one number, one
  call at a time. The counts are kept in memory: a restart of harness
  starts them again.
- **What is kept.** The number is held for the call and, as a hash, for
  the day's count. The log has its last four digits. The page is told
  only whether the call was placed, never why Twilio refused one.

Each try call costs what a Twilio call to that number costs, on your
account. `/status` says how many were placed today.

### A made-up home to ring from

[homemcp](../../homemcp/)'s stand-in, `homemcp-sim`, plays a flat with 17
devices in 5 rooms, a leak sensor under the kitchen sink and a guarded
water main among them. With it the try call has something to talk
about: "is the back door closed?", "turn on the living room light", and
"close the water main", which waits for your yes in the chat.

```
cd homemcp && zig build -Doptimize=ReleaseSafe
./zig-out/bin/homemcp-sim ha 8123 not-a-real-token &
```

In a data folder of its own (`HARNESS_HOME=/path/to/a/new/folder`), with
a model's key stored as in [setup.md](setup.md), `mcp.ini` gets:

```ini
[home]
command = /path/to/homemcp /path/to/homemcp/examples/ha.ini
secret = HA_TOKEN:homeassistant
money = home_guarded
amount = home_guarded:none
```

`harness secret add homeassistant` takes the stand-in's token
(`not-a-real-token` above). Then the `[phone]` lines with `try_calls =
on`, `harness secret add twilio`, `harness secret add phone-try`, and
`harness run`.

This has run against stand-ins of Twilio only. No try call has rung a
real phone.

## What can go wrong

- **Twilio refuses the call** (a number not verified on a trial account,
  no balance, a wrong token): your chat gets "I couldn't ring your phone
  about it:" with Twilio's own sentence and code.
- **The address doesn't reach harness**: the phone rings, you pick up,
  and Twilio has nothing to connect to. Your chat gets "I rang your
  phone about it, and nobody picked up." after the ringing time. The log
  has no "phone call" line for it.
- **Your voicemail picks up.** harness can't tell it from you: the alert
  is read to your voicemail, nothing is heard back, and the call ends
  after the two silences. Your chat says the call brought no answer. An
  alert you would not want on your voicemail should be marked private or
  have no call step.
- **Twilio's signature.** Twilio signs the request that opens the
  WebSocket. harness checks it and logs what it found (`signature` in
  the "phone call" line), but doesn't refuse on it yet: which address
  Twilio signs for a WebSocket is not on its pages, and this has met no
  real call. The key in the call is what keeps strangers out.
- **One call at a time.** A second alert that comes to its call step
  while a call is going says so in your chat and is not rung.
