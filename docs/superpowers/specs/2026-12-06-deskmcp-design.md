# deskmcp: desktops as tools, with a record of what was on screen

2026-12-06, branch `build/deskmcp`. Closes the computer-use gaps of the
"close all the gaps" job: headdesk is not a harness tool, nothing records
what was on screen when an agent acted, the person who is asked sees
"click at 412,300" and not what it does, and "settled" is not "done".
Choices made without asking are marked **Call**, each with why and what it
costs if it is wrong.

## What it is

An MCP server on stdio, `deskmcp`, in the shape of kvmmcp: a file the
owner writes lists desktops by name and says what may be done on each;
looking only is the default; acting tools are marked so that a client asks
a person before every call. Three backends drive one command line:

| Backend | Where | Drives |
|---|---|---|
| `headdesk` | Linux | the headdesk CLI on this machine |
| `vm` | a Mac (any host with Lima) | the headdesk CLI inside a Lima VM: `limactl shell --workdir / VM -- headdesk ...` |
| `mac` | the owner's own Mac | `headsight`, whose commands mirror headdesk's (built in parallel on `build/deskhands`) |

The three answer in the same words (`window 1 toplevel at=0,0 ...`,
`click=674,23 push button "OK" at=...`, a 16-digit hash), so one parser
reads them all.

## The file

```ini
[deskmcp]
ask = yes                ; no: the acting tools are not marked for asking
data = ~/.local/share/deskmcp   ; frames and the action log
irreversible = confirm*, pay, payment*, send, submit*, delete*, buy, transfer*, sign, purchase*, order, checkout, remove*, erase*, publish*, withdraw*, approve*
limactl = /opt/homebrew/bin/limactl

[desk gtk]
backend = headdesk       ; headdesk (default), vm or mac
app = env GSK_RENDERER=cairo gtk4-widget-factory
size = 1280x800
may = act
```

Per desktop: `backend`, `app` (the command deskmcp starts the desktop
with; none: a desktop the owner started, attached to by name), `size`,
`sandbox` (yes), `box` (the desktop's name), `network` (yes), `frozen`
(yes), `names` (yes: the app runs under `dbus-run-session`, so it can
describe itself), `record` (a directory where headdesk keeps its own
recording of the desktop), `program` (the headdesk or headsight program),
`vm` (the Lima instance), `may` (look), `max_type` (200),
`actions_per_minute` (60), `allow_keys`.

`deskmcp` with no file reads `$DESKMCP_FILE`, else
`$XDG_CONFIG_HOME/deskmcp/desks.ini`, else `~/.config/deskmcp/desks.ini`.

- **Call: the desktop's headdesk name is the file's name for it.** Why:
  the owner can `headdesk shot gtk x.png` the same desktop by hand. Cost if
  wrong: a desktop the owner runs by hand under that name is attached to,
  not started; `desk_list` says which.
- **Call: a desktop with `app` is started on first use, by `desk_look`
  too, in a box, frozen, under `dbus-run-session`.** Why: the owner named
  the program; a box keeps its writes away from the owner's files. Cost if
  wrong: a read-only tool starts a program (the owner's, boxed).
- **Call: desktops deskmcp started are ended when deskmcp ends** (stdin
  closed); their boxes stay. Why: no desktops left behind by a client that
  went away. Cost if wrong: a desktop the agent wanted to keep across
  sessions has to start again (its box still holds what it wrote).

## Tools

| Tool | Kind | What |
|---|---|---|
| `desk_list` | read | The desktops, backend, what may be done, running or not, the last frame. |
| `desk_look` | read | One frame as a PNG picture, with its hash (the frame's name) and the windows. |
| `desk_tree` | read | What the apps say is on screen: role, name, place, state. |
| `desk_find` | read | The things whose name holds a text, best fits first, with the point to click. |
| `desk_wait` | read | Until a named thing appears, or with `gone` disappears; at most 60 s. |
| `desk_changes` | read | What the box changed (`box diff`). |
| `desk_click` | act | By name (`name`, `role`, `nth`) or at a point of the frame. |
| `desk_press` | act | The app's own action of a named thing, no pointer. |
| `desk_fill` | act | Text into a named field, any characters. |
| `desk_type` | act | ASCII typed key by key where the keyboard is. |
| `desk_key` | act | Chords, `ctrl+s Return`; guarded chords refused unless listed. |
| `desk_scroll` | act | Wheel notches, at a point if given. |
| `desk_stop` | act | Ends the desktop; `discard` also empties its box. |

Read tools carry `readOnlyHint`. Acting tools carry `destructiveHint` and,
unless `ask = no`, `_meta["anthropic/requiresUserInteraction"]`; they are
listed only when some desktop has `may = act` and can name only those.

- **Call: acting by name is preferred and the tool descriptions say so**:
  "a name survives a window that moved; a pixel does not".

## Every acting call names its frame (gap 2)

`desk_look` returns a frame: headdesk's `hash` (a number for the pixels,
the same picture the same number), the PNG, its SHA-256. Every acting call
takes `frame`, required:

1. The frame must be one deskmcp returned for that desktop in this session
   ("no click before a look", as kvmmcp).
2. The desktop's hash now must equal it, or the call is refused as a stale
   look: "the desktop changed since frame A (it is B now): look again".
3. After the action the desktop is let settle, and the result names the
   frame before and after, each with the SHA-256 of its PNG. Both PNGs are
   in deskmcp's data folder, `frames/DESK/HASH.png`; one JSON line per call
   goes to `actions.log` there.

- **Call: desktops deskmcp starts are frozen** (`headdesk start
  --frozen`), and stepped until quiet (at most 60 frames) at each look and
  after each action. Why: an app with a spinner or a blinking caret changes
  its pixels all the time, so between a look and an act the hash would
  always differ and every action would be refused. A frozen desktop draws
  only when stepped, so its hash holds still between a look and an act.
  Cost if wrong: an app that needs real time to pass between frames (a
  timer, the network) shows its progress only at the next look; `frozen =
  no` turns it off, and then an animating app is refused as stale.
- **Call: the first line of every acting result is the frames line**
  (`frames: before HASH (png sha256 ...) after HASH (png sha256 ...)`).
  Why: harness's log keeps a tool's output up to 2 KB and `harness
  receipt N` signs those lines, so a receipt names the pictures and their
  SHA-256, and the PNGs can be checked against it. No harness code change.
  Cost if wrong: none in harness; the README of harness says where the
  pictures are.
- **Call: by default the acting result carries the picture after**
  (`look_after`, default true), and that frame counts as looked at. Why:
  the agent sees what came of it and can act again without a second call.
  Cost if wrong: tokens; `look_after: false` leaves it out.
- **Call: headdesk's own `record` is off unless the file names `record =
  DIR`.** Why: deskmcp's frames already cover every action; a recording
  takes a picture whenever the desktop changes. Cost if wrong: one line in
  the file.
- **Call: on the Mac the hash of a look with a window is the window's**
  (`headsight hash --window ID`). Why: the menu bar clock changes the whole
  screen every minute. Cost if wrong: a change outside the window is not
  seen as stale.

## What the person is asked (gap 3)

Acting calls take a required `intent`, a short sentence: what this does.
Before acting deskmcp reads what is there:

- at a point: the smallest thing the apps name that holds the point, and
  the nearest control around it (button, menu item, link, tab, check box);
- by name: the thing `find` lists first (or the `nth`);
- typing and keys: the thing that has the keyboard (`focused`).

The result says it ("Clicked push button "Pay now" at 674,23").

**Irreversible words.** A configurable list (`irreversible =`; default
above, `word*` takes endings too) marks a target whose name, or the call's
intent, holds one of them. Such a call:

- is refused unless it says `irreversible: true`, with "push button "Pay
  now" holds "pay", which the owner's list marks as irreversible: nothing
  was done. If this is meant, call again with irreversible: true; the
  person who is asked sees that." So the question a client shows has
  `"irreversible": true` and the intent in it.
- with `ask = no` is refused outright: nobody is asked, so deskmcp cannot
  know a person watches.

- **Call: runs nobody watches are covered by the mark, not by deskmcp.**
  harness never runs a tool marked `requiresUserInteraction` in a run
  nobody watches, so with `ask = yes` every acting tool, irreversible or
  not, is refused there; with `ask = no` irreversible ones are refused
  everywhere. Why: an MCP server cannot tell whether a person watches.
  Cost if wrong: a client that runs marked tools unattended runs an
  irreversible one that said `irreversible: true`.
- **Call: the intent's words count too.** Why: an app that names nothing
  (Qt, a canvas) still gets "pay the invoice" caught. Cost if wrong: an
  honest intent like "cancel, do not pay" asks for `irreversible: true`.
- **Call: a point with no name under it needs no `target`**, and the
  result says "nothing named there". Why: apps that describe nothing must
  stay usable by pixels. Cost: the list cannot see a pixel click on an app
  that names nothing; the intent is all it has.

## Waiting for a name (gap 4)

`desk_wait` polls `find` (stepping a frozen desktop until quiet between
tries) until the text appears, or with `gone: true` until nothing holds
it, at most `timeout_s` (default 10, at most 60).

- **Call: built in deskmcp, no headdesk change.** Why: `find` already
  answers it; two other branches change headdesk now. Cost: one `find`
  (a few hundred ms of AT-SPI) per try.

## Backends in detail

- `headdesk`: `headdesk CMD NAME ...`. A picture is written by headdesk
  into deskmcp's data folder and read back.
- `vm`: the same words after `limactl shell --workdir / VM --`.
  **Call: frames come back over standard output**: `sh -c` inside the VM
  runs `headdesk shot` into a temporary file, `cat`s it and removes it. Why:
  it needs no shared folder and no setup on the host. Cost: one more copy
  of a few hundred KB through ssh. `deskmcp check` says how to make the VM
  when `limactl list` does not have it.
- `mac`: `headsight CMD ...` with no desktop name; `click`, `move`,
  `scroll`, `key`, `type`, `press`, `fill` and `focus` are `headsight act
  ...`. No start, stop, box or freezing: it is the owner's own screen.
  Tested only against a stand-in script.

## harness

- `src/connectors.zig`: an entry may name a `command` (a program on this
  computer) instead of a `url`; `[deskmcp]` is one, with no sign-in.
- `harness audit` names deskmcp's and kvmmcp's servers as acting on a
  screen: their acting tools are marked by the server, asked every time.
- README: "Desktop use" replaces "Not in 0.4.1: ... desktop use
  (headdesk)"; the receipts section says where the frames are.

## Tests

- Unit: the file, the parsers of headdesk's answers, the irreversible
  words, chords, argv per backend, and every tool against a fake backend.
- `scripts/smoke.sh`: an MCP session against `scripts/standin.sh`, which
  plays headdesk (and, under another name, headsight, and limactl).
- Real: in the Lima VM `zigtest` (Ubuntu 24.04, aarch64), deskmcp against
  headdesk and `gtk4-widget-factory`; from macOS the `vm` backend against
  the same VM.
