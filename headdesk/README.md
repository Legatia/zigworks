# headdesk

A headless desktop for AI agents on Linux. headdesk is its own Wayland
display server: graphical apps run inside it with no monitor and no GPU, and
an agent lists their windows, takes pictures of them, clicks, types, waits
until they have stopped drawing, and can freeze them and let single frames
through. "headterm, but for graphical apps." X11 apps run in it too, through
Xwayland, each X window a window of its own. With `--sandbox` the apps run in
a box: they read the system but write only into the box, their home is
empty, and what they changed can be listed, kept as a snapshot or thrown away.

One static binary of about 300 KB, pure Zig, no C libraries: it speaks the
Wayland wire protocol itself. Linux only (x86_64, arm64). On Windows it runs
inside WSL2, on macOS inside a Linux VM or container; it does not control the
host's own apps.

**State: 0.2.0, an experiment.** [CHANGELOG.md](CHANGELOG.md) says what it
has that the released 0.1.0 did not. The tests in this folder use a small
test client that ships with it (`headdesk-testclient`). Real apps were each
started by hand, see [Apps tried](#apps-tried): GTK 4, Qt 6, Chrome and
Firefox drew correctly and opened a menu on 19 November 2026, on the code
released as 0.1.0. The keyboard, clipboard, drag and drop, X11 and dma-buf
code written since was tried by hand on 6 December 2026 with GTK, foot and
X11 apps, and not with Qt, Chrome or Firefox. See
[What was run when](#what-was-run-when) and [Limits](#limits).

## Using it from an agent

Put headdesk on PATH and add one line to the agent's instructions (for Claude Code, `CLAUDE.md`):

```
For graphical Linux apps use the headdesk CLI: `headdesk start NAME -- CMD` makes a private desktop with the app in it, then `headdesk wait NAME`, `headdesk windows NAME`, `headdesk shot NAME FILE.png [--window N]`, `headdesk click NAME X Y [--window N]`, `headdesk key NAME ctrl+s`, `headdesk type NAME TEXT`, `headdesk copy NAME TEXT`, `headdesk paste NAME`, `headdesk drag NAME X1 Y1 X2 Y2`, and `headdesk kill NAME` at the end; for X11 apps add `--x11` to `start` or `exec`; `headdesk help` has the rest.
```

As MCP tools, with a picture named by its hash before every action and
the owner's file saying what may be done: [deskmcp](../deskmcp/) drives
this CLI, here or in a Lima VM.

## Quick start

Real output, with the test client as the app (a blue window with a red
button; a click on the button opens a green menu):

```
$ headdesk start demo --size 640x400 -- headdesk-testclient "first window"
started demo pid=399 size=640x400 layout=us

$ headdesk wait demo --windows 1
settled after=323ms windows=1 changed=0,0,640x400

$ headdesk windows demo
window 1 toplevel at=0,0 size=640x400 keyboard app=headdesk.testclient title="first window"

$ headdesk click demo 50 40
at=50,40 window=1

$ headdesk wait demo --windows 2
settled after=302ms windows=2 changed=20,60,120x80

$ headdesk windows demo
window 1 toplevel at=0,0 size=640x400 app=headdesk.testclient title="first window"
window 2 popup at=20,60 size=120x80 parent=1 keyboard

$ headdesk shot demo menu.png --window 2
shot file=/home/me/menu.png size=120x80 bytes=517

$ headdesk click demo 40 40 --window 2
at=60,100 window=2

$ headdesk wait demo
settled after=303ms windows=1 changed=20,20,120x120

$ headdesk key demo ctrl+s Return
$ headdesk type demo 'Hi! ✓'
$ headdesk kill demo
```

`wait` answers when nothing has been drawn for a while and says which part
of the desktop is different from the last time it answered: after the click
on the button, exactly the menu's rectangle.

## Commands

`NAME` is the desktop's name. Every answer is a line of `key=value` words
(or a list of lines) and an exit code: 0 done, 1 not reached (a wait timed
out), 2 a wrong command (a number that is not one included: `--timeout 5s`),
4 no such desktop.

A lone `--` ends the options: every argument after it is taken as it is, so
a `TEXT`, `FIELD` or name may start with `--`
(`headdesk find NAME --role button -- --force`,
`headdesk fill NAME -- FIELD --text`, `headdesk copy NAME -- --x`). An
option's own value is always taken as it is (`click NAME --name --force`).
In `start` and `exec` the `--` comes before `CMD`. `type` and `key` have no
options and take every word as it is: `type NAME --` types two dashes.

| Command | |
|---|---|
| `start NAME [--size WxH] [--cwd DIR] [--layout L] [--frozen] [--x11] [--sandbox ...] -- CMD...` | A new desktop (default 1280x800) with `CMD` in it. Returns once the desktop answers; it keeps running in the background. `--layout` is the [keyboard layout](#keyboard-clipboard-drag-and-drop) apps get (an XKB name: `de`, `fr`, `si`, `de(nodeadkeys)`; default `us`). With `--frozen` it starts [frozen](#frozen-desktops); with `--x11` it starts [Xwayland](#x11-apps) first and answers `x11=:N`; with `--sandbox` the apps run in a [box](#boxes). |
| `exec NAME [--x11] -- CMD...` | One more program on that desktop. `--x11` starts Xwayland first if the desktop has none. |
| `list` | The desktops that are running. |
| `status NAME` | Size, number of windows and apps, each app's pid or exit code, the box if there is one, X (`x11 display=:N pid=P windows=K`, or `x11 failed: ...`), every request an app made that this server does not know (`unknown ...`), and every GPU buffer it refused (`refused dmabuf: ...`). |
| `kill NAME` | Ends the apps (SIGTERM, then SIGKILL after half a second) and the desktop; returns when the desktop is gone. |
| `windows NAME` | Every window, menu and popup: number, kind, place, size, parent, which one has the keyboard, title; `x11` marks an X window. |
| `shot NAME FILE.png [--window N]` | The whole desktop as a PNG, or window `N` alone at full size, whatever covers it. |
| `wait NAME [--idle MS] [--timeout MS] [--windows N]` | Until nothing has been drawn for `--idle` (300 ms) and at least `N` windows are open. Says how long it took and the area that changed since the last wait that settled (`changed=X,Y,WxH` or `changed=none`). After `--timeout` (10 s): `timeout`, exit 1. |
| `tree NAME [--all] [--max N]` | What the apps say is on the desktop, see [Names instead of pixels](#names-instead-of-pixels): every button, field, menu entry and label with its role, name, place and state. `--all` also lists what is not on screen. |
| `find NAME TEXT [--role ROLE]` | The things whose name (or text) holds `TEXT`, best fits first, each with the point to click. Exit 1 if there are none. |
| `click NAME --name TEXT [--role ROLE] [--nth N]` | Clicks the one thing called `TEXT`. If several fit equally well it lists them and does nothing; `--role` narrows, `--nth` takes the Nth as `find` lists them. |
| `press NAME TEXT [--role ROLE] [--nth N]` | Does what a click on it would, without the pointer (the app's own action). |
| `fill NAME FIELD TEXT [--role ROLE] [--nth N]` | Puts `TEXT` into the field called `FIELD`: handed to the app as text (`filled ...`) when the field says it offers AT-SPI's EditableText. A field that does not say so is not asked, and one whose app refuses is left as it was: either gets clicked, its content selected and the text typed (`typed into ...`, with `(it does not offer EditableText)` in the first case). |
| `click NAME X Y [--window N] [--button left\|right\|middle] [--double]` | Moves the pointer there and clicks. `X Y` are desktop pixels from the top left, or with `--window` pixels of that window. |
| `move NAME X Y [--window N]` | Moves the pointer only. |
| `scroll NAME STEPS` | Wheel notches down (negative: up) where the pointer is. |
| `key NAME KEY...` | Keys with their modifiers, each pressed and let go: `Return`, `Tab`, `Escape`, `F5`, `a`, `ctrl+s`, `ctrl+shift+t`, `alt+F4`, `ä`, `altgr+q`. A character or keysym name (`slash`, `adiaeresis`) is the key that types it on the desktop's layout, with Shift or right Alt as needed. |
| `type NAME TEXT` | Any text (UTF-8), key by key: the layout's keys where it has the character, [spare keys](#keyboard-clipboard-drag-and-drop) for the rest. A line break is Return, a tab Tab. |
| `drag NAME X1 Y1 X2 Y2 [--window N] [--steps K]` | Presses the left button at `X1 Y1`, moves to `X2 Y2` in `K` steps (10) and lets go. Says what an app's drag came to: `drag=dropped window=M type=... action=copy`, `drag=cancelled`, or `drag=none` (no app started a drag). |
| `copy NAME TEXT [--mime TYPE] [--primary]` | Puts `TEXT` on the clipboard (or the primary selection, for middle-click paste), offered as text, or as `TYPE` only. |
| `paste NAME [--mime TYPE] [--primary] [--types]` | Prints what is on the clipboard, as UTF-8 text unless `--mime` says otherwise; `--types` lists the types offered. Exit 1 when it is empty. |
| `focus NAME N` | Brings window `N` to the front and gives it the keyboard. |
| `close NAME N` | Asks window `N` to close, as its close button would. |
| `freeze NAME` | Apps are no longer told to draw (they get no frame callbacks), and the time they are given with frames and input stands still. |
| `step NAME [N] [--until-quiet]` | While frozen: lets `N` frames (1) through, each 16 ms later on that clock. With `--until-quiet`: one frame at a time, each when the apps have answered the one before, until no app asks for another (at most `N`, default 600); answers `frames=K quiet=yes` or `quiet=no`. |
| `thaw NAME` | Back to normal. |
| `hash NAME` | A number for how the desktop looks now: the same picture, the same number. |
| `log NAME [--since N]` | One numbered record of every input and every drawing, in order, with the area each drawing changed. |
| `output NAME` | What the apps printed (stdout and stderr) since this desktop was started: `start` begins the file empty, so nothing of an earlier desktop of the same name is in it. Exit 4 once the desktop is gone. |
| `record NAME DIR [--fps N]` | From now on, keeps a [recording](#recordings) in `DIR`: the log, every input, and a picture whenever the desktop changed (at most `N` a second, default 10). |
| `record NAME --stop` | Ends the recording and writes its page. `kill` ends it too. |
| `replay NAME DIR [--settle \| --frozen] [--speed X]` | Sends a recording's inputs to this desktop again, at the recorded times (`X` times as fast), or with `--settle` each one once the desktop has been quiet for 200 ms, or with `--frozen` on a [frozen desktop](#frozen-desktops), stepping until the apps are quiet after each. Then says whether the desktop ends up looking the same: `picture=same`, or `picture=differs` and exit 1. |
| `box list` | The boxes: name, number of snapshots, open or closed. |
| `box diff BOX` | What was `added`, `changed` or `deleted` in the box since its last snapshot, as paths the apps saw. |
| `box snapshot BOX LABEL` | Keeps the box as it is now under `LABEL`; the box goes on from there. |
| `box snapshots BOX` | Its snapshots, oldest first. |
| `box restore BOX LABEL` | Back to that snapshot: what was written after it, and later snapshots, are gone. |
| `box reset BOX`, `box delete BOX` | Empties the box, snapshots included; removes it. |
| `check` | Whether this system lets you make boxes, and if not, why. |

## Boxes

```
$ headdesk start work --sandbox --share ~/project -- some-app
started work pid=439 size=1280x800 layout=us box=work
```

Options that go with `--sandbox`: `--box BOX` (which box; default the
desktop's name), `--share DIR` and `--share-ro DIR` (a directory of yours the
apps may use, or only read; shown at the same path), `--no-network`, and
`--as-root` (the apps are root inside the box, so that they can write
anywhere in it).

What an app in a box sees:

- **The system, to read.** `/usr`, `/etc`, `/var`, `/opt` and the rest of the
  root file system are there. Anything written, changed or deleted goes into
  the box's directory and nowhere else.
- **An empty home** of its own, kept in the box. Nothing of `/home`, `/root`,
  `/mnt` or `/media` is there, except what `--share` names.
- **Fresh `/tmp`, `/run` and `/dev`** (null, zero, full, random, urandom, tty,
  terminals of its own), its own `/proc` with only its own processes, and its
  own host name.
- **The network** as the host has it, or with `--no-network` only a loopback
  that is down.
- **The desktop's Wayland socket**, and not the desktop's control socket: an
  app can't drive its own desktop.

`exec` starts further programs in the same box while its first program
lives. When that ends, everything left in the box is ended with it.

A box outlives its desktop: start another desktop with the same `--box` and
the apps find what they left. Real output, after an app had written four
things:

```
$ headdesk box diff b1
added   /usr/hello-from-box
added   /root/note.txt
deleted /etc/hostname
changed /etc/issue
4 changed in box b1

$ headdesk box snapshot b1 clean
$ headdesk box restore b1 clean      # later: everything since is gone
```

`snapshot`, `restore`, `reset` and `delete` need the box closed (no desktop
using it). A snapshot costs nothing: what was written so far is set aside as
a layer and the box goes on writing above it.

Boxes are kept in `$HEADDESK_BOXES`, else `$XDG_DATA_HOME/headdesk/boxes`,
else `~/.local/share/headdesk/boxes`.

**How strong it is.** A box is made of Linux namespaces (user, mount, pid,
ipc, uts, and network with `--no-network`) with an overlay over each
top-level directory of the system, as containers and bubblewrap are made.
The apps have no privileges outside it and can't gain any (`no_new_privs`).
It is not a virtual machine: the kernel is shared, so a kernel bug can be a
way out, and nothing limits the CPU, memory or disk a box uses. With the
network on, an app can reach whatever the host can, including services on
localhost.

Tried on Ubuntu 24.04 in WSL2 (kernel 6.18), as root and as an ordinary
user: the tests, and by hand the GTK 4 demo and Chrome (which loaded a page
and left its 261 profile files in the box). Not tried: installing packages
inside a box, and other distributions.

## Names instead of pixels

Apps describe themselves to screen readers over the accessibility bus
(AT-SPI). headdesk reads the same description, so that an agent can click
"Save" instead of 412,88. Real output, GTK 4 demo and Chrome:

```
$ headdesk tree gtk
app "gtk4-widget-factory"
  application "GTK Widget Factory" at=0,0 size=1400x800 window=1
    tab panel "Page _1" at=10,57 size=1380x733 window=1
      text box "" at=19,146 size=412x34 window=1 editable
      checkbox "checkbutton" at=14,413 size=118x26 window=1 checked
      ...

$ headdesk find chrome "Press me"
click=44,220 push button "Press me" at=8,209 size=73x22 window=1

$ headdesk click chrome --name "Press me"
at=44,220 window=1

$ headdesk press chrome "Press me"
pressed push button "Press me"

$ headdesk fill gtk "" "héllo wörld ✓" --role "text box" --nth 3
filled text box ""
```

Places are desktop pixels, ready for `click`. A name fits best when it is
the same, then when it is the same but for case, then when it holds the
text; a label inside a button of the same name counts as the button.
Containers without a name are left out of `tree`, and so is everything the
app says is not on screen.

What it needs: the app started under a D-Bus session (`headdesk start NAME
-- dbus-run-session -- APP`), and `at-spi2-core` installed, which desktop
systems have. Per toolkit, as tried on Ubuntu 24.04:

| | |
|---|---|
| GTK 4.14 | Describes itself without being asked. `tree` (about 150 things in 0.3 s), `click --name`, `press` and `fill` worked. The entries of an old-style combo box's popup are not in its description. |
| Chrome 158 | Needs `--force-renderer-accessibility`; then the page is described too (headings, buttons, fields). `click --name` worked on a page button and on an entry of the main menu, `press` on a page button; `fill` fell back to typing. |
| Firefox 160 | Describes itself (headdesk sets `GNOME_ACCESSIBILITY=1`); `tree` listed its welcome screen. Nothing more was tried. |
| Qt 6.4 | Did not put itself on the accessibility bus at all, with `QT_LINUX_ACCESSIBILITY_ALWAYS_ON=1` set. By position only. |

What to know:

- The description is the app's, and apps differ: roles have each toolkit's
  names (`push button` in Chrome, `button` in GTK), many things have no
  name, and some are not described at all.
- Reading it asks the app several questions per thing, so a large window
  takes a moment (`--max`, default 1500 things for `tree`). It is read by
  the `headdesk` command itself, not by the desktop's process, so a slow app
  holds nothing else up.
- headdesk asks each thing only about what it says it offers: its place
  of a thing with Component, its text with Text, `press` with Action, and
  `fill`'s direct way with EditableText. Asked about more, GTK 4.14 crashed.
- The tests can't cover this (the test client does not describe itself):
  they check how names are matched and that `tree`, `find`, `click --name`,
  `press` and `fill` say "no accessibility bus" without one, and no more.
  Everything above was done by hand, once, by 19 November 2026 (GTK 3 under
  X on 6 December). `fill` has asked for EditableText before using it only
  since 16 December 2026, and that has not been run with any app.

## Keyboard, clipboard, drag and drop

headdesk writes the keymap apps get, so it decides which key types which
character. `type` uses the layout's own keys (Shift and right Alt as the
character needs); a character the layout does not have is put on a spare
key first (F13 to F24, the RO and YEN keys, keypad keys other than Enter),
and every app gets the new keymap before the key. Apps see a key press with
the right character; a web page sees `code: "F13"` for such a key.

Real output, GTK 4 demo (a click on a field first):

```
$ headdesk start gd --layout de --size 1024x700 -- env GSK_RENDERER=cairo dbus-run-session -- gtk4-widget-factory
started gd pid=15555 size=1024x700 layout=de
$ headdesk type gd 'zy@ÄöÜß€<>|{} ✓'      # all on de keys but ✓
$ headdesk key gd ctrl+a ctrl+c
$ headdesk paste gd
zy@ÄöÜß€<>|{} ✓

$ headdesk drag g 60 75 150 250             # selected text, onto another field
drag=dropped window=1 type=application/x-gtk-local-dnd action=copy
```

- **Layouts.** `--layout` reads the layout from the system's XKB files
  (`/usr/share/X11/xkb`, or `$XKB_CONFIG_ROOT`; the xkb-data package):
  the 49 keys of the main block, group 1, levels 1 to 4. headdesk writes
  the whole keymap itself, with its own key types, so the app sees exactly
  what headdesk thinks it sent; `us` is built in. `key` keeps naming the
  same keys on every layout (`Return`, `F5`, `ctrl`); a character is
  looked up on the layout, so on `de` `ctrl+z` is the key US calls Y.
  Recordings keep the layout, and `replay` refuses a desktop with another.
- **Clipboard.** Apps copy and paste through `wl_data_device` as on any
  desktop; `copy` makes headdesk the owner of the clipboard, `paste` asks
  the owner for its data (at most 5 s, 16 MB). The primary selection
  (select, then middle-click) works the same way with `--primary`.
- **Drag and drop.** `drag` paces itself: 80 ms after the press, 30 ms per
  step, 120 ms before the release, so that the app sees the motion and
  starts its drag. headdesk then carries the drag to whatever surface is
  under the pointer, in any window of the desktop: the target's choice of
  type and action goes back to the source, and the data goes from app to
  app through a pipe. `copy` and `drag` are inputs: recorded and replayed.

## X11 apps

```
$ headdesk start x --x11 --size 1024x700 -- xterm
started x pid=15116 size=1024x700 layout=us x11=:0
$ headdesk exec x -- xeyes
$ headdesk windows x
window 1 toplevel at=0,0 size=1024x700 app=XTerm x11 title="me@vm: ~"
window 2 toplevel at=0,0 size=1024x700 keyboard app=XEyes x11 title="xeyes"
```

With `--x11` (on `start`, or on `exec` for a desktop that has none yet)
headdesk starts Xwayland, rootless, and is its window manager. Every X window
an app maps is a window here: `windows`, `shot --window`, `click --window`,
`focus`, `close`, `wait`, `hash`, the log, freezing, recordings and `tree`
treat it as a Wayland window. Menus and tooltips (X override-redirect
windows) are popups with the app's main window as parent.

- **Where X windows go**: as Wayland windows. A main window fills the
  desktop (and is told it is maximized); a dialog, a window for another
  (`WM_TRANSIENT_FOR`) or one of fixed size keeps its size and is centred;
  menus go where the app puts them. No frames are drawn.
- **Focus and stacking**: a click or `focus` brings an X window to the front
  in X too and gives it X's keyboard focus. Xwayland's input waits until X
  has done that (one round trip), so that a click lands on the window shown
  on top. `close` sends `WM_DELETE_WINDOW`, or ends the app's connection to
  X when the window does not take that.
- **DISPLAY**: Xwayland chooses the display number. Its socket is the file
  in `/tmp/.X11-unix` only (no abstract socket), and a client needs the
  cookie in `XAUTHORITY`, a file in the desktop's directory. Every program
  started after X is up gets both; Wayland apps keep to Wayland (`GDK_BACKEND`
  and `QT_QPA_PLATFORM` say so), so GTK 3 needs `GDK_BACKEND=x11` to run
  under X.
- **In a box** Xwayland runs inside the box, its socket in the box's own
  `/tmp`.
- **What it costs**: `start --x11` took 52 ms instead of 31, and Xwayland
  60 MB (VM, arm64).

What does not reach X apps:

- **The keyboard layout.** X apps type on US keys: Xwayland 23.2 kept its
  own US keymap whatever keymap headdesk sent (also after `setxkbmap`). So
  `--layout` and characters outside US ASCII do not reach X apps (`type`
  of `ä` into xterm gave nothing).
- **The frame clock.** A frozen desktop shows no new picture of an X window
  until a step (Xwayland waits for frames as Wayland apps do), but X events
  carry the X server's own time: an X app's animation runs on and jumps.
- **The clipboard and drag and drop between X and Wayland apps.** Between X
  apps it is Xwayland's own (not tried).
- **Window-manager requests**: moving or resizing by the window manager,
  iconifying, full screen by `_NET_WM_STATE`.
- **Names**: from toolkits that speak AT-SPI under X (GTK 3: `tree`, `find`,
  `click --name` worked); xterm, xeyes and other Athena apps are pixels.

## Recordings

```
$ headdesk record demo run1 --fps 20
recording dir=/home/me/run1 fps=20
  ... clicks, keys ...
$ headdesk record demo --stop
stopped pictures=5 inputs=4 dir=/home/me/run1
```

A recording is a directory:

| File | |
|---|---|
| `index.html` | A page with the pictures in order, a slider, and the log up to the picture shown, inputs in bold. Open it in a browser; it needs nothing else. |
| `frames/000001.png` ... | The desktop each time it looked different. |
| `frames.txt` | Per picture: number, milliseconds since the start, a hash of the pixels, and the area that changed (`20,60,120x80`). |
| `inputs.txt` | Per input: milliseconds, and the command as it was given. |
| `events.txt` | The log: inputs, windows opening and closing, every drawing. |
| `meta.txt` | The desktop's size and when the recording started. |

`replay` sends the inputs to a desktop again and compares the hash of how
it looks at the end with the recording's last picture, so a recording made
once is a test that can be run again:

```
$ headdesk start demo2 --size 640x400 -- the-app
$ headdesk replay demo2 run1 --settle
replayed inputs=4 picture=same
```

The desktop must have the recording's size, and the app must be in the state
it was in when the recording began: inputs are positions and keys, not
names of buttons. A picture that differs in one pixel differs; an app that
shows the time, a caret that blinks or an animation will differ for no good
reason (`freeze` helps with the last two).

## Frozen desktops

An app draws when the display server tells it that a frame is due. A frozen
desktop tells it only when stepped, and counts time for it in frames: the
timestamp that goes out with each frame, and with input, is a clock that
moves 16 ms per step and not at all in between. What an app draws from
frames and their timestamps is then the same on every run, however long the
steps take in real time.

```
$ headdesk start a --frozen -- the-app     # draws its first picture, then waits
$ headdesk step a 5 --until-quiet
frames=5 quiet=no                           # it wanted a sixth: it is animating
$ headdesk hash a
3f8a6c0d5e21b794
```

The tests start two frozen desktops with an animating client, step each five
frames with a different pause, and get the same hash from both.

`step --until-quiet` is the frozen way to wait: after an input, let frames
through until the app stops asking. `replay --frozen` does that after every
input of a recording.

What this does not reach: an app's own clock. Apps read the system's time
themselves, for a blinking caret, a timer, an animation that is not driven by
frames, or anything from the network, and headdesk does not change what they
read (that would mean putting code into the app). Freezing makes those apps
stop drawing, not stop counting: they jump ahead when stepped.

## Many at once

A desktop is one process with no GPU and no display behind it, so many fit
on a machine. `scripts/many.sh N` starts `N` desktops with the test client in
each and measures them. On a 20-core machine with 12 GB (Ubuntu 24.04 in
WSL2, one run each):

| Desktops | Size | Memory, desktop + test client | All together | CPU while idle | A picture of one |
|---|---|---|---|---|---|
| 10 | 1280x800 | 8.9 MB + 4.3 MB | 128 MB | 0.00% of a core | 8 ms |
| 100 | 1280x800 | 8.9 MB + 4.3 MB | 1.3 GB | 0.00% | 10 ms |
| 300 | 1280x800 | 8.9 MB + 4.3 MB | 3.9 GB | 0.60% | 10 ms |
| 100 | 640x400 | 2.9 MB + 1.3 MB | 410 MB | 0.00% | 2 ms |

Starting took 133 ms per desktop, one after the other, and a click on every
one of 300 with a wait for each to settle 32 s (the wait itself is 100 ms of
quiet). The memory is mostly pictures: each window's last picture is kept,
4 MB at 1280x800. A real app costs what the app costs (a browser takes
hundreds of megabytes); the numbers above are the floor. More than 300 was
not tried.

## How it works

- **One process per desktop.** `start` forks a process that listens on a
  Wayland socket and a control socket in its own directory
  (`$XDG_RUNTIME_DIR/headdesk/NAME`, else `$TMPDIR/headdesk-UID/NAME`;
  `HEADDESK_DIR` overrides the base). Apps are started with
  `XDG_RUNTIME_DIR` set to that directory and `WAYLAND_DISPLAY=wayland-0`,
  so nothing of theirs meets another desktop. `GDK_BACKEND`,
  `QT_QPA_PLATFORM` and `MOZ_ENABLE_WAYLAND` are set to Wayland, and
  `GNOME_ACCESSIBILITY` and `QT_LINUX_ACCESSIBILITY_ALWAYS_ON` to 1, unless
  the caller set them; `DISPLAY` is removed, and set to this desktop's X
  server once it has one.
- **The protocol by hand.** No libwayland, no wlroots: messages are parsed
  and built in `src/wire.zig`. Offered to apps: `wl_compositor`,
  `wl_subcompositor`, `wl_shm`, `wl_seat` (pointer and keyboard),
  `wl_output`, `wl_data_device_manager` (clipboard, drag and drop),
  `zwp_primary_selection_device_manager_v1`, `xdg_wm_base` (windows, and
  popups with grabs), `wp_viewporter`, `zwp_linux_dmabuf_v1`, and to
  Xwayland alone `xwayland_shell_v1`.
- **Pictures in memory.** Apps hand over pictures in shared memory
  (`wl_shm`) or in dma-bufs (`zwp_linux_dmabuf_v1`, version 3). There is no
  GPU: a dma-buf is read by mapping it, which works for one plane in the
  LINEAR layout (ARGB, XRGB, ABGR, XBGR 8888) in memory the CPU can map
  (udmabuf, vgem, a GPU driver asked for LINEAR). Anything else is refused
  when the buffer is made, and `status` says why (`refused dmabuf: a
  modifier other than LINEAR ...`); the app can then fall back to shared
  memory. On every commit the picture is copied and compared with the one
  before, which is where `changed=` comes from: what really differs, not
  what the app said it damaged.
- **X11.** `src/xwm.zig` is a window manager speaking X11 on Xwayland's
  `-wm` socket, with the wire format in `src/x11.zig` (no libxcb). It
  redirects the root's children (Composite), so that Xwayland gives each X
  window a surface and says which by a serial; it never waits on X, and
  matches replies to requests by their sequence numbers.
- **Windows.** A window without a parent fills the desktop (it is told it is
  maximized); a window with a parent (a dialog) keeps its own size and is
  centred. Popups go where their positioner says, slid onto the desktop.
- **Input** goes straight into the protocol: there is no input device and no
  permission prompt. A click goes to the topmost surface whose input region
  holds the point; while a button is held, motion goes to the surface it
  went down on. The keyboard is a layout that apps get as XKB text,
  `src/keymap.zig` writes it and `src/xkb.zig` reads layouts.
- **Freezing.** An app draws when the server tells it a frame is due.
  `freeze` stops telling; `step` tells once, with a timestamp 16 ms after
  the last.

## Apps tried

The experiment this version was built for: do real apps start, draw and open
a menu on a display server that offers shared-memory buffers only? Each app
below was started by hand on 19 November 2026 (Ubuntu 24.04 in WSL2,
x86_64, as root, each under `dbus-run-session`, desktop 1024x700), and its
pictures were looked at.

| App | Started with | Connects | Draws | Picture right | Menu after a click | Asked for something unknown |
|---|---|---|---|---|---|---|
| GTK 4.14, `gtk4-widget-factory` | `GSK_RENDERER=cairo` | yes | yes | yes | yes: a dropdown opened under its button, and a click on an entry chose it | no |
| Qt 6.4, Qt Linguist | | yes | yes | yes | yes: the File menu | no |
| Chrome 158 | `--ozone-platform=wayland --disable-gpu --no-sandbox --no-first-run` | yes | yes | yes | yes: the main menu; Escape closed it | no |
| Firefox 160.0.1 | `--no-remote --profile DIR` | yes | yes | yes | yes: the main menu, after the welcome screen's button | no |
| Qt 5.15, FeatherPad | | yes | yes | yes | not checked | no |

Firefox did not react to clicks at first: it draws into a child surface
whose input region is empty, so that clicks reach its window underneath, and
this server ignored input regions. It honours them now; GTK, Qt and Chrome
were run again afterwards and still opened their menus.

Also seen: an address typed into Chrome with `type` loaded, and text typed
into the page arrived whole, shifted characters included
(`~!@#$%^&*()_+{}|:"<>?`). The layout's XKB text compiles with
libxkbcommon's `xkbcli`. GTK's window asked for 1391x757 on the 1024x700
desktop and was cut off at the edges. The GTK demo (spinners) and FeatherPad
(a blinking caret) never settled, as the limits below say.

Not tried: GTK without `GSK_RENDERER=cairo`, Chromium itself (Chrome stood
in for it), Electron apps, any real app on arm64, and more than a start, a
click or two and some typing in each.

### Keyboard, clipboard, drag and drop (6 December 2026)

Tried by hand on Ubuntu 24.04 in a Lima VM (aarch64, kernel 6.8), as an
ordinary user, each app under `dbus-run-session` where it uses D-Bus. The
pictures were looked at.

| App | Text typed | Clipboard | Drag and drop |
|---|---|---|---|
| GTK 4.14, `gtk4-widget-factory` (`GSK_RENDERER=cairo`) | us: `Grüße ✓ 😀 Привет €` arrived whole. de: `zy@ÄöÜß€<>\|{} ✓` (AltGr keys and one spare key). | ctrl+c then `paste`: the text. `copy` then ctrl+v: pasted. Primary: a double-click selection came out of `paste --primary`; `copy --primary` then a middle click pasted it. | Selected text dragged from one field to another (GTK's own type). The test client's drag dropped into a GTK field as `text/plain;charset=utf-8`. |
| GTK 3.24, `gtk3-demo --run=clipboard` | `GTK 3: Grüße ✓ 😀` | Copy and paste both ways, as for GTK 4. | Its image icon dragged onto the other icon: `image/tiff`, copied. |
| foot 1.16 (terminal, `cat` into a file) | us: `Grüße ✓ 😀 Привет ½`; fr: `azerty €@ç àé`. The file held both lines exactly. | `copy`, then ctrl+shift+v in foot: the text in the file. | not tried |
| wl-clipboard 2.2 (`wl-copy`, `wl-paste`) | | `wl-copy` then `paste`, and `copy` then `wl-paste`: the text, both ways. | |

Also checked: the keymap headdesk sends for us (with spare keys), de, fr,
si and de(nodeadkeys) compiles with libxkbcommon 1.6 (`xkbcli`; the tests
do this too where `xkbcli` is installed, and their last line says so where
it is not). Compared key by key with libxkbcommon's own compile of 13 layouts
(us, de, fr, si, gb, es, it, ru, ch, pl, de(nodeadkeys), se, cz), the main
block is the same but for other names of the same keysym (`guillemot` and
`guillemet`, `masculine` and `ordmasculine`), US's key between left Shift
and Z (headdesk's us leaves it out, as before), and si's `TLDE`, which
headdesk gives four levels where libxkbcommon gives two.

Not tried with these inputs: Qt, Chrome and Firefox (not installed in that
VM), so the spare key codes are untested in Chrome's own key handling; a drag from a GTK window to another app's window (a press raises the
GTK window, which covered the whole desktop and so the target).

### X11 apps (6 December 2026)

Tried by hand on Ubuntu 24.04 in a Lima VM (aarch64, kernel 6.8), Xwayland
23.2.6, as an ordinary user; the pictures were looked at.

| App | Started with | Draws | Picture right | Input | Menu | Names |
|---|---|---|---|---|---|---|
| xterm 390 | `start --x11` | yes | yes | `type` and `key Return`: the command ran | not tried (needs ctrl+click) | no (no AT-SPI) |
| xeyes | `exec` on the same desktop | yes | yes | the eyes followed `move` | none | no |
| xclock | `exec` | yes | yes | | none | no |
| GTK 3.24, `gtk3-widget-factory` | `dbus-run-session -- env GDK_BACKEND=x11` | yes | yes | clicks on tabs | yes: a combo box's popup (an override-redirect window, a popup here), and `click --name Right --role "menu item"` chose its entry | yes: `tree` (on the bus `at-spi/bus_0`), `find`, `click --name` |

`close` on the GTK window ended the app with exit 0 (`WM_DELETE_WINDOW`);
`close` on xeyes ended it. Three X apps at once each had their own window
number, `focus` moved X's keyboard focus with the picture. With `--layout
de`, xterm got US characters for the keys, see [X11 apps](#x11-apps).

The test client's X mode draws the same picture as its Wayland mode, and the
tests check that both desktops hash the same, and that a dma-buf (a memfd,
and a real udmabuf where `/dev/udmabuf` may be opened) hashes the same as
shared memory.

Not tried under X: Qt, Firefox and Chrome with `--ozone-platform=x11`, OpenGL
apps, and the clipboard.

### What was run when

| When | Code | By hand | Not run |
|---|---|---|---|
| 19 November 2026 | what was released as 0.1.0 | GTK 4.14, Qt 6.4, Chrome 158, Firefox 160, Qt 5.15: each started and drew, and all but Qt 5.15 opened a menu; `tree`, `find`, `click --name`, `press`, `fill` as the table under [Names instead of pixels](#names-instead-of-pixels) says | |
| 6 December 2026 | the keyboard as rewritten, clipboard, drag and drop, X11, dma-bufs | GTK 4.14, GTK 3.24, foot, wl-clipboard; under X xterm, xeyes, xclock, GTK 3.24 | Qt 6, Chrome, Firefox (not installed in that VM); a real GPU driver's dma-bufs |
| 16 December 2026 (0.2.0) | `--` before text, `fill` asking for EditableText first, numbers checked, `output` | nothing: these were compiled for Linux and are run by the tests only | every real app; `fill` on GTK 4 and Chrome again |

So Qt 6, Chrome and Firefox have not been started on the keyboard, clipboard
or dma-buf code at all, and nothing has been started by hand on 0.2.0 as it
is. A container (the first paragraph names one for macOS) has not been
tried either: every run above was in WSL2 or a Lima VM.

- **Boxes** are the namespaces above, set up by hand with system calls (no
  bubblewrap, no container runtime). A directory that has other file systems
  mounted inside it can't be overlaid in one piece (WSL mounts drivers under
  `/usr/lib`): it is taken apart, its directories overlaid one by one, and
  the files directly in it and the other file systems shown read-only.

## Limits

- **A box is not a virtual machine**, see [Boxes](#boxes). Systems that
  forbid unprivileged user namespaces can't make one (`headdesk check` says
  so; on Ubuntu 24.04 `sysctl kernel.apparmor_restrict_unprivileged_userns=0`
  allows it). With `--as-root` an ordinary user is root only over the box's
  own files: programs that switch to other users, as package managers do,
  may fail.

- **Few apps, each tried briefly.** The set of interfaces was a guess at what
  GTK 4, Qt 6, Firefox and Chromium need, and held for the five above;
  `status` lists what an app asked for and did not get.
- **"Settled" is not "done".** An app that waits for the network looks idle;
  an app with a blinking caret or a spinner never settles (use `--timeout`,
  or `freeze`).
- **No GPU.** A dma-buf is read only when it is one LINEAR plane the CPU
  can map; tiled or compressed buffers, several planes (YUV video) and
  dma-buf feedback (version 4) are not there. An app that can draw neither
  into shared memory nor into such a buffer shows nothing, and `status`
  says what was refused. Tried with udmabuf and the test client only, no
  real GPU driver.
- **Typing** is key presses: no input method, and `type` never composes
  with dead keys. A layout is read as group 1, levels 1 to 4 of the main
  block; layout options (`lv3:caps_switch`, ...) and more than one group
  are not supported, and the third level is always on right Alt. Characters
  a layout lacks arrive on spare keys that some app could treat as F13 or
  keypad keys.
- **Drag and drop** is paced by real time: an app slower than the steps
  misses the drag (`--steps` makes it slower). A frozen desktop gives apps
  no frames during it. The drag icon is not drawn, and the `ask` action
  opens no menu. A press raises the window under it, so a drag can only
  reach windows that are not covered by the source's window.
- **Names** only where the app gives them, see [Names instead of
  pixels](#names-instead-of-pixels); elsewhere a window's contents are
  pixels.
- **X11 apps** need `--x11` and Xwayland installed; they type on US keys
  only, and what else does not reach them is under [X11 apps](#x11-apps).
- No touch, no cursor in pictures, one output at scale 1, no window
  decorations drawn by the server.
- **Without `--sandbox`** apps run as the calling user with its files; the
  desktop only gives them their own display.
- Subsurfaces apply on every commit (no synchronized mode) and are stacked
  in the order they were made.

## Building

Zig 0.17.1, on Linux:

```sh
zig build -Doptimize=ReleaseSafe      # zig-out/bin/headdesk and headdesk-testclient
zig build test                        # unit tests, then scripts/smoke.sh with the test client
```

On another system `zig build` stops with one line saying that headdesk needs
Linux; `zig build -Dtarget=x86_64-linux-musl` (or `aarch64-linux-musl`)
builds the Linux binaries there, and the tests can't run. The version is
`build.zig.zon`'s.

`scripts/smoke.sh` skips what the system can't do and ends with one line
that counts the groups of checks it skipped and says why, so a run that
passed shows what it did not check. For none to be skipped it needs:
`xwayland` (the X11 checks), `libxkbcommon-tools` (`xkbcli`, which compiles
the keymaps headdesk writes), `xkb-data` (the layouts for `--layout`), the
`udmabuf` kernel module with `/dev/udmabuf` open to the user (a real
dma-buf), and unprivileged user namespaces (the boxes; on Ubuntu 24.04
`sysctl kernel.apparmor_restrict_unprivileged_userns=0`). The names of the
packages are Ubuntu's.

## Layout

| File | |
|---|---|
| `src/main.zig` | The command line; `start` forks the desktop |
| `src/desk.zig` | One desktop: sockets, the loop, the commands, starting apps |
| `src/server.zig` | The display server: clients, surfaces, windows, the picture, input |
| `src/wire.zig` | The Wayland wire format |
| `src/keymap.zig` | The keyboard: layouts, spare keys, the XKB text, how text becomes keys |
| `src/xkb.zig` | Reads XKB symbols files (`--layout`) |
| `src/keysyms.zig` | Keysym names and their characters, written by `scripts/keysyms.sh` |
| `src/datadev.zig` | Clipboard, primary selection, drag and drop |
| `src/dmabuf.zig` | GPU buffers (`zwp_linux_dmabuf_v1`), read by mapping them |
| `src/xserver.zig` | Starting Xwayland: the cookie, its sockets, its display number |
| `src/xwm.zig` | The X window manager: X windows as headdesk windows |
| `src/x11.zig` | The X11 wire format |
| `src/png.zig` | PNG files |
| `src/box.zig` | Boxes: namespaces and the file system view an app gets |
| `src/boxes.zig` | Boxes on disk: snapshots, restore, what changed |
| `src/a11y.zig` | What apps say about themselves (AT-SPI): roles, names, places |
| `src/dbus.zig` | A small D-Bus client, for the accessibility bus |
| `src/record.zig` | Recordings: pictures, inputs, log, the page |
| `src/sys.zig` | Linux system calls |
| `src/testclient.zig` | The test client: a window, a button, a menu; it prints what it types, copies and pastes, drags and takes drops; `--dmabuf`, `--udmabuf` and `--dmabuf-tiled` hand pictures over as dma-bufs |
| `src/testclient_x11.zig` | The test client's X11 mode (`--x11`) |
| `scripts/smoke.sh` | The end-to-end test, run by `zig build test` |
| `scripts/many.sh` | Starts N desktops and measures what they cost |
| `CHANGELOG.md` | What each version has that the one before did not |
| `HANDOFF.md`, `research/` | Where the project came from: the question it started with, and the reading done before any code |

## License

MIT
