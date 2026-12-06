# headsight

Sight for AI agents without a stream of screenshots. headsight waits until a
region of the screen, a window or the camera changes, goes still, or shows
some text, and then prints one line and the path of a small crop of just that
region. It also reads text on the device, and compares a region with a
reference taken earlier.

An agent that waits for something visual today takes screenshot after
screenshot and sends each one to the model: a 1600x900 image is about 1,900
input tokens, so polling every 10 s for 10 minutes is about 115k tokens and 60
model turns. With headsight it is one command that blocks, and the model does
nothing until there is something to look at.

macOS 14 or later on Apple Silicon: the screen, windows and the camera, with
text recognition. Linux (x86_64, arm64): the screen and windows on X11, on
sway and other wlroots Wayland compositors and on headdesk desktops, the
camera, and text recognition through tesseract when it is installed. Not
GNOME or KDE on Wayland (see Linux). Zig standard library, libc and, on the
Mac, Apple's frameworks (ScreenCaptureKit, AVFoundation, Vision, ImageIO);
one binary.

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
| `text [source] [--region R] [--accurate]` | the text lines in the region, with boxes |
| `windows` | windows that can be watched, front to back |

- Sources: the main display (default), `--window TEXT` (the frontmost window
  on the current desktop whose app name or title contains TEXT, including
  always-on-top windows; it is followed when it moves or is covered), `--source camera`, `--camera NAME`.
  On Linux the display comes from the environment; see Linux.
- Regions are `X,Y,W,H` in pixels of the source, origin top left. Every box
  headsight prints uses the same coordinates, so a box can be passed back as
  `--region`.
- `--json` gives one JSON object instead of the line.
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

## Permissions and hosts

macOS gives Screen Recording and Camera access to the app that started the
agent (Terminal, iTerm2, VS Code, Claude), not to headsight. When access is
missing, headsight names that app and the System Settings page:

```
permission: Screen Recording is off for "Terminal". System Settings > Privacy & Security > Screen Recording.
```

Tested: Terminal (screen, windows and camera). Not yet tested: iTerm2,
Ghostty, VS Code's terminal, the Claude desktop app. Agents over ssh or under
launchd have no app to hold the permission and get a message saying so.

## Linux

Every command works on Linux with the same output as on the Mac. The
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
foot; a headdesk desktop with its test client; tesseract 5.3.4. Not run: a
real X11 desktop with a compositor, a HiDPI or multi-monitor setup, Wayland
compositors other than sway, an x86_64 machine.

## Privacy

- Frames stay on the machine. Nothing is sent anywhere; headsight prints paths,
  boxes and text.
- Crops are capped at 1024 px on the long side and removed after a day.
  Full-resolution frames exist only as named references, removed after an hour.
- The camera opens only for a command that names it (`--source camera`,
  `--camera NAME`) and closes before the command returns.

## Limits

- macOS doesn't redraw windows that are fully covered, so nothing changes
  there.
- While the screen is locked, the screen source shows the lock screen and
  headsight prints a note saying so. Windows keep drawing: `--window` works
  with the screen locked.
- Text recognition mixes up similar characters (`0`/`O`) like any OCR;
  `--accurate` is slower and better on small text.
- It sees and reads; it doesn't click or type.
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
zig build test                     # unit tests and CLI checks (no capture needed)
scripts/live.sh                    # live check against a test window (needs Screen Recording)
scripts/live-linux.sh              # Linux: live check against virtual cameras (v4l2loopback, ffmpeg)
scripts/screen-linux.sh            # Linux: X11 (Xvfb), sway headless, headdesk, tesseract; part of zig build test
```

## License

MIT
