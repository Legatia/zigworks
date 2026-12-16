# harness: a live session on a desktop (say it, and it acts while you watch)

Builds on `2026-12-06-deskmcp-design.md`, `2026-12-06-headsight-hands-design.md`
and `2026-11-24-harness-desktop-app-design.md`. Started on 2026-12-15, after
the owner asked what stands between harness and OpenAI's Skydive (a mode
of the ChatGPT app for the Mac, out the day before: the screen as live
video and the voice as audio go to the model, which clicks and types
while you talk) and Freefall (an open-source program of the same kind,
out that day). Every choice made here is marked **Call**: what, why, and
what it costs if wrong.

What is known of the two comes from Freefall's README and file list and
from the press on Skydive. No code of either was read or used.

## Intent

Before: harness acts on a desktop through deskmcp one step at a time. A
step is one whole model answer, then one question to the owner (every
acting call is asked, with no "allow for a day"), then the action with a
picture before and after. That is right for an agent working on its own.
It is useless for "do this for me now while I watch": ten clicks are ten
questions.

After, on this Mac:

1. The owner starts a live session on one desk and one app, from the
   desk, and says or types what they want. Inside the session, actions on
   that app run without a question each.
2. Esc twice stops everything at once. The owner's own click or key
   pauses it.
3. Actions go through Accessibility first, so the pointer stays where it
   is. A reply may hold several actions that run one after the other.
4. A few plain commands ("scroll down", "next tab") run with no model.
5. The owner can hold a key and talk while another app is in front.
6. Every action is still logged with its pictures, and what a session
   sends to the model is one app's window, not the screen.

What is not in it is at the end. The short of it: no realtime audio
model, nothing drawn on the screen, macOS only.

## 1. The session, and what it changes in the gate

This section changes a rule made on purpose (`deskmcp` spec: acting tools
are asked every time, never for a helper or in a run nobody watches).
Outside a live session that rule stays as it is.

- **Call: a live session is a yes the owner gives in person, for one desk
  and one app, for a short time.** `/live DESK APP` starts it,
  `/live stop` ends it. While it holds, deskmcp's acting calls on that
  desk run unasked, except those that name `irreversible: true`, which
  are asked as today. Why this is still safe enough:
  1. the owner is there and watching, and has the stop key (section 2);
  2. deskmcp refuses every action outside the one app (below);
  3. deskmcp's irreversible words (send, delete, pay, and the owner's
     own list) still stop an action until the owner says yes to it;
  4. the frame check, the actions-per-minute limit and the log with both
     pictures are unchanged.
  Cost if wrong: an action the owner did not want happens before they
  press Esc. It is in one app and is not on a thing named with an
  irreversible word. A button whose name says nothing ("OK" in a dialog
  that deletes) is the hole in that; the intent the model gives is
  searched for the words too, which closes it only when the model says
  what it is doing.
- **Call: only the owner starts one, only from this computer, and never
  the model.** From the desk's window or `harness chat` on this machine.
  Not from Telegram, WhatsApp, a call or mail, not by a helper, not in a
  scheduled run, a trigger or a workflow. There is no tool that starts
  one. Why: the whole case for dropping the question is that a person
  sits in front of the screen.
- **Call: it ends by itself**: after 10 minutes (`/live DESK APP 30` for
  up to 60), when nothing was asked of it for 2 minutes, when the app
  quits, when the screen locks, when the desk's window closes, and when
  harness stops. The desk says why it ended.
- **Call: one session at a time, one app.** Why not the whole screen, as
  Skydive and Freefall do: one app is what makes point 2 above a rule
  that can be checked, and what keeps the rest of the screen out of the
  model (section 6). Cost: "copy this from Mail into Numbers" is two
  sessions. A session over two named apps is a later step.
- **Call: deskmcp holds the app rule, not harness.** deskmcp has the
  hands, so it is the last place a wrong action can be refused.
  `desk_live {desk, app, minutes, dry}` opens the session there, and from
  then on, on that desk:
  - a target named by Accessibility is looked for in that app only
    (`--app`);
  - a click at a point is refused unless the window under the point is
    the app's;
  - keys, typing and scrolling are refused unless the app is in front.
  harness's part is small: `/live` calls `desk_live` itself, the model
  never sees that tool, and while the session holds harness's gate lets
  that desk's acting tools through unasked. Everything else the model
  may call in that conversation (mail, money, the shell, other MCP
  servers) is gated as always. To any other client `desk_live` is one
  more acting tool, asked like the rest, and a session then only narrows
  what a call may reach.
- **Call: what the screen says is outside text, as today.** A page in the
  app can try to steer the model. Inside a session it can then make it
  click in that one app without a question, which it could not before.
  That is the price of speed, and it is why the session is short, one
  app, and stops on the irreversible words. `docs/limits.md` says so.
- **Call: a dry session** (`/live DESK APP dry`): everything happens but
  the action itself. deskmcp checks the frame, finds the target, says
  what it would do, and posts nothing. It is how a first session on a
  real app is tried, and how the whole path is tested.

## 2. Stopping it

Nothing above is built before this is.

- **Call: Esc twice within one second ends the session**, in any app.
  deskmcp stops: an action under way is not followed by another, and
  every later acting call on that desk says "stopped by the owner",
  session or not, until the owner starts a session again or says to go
  on. harness takes that answer as `/stop` for the run. (deskmcp hears
  the guard before each call, not in the middle of one: a single action
  is short.)
- **Call: the owner's own click or key pauses what posts input**: a
  click, typing, keys and the wheel wait, since two hands on one
  keyboard make wrong text. What goes through the app's own actions
  (`desk_press`, `desk_fill`) goes on, so the owner can work in another
  app meanwhile. The rest goes on when the owner says so in the desk.
- **Call: headsight listens, with a new command `headsight guard`.** It
  opens a listen-only tap on the keyboard and mouse and prints a line
  for each thing worth knowing: `stop` (Esc twice), `touched key`,
  `touched mouse`. It changes no event and keeps none: no key's name
  leaves the program, only that a key was pressed. deskmcp starts it
  with the session and reads its lines. Why headsight: it has the Mac's
  hands already, and it must tell its own posted input from the
  owner's (its own events are marked when posted).
- **Call: no guard, no session.** A listen-only tap needs Input
  Monitoring (Apple's WWDC 2019 session 701: without it the tap is not
  made and macOS shows a prompt). So `headsight guard` asks whether the
  permission is on before it opens anything, and no prompt appears; if
  it is off, `desk_live` refuses and passes on headsight's line, which
  names the switch in System Settings. `headsight check` has a third
  line for it. Cost: a third permission for the owner to give. If the
  guard ends during a session, the session ends.
- **Call: while a password field has the keyboard, nothing is done.**
  macOS passes keys to no listener while secure event input is on
  (Apple's Technical Note TN2150), so Esc twice would not be heard. The
  guard says `deaf` and `hearing`; deskmcp refuses every acting call in
  between and the session goes on after. Cost: with Terminal's Secure
  Keyboard Entry on, a session does nothing while Terminal is in front.
  Without this call there would be moments when the stop key does not
  work and nothing says so.
- **Call: the owner's next request is their word to go on.** After a
  pause (their own key or click), what posts input waits until the owner
  says so; a new request from them in the desk, typed or spoken, counts
  as saying so, and harness sends the resume with it (step 3). Without
  this, holding the talk key to say the next thing would pause every
  session it is used in. A stop (Esc twice) is not lifted that way: it
  takes a new `/live`.
- The stop takes hold in deskmcp, not in harness, on purpose: a model
  call under way in harness must not be what the stop waits for.

## 3. Where the time goes, and what is cut

A step today: the look (a picture), the model's whole answer, the
owner's yes, the frame check, the action, 300 ms, the picture after.

- **Call: no question** (section 1). The largest part by far.
- **Call: Accessibility first.** The session's instructions tell the
  model to press and fill things by name and role (`desk_press`,
  `desk_fill`), and to click at a point only where the app names
  nothing. The pointer then stays where it is, and the owner can go on
  working elsewhere.
- **Call: a reply may hold several actions, and a named target need not
  be looked at again.** Today the second action of a reply is refused:
  the first changed the frame it names, and the model cannot know the
  new one before it has the first's result. In a live session an action
  on a target named by Accessibility may say `frame: "now"` in place of
  a look's frame. Why that is sound: such a target is looked up in the
  app at the moment of acting, and refused when nothing fits; a point
  on a picture is not looked up, so a click at a point, keys and typing
  still need the frame of a look. deskmcp takes the picture before
  itself, so the log is as whole as ever. Cost: a button of the same
  name in a dialog that came up in between is pressed.
- **Call: what the model sees in a session is the app's window, small,
  and its tree.** `desk_look` gives the app's window alone, scaled down
  (the long side at most 1280 pixels), with the tree of what it names.
  A model that needs the detail asks for the full picture.
- **Call: the wait after an action is as long as the screen needs.**
  `headsight wait --still` in place of the fixed 300 ms, with a short
  limit. To be measured: it may be no gain.
- **Call: measure before the larger change.** The log gets the times of
  a live action: look taken, request sent, answer complete, action
  posted, frame after. `harness receipt` shows them.
- **Call: actions run as the model writes them, later, and only if the
  numbers ask for it.** harness takes one whole answer from a model
  today; no provider is read as a stream. Reading the stream and running
  a tool call when its block is complete would start the first action
  earlier by the time the rest of the answer takes. It is the largest
  change here (every provider's reading) and the one whose gain is not
  known. It is built after a real session on a real Mac has been timed.

## 4. Commands with no model

- **Call: in a live session, a few exact sentences are done at once**:
  `scroll down`, `scroll up` (with a number of steps), `next tab`,
  `previous tab`, `zoom in`, `zoom out`, `press KEYS`, `type TEXT`,
  `again`. They are matched before the model is called, as `/commands`
  are, and go through deskmcp like any action: the app rule, the
  irreversible words, the log. English at first. Anything that is not
  one of these word for word goes to the model.
- `type` takes everything after it as the text. Cost: "type hello to my
  manager" types those four words. The desk shows what an instant
  command did, so a wrong one is seen.

## 5. Talking

- **Call: hold a key and talk, from any app.** The Mac desk app
  registers one key for the whole system (`[desk] hold_to_talk`, default
  control+option+space; control+space changes the keyboard layout on
  many Macs). While it is held the desk records; when it is let go the
  recording is transcribed and taken as typed, as the desk's "Record a
  message" does today. Only while a live session holds: outside one the
  key does nothing.
- **Call: the request starts when the key is let go.** Freefall reads the
  transcript as it grows and starts before the sentence ends, with a
  second model judging whether it is complete. headsound gives no
  partial text, and letting go of a key is an end nobody has to guess.
  Cost: slower by the length of the sentence's tail.
- **Call: `[voice] provider = here` transcribes on this Mac** with
  headsound (Apple's on-device recognition): the voice leaves the
  computer only as text to the model. The other providers stay as they
  are.
- Replies are read aloud where `[desk] speak` is on, as today.

## 6. What leaves the computer, and what the owner sees

- **Call: a session sends the one app's window and its tree to the
  model, nothing else of the screen.** Pictures are of that window only;
  the tree is that app's only.
- A picture is read for stored secrets before it goes, as any picture
  an MCP server returns is (`2026-12-15-harness-ocr-design.md`). With
  Apple's recognition that is about 1.4 seconds a look while a secret is
  stored. Not changed here: it is to be measured in a real session.
- **Call: the value of a password field is never in a tree.** To be
  checked in headsight when this is built, with a test.
- **Call: the desk says what a session sends before the first one**, in
  the line under `/live`'s answer: "This sends pictures of APP's window
  and the names of what is in it to PROVIDER while the session runs."
  It stays there for every session, as a risk a person must see.
- **Call: nothing is drawn on the screen in this build.** The desk's
  window has a strip while a session runs: the app, the time left, the
  last action in words ("pressed button Save"), paused or not, and
  Stop. Cost: with the desk's window covered, the owner sees the
  actions only by their effect. A mark on the screen where it is about
  to act, and a session that only points and explains, are later steps;
  headsight draws nothing yet.

## What is not in this build

- **A realtime model** (OpenAI's Realtime, Gemini Live): voice as audio
  and the screen as frames into one model that answers while you talk.
  It is what makes Skydive feel as it does, and it is a provider of a
  new kind (a WebSocket held open, audio both ways).
- **A second, fast model for small questions** (is this for me, is the
  step done, is this risky). `[triggers] check_model` is the nearest
  thing harness has.
- **Partial transcripts and talking over it.**
- **Anything drawn on the screen**, and a session that guides without
  acting.
- **The whole screen, or more than one app.**
- **Windows and Linux.** headsight has hands on macOS only.

## The order of the work, and whose it is

1. deskmcp: `desk_live`, the app rule, the dry session, `frame: "now"`
   for named targets, the ends of a session, the place for a guard.
   Against the stand-in for headsight. **Done on 2026-12-15** (42 unit
   tests, 37 smoke checks), but for the times, which go with step 3.
2. headsight: `guard`, the mark on its own posted events, `check`'s
   third line (a tree already left out a password field's value), and
   deskmcp starting the guard with a session and ending it with it.
   **Done on 2026-12-16**, as far as it can be without the permission:
   the guard's rules and its refusal are tested on the Mac, deskmcp
   against a stand-in guard (44 unit tests, 42 smoke checks). The
   listener itself has not heard a real key on the owner's Mac. On
   GitHub's Mac, which has the permissions on, the smoke script sent a
   wheel notch and Esc twice and the guard said what it should, for
   marked and unmarked input both (the run of `f5a7f9c`).
3. harness: `/live`, what its gate lets through while a session holds,
   the ends of a session, the desk's strip, the notice, the times in
   the receipt. **Done on 2026-12-16**, against a
   stand-in for deskmcp (four tests: the gate's rule, the owner's turn
   against a helper's and an unwatched run's, a whole session from
   `/live` to Esc twice, and what a session does not cover). Calls made
   while building it:
   - **harness asks deskmcp before each action it lets through** whether
     the session still runs (`desk_live` with the desk alone). Only
     deskmcp knows: its time, its quiet, the app, the screen, Esc. A
     look can end a session without the client hearing of it, so a copy
     of the state in harness would let a call through after the end.
     Cost: one more call to deskmcp for each action.
   - **Where it is started is told by where the words were typed.** The
     desk's window hands `/live` over itself; `harness chat` has a
     conversation of its own. A `/live DESK APP` that reaches harness
     any other way is answered with where to type it. Someone signed in
     over ssh who runs `harness chat` is at this computer as far as
     harness can tell; deskmcp refuses while the screen is locked.
   - **While a session runs, your messages in its conversation act under
     it, from the phone too.** The main conversation is one, whether you
     type in the desk's window or in Telegram, and harness does not keep
     which it was by the time the turn runs. A forwarded message, an
     editor's prompt, a job's report and a private conversation do not.
     Cost: a message from your phone in those minutes is done on the Mac
     without a question, and you may not be at the screen.
   - **Only turns in the owner's own words.** A turn harness starts
     with words of its own in that conversation (`/order`'s regular
     pass; a review of the memory) has no session, though it is no
     job's report and nobody forwarded it. Found on 2026-12-16 when the
     Windows session's memory review met this code in a merge; until
     then such a turn would have acted under a running session.
   - **The model is told once when a session is over.** Earlier turns it
     still sees say one runs.
   - **Not in a private conversation**: a session's actions are logged
     with their pictures.
   - **A look in a session is of the app's window alone** (deskmcp,
     2026-12-16). Step 1 kept actions in the app but still showed the
     whole screen to whoever looked, which made the line under `/live`
     untrue. Not done of section 3's call: the picture is not scaled
     down, and the tree does not come with it.
   - **A session started in the desk's window ends when that window is
     gone; one started in `harness chat` does not end with the
     terminal** (2026-12-16). harness knows a desk page is open by its
     long-poll: with none waiting and nothing asked for 20 seconds, the
     page is gone, which is found at most about 45 seconds after a tab
     closes or the app quits (a poll the page left behind waits out its
     25 seconds). The Mac app's window closes with its page still
     loaded, so the app tells the page and the page tells harness
     (`POST closed`): at once. With two desk pages open, closing the
     Mac app's window ends the session though the other is open: the
     end errs towards stopping. A window that is only covered or
     minimized is open. Tested: a unit test in harness for each way,
     and the Mac app's smoke script closes the window and reads that
     the page was told (first run: on CI).
   - **The times are harness's own, five of them** (2026-12-16): the
     last look of the turn came back, the request was sent, the answer
     was complete, the action was handed to deskmcp, deskmcp answered.
     They are on the action's log line and in its receipt
     (`times.live`), in milliseconds. Not split further: when deskmcp
     posted the input and when it took the frame after lie between the
     last two, and deskmcp's own log has no finer time. A call that
     acts by name (`"frame":"now"`) went by no look; `looked` is then
     an earlier look of the same turn, or null.
4. harness: the commands with no model. **Done on 2026-12-16**
   (`harness/src/live.zig` says which sentences; tested with the
   stand-in). Each takes a look at the app's front window for its frame,
   then acts on it. `press` takes what reads as keys only, so "press the
   red button" goes to the model. Typed text is not written to harness's
   log. Said as well as typed: a voice note's transcript and a recording
   made in the desk's window are matched the same way.
5. The Mac desk app: the talk key; `[voice] provider = here`.
   **The key is built (2026-12-16)**: the desk's page asks the app for
   it while a session runs and recordings can be transcribed, the app
   registers control+option+space for the whole system (Carbon's
   RegisterEventHotKey, which needs no permission) and tells the page
   when it goes down and when it is let go. Tested: the message and its
   effect (unit tests), and that the app builds. Never run: the key
   itself, and a recording started while another app is in front.
   **The setting is built (2026-12-16), as `[desk] hold_to_talk`**, not
   `talk_key`: harness takes any setting whose name ends in `_key` for
   the place of a secret, and leaves it out of a setup file. One or
   more of control, option, shift and command, and space or f1 to f19.
   No letters: a
   letter's key code is a place on the keyboard, so `control+z` would
   be another key on a German layout. harness reads the setting, the
   desk's page hands the app the key as two numbers, and the app
   registers that one (a key changed while a session runs is taken
   anew). Not built: `[voice] provider = here`. headsound's
   `transcribe FILE` is there for it, but what the page records (MP4
   audio in the Mac app, Ogg from Telegram) has not been tried against
   it, and Apple's recognition asks for a permission of its own.
6. **The owner's:** the three permissions, then a dry session and a
   real one on a real app with a key of their own. The times from it
   decide step 7.
7. Reading a model's answer as a stream, and acting on it as it comes.

## Tests

Each step against stand-ins, as the rest of harness is: a made-up
headsight that answers as the real one does, a made-up guard that says
`stop` and `touched`, the stand-in model. The rules of section 1 each
get a test that tries to break them: an action in another app, a click
on another app's window, keys with another app in front, a session
started from Telegram, by a helper, in a scheduled run, an irreversible
word inside a session, a session past its time.

What no test here can show, and only a person at a Mac can: that the
tap sees Esc in every app, that headsight tells its own input from the
owner's, that a real app's names are good enough to act by, and how
long a step takes with a real model. Until step 6 is done this is
experimental, and the README's table says so.
