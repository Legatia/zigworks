# harness: a voice on this computer (2026-12-03)

The owner's wish: "Voice in the house should just work with whatever
speaker through Bluetooth." A Bluetooth speaker paired with the computer
is the system's current sound output. So harness plays a spoken line on
this computer's current sound output, with no Home Assistant.

## What exists already

- A line is said aloud only through an MCP tool named `announce`
  (homemcp's). The rules hang on that name: nothing private
  (`aloud.zig`), the 300-byte one-line cap, quiet hours and `/quiet`
  (a run's call is refused, a trigger's line is not said, an urgent
  trigger and an urgent alert speak), the gate, the log.
- A trigger's and a schedule's `announce = TEXT`, and an urgent alert's
  line said again at each step, call the first `announce` tool found
  (the trigger's own server's first).
- The desk reads replies aloud with `[desk] speak`: `voice.zig`'s
  `Speaker` fetches audio from an OpenAI-format provider (MP3) or a
  Gemini-format one (WAV). The audio is played by the desk's page.
- Nothing in harness plays audio itself.

## Calls

**Call 1: this computer is a speaker behind the same tool name.** What:
with `[voice] here = on`, harness adds an MCP server that runs inside
harness, named `here`, with one tool `announce` (`message`; a `room` is
taken and ignored). `mcp.Server` gets a third kind beside a program and
a url: `inside`, a function called in place of a request. Why: every
rule is keyed on a tool named `announce`. With the same name the private
rule, the cap, quiet hours, the gate (`here/announce {…}`), the log and
the three callers (a run, a trigger's or schedule's line, an alert's
repeated line) apply without a second copy. With no homemcp it is the
only `announce` tool, so announcing uses it with no further setup. Cost
if wrong: `mcp.Server` carries a kind that is no server; a mistake in
its guards could touch a process that is not there. Each public
function of `Server` is guarded and tested.

**Call 2: the name is `here`, shown as "this computer".** What: the
server name `here` is fixed: the model sees `here__announce`, rules
match `mcp here/announce *`, a trigger names it with `speakers = here`.
An `mcp.ini` section named `here` wins: the local speaker is then not
added and the status line says so. Why: a short fixed name that can be
written wherever a speaker is named. Cost if wrong: an owner with an MCP
server called `here` has to rename it to use this.

**Call 3: the settings are `[voice] here` and `[voice] player`.** What:
`here = on` (off by default) and `player = COMMAND` (empty: the system's
own player). Why: `[voice]` holds what harness hears (voice notes); what
it says in the room sits beside it. The voice itself stays where it is
set already (`[desk] speak`, `speak_model`, `speak_voice`), so there is
one voice, not two. Cost if wrong: an owner looks under `[desk]`; the
README and `harness init`'s file name the keys.

**Call 4: the voice is `[desk] speak`'s provider; `off` and `browser`
have no audio.** What: the line goes to the provider `[desk] speak`
names, with its model and voice. With `speak = off` or `browser` (the
browser's voice lives in the desk's page, harness gets no audio from
it) the call is refused: "not said on this computer: it has no voice:
[desk] speak is browser, and the browser's voice plays only in the
desk's window; set [desk] speak to a provider". The status line says the
same. Why: the
brief; one voice everywhere. Cost if wrong: an owner who wants the desk
silent and the room spoken can't have both; a second setting would fix
it.

**Call 5: the audio asked for is WAV.** What: an OpenAI-format provider
is asked for `response_format: "wav"` on this route (the desk keeps
MP3); a Gemini-format one already answers WAV. What comes back is
looked at, not trusted: a RIFF/WAVE file is saved as `.wav`; MP3 (an
`ID3` tag or an MPEG frame sync) is saved as `.mp3` and played only by
`afplay` or by the owner's own `player`; with `pw-play`, `paplay`,
`aplay` or Windows it is refused ("the provider sent MP3; PLAYER plays
WAV only"). A WAV header whose sizes are 0 or 0xFFFFFFFF (a streamed
file) is mended to the real lengths; nothing else is converted. Why:
WAV is the one format every built-in player takes (`aplay` and
`System.Media.SoundPlayer` take nothing else). Cost if wrong: an
OpenAI-compatible server that ignores `response_format` gives MP3 and
speaks only on macOS or with a custom player.

**Call 6: the player is a program the system has, started without a
shell.** What:
- macOS: `afplay FILE`.
- Linux: the first found on PATH of `pw-play FILE`, `paplay FILE`,
  `aplay -q FILE`.
- Windows: `powershell -NoProfile -NonInteractive -Command "(New-Object
  System.Media.SoundPlayer 'FILE').PlaySync()"`, the path's `'` doubled.
  It is built and compiles; it has not been run on Windows.
  (Run since: see "Not verified" at the end.)
- `[voice] player = COMMAND`: its words (split as `mcp.ini`'s `command`,
  double quotes group), then the file as the last word.
- None found: refused, "not said on this computer: no player found
  (pw-play, paplay, aplay); set [voice] player in config.ini", before
  any provider is asked.
Why: nothing to install; no shell means the line's text and the path
can't become a command. Cost if wrong: a system with another player
needs the setting.

**Call 7: the player gets a small environment.** What: PATH, HOME, the
system's own variables (Windows), and, when set, `XDG_RUNTIME_DIR`,
`PULSE_SERVER`, `PIPEWIRE_REMOTE` and `DBUS_SESSION_BUS_ADDRESS` (how a
Linux player finds the session's sound server). No key or token. Why:
as every other program harness starts. Cost if wrong: a setup that
needs another variable plays nothing; the log line has the player's
exit code.

**Call 8: one line at a time, four may wait, urgent first.** What: one
line plays at a time. A line that comes meanwhile waits its turn, in
order; an urgent one goes before those that are not. With four waiting
(eight for an urgent one) a new line is refused, before any provider is
asked: "not said on this computer: it is still speaking (4 lines
wait)". An urgent line cuts a line that is not
urgent as it plays (its player is ended; its caller reads "cut short by
an urgent line"); an urgent line is never cut. Urgent here means: the
line of an urgent trigger or schedule, and an urgent alert's line said
again. A run's own call is not urgent in the queue (quiet hours still
let an urgent run speak). Why: the brief; two voices at once are noise.
Cost if wrong: an urgent workflow's agent step waits behind up to four
lines (about a minute).

**Call 9: time limits.** What: the provider has 20 s; a line waits at
most 60 s for its turn; the player has 60 s and is ended after
(a 300-byte line is under 30 s of speech). A stop (`/stop`, harness
ending) ends the wait and the player. Why: a player that hangs must not
hold the queue. Cost if wrong: a very slow voice is cut at 60 s.

**Call 10: the audio file is the owner's and short-lived.** What: it is
written to `state/here/` (made 0700) as `RANDOM.wav` with mode 0600,
and removed when the player ends, however it ends; files left from a
crash are removed when harness starts. On Windows the folder's access
is the data folder's. Why: the line may name people; nothing of it
should stay on disk. Cost if wrong: none seen.

**Call 11: which speaker when there are two.** What: as built, a
trigger's line goes to its own server's `announce`, else the first
`announce` tool; `here` is added last, so a home with Home Assistant
speakers keeps them. `speakers = here` on a trigger or a schedule says
its line on this computer (and an alert's repeats follow it). A run
sees both tools and picks. A room is nothing to this computer: it is
one speaker. Several speakers at once are not built: `speakers = all`
means every speaker of the home's server, not this computer too. Why:
no existing setup changes when the setting is turned on. Cost if wrong:
an owner who wants both writes two triggers.

**Call 12: every rule stays, on this route too.** What, each tested
here:
- the private rule (`aloud.zig`): a private conversation, mail, a money
  amount;
- the cap: one line, 300 bytes (checked by harness before the call, and
  again by the speaker itself);
- quiet hours and `/quiet`: a run nobody watches is refused, a trigger's
  line is not said; urgent ones speak;
- the gate: a trigger's own line is allowed as listed in triggers.ini (a
  `deny mcp here/announce *` stops it); a run's call is decided like any
  MCP call (`allow mcp here/announce *` lets it);
- the log: the gate's line, then the tool's line with what happened.
Why: the brief. Cost if wrong: none; nothing is loosened.

**Call 13: "played" means the player exited 0.** What: the answer is
`played on this computer (PLAYER ended well; harness can't tell whether
anyone heard it)`. Other ends: `not played on this computer: PLAYER
ended with code N`, `… did not end in 60 s`, `cut short by an urgent
line`, or the provider's failure in its own words (`voice.zig`'s). All
but the first are errors to the caller. Why: harness knows what the
player did, not what the room heard: a Bluetooth speaker that is off
still "plays". Cost if wrong: none.

**Call 14: `/say here TEXT` tries it.** What: there was no command to
try a speaker; `/say here TEXT` says TEXT on this computer and answers
with what happened. It is a command run by hand: it speaks in quiet
hours (as built for commands run by hand). The line's own checks hold
(the cap, no money amount), the gate decides it as the owner's own line
(a deny rule stops it), and it is logged. `/say` alone shows the status
line. Why: a Bluetooth speaker is tried by hearing it. Cost if wrong: a
command more in `/help`.

**Call 15: one status line in `/setup` and in `harness doctor`.** What:
`Voice here: …` says one of: off (and how to turn it on); on, the
voice's provider and the player found; on but no voice (`speak = off`
or `browser`); on but no player; on but the name is taken in mcp.ini.
doctor also checks the provider's key is stored. Neither plays
anything. Why: neither listed speakers before; this one has three
parts that can each be missing. Cost if wrong: a line more.

**Call 16: tests make no sound and call no provider.** What: the player
in tests is `harness-fake --player DIR [--ms N] [--exit N] FILE`, set
through `[voice] player`: it notes `begin EXT TEXT` in DIR (a file an
event, named by the time, so two players at once can't hide each other)
and, when it ends on its own, `end EXT TEXT`. The provider is harness's
stand-in (`fake.zig`), which now answers `response_format: "wav"` with
a WAV file whose samples are the text. Why: the brief's rule. Cost if
wrong: the real players' flags are untested (stated below).

**Call 17: what this computer answers is not outside text.** What: a
result of a server inside harness does not mark the run as having read
outside text (a result of any other MCP server but the home's does).
Why: "played on this computer" is harness's own sentence; with the mark
a run that said a line would then be asked before `remember`. Cost if
wrong: none seen; a server from mcp.ini that happens to be named `here`
is still marked.

**Call 18: routines offer their spoken lines when this computer is the
only speaker.** What: `/setup routines` writes `announce` lines (smoke
alarm, doorbell) when the home file has a speaker; it now does too when
the home has none and this computer's voice is on and whole. Why: the
brief names the doorbell and the other routines. Cost if wrong: the
routine's sentence says "on every speaker" and means one.

## Not built

- Choosing an output device by name. The line plays on whatever output
  the system has selected; pairing and selecting a Bluetooth speaker is
  done in the system's own settings.
- Any microphone or listening.
- Several speakers at once (this computer and the home's).
- Volume, a chime before the line.
- Not verified: any real player (`afplay`, `pw-play`, `paplay`, `aplay`,
  PowerShell) and any real provider's WAV. The Windows player has not
  been run at all.
- 2026-12-03, the Windows session, on Windows 11: `/say here The post
  is here.` answered "Played on this computer (powershell ended well;
  harness can't tell whether anyone heard it)", once from `harness chat`
  in a terminal and once from a harness started hidden with its input
  and output in files (no terminal; the Run key starts it in the same
  session of the same user, so its sound output is the same). The audio
  was a WAV of 0.7 s from a stand-in provider (`[provider NAME]`, `api =
  openai`, `auth = none`, on 127.0.0.1), which was asked for
  `"response_format":"wav"`. Nobody was at the machine to hear it:
  what is shown is that PowerShell found the file, played it to the end
  and ended with 0. Still not verified there: a real provider's WAV, a
  line cut by an urgent one with the real player.
- Linux, the same day: not run. The distro it would have run in (Ubuntu
  24.04 in WSL, with WSLg's PulseAudio socket) has none of `pw-play`,
  `paplay`, `aplay`, and installing one waits for the owner's word.
