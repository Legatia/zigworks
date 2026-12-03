# harness: a voice in the house (2026-12-03)

The gaps file lists as left out: "Spoken replies; … announcing on Echo or
Nest; asking back in a room". This design closes the second and third and
says why the first is not built.

## What exists already

- homemcp's `announce` tool says a message on the speakers the home file
  allows: a Home Assistant voice satellite (`assist_satellite.announce`)
  or a media player (`tts.speak` with `[home] tts`). Text only, one line,
  300 bytes, 10 s apart and 20 an hour a speaker, read back.
- harness calls it as an MCP tool. The gate decides it like any MCP call.
  A trigger's `announce = TEXT` says a line per event. In quiet hours
  (the hours and the `/quiet` switch) only urgent triggers and workflows
  speak; an urgent alert says its line again at each escalation step.
- Speech in a room comes through Home Assistant's llama.cpp integration to
  `[voice_agent]`, runs as `room:NAME`, and a follow-up within five minutes
  keeps its conversation.

## What is missing

1. An Echo can't be a speaker (it is no satellite and no media player in
   Home Assistant's official integration). A Nest speaker can, but nothing
   says so.
2. Nothing stops a run from saying something private aloud.
3. A schedule can't say a line (a bedtime line, a line at a set time).
4. A room's unclear request gets a guess or "I have no answer", never a
   question back.

## Sources read (2026-12-03)

- https://www.home-assistant.io/integrations/alexa_devices/ : each Echo
  has a Speak and an Announce notify entity; the action is
  `notify.send_message` with `message` and `target.entity_id`
  (`notify.echo_dot_living_room_announce`); Announce plays the chime
  first.
- https://www.home-assistant.io/integrations/notify/ : `notify.send_message`
  takes `message`; a notify entity's state is the time a message was last
  sent, or `unavailable` / `unknown`.
- https://www.home-assistant.io/integrations/tts/ : `tts.speak` targets a
  text-to-speech entity with `media_player_entity_id` and `message`; the
  page's notes on Google Cast devices (Google Home, Chromecast): they
  reject self-signed certificates and need an address they can resolve.
- https://www.home-assistant.io/integrations/assist_satellite/ : the
  actions `announce`, `ask_question`, `start_conversation`.
- https://contributors.home-assistant.io/core/entities/conversation/ :
  a conversation result's `continue_conversation` is set "when the last
  message ends with a question mark" (Greek and Chinese marks count).
- https://www.home-assistant.io/blog/2025/04/02/release-20254/ : "If the
  LLM returns with a question, we will detect that and keep the
  conversation going".

## Calls

**Call 1: the route stays homemcp's `announce`; an Echo is a new speaker
kind there.** What: `kind = notify` in the home file, a Home Assistant
notify entity (`notify.NAME_announce` or `notify.NAME_speak`, from the
official Alexa Devices integration), said through `notify.send_message`.
Only `announce` is allowed on it. Why: it is the one official route to an
Echo in Home Assistant, and every rule homemcp already has (the allow
line, text only, the cap, the rate limit, the log) applies unchanged.
Cost if wrong: an owner with the custom Alexa Media Player integration
(a `notify.alexa_media_*` service, not an entity) gets nothing; they
would need a second shape.

**Call 2: a Nest or Google Home speaker is a media player; no new code.**
What: Home Assistant's Google Cast integration makes it a `media_player`;
`kind = media` with `allow = announce` and `[home] tts` says the line
through `tts.speak`. The READMEs now say so, with Home Assistant's two
notes on Cast devices. Why: it was built on 2026-11-23 and only unnamed.
Cost if wrong: nothing new can break.

**Call 3: an Echo's message is "sent", never "said".** What: the answer
is `sent to NAME (Home Assistant can't tell whether it spoke)`, logged
`unconfirmed`; a notify entity that reads `unavailable` gets nothing and
the answer says it is offline. Why: a notify entity's state is the time
of the last message, not what the speaker did. Cost if wrong: an owner
reads "sent" as "said" once and learns the difference.

**Call 4: `homemcp discover` names an Echo and writes none.** What: a
notify entity is listed in the file's comments ("notify entities (an
Echo's Announce): to let one speak, add it by hand as kind = notify with
allow = announce"); no device is written for it. Why: a satellite is a
device bought to speak; a notify entity may be anything (a phone, a
file), and the `_announce` name is only a convention. It also keeps the
device counts of every existing setup. Cost if wrong: five lines for the
owner to write.

**Call 5: what is private, and it is never said aloud.** What: harness
refuses a call of a tool named `announce`, before the gate's rules are
read, when
- the run is in a private conversation (`/private`, or a conversation
  marked private);
- the run is in the conversation `email`, or it read mail (`mail_list`
  or `mail_read` of a mail server) earlier in the same turn;
- the message carries a money amount: a number next to a currency sign
  or code (zł, PLN, €, EUR, $, USD, £, GBP, CHF, CZK, SEK, NOK, DKK).
A trigger's own `announce` line is checked the same way after its fields
are filled (the amount), and a trigger that reads a `mail://` resource
says no line with a field in it. Why: these are the three things harness
already knows to be private (the private switch, mail text it marks as
outside data, amounts its money rules count), and the check is a fixed
pattern, not a judgement by a model. Cost if wrong: too strict: "the
parcel cost 20 zł" is not said, and the model is told why; too loose: a
private fact written as words ("twenty zlotys", a diagnosis read from a
calendar) is said. The speech instructions already say to tell nothing
private; this is the floor under them.

**Call 6: every speaker is a shared room.** What: there is no list of
"own" rooms where private things may be said. Why: harness can't tell
who is in a room, and homemcp says a room's line on every speaker when
the room has none. Cost if wrong: an owner alone in a study hears no
amounts; they read them on the phone.

**Call 7: quiet hours and `/quiet` stay as built.** What: no change: in
quiet hours a run nobody watches says nothing unless its trigger or
workflow is urgent; the owner's own runs, a room's speech and commands
run by hand speak. An urgent alert's line breaks quiet, as its post does.
Why: the rule exists, is tested, and the brief says to follow it. Cost
if wrong: none new.

**Call 8: the cap is checked in harness too.** What: a message over 300
bytes, or with a line break, is refused by harness before the call. Why:
any MCP server may offer a tool named `announce`; the cap should not
depend on which. Cost if wrong: a server that would take more is held to
300.

**Call 9: a schedule may say a line.** What: a schedule trigger takes
`announce = TEXT`, `speakers = all` and a new `room = NAME` (the room
whose speakers say it; without it every speaker). It is said when the
schedule runs, beside its `say`, `do` or `start`, once a run. Quiet
hours hold it unless the schedule is urgent. Why: "bedtime in ten
minutes" and a timer's line are schedules; they had no voice. Cost if
wrong: a line said in an empty room.

**Call 10: asking back uses Home Assistant's own listening.** What: when
a spoken request is unclear the model answers with one short question.
An answer that ends with a question mark makes Home Assistant keep the
satellite listening (its `continue_conversation`); harness opens no
microphone and calls no `assist_satellite.ask_question`. Why: the
existing path already carries it; `ask_question` would need the
satellite's entity, which a chat request does not carry. Cost if wrong:
a satellite or pipeline that ignores the mark hears no answer; the
person says the wake word and answers, which still works within the time
limit.

**Call 11: one question, then an answer.** What: harness notes for the
Home Assistant conversation that a question was asked and when. The next
words in that conversation within `[voice_agent] ask_seconds` (30; 5 to
120; 0 turns asking back off) are the reply: the model is told its
question and that this is the answer, and its next answer may not end in
a question mark (harness ends it with a full stop), so the microphone
closes. Why: one question is help; two is an interrogation by a speaker.
Cost if wrong: a request that needs two details takes two wake words.

**Call 12: past the time limit the question is forgotten.** What: words
that come later than `ask_seconds` start a fresh context: a late "yes"
answers nothing. Why: a "yes" said a minute later may be to someone
else. Cost if wrong: a slow answer is asked again.

**Call 13: no conversation id, no question.** What: when Home Assistant's
request carries no conversation id (`user`), the question mark is
replaced by a full stop. Why: the reply could not be matched to the
question. Cost if wrong: such a setup never asks back.

**Call 14: a question back approves nothing.** What: unchanged: a guarded
call still becomes the owner's one-tap question; a "yes" said in the
room is words to the model. The members' and rooms' rights are not
touched. Why: the brief; anyone may be speaking.

**Call 15: spoken replies are not built.** What: a Telegram voice note
is still answered in text. Why: Telegram's `sendVoice` takes Opus in
OGG; harness's speech providers give WAV or MP3, and there is no encoder
in the tree (downloading one is against the rules of this build). The
desk already speaks its answers. Cost: the gap stays in the list.

## Not built

`assist_satellite.ask_question` and `start_conversation`; the custom
Alexa Media Player integration; Google Assistant's broadcast; a list of
private rooms; a second question in a row; spoken replies in Telegram;
anything against a real Home Assistant, Echo or Nest.
