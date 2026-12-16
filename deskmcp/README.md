# deskmcp

Desktops as a few tools for an AI agent, over MCP on stdio. A desktop is a
headless Linux desktop (headdesk) on this machine or in a Lima VM, or this
Mac's own screen (headsight). The owner's file lists the desktops and says
what may be done on each.

Every acting call names the frame it was decided on: a hash of the pixels
the agent looked at. A call whose frame is no longer what the desktop shows
is refused. Its result names the frame before and after, with the SHA-256
of each picture, and both pictures are kept.

```
agent ◀─MCP, stdio─▶ deskmcp ─┬─ headdesk CMD NAME ...                      (Linux)
                              ├─ limactl shell VM -- headdesk CMD NAME ...  (a Mac, a VM)
                              └─ headsight CMD ...                          (this Mac's screen)
        desktops by name, look only or act, frames, intents, irreversible words, a log
```

**State: 0.1.0-dev.** It needs headdesk 0.2.0 or newer and headsight 0.3.0
or newer: from those on both take `--` before a name or a text, headsight
takes `--no-prompt`, and headdesk types any text. `deskmcp check` and the
first use of a desktop say so when a program is older ("this deskmcp needs
headsight 0.3.0 or newer; found 0.2.0"), and nothing else is asked of it.

- Run for real on Ubuntu 24.04 (arm64) in a Lima VM, in an earlier state:
  against headdesk 0.1.0 with `gtk4-widget-factory` (19 calls: look, find,
  click by name and at a point, fill with "héllo wörld", type, keys,
  scroll, wait, the box, stop) and with `headdesk-testclient` (a click
  that opens a menu, a look at the menu's window, a click in it). From
  macOS, the `vm` backend against the same VM (9 calls). The calls are in
  `examples/e2e/`. **Not run since** deskmcp put `--` into its command
  lines, asked for headdesk 0.2.0, typed more than ASCII and took `x11`
  and `layout`: against a real headdesk 0.2.0 none of that has run.
- The `mac` backend has never met a Mac's screen. It is tested against a
  stand-in that answers as headsight's commands do (`windows`, `shot`,
  `tree`, `find`, `act ...`, `hash`, `check`, `guard`, `version`).
- Live sessions on the Mac (`desk_live`) have met the stand-in only: no
  real session has run on a Mac yet. The first is the owner's to run, dry
  first. The guard that hears the owner's Esc (`headsight guard`) has
  heard real keys on a CI Mac, not yet through deskmcp.
- On a Retina display: by headsight's code, `shot` writes the screen at
  its full pixel size (3024 x 1964 on a 14-inch MacBook Pro), and
  `windows`, `tree`, `find` and `act click X Y` count in those same
  pixels. So a point of the picture is the point clicked. Not known, and
  it needs a run: whether a client that shows the model a smaller copy of
  such a picture gives back points of the copy, which would land
  elsewhere.
- 55 unit tests and a smoke script of 49 checks, on macOS on 2026-12-16
  (the Linux run of the newest tests and checks is CI's). CI runs them on
  Linux and macOS; deskmcp has no Windows backend and is not built there.

One binary, nothing beyond the Zig standard library (and libc on macOS).

## Try it

On Linux, with headdesk built and on PATH:

```
$ zig build -Doptimize=ReleaseSafe
$ mkdir -p ~/.config/deskmcp && cp examples/desks.ini ~/.config/deskmcp/
$ ./zig-out/bin/deskmcp check
3 desks. The acting tools are marked so that a person is asked before every call.
Frames: /home/me/.local/share/deskmcp/frames. Log: ...actions.log (typed text is never written, only its length)
gtk: headdesk, look, click and type
  headdesk 0.2.0, check: sandbox yes
  app: [env] [GSK_RENDERER=cairo] [gtk4-widget-factory]
  started on first use, in box gtk, frozen
...
```

Then let an agent start `deskmcp`. A session from the real run, shortened:

```
desk_look {"desk":"gtk"}
  gtk: frame a19cc9d0fe7a744f, 1280 x 800 pixels, the whole desktop. ...
desk_click {"desk":"gtk","frame":"a19cc9d0fe7a744f","intent":"turn the first toggle button on",
            "name":"togglebutton","role":"toggle button","nth":1}
  frames: before a19cc9d0fe7a744f (png sha256 ...) after ecd9fbe48dcf01d6 (png sha256 ...); pictures kept ...
  Done on gtk: click on toggle button "togglebutton". Intent: turn the first toggle button on
desk_click {"desk":"gtk","frame":"a19cc9d0fe7a744f",...}
  stale look: gtk has changed since frame a19cc9d0fe7a744f (it is ecd9fbe48dcf01d6 now), so nothing was done.
desk_click {"desk":"gtk","frame":"4af300612df8a2fe","intent":"delete the draft",...}
  the intent holds "delete", which the owner's list marks as irreversible: nothing was done. If this is
  meant, call again with irreversible: true; the person who is asked sees that it cannot be undone.
```

## The file

`deskmcp FILE`, or with no file `$DESKMCP_FILE`, else
`$XDG_CONFIG_HOME/deskmcp/desks.ini`, else `~/.config/deskmcp/desks.ini`.

```ini
[deskmcp]
irreversible = confirm*, pay, payment*, send, submit*, delete*, buy, transfer*, sign

[desk gtk]
app = env GSK_RENDERER=cairo gtk4-widget-factory
size = 1280x800
may = act

[desk linux]
backend = vm
vm = default
app = firefox --no-remote

[desk mac]
backend = mac
```

| Key | Meaning |
|---|---|
| `[deskmcp] ask` | `no` takes the "ask a person" marking off the acting tools; then an irreversible target is always refused. Default `yes`. |
| `[deskmcp] data` | Frames and `actions.log`. `~/` is the home folder, a relative path is beside the file. Default `$XDG_DATA_HOME/deskmcp`, else `~/.local/share/deskmcp`. |
| `[deskmcp] log` | `no`: no `actions.log`. Default `yes`. |
| `[deskmcp] irreversible` | The words that mark a target as irreversible, with commas between. A word matches a whole word of a name, case aside; `word*` also matches words that start with it. Default: `confirm*, pay, payment*, send, submit*, delete*, buy, transfer*, sign, purchase*, order, checkout, remove*, erase*, publish*, withdraw*, approve*`. |
| `[deskmcp] limactl` | The limactl program. Default: Homebrew's, else `limactl` on PATH. |
| `backend` | `headdesk` (default), `vm` or `mac`. |
| `app` | The command deskmcp starts the desktop with. None: a desktop the owner starts with `headdesk start NAME`, used by its name. Not for `mac`. |
| `size` | 64x64 to 8192x8192, default 1280x800. |
| `sandbox` | `yes` (default): the app runs in headdesk's box. |
| `box` | The box's name; default the desktop's name. |
| `network` | `no`: the box has no network. |
| `frozen` | `yes` (default): see [Frames](#frames). |
| `names` | `yes` (default): the app runs under `dbus-run-session`, so that it can say what is on screen. |
| `x11` | `yes`: headdesk starts Xwayland first (`headdesk start --x11`), for an app that speaks X11, such as xterm. Default `no`. Only with `app`. |
| `layout` | The keyboard layout the apps get, an XKB name such as `de` or `de(nodeadkeys)` (`headdesk start --layout`). Default: headdesk's own, `us`. Only with `app`. |
| `record` | A folder, as headdesk sees it: headdesk keeps its own recording of the desktop there (`headdesk record`). |
| `program` | The headdesk or headsight program (inside the VM for `vm`). |
| `vm` | The Lima instance, for `vm`. |
| `may` | `look` (default) or `act`. |
| `max_type` | The most bytes in one `desk_type` or `desk_fill`, 1 to 2000, default 200. |
| `actions_per_minute` | 1 to 600, default 60. |
| `allow_keys` | Guarded chords that may be pressed on this desktop, with commas between. On a `mac` desktop it cannot allow Cmd+Shift+Q, Ctrl+Cmd+Q or Cmd+Option+Esc: headsight presses those for nobody. |

What is passed on to `headdesk start`: `size`, `frozen`, `sandbox`, `box`,
`network`, `layout`, `x11`, and `dbus-run-session` before the app for
`names`. Not passed on: headdesk's `--cwd`, `--share`, `--share-ro` and
`--as-root`. A desktop that needs one of them is started by the owner
(`headdesk start NAME ...`) and listed without `app`.

A desktop's name is its headdesk name: `headdesk shot gtk x.png` shows the
same desktop.

## Tools

| Tool | | What it does |
|---|---|---|
| `desk_list` | read | The desktops, what may be done, running or not, the last frame; the irreversible words. |
| `desk_look` | read | A picture of the desktop or of one window, its frame, and the windows. Starts a desktop that has `app`. |
| `desk_tree` | read | What the apps say is on screen: role, name, place, state. |
| `desk_find` | read | The things whose name holds a text, best fits first, with the point to click. |
| `desk_wait` | read | Until a named thing appears, or with `gone` until it is gone; at most 60 s. |
| `desk_changes` | read | What the apps wrote in their box. |
| `desk_click` | act | By name (`name`, `role`, `nth`), or at a point of the frame; `button`, `double`. |
| `desk_press` | act | The app's own action of a named thing, without the pointer. |
| `desk_fill` | act | Text into a named field, any characters. |
| `desk_type` | act | Text where the keyboard is, key by key. |
| `desk_key` | act | Chords one after another: `ctrl+s Return`. |
| `desk_scroll` | act | Wheel notches, positive for down, at a point if given. |
| `desk_live` | act | A live session on this Mac's screen: start, end, go on, or its state. See [Live sessions](#live-sessions). |
| `desk_stop` | act | Ends a desktop deskmcp started; `discard` empties its box. |

Read tools carry `readOnlyHint`. Acting tools carry `destructiveHint` and,
unless `ask = no`, `_meta["anthropic/requiresUserInteraction"]`, so that a
client asks a person before every call. They are listed only when some
desktop has `may = act`, and name only those. The descriptions say to act
by name: a name survives a window that moved, a pixel does not.

Every acting call (but `desk_stop`) takes:

- `frame`: a hash `desk_look` returned for that desktop in this session, or
  the picture after an earlier action.
- `intent`: a short sentence, what this does. The person asked sees it.
- `irreversible`: `true` only after deskmcp said the target is irreversible.
- `look_after`: `false` leaves the picture after out of the result; then
  that frame can't be named.

## Live sessions

For "do this for me now while I watch" on this Mac's own screen
(`backend = mac`, `may = act`). The owner starts one for one app and some
minutes; while it runs, deskmcp keeps every acting call inside that app,
and a call on a named thing needs no look before it. The design is in
`docs/superpowers/specs/2026-12-15-harness-live-desk-design.md`.

```
desk_live {"desk":"mine","app":"Numbers"}            start, 10 minutes
desk_live {"desk":"mine","app":"Numbers","minutes":30,"dry":true}
desk_live {"desk":"mine"}                            its state
desk_live {"desk":"mine","resume":true}              go on after a pause or a stop
desk_live {"desk":"mine","end":true}
```

While a session runs, on that desktop:

- **A look shows the app's window alone.** `desk_look` without a window
  is the app's front window, one of another app's is refused, and the
  list of windows under the picture names the app's own only. So what
  goes to the model is that app, not the rest of the screen.
- **A named thing is looked for in the app only** (`desk_press`,
  `desk_fill`, `desk_click` with a name; headsight's `--app`).
- **A point must be in a frame of one of the app's windows**
  (`desk_look` with `window`). A frame of the whole screen is refused.
- **Keys, typing and the wheel need the app in front.** deskmcp does not
  bring it forward: the owner may be typing somewhere else.
- **`"frame":"now"`** may stand in place of a look's frame, for a named
  thing only. The thing is looked up in the app as it is at that moment,
  and deskmcp takes the picture before itself, for the log. So a reply may
  hold several such calls in a row. A point, keys and typing still need
  the frame of a look.
- The irreversible words, the limit of actions a minute and the log are
  as ever.

It ends after its minutes (10, at most 60), after 2 minutes with nothing
asked of it, when the app has no window left, when the screen is locked
(none starts while it is), and when the owner presses Esc twice. After Esc twice nothing is done on that desktop at all until
the owner starts a session again or says to go on (`resume`). The owner's
own key or click pauses what posts input (`desk_click`, `desk_type`,
`desk_key`, `desk_scroll`); `desk_press` and `desk_fill` go on.

**The guard.** Esc and the owner's input are heard by
[`headsight guard`](../headsight/README.md#the-guard), which deskmcp
starts with the session and ends with it (the guard also ends by itself
if deskmcp dies). Without it no session starts, except a dry one: if the
guard can't listen, `desk_live` answers with headsight's own reason, such
as Input Monitoring being off for the app that runs the agent, a third
switch in System Settings next to Accessibility and Screen Recording.
deskmcp asks the guard before every call, not in the middle of one.

- **While a password field has the keyboard nothing is done.** macOS
  passes keys to no listener then, so Esc twice would not be heard.
  Acting calls are refused until the field is left; the session goes on.
  Terminal's Secure Keyboard Entry has the same effect while Terminal is
  in front.
- **If the guard ends** (macOS turned the listening off, or headsight
  died), the session ends with it.

**A dry session** (`"dry":true`) checks every call as a real one (the
frame, the app, the name, the irreversible words), answers "It would:
press button ...", logs it, and does nothing.

A session changes nothing about who is asked: the tools are marked as
before. A client that knows sessions (harness) is what stops asking while
one runs.

## Frames

A frame is headdesk's (or headsight's) hash of the pixels: the same
picture, the same hash. Before an action deskmcp asks for the hash again;
if it differs from the frame the call names, nothing is done and the agent
is told to look again.

Desktops deskmcp starts are frozen (`headdesk start --frozen`): apps draw
only when stepped. deskmcp steps them until they are quiet (at most 60
frames) at each look, after each action and between the tries of a wait.
Between a look and an action nothing is drawn, so an app with a spinner or
a blinking caret does not make every action stale. With `frozen = no`
deskmcp waits until nothing has been drawn for 300 ms instead, and such an
app will be refused as stale.

The result of an action starts with one line:

```
frames: before A (png sha256 S1) after B (png sha256 S2); pictures kept in deskmcp's data folder as frames/gtk/A.png and frames/gtk/B.png
```

and `actions.log` gets a JSON line with the time, desktop, tool, intent,
target, both frames and their SHA-256, the irreversible word if any, or
why nothing was done. Typed and filled text is never in it, only its
length. harness keeps a tool's output in its own log and `harness receipt
N` signs it, so a receipt names the pictures, and a picture can be checked
against it with `shasum -a 256`.

On the Mac, a look at one window (`window`) hashes that window only: the
menu bar's clock changes the whole screen every minute.

## What the person is asked

Before acting deskmcp reads what is there, from what the apps tell screen
readers:

- at a point: the smallest control that holds it, and the smallest thing
  with a name that holds it. When they are two things (a label or a
  picture in a button, a button on a named page), the words of both are
  checked; the result names the control, else the named thing. A control
  is a thing whose role is one of a list of whole roles: button, push
  button, toggle button, radio button, menu item, link, tab, page tab,
  check box, combo box, switch, slider, spin button and their like. A
  thing that only holds others (a tab panel, a tab list, a table, a radio
  group) is not one;
- by name: the thing `find` lists first, or the `nth`. When several things
  fit a name equally well and the call gives no `nth`, the words of the
  first are checked and then nothing is done: headdesk and headsight
  refuse, and their answer lists the things to choose from with `role` or
  `nth`;
- typing and keys: the thing that has the keyboard.

The result says it: `click at 67,459 on checkbox "checkbutton"`. A target
whose name or text holds one of the owner's irreversible words, or a call
whose intent does, is refused until the call says `irreversible: true`.
The call that does is the one the person is asked about, with the intent
and `"irreversible": true` in it. With `ask = no` such a call is refused
outright: nobody is asked.

## Backends

**headdesk** (Linux). deskmcp runs the headdesk CLI. A desktop with `app` is
started at its first look:

```
headdesk start gtk --size 1280x800 --frozen --sandbox --box gtk -- dbus-run-session -- APP...
```

It is ended when deskmcp ends; its box stays, and the next start finds what
the apps left. `desk_stop` with `discard` empties it (`headdesk box reset`).
headdesk's box starts the app with a fresh `/tmp` and an empty home: a
program kept there is not found, use `sandbox = no` for it.

**vm** (a Mac, or any host with Lima). The same commands after `limactl
shell --workdir / VM --`. A picture comes back over standard output: `sh`
in the VM runs `headdesk shot` into a temporary file and writes it out.
Make the VM once:

```
limactl create --name=desk template://ubuntu-lts && limactl start desk
limactl shell desk -- sudo apt-get install -y dbus-x11 at-spi2-core gtk-4-examples
# in the VM, in a checkout of this repository:
cd headdesk && zig build -Doptimize=ReleaseSafe --prefix ~/.local
```

and name it with `vm = desk` and `program = /home/YOU.linux/.local/bin/headdesk`.
`deskmcp check` says when the VM is missing or stopped, with these lines.
Ubuntu 24.04 restricts user namespaces, which boxes need: `headdesk check`
says so, and `sudo sysctl kernel.apparmor_restrict_unprivileged_userns=0`
allows them.

**mac** (this Mac's own screen). deskmcp runs `headsight`: `shot`, `tree`,
`find`, `hash`, `check` and `version` as they are, `windows --no-prompt`,
`guard` for a live session, and `act click`, `act press`, `act fill`,
`act type`, `act key`, `act scroll`, `act move`. There is no start, stop,
box or freezing. headsight needs Accessibility and Screen Recording for
the program that runs it; `deskmcp check` shows `headsight check`.

deskmcp never lets macOS put its Screen Recording prompt on the screen:
of headsight's commands it runs, only `windows` could ask for it, and it
is run with `--no-prompt`. When a permission is off, the call is answered
with which one, for which app, and where the owner turns it on (System
Settings > Privacy & Security), and nothing is done.

**Names and texts.** On every backend a name or a text is handed over
after `--` (`headdesk fill gtk -- FIELD TEXT`, `headsight find --role
button -- TEXT`), so one that starts with `--` is not read as an option.
`type` and `key` take their words as they are on both.

## harness

`harness connect deskmcp` writes `[deskmcp]` into mcp.ini (`command =
deskmcp`, `reads = hints`). deskmcp's reads run unasked when you are there;
its acting tools are marked, so harness asks you before every one, with no
"Allow 24 h", and never runs them for a helper or in a run nobody watches.
`harness audit` names deskmcp as acting on a screen.

## Limits

Each of these is in the tool. The unit tests and the smoke script check
them.

1. **Looking only is the default.** A desktop is clicked and typed on only
   when its section says `may = act`.
2. **No action before a look, and none on a stale look.** The frame must be
   one deskmcp returned for that desktop, and the desktop must still show
   it. The frame's age is not checked.
3. **Irreversible words are only as good as the names.** Apps that describe
   nothing (Qt 6 here, a canvas, a game) give no names: then only the
   intent's words are checked. A button called "OK" that pays is not
   caught.
4. **Some chords are refused unless the file lists them**: Ctrl+Alt with
   Delete or Backspace, Ctrl+Alt with F1 to F12, Alt with Print Screen, the
   power and sleep keys, and on a Mac Cmd+Option+Esc, Ctrl+Cmd+Q and
   Cmd+Shift+Q, also with more modifiers. The three Mac chords stay
   refused even when `allow_keys` lists them: deskmcp would pass them on,
   and headsight presses them for nobody.
5. **Typing is key by key.** On Linux headdesk types any text, with a
   spare key for a character the desktop's layout has none for. A headdesk
   that prints no version deskmcp can read is typed on in ASCII only.
   `desk_fill` puts any text into a named field without the keyboard.
6. **At most `max_type` bytes a call, `actions_per_minute` actions a
   minute** per desktop. The count is in memory.
7. **A frozen desktop shows time passing only at a look.** An app waiting
   for the network or a timer is seen where it is when stepped. `desk_wait`
   steps it between tries.
8. **"Settled" is not "done":** `desk_wait` waits for a name. headdesk 0.1.0
   does not read the text inside GTK 4's entries, so a field's content
   can't be waited for; a label or a button can.
9. **Pictures are never deleted** by deskmcp. Each is a few hundred KB.
10. **deskmcp names no program and no path of the owner's machine** to the
    agent, only desktop names and the data folder's own names
    (`frames/gtk/...`). headdesk's and headsight's own messages are passed
    on as they are, and one may name a path.

What deskmcp cannot do:

- Know what a click does beyond what the target is called.
- Make sure a person is really asked. The client does that.
- Tell whether a person watches: an MCP server isn't told.
- Hover menus, drag, or hold keys between calls.
- Drive the Mac's screen when it is locked: headsight refuses.

## Tests

- Unit tests: the file, chords, the irreversible words, headdesk's and
  headsight's answers read back (real `tree` and `find` lines of GTK 4),
  each backend's command lines, and every tool against a fake desktop that
  answers as headdesk, headsight and limactl do (`src/server_test.zig`).
- `scripts/smoke.sh`: MCP sessions against `scripts/standin.sh`, which plays
  headdesk, headsight and limactl from a little state in a folder. Its hash
  is known in advance, so the session can name frames.
- `scripts/e2e.py DESKMCP DESKS.ini STEPS.json`: the real runs, not part of
  `zig build test`. The steps are in `examples/e2e/`.

Run in the VM: `zig build test` (36 tests, 33 checks, before live
sessions were added), then
`examples/e2e/gtk.json` and `tc.json` against headdesk built from this
repository (0.1.0 then). From macOS: `examples/e2e/vm.json` with backend
`vm`. Not run: any of these since deskmcp asked for headdesk 0.2.0 and
headsight 0.3.0; `x11` and `layout` on a real headdesk; typing other than
ASCII on a real headdesk; the `mac` backend on a real screen; Windows
(there is no backend for it); apps other than GTK 4's widget demo and
headdesk's test client. x86_64 Linux runs `zig build test` in CI, not the
real runs.

## Layout

| File | |
|---|---|
| `src/main.zig` | The command line, `check`, where the file and the data folder are |
| `src/server.zig` | MCP: the tools, frames, the gate, the log |
| `src/backend.zig` | The command lines per backend, and running them |
| `src/lines.zig` | headdesk's and headsight's answers, read |
| `src/config.zig`, `src/ini.zig` | The file |
| `src/words.zig` | The irreversible words |
| `src/keys.zig` | Chords, and which are guarded |
| `src/png.zig` | A PNG's size, its SHA-256, a test picture |
| `src/server_test.zig` | The tools against a fake desktop |
| `scripts/smoke.sh`, `scripts/standin.sh` | The end-to-end test with a stand-in |
| `scripts/e2e.py`, `examples/e2e/` | Runs against real desktops |

## License

MIT.
