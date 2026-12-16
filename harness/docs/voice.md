# Voice

**State: experimental.** Voice notes, Home Assistant's voice and the
speakers are tested against stand-ins of Telegram, a transcription
service and Home Assistant. None has met the real one yet.

## Voice notes

Send a voice note (or an audio file) in your chat with the bot or one of
its topics: harness fetches it from Telegram, has it transcribed, shows
what it heard in one quoted line, then answers as if you had typed it.

```
You:     🎤 0:04
Butler:  "turn the heating up a bit in the living room"
         Living room heating is at 21.5 °C (was 20.5).
```

Transcription goes to a service that speaks OpenAI's `POST
/audio/transcriptions` (multipart: the audio, `model`, `language`), set
in `config.ini`, its key stored like a model provider's:

```ini
[voice]
provider = groq                  ; openai, or a [provider NAME] with api = openai
model = whisper-large-v3-turbo   ; the service's transcription model
language = pl                    ; the language you speak; leave it out to have it found

[provider groq]
api = openai
url = https://api.groq.com/openai/v1
```

Then `harness secret add groq` and `/reload`.

| Service | Settings | Cost (2026-11) | Notes |
|---|---|---|---|
| Groq | as above | about $0.04 an hour of audio; at least 10 s billed a note | about half a second for a short note; Whisper large-v3 turbo |
| OpenAI | `provider = openai`, `model = gpt-4o-mini-transcribe` (or `gpt-4o-transcribe`); no section; `harness secret add openai` | $0.18 an hour (mini), $0.36 (gpt-4o-transcribe) | 1–2 s for a short note |
| whisper.cpp on your machine | `[provider whisper]` with `api = openai`, `url = http://127.0.0.1:8090/v1`, `auth = none`; `provider = whisper`, any `model` | free | the audio never leaves the machine; run `whisper-server -m ggml-large-v3-turbo.bin --port 8090 --convert --inference-path /v1/audio/transcriptions` (`--convert` needs ffmpeg: Telegram's notes are OGG/Opus); 1–3 s a note on Apple Silicon, too slow on a Raspberry Pi |

At 30 notes of 20 s a day (about 10 minutes) Groq costs about $0.20 a
month and OpenAI's mini about $0.90. All three understand Polish; set
`language = pl` (it helps short notes), and try a few of your own notes
on each before you pick: how well they hear you matters more than the
price.

- **What is taken.** Notes of up to 2 minutes and 20 MB (the most
  Telegram lets a bot download); a longer one gets one line saying so,
  and nothing is downloaded. Without `[voice]` a note gets a line saying
  how to set it up. `config.ini` refuses a provider that doesn't speak
  OpenAI's format and a `[voice]` without a model.
- **What you see.** The quoted line comes first, without a sound, then
  the answer. A note is a message: it waits its turn like typed text (a
  message you type after it comes after it), it never runs a `/command`
  (in a live session on a desktop its plain commands, such as "scroll
  down", are done as when typed: [Desktop use](desktop.md#live-sessions-experimental-macos)), and
  the agent is told it was spoken, so a misheard word may be asked about.
  A voice note in reply to a question's message answers it, as a typed
  reply does.
- **Privacy.** The audio is held in memory while it is transcribed, never
  written to disk or to the log. The words are logged as typed messages
  are (in a private conversation, sizes and hashes only), after a `voice
  note` line with its length, bytes, service, model and time.
- **Errors** read like the model's: a missing key names the secret to
  add, a refused key (401, 403) names the secret it was stored as, a rate
  limit (429) says to try again later, nothing is sent twice.

Spoken replies come later.

## Home Assistant's voice

People at home can speak to Home Assistant's voice satellites (Voice
PE, ESPHome and Wyoming satellites, Home Assistant's phone and watch
apps) and harness answers: Home Assistant hears the wake word, turns
speech into text and reads the answer aloud; harness is the agent in
between. Polish works, as every language your speech-to-text and
text-to-speech speak.

```
Kitchen:  "Okay Nabu, is the back door closed?"
Speaker:  "Yes, the back door is closed."
Hall:     "Okay Nabu, unlock the front door."
Speaker:  "I've asked the owner on their phone."
You:      Someone in Hall asked by voice to unlock the front door.
          Anyone in a room can speak: harness can't tell who it was.
                                             [Unlock] [No]
```

**Setting it up** (Home Assistant 2026.8 or later):

1. Make a token of at least 16 characters (`openssl rand -hex 24` makes
   one) and store it: `harness secret add ha-agent` (typed, not shown).
2. Home Assistant on another machine: set this machine's address on your
   network in `config.ini`, then `/reload`:

   ```ini
   [voice_agent]
   listen = 192.168.1.20:8765        ; default 127.0.0.1:8765: this machine only
   ```

   `/status` says `Voice agent: Home Assistant's requests on
   192.168.1.20:8765.` It runs with `harness run`.
3. In Home Assistant: Settings, Devices & services, Add integration,
   **llama.cpp**. URL `http://192.168.1.20:8765/v1`, API key the token,
   model `harness`.
4. Its options (the cogwheel): paste these two lines into
   **Instructions**, so harness hears the room and the language:

   ```
   Room: {% if llm_context.device_id %}{{ area_name(llm_context.device_id) }}{% endif %}
   Language: {{ llm_context.language }}
   ```

   **AI tools**: none (harness reaches the home through homemcp; Home
   Assistant's tools only make each request bigger and slower).
5. Settings, Voice assistants, your assistant: the conversation agent
   is the llama.cpp one; keep **Prefer handling commands locally** on, so
   "turn on the kitchen light" stays Home Assistant's own and instant,
   and what it doesn't know comes to harness. Put each satellite in its
   area: that is the room harness hears.

**What speech may do.** Anyone in a room can speak (a guest, a child,
the TV), so speech is a room, `room:NAME`, never a person: NAME is the
area's name in lower case with spaces as `_` (`room:living_room`,
`room:łazienka`), `room:unknown` without one. It has the household's
rights (as members: [Household](household.md)), decided by `[room]` and `[room:NAME]`
sections:

| | |
|---|---|
| Alone | web search; homemcp's `home_state` and `home_set` (reading the home, and lights, plugs, heating and blinds within the home file's limits) |
| Asked of you, every time | money tools, homemcp's `home_guarded` among them (locks, alarms, valves, the garage), and every other MCP tool |
| Alone, one a minute | `announce`: a line on the house's speakers, at most one a minute from each room, never in quiet hours and never what is not said aloud (below) |
| Not at all | reading web pages (`fetch`, `browse`); waiting on a device (`home_wait`: an answer is spoken within seconds, and homemcp serves one call at a time) |
| Never, whatever the rules | commands, files, memory, `history`, `web` with your logins, `skill`, `delegate`, `ask_owner`, setting up triggers, workflows or definitions, posting anywhere |

A `[member]` line never reaches speech, nor a `[room]` line a member;
for speech, the shared part of `rules` and `[agent:…]` sections only
deny or ask; no grant covers it. A room's section is written as its who
is (`[room:Kitchen]` or `[room:kid's_room]` would never match, so
`rules` refuses them).

```
[room:kids_room]
ask mcp */home_set *
deny mcp home/announce *
```

**When you are asked.** Nothing guarded is approved by voice: a "yes"
said in the room is only words. You get one message in your chat:
where it was said, that harness can't tell who spoke, and [Unlock]
[No] (no "Allow 24 h"; a reply in words says no). The speaker says in
one sentence that you were asked, and the run doesn't wait. Your tap
makes that exact call (the gate decides it again) and adds what the
device said to your message; nothing more is said in the room. The
calls waiting for you are kept in `state/room-asks`, five a room at
most; the same call asked again is the same message.

**How it answers.** In a sentence or two, in the language spoken, made
for the ear: no lists, marks or links, at most 400 bytes. It runs
beside your chat (your long turn doesn't hold a speaker up), one room at
a time, with harness's own instructions for speech (not
`agents/main.md`'s), the main definition's tools and model
(`[voice_agent] model` picks another), no memory or history,
and at most `[voice_agent] seconds` (20; Home Assistant itself waits
much longer). A follow-up within five minutes ("and dimmer") keeps its
conversation. Past its time it says so; harness's few own lines are in
Polish or English. Speech is logged as runs `speech` in the conversation
`home`, by `room:NAME`, with a `speech` line each (room, language,
milliseconds); never written to memory.

**Asking back.** When a request is unclear ("turn on the light", with
three lights in the room) the answer is one short question. Home
Assistant keeps the satellite listening after an answer that ends in a
question mark, so the person answers without the wake word; harness
opens no microphone of its own.

```
Salon:    "Okay Nabu, turn on the light."
Speaker:  "Which light, the lamp or the ceiling?"
Salon:    "The lamp."
Speaker:  "The lamp is on."
```

- One question, then an answer: the words that follow in the same Home
  Assistant conversation are the reply, and the next answer never ends
  as a question (harness ends it with a full stop), so the microphone
  closes.
- The reply has `[voice_agent] ask_seconds` (30; 5 to 120) to come. Later
  words start afresh: a "yes" a minute later answers nothing. `ask_seconds
  = 0` turns asking back off.
- A request without Home Assistant's conversation id gets no question.
- A question back approves nothing: a guarded call is still your tap on
  your phone, and a "yes" said in the room is only words.
- The log has `speech asked back`, `speech answer` and `speech question
  expired` lines.

**The endpoint**, for those who look: `POST /v1/chat/completions` and
`GET /v1/models` (one model, `harness`) only, anything else 404 or 405;
`Authorization: Bearer TOKEN` compared as SHA-256 digests in constant
time before a body is read, else 401; a request over 256 KB 413; JSON,
or server-sent events when the request streams. Home Assistant's tools,
`max_tokens`, `temperature` and model are ignored. The listener binds
only the address `listen` names: an IP address and port, never a name,
`0.0.0.0`, `::` or an IPv4 address written as IPv6; `listen = off`
switches it off. The token is never
logged and is masked like every secret.

### Saying things on the house's speakers

homemcp's `announce` tool says a short message on the speakers the home
file allows (see homemcp's README). A trigger says a line aloud for each
event with `announce` (three at most at once, each event once however
often it is retried), filled like `say`, in the event's room when it
names one (homemcp's changes do: the room's speakers, else every one),
beside its action: the post never waits for the speakers.

```ini
[leak]
mcp = home resource home://device/sink_leak
match = text has "to":"wet"
urgent = yes
say = Water under the kitchen sink.
announce = Water under the kitchen sink.
```

The line is yours (written in `triggers.ini`), so it needs no rule; a
`deny mcp home/announce *` stops it. A run, or a workflow's tool step,
calls `announce` like any MCP tool (`allow mcp home/announce *` under
`[trigger:NAME]`, `[schedule:NAME]` or `[workflow:NAME]` lets it).
Speech in a room says its line without asking you, one a minute from
each room (a second within the minute is refused and logged); a `deny`
or `ask` line under `[room]` takes that back. During quiet hours only
urgent triggers and workflows speak: the rest of what runs nobody watches,
and speech in a room, say nothing on the speakers (a call refused, a line
not said, both logged; speech's own answer is still spoken where it was
asked); your own runs and commands you run by hand speak whenever.

**Which speakers.** The ones homemcp's home file lets announce: a voice
satellite, a media player with text-to-speech (a Nest or Google Home
speaker is one), an Echo through its notify entity (`kind = notify`).
homemcp's README, "Speakers: announce", has each.

**A schedule says a line too**, in a room when it names one, else on
every speaker:

```ini
[bedtime]
at = 20:50
say = Bedtime in ten minutes.
announce = Bedtime in ten minutes.
room = Kids room
```

**Nothing private is said aloud.** harness can't tell who is in a room,
so every speaker counts as a shared room. Before any rule is read,
harness refuses to say:

- anything from a private conversation (`/private`);
- anything from the conversation `email`, or from a turn that read mail
  (`mail_list`, `mail_read`) before it; a trigger on a `mail://` resource
  says no line with a field of the mail in it;
- a money amount: a number with a currency sign or code (`240 zł`,
  `€12.50`, `PLN 30`), in a run's message and in a trigger's own line;
- a message over 300 bytes or of more than one line.

The model is told why ("refused by the gate: said aloud to anyone in the
room: no money amounts") and the log has the line. These are fixed
patterns: an amount written in words is not caught, so the speech
instructions also say to tell nothing private.

### A voice on this computer

harness can say a line on this computer's own sound output, with no
Home Assistant. A Bluetooth speaker paired with the computer and
selected as its output is that output, so the line comes out of it.

```ini
[desk]
speak = openai          ; the voice: a provider that can speak (see Desk)

[voice]
here = on               ; off by default
```

Then `/reload`, and try it in the chat: `/say here Dinner is ready.`

- **The speaker is called `here`.** The model sees the tool
  `here__announce`; rules match `mcp here/announce *`; a trigger or a
  schedule names it with `speakers = here`. With no Home Assistant
  speaker it is the only one, so a trigger's or schedule's `announce`,
  the routines' lines (doorbell, smoke alarm) and an urgent alert's
  repeated line are said on it with nothing more to set up. With a
  home's speakers too, those keep the lines; `speakers = here` on a
  trigger moves one to this computer. A `room` is nothing to it: it is
  one speaker.
- **The voice is `[desk] speak`'s**, with its `speak_model` and
  `speak_voice`. With `speak = off` or `browser` there is no audio to
  play (the browser's voice plays only in the desk's window): `/setup`
  says so and a line is refused. An OpenAI-format provider is asked for
  WAV (`response_format: wav`); a Gemini-format one answers WAV. MP3
  that comes back anyway is played by `afplay` or your own player and
  refused by the others.
- **The player** is a program the system has, started without a shell
  and ended after 60 s: macOS `afplay`; Linux the first found of
  `pw-play`, `paplay`, `aplay -q`; Windows PowerShell's
  `System.Media.SoundPlayer`. For another one: `[voice] player = aplay
  -D plughw:1 -q` (its words, "double quotes" group; the file is added
  as the last word).
- **One line at a time.** A line that comes while another plays waits
  its turn; four may wait, a fifth is refused. An urgent trigger's line
  and an urgent alert's line go first and cut short a line that is not
  urgent.
- **The rules are the house's speakers' rules**, unchanged: nothing
  private (above), one line of at most 300 bytes, quiet hours and
  `/quiet` (only urgent triggers and workflows speak then; `/say` is a
  command by hand and speaks whenever), the gate (a trigger's own line
  needs no rule and a `deny mcp here/announce *` stops it; a run's call
  needs `allow mcp here/announce *` or your tap).
- **The log says what the player did**, not what anyone heard: `played
  on this computer (afplay ended well; harness can't tell whether anyone
  heard it)`, or why not (the player's exit code, the provider's
  refusal, "cut short by an urgent line"). A speaker that is switched
  off still "plays".
- **The audio file** is written to `state/here/`, readable by you alone,
  and removed when the player ends.

`/setup` and `harness doctor` have a line `Voice here:` that says what is
missing: the setting, a voice, the provider's key, a player.

Not built: choosing an output device by name (the line plays on
whatever output the system has selected; pairing and selecting a
Bluetooth speaker is done in the system's own settings); any microphone
or listening; several speakers at once (this computer together with the
home's); volume. On Windows the player has run (2026-12-03, Windows
11): `/say here` played a WAV through PowerShell's `SoundPlayer`, from a
terminal and from a harness started hidden with no terminal, as the
login's Run key starts it; the audio came from a stand-in provider on
127.0.0.1 that answers a short tone, and harness cannot tell whether
anyone heard it. On Linux no player has been run: `pw-play`, `paplay`
and `aplay` were on no machine it was tried on. No real provider's WAV
has been tried. The tests use stand-ins and make no sound.
