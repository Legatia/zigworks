# headsight hands: pictures, names and input on the owner's Mac

2026-12-06. Gap: harness's agent cannot operate the owner's own Mac.
headsight (macOS 14+, Apple Silicon) watches the screen, windows and camera
but has no hands. This adds them, with headdesk's command shapes and output
lines, so that deskmcp (built at the same time on another branch) drives a
Mac as it drives headdesk on Linux. Choices made without asking are marked
**Call**, each with why and what it costs if it is wrong.

The screen of the machine this was built on is locked and stays locked, and
permission prompts are the owner's. Nothing that needs the real screen,
Accessibility or posting input was run. What can be tested without them is
tested with stand-ins; the README says which paths never ran.

## Commands

| Command | headdesk's | Output on success |
|---|---|---|
| `shot FILE.png [--window ID]` | `shot NAME FILE.png [--window N]` | `shot file=ABS size=WxH bytes=N` |
| `windows` | `windows NAME` | unchanged: `id=N app="…" title="…" size=WxH at=X,Y` |
| `tree [--app NAME] [--all] [--max N]` | `tree NAME [--all] [--max N]` | `app "NAME"` and indented thing lines |
| `find TEXT [--role ROLE] [--app NAME]` | `find NAME TEXT [--role ROLE]` | `click=X,Y ROLE "NAME" at=X,Y size=WxH window=ID …` |
| `act click X Y [--window ID] [--button left\|right\|middle] [--double]` | `click NAME X Y …` | `at=X,Y window=ID` or `window=none` |
| `act click --name TEXT [--role ROLE] [--nth N] [--app NAME]` | `click NAME --name TEXT …` | as above |
| `act move X Y [--window ID]` | `move NAME X Y …` | as above |
| `act scroll STEPS` | `scroll NAME STEPS` | nothing |
| `act key KEY...` | `key NAME KEY...` | nothing |
| `act type TEXT` | `type NAME TEXT` | nothing |
| `act press TEXT [--role ROLE] [--nth N] [--app NAME]` | `press NAME TEXT …` | `pressed ROLE "NAME"` |
| `act fill FIELD TEXT [--role ROLE] [--nth N] [--app NAME]` | `fill NAME FIELD TEXT …` | `filled ROLE "NAME"` or `typed into ROLE "NAME"` |
| `act focus ID` | `focus NAME N` | nothing |
| `hash [--window ID]` | `hash NAME` | 16 hex digits |
| `check` | `check` | `host`, `accessibility`, `screen-recording`, `screen` lines |

A thing line, as headdesk's: `ROLE "NAME"`, then ` text="…"` when it holds
text other than its name, ` at=X,Y size=WxH` when the app says where it is,
` window=ID` when that place is in a listed window, then the states
(` focused`, ` checked`, ` selected`, ` expanded`, ` editable`,
` disabled`).

Exit codes: 0 done; 1 not reached (`find` found nothing, nothing is called
that, the app did not do it, `check` found a permission off); 2 a wrong
command (usage, an unknown key, a refused chord, several things fit equally,
no window with that id, a point off the display); 3 a permission is off
(headsight's existing code; headdesk has none); 4 failed (capture failed,
the screen is locked for input, not macOS).

Errors go to stderr as `headsight: …`, as headdesk's go as `headdesk: …`.
Lines that are results go to stdout, including `nothing is called that`
from `find`, as headdesk does.

- **Call: `act` is one command with sub-commands, as the brief names them,
  not ten top-level commands.** Why: headsight's top level is about
  looking; input is one word away from it and easy to refuse as a whole.
  Cost if wrong: deskmcp writes `act click` where headdesk has `click`.
- **Call: no `--json` for the new commands.** deskmcp parses headdesk's
  lines; the same lines here mean one parser. Cost if wrong: a JSON user
  parses lines.
- **Call: `scroll`, `key`, `type` and `focus` print nothing on success**, as
  headdesk's do (its desktop answers `ok` and the CLI prints the rest,
  which is empty). Cost if wrong: none; the exit code says it.

## Coordinates

- **Call: every place is in pixels of the main display, origin top left,
  the same pixels `shot` writes and `windows` prints.** A point from a
  picture, from `find` or from `tree` goes straight into `act click`.
  Internally macOS uses points (Accessibility frames, input events); the
  conversion is pixels / scale, the scale read from the main display's
  mode (no permission needed). Cost if wrong: none known on one display.
- **Call: the main display only.** A point outside it is refused ("that
  point is off the display", exit 2). Things on other displays are listed
  with their places in the main display's pixel grid (possibly negative or
  past its size) and can't be clicked by position or by name. Why: one
  picture, one grid; a second display has its own scale. Cost if wrong:
  an owner with two displays drives only the main one.
- `--window ID` with `act click`/`move`: X Y are pixels of that window's
  `shot`; the window's place comes from the window server (no Screen
  Recording needed).

## Window ids

`headsight windows` already prints `id=N`, the window server's number
(CGWindowID, the same one ScreenCaptureKit uses).

- **Call: the new commands take `--window ID` as that number only.** Text
  gets a usage error that points at `headsight windows`. The old commands
  (`snap`, `wait`, `text`) keep `--window TEXT` and now also take an id: a
  `--window` that is a number equal to a listed window's id picks that
  window first. Cost if wrong: a window titled only with digits that are
  also another window's id is picked by id.
- **Call: an Accessibility window is matched to its id by its app's pid and
  its frame** (within 2 points), against the window server's list, the
  frontmost match first, not through the private `_AXUIElementGetWindow`.
  Why: no private symbols in a public tool. Cost if wrong: two windows of
  one app with the same frame (tabs as windows, stacked panels) can swap
  ids; the place printed is right either way.

## Names (Accessibility)

Read with `AXUIElement`: for each thing its role, subrole, title,
description, value, the title of the element that labels it, its frame,
enabled, focused, selected, expanded and minimised, in one request per
thing (`AXUIElementCopyMultipleAttributeValues`), then its children.

- **Call: a role is printed as macOS's role without `AX`, split into lower
  case words**: `AXButton` is `button`, `AXTextField` `text field`,
  `AXPopUpButton` `pop up button`, `AXStaticText` `static text`. Why:
  English whatever the system language (the role description is
  localised), close to AT-SPI's words, and `--role AXButton` is accepted
  too (turned into `button`). Cost if wrong: an agent used to headdesk's
  `push button` gets nothing for `--role "push button"`; `--role button`
  works on both.
- **Call: the name is the title, else the description, else the labelling
  element's title or value, else (static text) the value.** The value is
  shown as `text="…"` when it is a string and not the name. Values and
  names are cut to 200 bytes on a character boundary; control characters
  become spaces. Cost if wrong: a field named only by its placeholder has
  the name `""`; `--role "text field"` with `""` reaches it, as in
  headdesk.
- **Call: a secure text field's value is never read or printed**, even if
  an app gave it. Cost if wrong: none.
- **Call: `editable` comes from the role (text field, text area, combo box,
  secure text field, search field)**, not from asking each thing whether
  its value can be set: that is one more question per thing. `fill` asks
  that one thing. Cost if wrong: a read-only field shows `editable`.
- `checked` is a check box, radio button or toggle whose value is 1.

What is shown (without `--all`), as headdesk leaves out what an app says is
not on screen:

- **Call: which apps.** Without `--app`, the frontmost app first, then
  every app with a normal window on screen (window layer 0 to below the
  Dock), each once. `--app NAME` takes every running app whose name holds
  NAME (case ignored), on screen or not. **The menu bar is read for the
  frontmost app only** (the others' menu bars are not on screen and would
  sit on the same pixels); status items (`AXExtrasMenuBar`) are read for
  every app read. Not the Dock unless `--app Dock`. Cost if wrong: an
  agent that wants a menu bar extra of a windowless app names it with
  `--app`.
- **Call: a thing is on screen when its frame has a size, meets the
  frame of the window it is in (things scrolled out of a view lie outside
  it) and meets the main display, and its window is not minimised;** what
  is in a thing that is not on screen is not on screen. macOS has no
  "showing" state. Cost if wrong: things covered by another window are
  listed; the window server's order is not consulted.
- Containers without a name or text (`group`, `scroll area`, `split
  group`, `layout area`, `unknown`, `splitter`…) are left out of `tree`, as
  headdesk leaves out unnamed panels; their contents are kept.
- `--max`: 1500 things for `tree`, 5000 for `find`, `click --name`,
  `press`, `fill`, as headdesk.
- **Call: each app gets 1.5 s per question** (`AXUIElementSetMessagingTimeout`),
  and an app that does not answer its first question is skipped with
  `app "NAME" does not answer` in its place. Cost if wrong: a slow app is
  left out of one call.
  A hidden app (cmd+h) named with `--app` is one line, `app "NAME" is
  hidden (--all lists its things)`.
- **Call: headsight sets `AXManualAccessibility` on each app it reads.**
  Chromium and Electron apps describe their pages only when an assistive
  app asks for it; other apps ignore the attribute. Why: without it the
  page inside Chrome, Slack or VS Code is one empty group. Cost if wrong:
  such an app keeps its description on until it quits (it costs it some
  speed); nothing else changes in it.

Matching, as headdesk's (the code is ported, not linked): a name fits best
when it is the same, then the same but for case, then when it holds the
text; the role with `--role` must hold the role asked for; a thing inside a
thing that fits as well counts as that thing; one listed twice (same role,
name and frame) counts once. `--nth N` takes the Nth as `find` lists them.
Several at the best fit and no `--nth`: they are listed on stderr (up to
8) and nothing is done, exit 2.

## Input

Posted with CoreGraphics events (`CGEventPost` at the HID tap):

- click: a move to the point, then down and up; `--double` sends two with
  click counts 1 and 2; right and middle buttons.
- scroll: one wheel event per notch, line units; positive steps scroll
  down, as headdesk.
- key: each chord is its modifier keys pressed in order, the key pressed
  and let go, the modifiers let go in reverse; every event carries the
  modifier flags. Chords are pressed one after the other.
- type: **any Unicode text, one character per key event pair, the
  character set on the event (`CGEventKeyboardSetUnicodeString`)**, so the
  keyboard layout does not matter. `\n` is sent as the Return key and `\t`
  as Tab; other control characters refuse the whole text (exit 2, nothing
  typed).
- **Call: 5 ms between typed characters and 10 ms between the parts of a
  click or a scroll.** Why: some apps drop events that arrive in the same
  instant. Cost if wrong: 10,000 characters take 50 s.
- **Call: at most 10,000 bytes of text per `type`.** Longer is refused whole.
  Cost if wrong: a longer text is typed in parts.
- **Call: at most 100 scroll notches each way per `scroll`** (decided while
  writing the argument checks). Why: a mistyped number should not scroll
  for minutes. Cost if wrong: a long page takes two calls.

Chords use headdesk's syntax (`Return`, `Tab`, `Escape`, `F5`, `a`,
`ctrl+s`, `ctrl+shift+t`, `alt+F4`) and its key names, plus the Mac's:

- **Call: `cmd`, `command`, `super`, `meta` and `win` all mean Command;
  `alt`, `option`, `opt` mean Option; `ctrl`, `control` mean Control.**
  Why: headdesk's `super` is the key that sits where Command sits. Cost if
  wrong: none.
- **Call: `backspace` deletes to the left and `delete` to the right**, as
  on Linux (the Mac's key labelled delete is `backspace`). `insert` and
  `menu` have no key on a Mac and are unknown keys. `f13` to `f20` exist.
- **Call: a letter, digit or punctuation key in a chord is found in the
  current keyboard layout** (`UCKeyTranslate`, without and with Shift), so
  `cmd+z` is Command-Z on a German layout too; when the layout has no key
  for it, the US position is used. Named keys (Return, arrows, F-keys) have
  fixed codes. Cost if wrong: on a layout where a character needs Option,
  the US position is pressed.

### What headsight itself refuses

harness and deskmcp ask the owner before an action; headsight is the tool
under them and does not ask. It refuses a few things outright, whoever
calls it:

- **Call: chords that end the owner's session or take the screen away:
  `cmd+shift+q` (log out, and `cmd+alt+shift+q`, log out at once),
  `ctrl+cmd+q` (lock the screen), `cmd+alt+escape` (Force Quit).** A chord
  is refused when it contains one of these, so an added modifier does not
  get around it (as kvmmcp). There is no list to allow them: these are for
  the owner's own hands. The power, eject and media keys have no name and
  can't be pressed. Exit 2, nothing pressed. Why: as kvmmcp's refused
  chords; a locked screen or a logged-out session loses the owner's work
  and the agent's view at once. Cost if wrong: an agent can't lock the
  Mac for the owner.
- **Call: `cmd+q` passes.** Apps ask about unsaved work before they quit,
  and quitting an app is a common, wanted step; harness and deskmcp ask
  first. Cost if wrong: an app that quits without asking loses its
  unsaved work.
- **Call: pointer and keyboard input are refused while the screen is
  locked** (`click`, `move`, `scroll`, `key`, `type`, and `fill` when it
  would type): the events would go to the login window, so a typed text
  would land in the password field. Exit 4, nothing sent. `press`, `fill`
  through the value, `focus`, `tree` and `find` go to the apps and are
  allowed. Cost if wrong: an agent can't type while the owner is away
  with the screen locked, which is the point.
- Nothing is held between calls: every call ends with its keys and
  buttons let go. There is no dragging and no modifier-click.

## Acting by name

- `press`: the thing's `AXPress` action. A thing without one: `ROLE "NAME"
  can't be pressed that way; click it by position (headsight find)`, exit
  2. An error from the app: `the app did not do it`, exit 1.
- `fill`: sets `AXValue` to the text when the app says it can be set, then
  reads it back. **Call: when it can't be set or reads back different, the
  field is clicked at its centre, everything in it selected with cmd+a and
  the text typed as Unicode** (`typed into ROLE "NAME"`). headdesk's
  fallback types ASCII only; here typing takes any text. Why: Chromium's
  fields take a set value but don't notice it. Cost if wrong: cmd+a in a
  field that does not select its own text selects the window's.
- `focus ID`: the window's app is made frontmost (`AXFrontmost`), the window
  un-minimised, raised (`AXRaise`) and made main. Through Accessibility,
  not `NSRunningApplication.activate`, which macOS 14 may ignore from a
  process in the background.

## Pictures

- `shot` writes the main display or one window at full size (no
  downscaling), with ScreenCaptureKit as `snap` does; a window is drawn
  whatever covers it. The path printed is absolute.
- `hash`: the same capture; a 64-bit Wyhash of the pixels (rows without
  padding), 16 hex digits, as headdesk. The menu bar clock changes it
  every minute; hash a window or compare within a minute.
- **Call: the new commands never ask macOS for a permission prompt.**
  They check with `CGPreflightScreenCaptureAccess` and
  `AXIsProcessTrustedWithOptions(prompt: false)` and print headsight's
  permission line (exit 3). The old commands keep asking macOS to list the
  host app, as before. Cost if wrong: the owner adds the app by hand with
  the + button.

## check

```
host app="Terminal"
accessibility no: turn on "Terminal" in System Settings > Privacy & Security > Accessibility (tree, find and act need it)
screen-recording yes
screen unlocked
```

Exit 0 when both permissions are on, 1 when one is off. With no host app
(ssh, launchd): `host none: …` and each permission that is off says that
there is nothing to turn on and to run the agent from a terminal app on
this Mac. Screen Recording's line adds "then quit and reopen" the app (macOS
applies it at the app's next start). Accessibility is reported on when both
`AXIsProcessTrustedWithOptions` and `CGPreflightPostEventAccess` say yes
(the second is the right to post input; both are the Accessibility list).

## Where the code goes

- `src/hands/keys.zig`: chord parsing to Mac key codes, the refused chords,
  the layout lookup through a function so tests can stand in for it.
- `src/hands/ax.zig`: things from raw attributes (role words, names, text,
  states, pixels, on screen), window matching, `find`'s ranking, the one
  thing for `click --name`/`press`/`fill`, thing lines, the tree's text.
- `src/hands/cli.zig`: argument parsing for the new commands (pure), the
  check's lines, and running them.
- `src/hands/sys.zig`: the Zig side of `src/mac/hands.m` (Accessibility,
  CoreGraphics input, the window server's list, the keyboard layout).
- `main.zig`: hands the new commands to `cli.zig`; `--window` takes an id.

Linux: the new commands say they need macOS (exit 4), before anything else
but argument checks.

## Tests

Without the screen, Accessibility or input: argument parsing and every
usage error; chords, key codes, aliases, refused chords, `+` as a key;
typed text checks; role words, names, text cleaning, states; pixel
conversion and the on-screen rule; window matching; ranking, `--nth`,
ambiguity, the inside rule, duplicates, `--role`; thing lines and tree
text (indentation, containers, hidden subtrees, the limit note); the check's
lines for each case. On the Mac also: the layout lookup finds `a`, the main
display's scale is at least 1, the window server's list can be read, the
permission checks answer without a prompt. The smoke script runs the
usage errors, refused chords and `check` (which never prompts) against the
binary.

Never run here: `shot`, `hash`, `tree`, `find`, everything under `act`
against real apps, the window matching against a real Accessibility tree,
`check` with a permission on.
