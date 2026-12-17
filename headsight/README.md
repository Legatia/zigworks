# headsight

Sight for AI agents without a stream of screenshots. headsight waits until a
region of the screen, a window or the camera changes, goes still, or shows
some text, and then prints one line and the path of a small crop of just that
region. It also reads text on the device, and compares a region with a
reference taken earlier.

On the Mac it also has hands: pictures of the display or a window, what
apps say is on screen (Accessibility) by role and name, and clicks, keys and
typed text, with the commands and output lines of
[headdesk](../headdesk/README.md). See [Hands](#hands).

An agent that waits for something visual today takes screenshot after
screenshot and sends each one to the model: a 1600x900 image is about 1,900
input tokens, so polling every 10 s for 10 minutes is about 115k tokens and 60
model turns. With headsight it is one command that blocks, and the model does
nothing until there is something to look at.

macOS 14 or later on Apple Silicon: the screen, windows and the camera, with
text recognition. Linux (x86_64, arm64): the screen and windows on X11, on
sway and other wlroots Wayland compositors and on headdesk desktops, the
camera, and text recognition through tesseract when it is installed. Not
GNOME or KDE on Wayland (see Linux). Windows 10 and 11 (x86_64): the main
display and windows, with Windows's own text recognition; written on a Mac,
run on GitHub's Windows build machine and tried by hand on one Windows 11
machine (see Windows). Zig standard library, libc and, on the
Mac, Apple's frameworks (ScreenCaptureKit, AVFoundation, Vision, ImageIO,
ApplicationServices, Carbon, AppKit); one binary.

State: 0.3.0, built from source. The binaries on the releases page are
0.2.0 (macOS, and the camera only on Linux), which has no hands, no guard,
no screen or text on Linux, nothing for Windows, and no `text --file`,
`--no-prompt` or `--`. [CHANGELOG.md](CHANGELOG.md) lists what 0.3.0 adds;
deskmcp needs 0.3.0.

## Using it from an agent

Put headsight on PATH and add one line to the agent's instructions (for Claude Code, `CLAUDE.md`):

```
To wait for something on screen or camera to change, settle, or show text, use the headsight CLI instead of repeated screenshots: `headsight wait --change|--still|--text TEXT [--window APP] [--region X,Y,W,H]` blocks and prints a crop path; `headsight help` has the details.
```

With that line, Sonnet answered 12/12 watching tasks against 10/12 with screenshots, for 37% less cost and with 76% fewer images read (see Evaluation below).

## Quick start

Real output, against the test window in `scripts/fixture.swift`:

```
$ headsight wait --text "Export Done" --window "headsight fixture" --timeout 20
text after=2.4s found="Export Done: 42 files" box=130,197,770,82 crop=/var/folders/…/T/headsight/9e3a-1.png origin=114,181 scale=1

$ headsight wait --still --window "headsight fixture"
still after=2.1s crop=/var/folders/…/T/headsight/9e2e-1.png origin=0,0 scale=0.51

$ headsight snap --window "headsight fixture" --name before
snap source=window size=2000x1336 pixel_scale=2 region=0,0,2000,1336 crop=/var/folders/…/T/headsight/9e25-1.png origin=0,0 scale=0.51 ref=before
  (the page changes)
$ headsight diff --since before
diff since=before age=7s boxes=3
  box 368,192,544,96 crop=/var/folders/…/T/headsight/9e59-1.png origin=352,176 scale=1
  box 128,592,320,80 crop=/var/folders/…/T/headsight/9e59-2.png origin=112,576 scale=1
  box 464,384,208,80 crop=/var/folders/…/T/headsight/9e59-3.png origin=448,368 scale=1

$ headsight text --window "headsight fixture"
  "Export Done: 42 files" box=130,197,770,82
  "Counter: 7310" box=126,397,530,68
  "Plan: Pro" box=130,597,316,68
```

The crop is a PNG the agent opens with its own image tool. `origin` and `scale`
convert crop pixels back to source pixels: source = origin + crop / scale.

## Commands

| command | what it does |
|---|---|
| `snap [source] [--region R] [--name NAME]` | saves a crop; with `--name`, also keeps the region at full resolution as a reference |
| `wait --change\|--still[=MS]\|--text TEXT [source] [--region R] [--ignore R]... [--since NAME] [--timeout S]` | blocks until the region changes, stays unchanged for MS (default 800), or shows TEXT (case-insensitive; text already there counts) |
| `diff --since NAME` | every area that changed since the reference, with a crop of each (up to 8) |
| `drop NAME` | deletes a reference |
| `text [source \| --file IMAGE] [--region R] [--accurate]` | the text lines in the region, with boxes; `--file` reads an image file in place of a source (on Linux a PNG) |
| `windows` | windows that can be watched, front to back, each with the id `--window` takes |
| `shot FILE.png [--window ID]` | the main display or one window at full size, see [Hands](#hands) |
| `tree [--app NAME] [--all] [--max N]` | what the apps say is on screen, by role and name, with places |
| `find TEXT [--role ROLE] [--app NAME]` | the things called TEXT, each with the point to click |
| `act click\|move\|scroll\|key\|type\|press\|fill\|focus ...` | input and actions, see [Hands](#hands) |
| `hash [--window ID]` | a number for how the display or a window looks now |
| `check` | whether Accessibility and Screen Recording are on, and how to turn them on |
| `guard` | listens for the person at the Mac while an agent uses it: Esc twice, and their own keys and mouse, see [The guard](#the-guard) |

- Sources: the main display (default), `--window TEXT` (the frontmost window
  on the current desktop whose app name or title contains TEXT, including
  always-on-top windows; it is followed when it moves or is covered; a
  number that is a window's id from `windows` picks that window), `--source camera`, `--camera NAME`.
  On Linux the display comes from the environment; see Linux.
- Regions are `X,Y,W,H` in pixels of the source, origin top left. Every box
  headsight prints uses the same coordinates, so a box can be passed back as
  `--region`.
- `--json` (`snap`, `wait`, `diff`, `text`, `windows`) gives one JSON object
  instead of the line. The hands (`shot`, `tree`, `find`, `act`, `hash`,
  `check`, `guard`) and `drop` take no `--json`.
- `--no-prompt` (`snap`, `wait`, `diff`, `text`, `windows`): on macOS with
  Screen Recording off, exit 3 with the permission line and do not ask
  macOS to show its prompt. See Permissions and hosts.
- A lone `--` ends the options: every argument after it is a name or a
  text, also one that starts with `--`. Options go before it:
  `headsight find --role button -- --force`,
  `headsight act fill --app Notes -- FIELD "--text"`. The value of an
  option (`wait --text TEXT`, `--window TEXT`, `act click --name TEXT`) is
  taken as it is and needs no `--`. `act type` and `act key` take their
  words as they are: there `--` is typed, and is no key.
- Exit codes: 0 event or success, 1 timeout, 2 usage error, 3 permission
  missing, 4 capture failed (including `window gone`: the watched window
  closed, was minimised, its app was hidden, or it moved to another desktop;
  macOS doesn't tell these apart without Accessibility access).

What changed since the agent last looked: `snap --name before`, make the
change, then `wait --change --since before` (reports a change made before the
call at once) or `wait --still` followed by `diff --since before`. References
live in `$TMPDIR/headsight/ref/` (`/tmp/headsight-UID/ref/` when TMPDIR is
unset) with mode 0600, are never shown to the model, and are deleted after an
hour or by `drop`. Names are shared by every agent of the same user, so agents
running at the same time should use different names.

## How it decides

- Screen and windows: frames come from ScreenCaptureKit at 30 fps (`--fps`).
  macOS marks frames where nothing changed, and those cost nothing. Other
  frames are compared with the reference in 16x16 blocks; a block changes when
  its mean difference per byte is above 0.5. Changed blocks within one block
  of each other form a box. A 6x6 pixel change on a Retina screen is found.
- Windows: the title bar (top 28 points) is left out of `wait` and `diff`. It
  changes when focus moves and shows macOS's recording indicator while a
  window is captured. Windows with a toolbar (Safari, Finder) also restyle the
  toolbar when focus moves; leave it out with `--ignore` or watch a `--region`
  below it.
- Camera: 1280x720. The first frames are skipped while exposure settles, a
  noise level is measured per block over about a second, and a change has to
  stand out from it for 3 frames in a row. Sensor noise and flicker do not
  count as changes.
- `--text` runs Apple's text recognition on the first frame and then only on
  frames that changed.
- `text --file IMAGE` reads an image file (PNG, JPEG, GIF, WebP, HEIC,
  TIFF) with the same recognition. A photo is turned upright as its camera
  recorded it, and a long side over 8000 pixels is scaled down. It asks for
  no Screen Recording or Camera access. On a clean printed page the fast
  reading kept every line; `--accurate` lost a line in two pictures of
  five and garbled two words in a third, and read a shrunk picture's
  headings where the fast one read none. Try both on a poor picture.

## Permissions and hosts

macOS gives Screen Recording and Camera access to the app that started the
agent (Terminal, iTerm2, VS Code, Claude), not to headsight. When access is
missing, headsight names that app and the System Settings page:

```
permission: Screen Recording is off for "Terminal". System Settings > Privacy & Security > Screen Recording.
```

Which commands can make macOS show a permission prompt:

- `snap`, `wait`, `diff`, `text` and `windows` on the screen or a window,
  when Screen Recording is off: headsight asks macOS to list the app
  (`CGRequestScreenCaptureAccess`), and macOS shows its prompt the first
  time. With `--no-prompt` they do not ask: they print the permission line
  and exit 3, as they do anyway. deskmcp runs `windows` with it.
- A command that names the camera (`--source camera`, `--camera NAME`),
  the first time: macOS asks about the camera. `--no-prompt` does not
  change this.
- `text --file`, `drop`, `help`, `version` and the hands (`shot`, `tree`,
  `find`, `act`, `hash`, `check`, `guard`) never ask; see Hands.

Tested: Terminal (screen, windows and camera). Not yet tested: iTerm2,
Ghostty, VS Code's terminal, the Claude desktop app. Agents over ssh or under
launchd have no app to hold the permission and get a message saying so.

## Hands

macOS only. The commands and their output lines are headdesk's, so that one
program (deskmcp) drives headdesk on Linux and headsight on a Mac. Real
output of what could be run here:

```
$ headsight check
host app="Terminal"
accessibility no: turn on "Terminal" in System Settings > Privacy & Security > Accessibility (tree, find and act need it)
screen-recording yes
input-monitoring no: turn on "Terminal" in System Settings > Privacy & Security > Input Monitoring, then quit and reopen "Terminal" if it stays off (only guard needs it)
screen locked: act sends no pointer or keyboard input until it is unlocked

$ headsight guard
permission: Input Monitoring is off for "Terminal". System Settings > Privacy & Security > Input Monitoring.

$ headsight tree
permission: Accessibility is off for "Terminal". System Settings > Privacy & Security > Accessibility.

$ headsight act key cmd+shift+q
headsight: cmd+shift+q was not pressed: Command-Shift-Q logs the owner out of macOS. headsight never presses it; that is for the owner's own hands
```

What the lines look like with the permissions on (from the unit tests, not
from a real app):

```
$ headsight tree --app TextEdit
app "TextEdit"
  window "Untitled" at=200,100 size=1600x1200 window=77
    button "Save" at=240,1200 size=160x60 window=77
    text field "Name" text="draft one" at=240,200 size=600x48 window=77 focused editable
    check box "Bold" at=240,500 size=120x40 window=77 checked
  menu bar "" at=0,0 size=3024x48
    menu bar item "File" at=120,0 size=80x48

$ headsight find save
click=320,1230 button "Save" at=240,1200 size=160x60 window=77
click=330,450 button "Save As…" at=240,420 size=180x60 window=77

$ headsight act click --name Save
at=320,1230 window=77

$ headsight act press Save
pressed button "Save"

$ headsight act fill Name "héllo wörld ✓"
filled text field "Name"
```

| Command | |
|---|---|
| `shot FILE.png [--window ID]` | The main display, or window `ID` alone whatever covers it, at full size: `shot file=/abs/FILE.png size=WxH bytes=N`. Needs Screen Recording. |
| `tree [--app NAME] [--all] [--max N]` | `app "NAME"` lines and, indented, every thing on screen: role, name, ` text="…"` when it holds other text, ` at=X,Y size=WxH`, ` window=ID` when it is in a listed window, then ` focused`, ` checked`, ` selected`, ` expanded`, ` editable`, ` disabled`. Without `--app`: the frontmost app (with its menu bar), then every app with a window on screen. `--app NAME`: running apps whose name holds NAME. `--all` also lists what is not on screen; `--max` (1500). A hidden app is one line, `app "NAME" is hidden (--all lists its things)`, and one that does not answer `app "NAME" does not answer`. |
| `find TEXT [--role ROLE] [--app NAME]` | `click=X,Y` and the thing's line, best fits first. Exit 1 and `nothing is called that` when there is none. `""` with `--role`: everything of that role. A TEXT that starts with `--` goes after a lone `--` (also for `act press` and `act fill`). |
| `act click X Y [--window ID] [--button left\|right\|middle] [--double]` | Moves the pointer there and clicks: `at=X,Y window=ID` (the window under the point, or `window=none`). With `--window`, X Y are pixels of that window. |
| `act click --name TEXT [--role ROLE] [--nth N] [--app NAME]` | Clicks the middle of the one thing called TEXT. Several fit equally: they are listed on stderr and nothing is done (exit 2); `--role` narrows, `--nth` takes the Nth as `find` lists them. |
| `act move X Y [--window ID]` | Moves the pointer only. |
| `act scroll STEPS` | Wheel notches down (negative: up) where the pointer is; at most 100. |
| `act key KEY...` | Chords one after the other: `Return`, `Tab`, `Escape`, `F5`, `a`, `cmd+s`, `ctrl+shift+t`, `cmd++`. |
| `act type TEXT` | Any text, whatever the keyboard layout, also `--` or one that starts with it. A line feed is Return, a tab is Tab. |
| `act press TEXT [--role ROLE] [--nth N] [--app NAME]` | The thing's own action (AXPress), without the pointer: `pressed ROLE "NAME"`. |
| `act fill FIELD TEXT [--role ROLE] [--nth N] [--app NAME]` | Sets the field's value and reads it back: `filled ROLE "NAME"`. If the app does not take it, clicks the field, selects all (cmd+a) and types the text: `typed into ROLE "NAME"`. |
| `act focus ID` | Makes window `ID`'s app frontmost and the window raised and main. |
| `hash [--window ID]` | 16 hex digits; the same picture gives the same number. The menu bar clock changes the display's every minute. |
| `check` | `host`, `accessibility`, `screen-recording`, `input-monitoring` and `screen` lines; exit 0 when Accessibility and Screen Recording are on, 1 when not (Input Monitoring is `guard`'s alone and does not count). Never asks macOS to show a prompt. |
| `guard` | A line for what the person at the Mac does, until its standard input ends: see [The guard](#the-guard). |

Exit codes for these: 0 done, 1 not reached (nothing found, the app did not
do it, a permission off in `check`), 2 a wrong command (also an unknown or
refused key, several things that fit equally, no window with that id, a
point off the display), 3 a permission is off, 4 failed (also: input while
the screen is locked). Errors go to stderr as `headsight: …`.

**Places.** Every place is in pixels of the main display, origin top left:
the pixels `shot` writes and `windows` prints. A point from a picture, from
`find` or from `tree` goes straight into `act click`. Window ids are the
ones `windows` prints; `--window` here takes the id only.

**Names.** Roles are macOS's without `AX`, in lower case words: `button`,
`text field`, `pop up button`, `static text`, `menu bar item`. `--role`
takes these or macOS's own (`AXButton`). A thing's name is its title, else
its description, else the title of what labels it, else (static text) its
text. A name fits best when it is the same, then the same but for case,
then when it holds the text; a label inside a button of the same name
counts as the button. Unnamed groups and scroll areas are left out of
`tree`; what is in them is kept. A secure text field's value is never read.
headsight sets `AXManualAccessibility` on the apps it reads, so that Chrome
and Electron apps describe their pages.

**Keys.** headdesk's names (`Return`, `Escape`, `Tab`, `backspace`, `delete`,
`Home`, `PageUp`, `Up`, `F1` to `F20`, `minus`, `period`, `plus`...) and
modifiers: `cmd` (also `command`, `super`, `meta`, `win`), `alt` (also
`option`, `opt`), `ctrl`, `shift`. `backspace` deletes to the left and
`delete` to the right, as on Linux. A letter in a chord is found in the
current keyboard layout, so `cmd+z` is Command-Z on a German layout too.

**What headsight refuses**, whoever asks:

- `cmd+shift+q` (log out), `ctrl+cmd+q` (lock the screen) and
  `cmd+alt+escape` (Force Quit), also with further modifiers. Nothing is
  pressed, exit 2. The power, eject and media keys have no name. `cmd+q`
  passes: apps ask about unsaved work.
- Pointer and keyboard input while the screen is locked: it would go to the
  login window. `press`, `fill` through the value, `focus`, `tree` and `find`
  go to the apps and work.
- Nothing is held between calls: every call lets go of its keys and buttons.
  No dragging, no modifier-click.

Asking the owner before an action is deskmcp's and harness's work, not
headsight's.

**Permissions.** `tree`, `find` and `act` need Accessibility, `shot` and
`hash` Screen Recording, `guard` Input Monitoring, all for the app that
runs the agent (Terminal, iTerm2...). `shot`, `tree`, `find`, `act`,
`hash`, `check` and `guard` never ask macOS to show its prompt; they print
the line above (exit 3) and `check` says what to turn on where. `windows`,
`snap`, `wait`, `diff` and `text` are not among them: with Screen
Recording off they ask macOS, which shows its prompt the first time,
unless they are run with `--no-prompt` (see Permissions and hosts).

### The guard

`headsight guard` is how a person stops an agent that is using their Mac,
and how the agent knows the person is using it too. It listens to the
keyboard and the mouse and prints a line for what it hears:

| Line | When |
|---|---|
| `ready` | it is listening |
| `stop` | Esc was pressed twice within one second |
| `touched key` | a key went down (at most one line in half a second) |
| `touched mouse` | a button went down or the wheel turned (the same) |
| `deaf` | a password field has the keyboard; see below |
| `hearing` | keys are heard again |
| `lost` | macOS turned the listening off for good; guard ends (exit 4) |

- **It changes and keeps nothing.** The listener is listen-only
  (`kCGEventTapOptionListenOnly`): every event goes on as it was. Which key
  it was is looked at only to tell Esc; no key is printed, written or sent
  anywhere.
- **headsight's own input is not counted.** Every event `act` posts carries
  a mark (the event's source user data), and the guard passes those by. So
  an agent pressing Escape twice through `act key` stops nothing.
- **While a password field has the keyboard, no key is heard.** macOS
  passes keys to no listener then (secure event input; Terminal's Secure
  Keyboard Entry does the same while Terminal is in front). The guard says
  `deaf`, since Esc twice would not be heard, and `hearing` when it is
  over. The mouse is heard throughout. What uses the guard should do
  nothing while it is deaf; deskmcp does so.
- **It runs until its standard input ends**, so it ends with the program
  that started it, also when that program dies. From a terminal: Ctrl-C.
- **It needs Input Monitoring**, and asks `check`'s question before it
  opens anything: opening the listener without the permission would make
  macOS show its prompt. Without it: the permission line and exit 3.
- Mouse movement alone is not a line, and a held key is one press.

**What was run, and what was not.** The Mac this was built on has its
screen locked, and permission prompts are the owner's. Run: the unit tests
(chords and key codes, refused chords, typed text, roles, names, states,
places, what is on screen, window matching, ranking, `--nth`, thing lines,
the tree's text, every argument check, `check`'s lines, the hash), the
reading of the main display's scale, the window server's list and the
keyboard layout, and the smoke script (every usage error and refused chord
against the binary, `check`, and `tree` and `find` stopping at the missing
permission). Never run on that Mac: `shot` and `hash` on a real display or
window, `tree`, `find`, `act` against any real app, the walk of a real
Accessibility tree and its matching to window ids, `check` with
Accessibility on, and any input event. Run nowhere at all: `click`,
`move`, `type`, `fill`'s typing, `press` and `focus`. `scroll` and `key`
were sent once on GitHub's Mac, in the guard check below; nothing there
looked at what they did to an app. Expect the first real run to find
something.

Since 0.3.0 the smoke script also runs `shot`, `hash`, `windows`, `snap`,
`text`, `tree` and `find` against the real screen, only on a CI machine
(`CI` set) where `check` says the permission is on. It checks the exit
code, that `shot` and `snap` wrote PNG files, and the shape of the lines,
and prints the rest (`mac: headsight ...` lines) unchecked. These checks
were written without a machine to run them on and have not run yet: the
first CI run of 0.3.0 is their first. `wait` is not among them (starting a
screen stream has no time limit of its own); `scripts/live.sh` runs it
against a test window, by hand.

Of `guard`, run on that Mac: the rules for its lines (unit tests), its
refusal without Input Monitoring, and `check`'s line. Never run there: the
listener itself, since the permission is off and giving it is the owner's.
The smoke script tries it where it may: on a CI machine with the
permissions on it sends a wheel notch and Escape twice with `act` and
expects no line, then the same without the mark (`HEADSIGHT_TEST_UNMARKED`,
which exists for this test and can only make the guard take headsight's
input for a person's) and expects `touched mouse`, `touched key` and
`stop`. GitHub's Macs have the three permissions on, and that check ran
and passed there on 2026-12-15 (macOS 15, the run of commit `f5a7f9c`):
the listener opened, heard the wheel and Esc twice, and passed by what
headsight sent. Not checked by any test: `deaf` and `hearing` with a real
password field, and a key pressed by a hand.

## Linux

`snap`, `wait`, `diff`, `drop`, `text` and `windows` work on Linux with
the same output as on the Mac. The hands (`shot`, `tree`, `find`, `act`,
`hash`, `check`, `guard`) are macOS only and say so (exit 4). The
display is chosen from the environment, in this order:

| variable | display | windows |
|---|---|---|
| `HEADSIGHT_DESK=NAME` | the headdesk desktop NAME (its control socket) | headdesk's windows, each captured alone |
| `WAYLAND_DISPLAY` | a Wayland compositor with wlroots screencopy (sway, Hyprland, river, Wayfire, labwc): the first output | sway only, through its IPC (`SWAYSOCK`) |
| `DISPLAY` | an X server on this machine (`:N`): the whole X screen | `_NET_CLIENT_LIST_STACKING`, or the top-level windows without a window manager |

With none set, headsight says so. To watch through X on a desktop that has
both, unset `WAYLAND_DISPLAY`.

- **GNOME and KDE on Wayland are not supported.** They offer no screencopy;
  capture there goes through the xdg-desktop-portal ScreenCast, which asks a
  person to pick a screen and streams through PipeWire. headsight doesn't
  use it yet and says so. It doesn't fall back to XWayland, which shows only
  X11 apps. An X11 session of GNOME or KDE works through `DISPLAY`.
- X11: the protocol is spoken over the local socket, with the
  `MIT-MAGIC-COOKIE-1` from `$XAUTHORITY` or `~/.Xauthority`, and MIT-SHM
  when the server has it. TCP displays (`host:0`, ssh's X forwarding) are
  refused. Depth 24 or 32 only.
- A window on X11 is the client window without the window manager's frame;
  a window on sway is its rectangle of the output, without sway's title bar;
  a window on headdesk is captured alone at full size. No title bar is left
  out of `wait` and `diff` on Linux.
- While waiting: X11 and headdesk are read at `--fps` (default 30; headdesk
  only when its `hash` changes); Wayland frames come from the compositor only
  when something changed.
- Text: `text` and `wait --text` run `tesseract` (`sudo apt install
  tesseract-ocr`; `HEADSIGHT_TESSERACT` names another program). The region is
  scaled up 3 times (4 with `--accurate`) and inverted when it is dark. Lines
  tesseract is less than 30% sure of are left out. Without tesseract these
  commands say to install it.

The camera (V4L2):

- `--source camera` takes the first camera; `--camera NAME` matches the
  device's name (`v4l2-ctl --list-devices`) or takes a path like `/dev/video2`.
- The user needs access to the device: `sudo usermod -aG video $USER`, then log
  in again. headsight names the device when access is missing.
- Cameras must offer YUYV, which nearly all USB cameras do. Frames are
  1280x720 when the camera offers it.
- Crops are uncompressed PNG files, about 1.8 MB at 1024x576. The image the
  model sees is the same.
- Tested on Ubuntu 24.04 (arm64) with the kernel's test camera (vivid) and
  v4l2loopback; not yet on a physical camera on a Raspberry Pi or Jetson.

Tested on Ubuntu 24.04 (arm64, in a VM): X11 under Xvfb 21 with xterm and
xlogo; Wayland under sway 1.9 headless (wlroots 0.17, pixman renderer) with
foot; a headdesk desktop with its test client; tesseract 5.3.4. On x86_64,
GitHub's Linux machine (Ubuntu) runs `scripts/screen-linux.sh` in CI with
Xvfb, xterm, sway, foot, tesseract and headdesk installed; a part whose
programs are missing is skipped with a line saying so. Not run: a real X11
desktop with a compositor, a HiDPI or multi-monitor setup, Wayland
compositors other than sway, an x86_64 machine other than GitHub's.

## Windows

Written on a Mac from Microsoft's reference and compiled for Windows. What
is known comes from GitHub's Windows build machine (Windows Server 2025, a
1024x768 desktop at 100%), where the tests and `scripts/smoke-windows.sh`
say what each command gave, and from one Windows 11 machine (one monitor,
1920x1080 at 100%), where the same tests and script passed and a few
commands were tried by hand on test windows. On 2026-12-15 on GitHub's
machine:

- the screen was captured, `windows` listed the two windows on it, and the
  first was captured by itself;
- `snap`, `snap --name` and `diff --since` worked;
- `text --file` read a made-up invoice's three printed lines exactly, with
  their boxes, in under a second;
- `text` on a corner of the screen read a terminal's lines, some
  characters wrong (`0` and `4` read as `U`, `-` as a long dash);
- `wait --still --timeout 5` timed out; a terminal on that screen was
  printing, so this says nothing either way.

On the Windows 11 machine, the same day:

- `windows` listed the windows on screen and left a minimized one out;
- `text --window` read a window's two lines and its title exactly, and read
  them the same while another window covered it; one reading took 0.9 s;
- `wait --text "done" --window` found the word about a second after the
  window showed it;
- `wait --still --timeout 5` came back after 0.9 s on a quiet desktop;
- a window made 520x300 at 200,200 was listed as 506x293 at 207,200: the
  frame without Windows's unseen border.

Not run anywhere: a monitor at another scale, two monitors, a window on
another virtual desktop, the lock screen. `wait --change`, and `wait
--still` on a window, have no recorded run either: since 0.3.0
`scripts/smoke-windows.sh` runs both and prints what they gave without
checking it, and no such run has been read yet.

- **What works:** `snap`, `wait`, `diff`, `drop`, `windows` and `text`, on
  the main display and on windows. Not the camera, and not the hands
  (`shot`, `tree`, `find`, `act`, `hash`, `check`): both say so.
- **The screen** is read through GDI (`BitBlt`), in real pixels on every
  monitor scale. Only the main display.
- **A window** is drawn by itself with `PrintWindow`, so covered parts are
  in the picture; where Windows refuses that, the picture is what the
  screen shows at the window's place. Its size is the frame you see,
  without the unseen border Windows keeps around a window for resizing.
  `windows` lists the windows a person sees: shown, not minimized, with a
  title; not tool windows, and not windows Windows hides (another virtual
  desktop, a suspended store app). `app` is the program's file name
  without `.exe`. No title bar is left out of `wait` and `diff`.
- **Text** is Windows's own recognition (Windows.Media.Ocr), which every
  Windows 10 and 11 has. It is reached through Windows PowerShell 5.1 from
  the system folder: the region is written as a BMP file in the temporary
  folder, read, and removed. Each reading starts PowerShell once (0.9 s a
  reading on the Windows 11 machine), so `wait --text` reads far fewer
  pictures a second than on the Mac. `--accurate` changes nothing.
  Every line's confidence is 0.5: Windows gives none.
- **A language for text:** Windows needs text recognition installed for
  one of your languages; where it has none, `text` says so.
  `HEADSIGHT_OCR_LANG=en-US` names the language to read with.
- **`text --file`** reads PNG files only (8-bit colour, not interlaced).
- **The lock screen:** headsight notes when it is up (the desktop that
  takes input can't be opened then). What a capture shows meanwhile was
  not tried.
- Crops and references are under `%TEMP%\headsight`.
- Not handled: a window of a program that does not scale with the monitor
  (its picture may be the wrong size), and HDR colour.

## Privacy

- Frames stay on the machine. Nothing is sent anywhere; headsight prints paths,
  boxes and text.
- Crops are capped at 1024 px on the long side and removed after a day.
  Full-resolution frames exist only as named references, removed after an hour.
- The camera opens only for a command that names it (`--source camera`,
  `--camera NAME`) and closes before the command returns.
- `guard` hears every key press and mouse button while it runs, and that
  is all it does with them: a line that a key or a button went down, or
  that Esc came twice. Which key, what was typed and where the pointer was
  are not printed, kept or sent. It runs only when started, and macOS
  lists the app that may start it under Input Monitoring.

## Limits

- macOS doesn't redraw windows that are fully covered, so nothing changes
  there.
- While the screen is locked, the screen source shows the lock screen and
  headsight prints a note saying so. Windows keep drawing: `--window` works
  with the screen locked.
- Text recognition mixes up similar characters (`0`/`O`) like any OCR;
  `--accurate` is slower and better on small text.
- `text --file` on Linux reads PNG files only (8-bit colour, not
  interlaced): for a JPEG or another kind run tesseract on the file
  (`tesseract FILE stdout`). Written on a Mac and compiled for Linux;
  run there by the tests on GitHub's Linux machines only.
- `guard` does not hear keys while a password field has the keyboard, and
  says so (`deaf`). It hears Esc from the session it runs in only: not at
  the login window, and not from another user's session.
- Hands (`shot`, `tree`, `find`, `act`, `hash`, `check`, `guard`) are macOS only,
  and only the main display: points elsewhere are refused and things on
  other displays are listed but not clicked.
- Names only where apps give them (Accessibility); elsewhere use `find`'s
  places or pixels from `shot`. Covered windows' things are listed: the
  window order is not consulted.
- An Accessibility window is matched to its id by its app and frame; two
  windows of one app with the same frame can swap ids.
- Typed text is one character per key event, 5 ms apart, at most 10,000
  bytes a call.
- On Linux, not GNOME or KDE on Wayland (see Linux above). Other systems are
  not supported.
- On an X server without a compositor, the covered part of a window shows
  what covers it: X keeps no hidden pixels. The part off screen is black.
- On Wayland the screen source is the first output only.
- tesseract is slower than Apple's recognition (0.1 to 1 s a read) and
  weaker on small or styled text.

## Speed

On a MacBook Pro (Apple Silicon, built-in Retina display 3024x1964):

| | |
|---|---|
| `snap` of a window | about 0.2 s |
| `wait --change --since NAME` when the change already happened | 0.14 s |
| `diff --since NAME` | 0.14 s |
| `text` on a window | 0.15 s |
| watching the whole screen at 30 fps (measured with the prototype, same capture and comparison code) | about 5% of one core, 84 MB |
| `snap --source camera` (includes warm-up) | about 1.9 s |

On Linux (VM on the same Mac, ReleaseFast, 1920x1080): `snap` 0.05 s on X11
(Xvfb), 0.01 s on sway; `wait` with nothing changing uses about 2% of one
core on X11 at 30 fps and nothing measurable on sway; `text` on an xterm
window 0.1 s.

## Evaluation

Headless Claude Code (Sonnet), 3 runs per task, one at a time, on a MacBook
Pro. Each task opens a floating test window with values that are random per
run (the same values and timings in both conditions):

- V1: wait for an export to finish (20 to 90 s) and report the file count
- V2: read a counter once it stops changing
- V3: edit a settings file, then report every change in the window, including
  one the agent didn't make (seats 12 to 1)
- V4: catch the file name in a notification shown for 3 s

Both conditions have the usual tools and one instruction line: for the shell,
how to use `screencapture` and read the PNG; for headsight, the line in
"Using it from an agent" above.

| | shell + `screencapture` | headsight |
|---|---|---|
| correct | 10/12 | 12/12 |
| cost, all 12 runs | $2.04 | $1.28 |
| model turns | 143 | 66 |
| images the model read | 38 | 9 |
| time from the event to the answer, all 12 runs | 542 s | 223 s |

Median seconds from the event to the answer, per task: V1 26 vs 6, V2 38 vs
24, V3 26 vs 17, V4 44 vs 4. The shell runs missed the notification once and
didn't report the window change once. One headsight run waited for the word
"finished" while the window said "Export Done", ran into its own 120 s
timeout, and then read the answer with `headsight text`.

Without any instruction line, the agent in this setup didn't try
`screencapture` at all and gave up on all 12 tasks.

## Build

Requires Zig 0.17.1, plus Xcode's command line tools on the Mac. Linux builds need nothing else; `zig build -Dtarget=aarch64-linux-musl` cross-compiles from either.

```sh
zig build                          # zig-out/bin/headsight
zig build test                     # unit tests and CLI checks (no capture; on a CI Mac with the permissions on, also the real screen)
scripts/live.sh                    # macOS: live check against a test window (needs Screen Recording); by hand, not part of zig build test or CI
scripts/live-linux.sh              # Linux: live check against virtual cameras (v4l2loopback, ffmpeg)
scripts/screen-linux.sh            # Linux: X11 (Xvfb), sway headless, headdesk, tesseract; part of zig build test
```

## License

MIT
