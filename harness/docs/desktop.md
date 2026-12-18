# Desktop use

harness uses desktops through [deskmcp](../../deskmcp/), an MCP server of its
own: a headless Linux desktop (headdesk) on Linux or in a Lima VM on a Mac,
or the Mac's own screen (headsight). deskmcp's file
(`~/.config/deskmcp/desks.ini`) lists the desktops and what may be done on
each; looking only is the default.

```
$ harness connect deskmcp       # [deskmcp] in mcp.ini: command = deskmcp, reads = hints
```

- Its looks, finds and waits are reads: they run unasked when you are
  there.
- Its clicks, keys and typing are marked by deskmcp
  (`_meta["anthropic/requiresUserInteraction"]`), as kvmmcp's acting tools
  are: asked every time, no "Allow 24 h", never for a helper or in a run
  nobody watches. `harness audit` lists both servers as acting on a
  screen.
- Each acting call names the frame it was decided on and says its intent;
  the question shows both. A target whose name holds one of deskmcp's
  irreversible words (pay, send, delete...) is refused until the call says
  `irreversible: true`, so the question says that too.
- The result's first line names the pictures before and after (hash and
  SHA-256); harness's log keeps it, so `harness receipt N` covers what was
  on screen. The pictures are in deskmcp's data folder.

## Live sessions (experimental, macOS)

For "do this for me now while I watch". Ten clicks are ten questions
otherwise. A live session is your yes, given in person, to actions on one
desktop and one app for some minutes.

```
/live mine Numbers          # the desktop "mine" of desks.ini, the app Numbers, 10 minutes
/live mine Numbers 30       # up to 60
/live mine Numbers dry      # every action is checked and answered, none is done
/live                       # how it stands
/live stop                  # ends it; from anywhere
/live go                    # after Esc twice: the desktop may be used again
```

- **Where it is started.** In the desk's window or in `harness chat`, on
  the computer harness runs on. Not from Telegram, WhatsApp, iMessage, a
  call or mail, not in a private conversation, and never by a model:
  deskmcp's `desk_live` tool is not offered to one.
- **What runs without a question.** deskmcp's acting tools (`desk_press`,
  `desk_fill`, `desk_click`, `desk_type`, `desk_key`, `desk_scroll`) on
  that desktop, in your own turns of the conversation the session was
  started in. Before each one harness asks deskmcp whether the session
  still runs.
- **While a checkout window is open** (keygate's, for a purchase), the
  session's actions are refused until it closes: a click could press Pay
  (see [Purchases](mcp-and-connectors.md#purchases-spendmcp)).
- **What is still asked.** A call that says `irreversible: true` (deskmcp
  refuses a target named with one of your irreversible words until the
  call says so). Every other tool, as always: mail, money, the shell,
  other servers. A helper's calls and a run nobody watches have no
  session. A `deny` rule in `rules` still refuses.
- **What keeps it in one app.** deskmcp: a named thing is looked for in
  that app only, a click at a point must be in one of its windows, and
  keys, typing and the wheel need it in front.
- **Stopping.** `/live stop` and `/stop` end it. Esc twice within a second stops everything: the session
  is over, the run stops as with `/stop`, and deskmcp does nothing more on
  that desktop until you start a session again or say `/live go`. Your own
  key or click pauses typing and clicks until your next message here. It
  also ends after its minutes, after 2 minutes with nothing asked of it,
  when the app has no window left and when the screen is locked. One
  started in the desk's window ends when that window closes: at once in
  the Mac desk app, and within about 45 seconds when the app quits or a
  browser tab with the desk is closed (harness notices that no desk page
  asks it for anything any more). One started in `harness chat` does not
  end with the terminal. The desk's window shows a strip while one runs,
  with Stop.
- **Plain commands are done at once, with no model.** In the session's
  conversation, typed or said, word for word (capitals and a full stop at
  the end aside): `scroll down`, `scroll up` (with a number of notches,
  3 unless you say), `next tab`, `previous tab`, `zoom in`, `zoom out`,
  `press KEYS` (`press cmd+s`, `press Return`), `type TEXT` (everything
  after `type `, as it is) and `again`. They go through deskmcp like any
  action: the app in front, the keys it never presses, the log. What you
  typed with `type` is not written to harness's log. Anything else goes
  to the model: "scroll down a bit" does, and so does "press the red
  button". "type hello to my manager" types those four words.
- **Talking from any app** (the Mac desk app, with `[voice]` set): while
  a session runs, hold control+option+space and say what you want; when
  you let go, the recording is transcribed and taken as typed in the
  session's conversation. The app has that key only while a session
  runs. Another key: `[desk] hold_to_talk = command+shift+f5` (one or more
  of control, option, shift and command, and space or f1 to f19). A key let go within half a second sends nothing. If the key is
  heard as your own, typing and clicks pause; what you said lets them go
  on when it arrives. The recording goes where `[voice]` says, as the
  desk's "Record a message" does. Not yet tried on a Mac: the key
  itself.
- **While a password field has the keyboard nothing is done**: macOS
  passes keys to no listener then, so Esc would not be heard.
- **Where the time of an action went.** The log line of each action a
  session let through has five times, in milliseconds since 1970, and
  `harness receipt N` shows them as `times.live`: `looked` (the last
  look at a desktop in that turn came back; `null` when there was
  none), `sent` (the request went to the model), `answered` (its answer
  was complete), `called` (harness handed the action to deskmcp) and
  `returned` (deskmcp answered, with the frame after). `answered` minus
  `sent` is the model's part, `returned` minus `called` the desktop's.
  `harness log tail` shows the actions' numbers.

This sends pictures of the app's window and the names of what is in it to
your model's provider while the session runs. `/live`'s answer says so
each time.

A page or a document shown in the app is outside text, as ever, and can
try to steer the model. Outside a session each action it led to would be
asked; inside one it is done in that one app unless it says it cannot be
undone. That is what a session gives up for speed, and why it is short,
one app, and has a stop key.

It needs three switches in System Settings for the app that runs harness
(`headsight check` lists them): Accessibility, Screen Recording, and Input
Monitoring for the Esc key. Not yet run on a real Mac screen: the tests
use stand-ins for deskmcp and for headsight. Try a dry session first.
