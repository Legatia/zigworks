# kvmmcp

A machine's screen, keyboard and mouse as a few tools for an AI agent, over
MCP on stdio. Nothing is installed on the machine that is operated. It sees
a USB keyboard and mouse, and its video output goes to a capture device.
The owner's file lists the machines and says what may be done on each.

```
                              ┌─ a command you name ◀─ capture card ◀─ video out ─┐
agent ◀─MCP, stdio─▶ kvmmcp ──┤                                                  target
                              └─ serial port ─▶ CH9329 chip ─▶ USB keyboard, mouse ┘
        machines by name, look only or act, refused chords, limits, a log
```

**State: 0.1.0-dev. It has never met a real chip, a capture card or a
machine.**

- Everything is tested against stand-ins: `--sim`, where kvmmcp plays the
  chip itself; `scripts/chip.py`, a stand-in chip on a pty; and
  `kvmmcp test-frame`, a test picture in place of a screen.
- The serial code (termios, 8N1) has only ever opened a pty. No serial
  device was opened.
- The chip's replies are the least sure part. The frame layout and the
  keyboard and mouse reports come from a page I read. That the chip answers
  every frame, and what its info reply holds, come from excerpts of the
  maker's document (see "The protocol"). If a real chip does not answer as
  expected, kvmmcp refuses to act and says so; it does not act blind.
- Keyboard layouts come from xkeyboard-config, the layouts as Linux has
  them (see "Keyboard layouts"). They were never checked against a Windows
  or macOS target, where the AltGr layer and some dead keys differ.
- Which key code each key of the main block has (a is 0x04) is written
  from memory of the USB HID usage tables. The US table generated from
  xkeyboard-config agrees with the one written by hand before; a test holds
  them equal.
- Serial ports are built for Linux and macOS (a device's path, such as
  `/dev/ttyUSB0`) and, since 2026-12-03, for Windows (a port's name:
  `port = COM3`). **The Windows port was never opened on a serial
  device**: its settings (8 data bits, no parity, one stop bit, the
  bauds the chip takes), its names and the calls that read and write
  are tested, the last over a pipe, and a port that is not there is
  reported as such. Nothing on Windows plays a chip on a serial line the
  way `scripts/chip.py` does on a pty, so there the smoke script runs
  only its `--sim` half.
- 110 unit tests (one skipped) and a smoke script of 122 checks, run by
  hand on macOS (arm64) on 2026-12-16. CI runs `zig build test` on Linux
  and Windows, not on macOS. The tests and checks added on 2026-12-16 have
  not run on Linux or Windows yet; the smoke script as it was on
  2026-12-06 (112 checks) ran on Ubuntu 24.04 (arm64, a VM). On Windows CI
  after layouts, dragging and frame ids were added, the 106 unit tests of
  then passed and the smoke script failed: a large write into a pipe from
  Git's bash stopped kvmmcp (see below). The fix has not run on Windows
  yet.
- After a failure on the line kvmmcp lets the mouse buttons go with a
  relative pointer report, though they were pressed with absolute ones.
  Whether a real chip then lets them go is not known.
- On Windows, standard output may be a handle opened for overlapped I/O (a
  pipe from Git's bash is one). Zig's standard library writes it as a
  synchronous one and stops the program when a write is left pending, as a
  large frame into a full pipe is. kvmmcp asks the handle's mode and writes
  such a handle itself, waiting for each write. An MCP client that starts
  kvmmcp with such a pipe would have hit the same stop on the first frame.
- The ffmpeg lines below are examples and were not run.

One binary, nothing beyond the Zig standard library (and libc on macOS).
The stand-in chip needs python3.

## Try it, without hardware

```
$ zig build -Doptimize=ReleaseSafe
$ ./zig-out/bin/kvmmcp check --sim record.txt examples/try.ini
1 machine. The typing and clicking tools are marked so that a person is asked before every call.
No log.
desk: look, type and click
  keyboard layout us (xkb us); an act names a frame at most 60 s old, of which at most 0.5 % may have changed; the frame after is taken 500 ms after the act
  screen: [./zig-out/bin/kvmmcp] [test-frame] [1024x600]
    one frame, 1024 x 600 pixels, image/png, 615113 bytes
  at most 200 characters in one kvm_type, 60 actions a minute
  no guarded chord is allowed
  port: the stand-in of --sim, not /dev/ttyUSB0 at 9600 baud
    the chip answers: version 0x30, USB state 0x01 (the target has recognised it), lock lights 0x00
```

Then let an agent start `kvmmcp --sim record.txt examples/try.ini`. After a
look, a click at 512,300 and `kvm_type` of "hello" (each naming the frame it
acts on), `record.txt` holds what a target would have received:

```
info
move to 2050,2051
click at 2050,2051
typed: hello
```

`zig build test` runs the unit tests and then `scripts/smoke.sh`.

## The hardware

What to buy:

- **A CH9329 cable.** A CH9329 is a chip that turns serial bytes into a
  USB keyboard and mouse. It is sold as a cable or a small board with a USB
  serial adapter (often a CH340 or CP2102) on one end, for the machine that
  runs kvmmcp, and a plain USB plug on the other, for the target. Look for
  "CH9329" in the name; a CH9350 or a plain USB serial cable is something
  else. kvmmcp speaks to it at 9600 baud, 8N1, the chip's own setting, in
  the mode it is sold in.
- **A USB capture device for HDMI** (a UVC device: it needs no driver on
  Linux, macOS or Windows), and an HDMI cable, or an adapter for the
  target's video output. Prefer one that offers an uncompressed format
  (YUYV) at the target's resolution over one that offers only MJPEG there:
  see "Frames" below.

The screen is anything that can write one frame to standard output. For
example the capture device, read with ffmpeg, writing PNG:

```
; Linux
screen = ffmpeg -loglevel error -f v4l2 -i /dev/video0 -frames:v 1 -f image2pipe -c:v png -
; macOS
screen = ffmpeg -loglevel error -f avfoundation -framerate 30 -i 0 -frames:v 1 -f image2pipe -c:v png -
```

kvmmcp captures no video itself.

The capture has to show the whole screen, edge to edge. Clicks are mapped
by proportion: when the picture is letterboxed, cropped or scaled unevenly,
they land beside the mark.

### The first real check

1. Plug the cable's serial side into the machine that runs kvmmcp and its
   USB side into the target. Find the port: `/dev/ttyUSB0` on Linux, a
   `/dev/cu.usbserial-*` name on macOS, `COM3` or another number on
   Windows.
2. Plug the target's video output into the capture device. Find the device
   (`ffmpeg -f v4l2 -list_formats all -i /dev/video0` on Linux,
   `ffmpeg -f avfoundation -list_devices true -i ""` on macOS). Run the
   screen command by hand into a file and open it: the whole screen, edge
   to edge, at the size the target sends.
3. Write the machine's section with `may = look` and run
   `kvmmcp check FILE`. It shows the frame's size, and when the chip is
   asked: "the chip answers: version 0x30, USB state 0x01". If the chip
   does not answer, nothing will be sent; the reply's layout is the least
   sure part of kvmmcp (see "The protocol").
4. Set `may = act` and `layout =` to the target's layout, keep `ask = yes`,
   start kvmmcp from an MCP client and open a text editor on the target.
   Have the agent look, type `kvmmcp 123`, click into the editor, select a
   word with a drag and with a shift-click, and look again.
5. `kvmmcp layout NAME` prints every character of the layout, by the keys
   it takes. Have each line typed into the editor and compare. A character
   that came out different is one the target puts elsewhere: on Windows
   and macOS this is to be expected in the AltGr line and after dead keys.
6. Keep the log (`log =`) and, for this check, the frames (`frames =`).

## The file

```ini
[kvmmcp]
log = kvm.log        ; optional, beside this file
frames = frames      ; optional: every frame taken, by its id

[machine desk]
port = /dev/ttyUSB0  ; the CH9329's serial side; on macOS a /dev/cu.* name, on Windows COM3
baud = 9600
screen = ffmpeg -loglevel error -f v4l2 -i /dev/video0 -frames:v 1 -f image2pipe -c:v png -
screen_timeout_s = 10
may = act            ; look (the default) or act
layout = de          ; the target's keyboard layout, us by default
frame_max_age_s = 60
frame_change_max = 0.5
after_ms = 500
max_type = 200
actions_per_minute = 60
allow_keys = ctrl+alt+delete

[machine wall]
screen = /usr/local/bin/grab-wall
```

| Key | Meaning |
|---|---|
| `port` | The serial device. Needed for `may = act`. |
| `baud` | 9600 (the default), 19200, 38400, 57600 or 115200. |
| `screen` | The command for one frame, PNG or JPEG. Every machine needs one. |
| `screen_timeout_s` | 1 to 60, default 10. The command is stopped at the limit. |
| `may` | `look`: the screen only. `act`: type and click too. Default `look`. |
| `max_type` | The most characters in one `kvm_type`. 1 to 2000, default 200. |
| `actions_per_minute` | The most acting calls a minute. 1 to 600, default 60. |
| `allow_keys` | Guarded chords that may be pressed on this machine, with commas between. |
| `layout` | The keyboard layout the target is set to (see "Keyboard layouts"). Default `us`. |
| `frame_max_age_s` | How old a frame an act names may be. 1 to 600, default 60. |
| `frame_change_max` | How much of a fresh frame may differ from the one named, in percent of its pixels. 0 to 100, one decimal, default 0.5. |
| `after_ms` | How long after an act the frame after it is taken. 0 to 5000, default 500. |
| `[kvmmcp] ask` | `no` takes the "ask a person" marking off the acting tools. Default `yes`. |
| `[kvmmcp] log` | A file for what was done. Default: none. |
| `[kvmmcp] frames` | A folder where every frame taken is kept, as `MACHINE-ID.png` (or `.jpg`). Default: none. A frame shows what was on the screen, typed text that was not hidden too. |

The screen command is split into words at blanks and run directly. No shell
reads it: no pipes, no `$VAR`, no `~`. Double quotes keep blanks in a word.
A line is cut at ` ;` and ` #`, as everywhere in the file. A command that
needs any of these goes into a script, and the script is named here.

`kvmmcp check FILE` reads the file, runs each screen command once and asks
each chip what it is. It shows ports and commands; it is your screen, not
the agent's.

## Tools

| Tool | What it does |
|---|---|
| `kvm_machines` | The machines by name, what may be done on each, its layout and limits, its last frame. |
| `kvm_screen` | One frame as a picture, with its size in pixels and its id. |
| `kvm_type` | Types text in the machine's layout; a line feed is Enter, a tab is Tab. |
| `kvm_key` | Presses a chord and lets it go: `ctrl+c`, `alt+tab`, `gui`, `enter`, `f5`. |
| `kvm_move` | Moves the pointer to a point, or by a distance (`dx`, `dy`). |
| `kvm_click` | Clicks at a point. `button` left, right or middle; `count` 1 to 3; `mods` such as `shift` or `ctrl+shift`. |
| `kvm_scroll` | Turns the wheel by -20 to 20 notches, positive for up; at a point if one is given. |
| `kvm_drag` | Presses a button at `x`,`y`, moves in `steps` (1 to 100, default 10) to `to_x`,`to_y` and lets go there; `mods` as for a click. |

Every acting tool names the frame it acts on: `frame`, the id `kvm_screen`
gave, or the id of the frame after the last act (see "Frames"). Its answer
holds the id of a fresh frame taken just before the act and a picture of a
frame taken `after_ms` after it, with its id; that one is named next.

`mods` takes `shift`, `ctrl`, `alt` and `cmd` (the GUI key: Windows key,
Command), joined by `+`. They are pressed before the pointer moves and let
go after the button.

The first two only read and are marked `readOnlyHint`. The other six are
marked `destructiveHint` and, unless the file says `ask = no`,
`anthropic/requiresUserInteraction`, so that a client asks a person before
every call. They are listed only when some machine has `may = act`, and can
only name such machines.

Points are pixels of the frame named: x from the left edge, y from the
top, from 0.

## Frames

A frame's id is the first 16 hex digits of the SHA-256 of its bytes; the
same picture has the same id. An act is refused, and nothing is sent, when:

1. no frame of that machine was returned in this session, or the frame it
   names is not the last one returned for that machine;
2. that frame is older than `frame_max_age_s`;
3. a fresh frame, taken now, no longer matches it.

Two PNG frames are compared pixel by pixel. A pixel differs when a channel
differs by more than 24 of 255. They match when at most `frame_change_max`
percent of the pixels differ, and at most 10 percent of a 41 by 41 box
around each point the act uses. A blinking cursor or a clock passes; a
dialog that opened, or a button that changed under the point, does not.
JPEG frames (kvmmcp has no JPEG decoder), interlaced PNGs and frames of
another size match only with the same bytes: so have the screen command
write PNG. A playing video refuses every act unless `frame_change_max` is
raised.

When 3 refuses, the fresh frame comes back with the refusal and becomes the
last frame; the agent can look at it and name it. A refusal for a frame
uses up no action of the minute. When no frame can be taken after an act,
the act is reported as done and the next act needs a look.

## Keyboard layouts

kvmmcp sends key positions, not characters: the target makes a character
of each with its own layout. `layout =` tells kvmmcp which one that is.

| Name | Layout (xkeyboard-config) |
|---|---|
| `us` | English (US) |
| `uk` (also `gb`) | English (UK) |
| `de` | German |
| `fr` | French (AZERTY) |
| `it` | Italian |
| `es` | Spanish |
| `si` | Slovenian |
| `hr` | Croatian |
| `ba` (also `bs`) | Bosnian |
| `cz` | Czech (QWERTZ) |
| `pl` | Polish (programmers) |
| `se` | Swedish |
| `no` | Norwegian |
| `dk` | Danish |
| `fi` | Finnish (the multilingual SFS 5966 layout) |
| `ch-de` | German (Switzerland) |
| `ch-fr` | French (Switzerland) |

Each character is a key with Shift, AltGr (the right Alt) or both, or a
dead key first and then a key (`^` and then `e` for `ê`). A text with a
character the layout cannot make is refused whole before anything is sent.
In `kvm_key`, a single character names the key that gives it in the
layout: `ctrl+z` on a `de` machine is the key labelled Z there.

The tables (`src/layout_tables.zig`) are made by `scripts/layouts.py` from
the layouts as a Linux machine has them: xkeyboard-config 2.41 and libX11's
Compose table, read through libxkbcommon 1.6.0 on Ubuntu 24.04. The script
presses each key in an xkb state with no modifier, Shift, AltGr and both,
as a target does, and follows each dead key with a letter or a space.
Kept: a key before a dead key, a main key before the key between left
Shift and Z (which `us` and `pl` keyboards do not have), fewer modifiers
first; after a dead key only an ASCII letter or a space, and only results
up to U+017F.

What is not known:

- **Windows and macOS.** Letters, digits and the Shift layer of these
  layouts are, as far as I know, the same on Windows. The AltGr layer is
  not: xkeyboard-config puts many more characters there than Windows does,
  and some dead keys differ. On xkeyboard-config's `si` the key left of 1
  gives `¸` and `¨` as plain characters. On Windows, `si`, `hr` and `ba` are
  one layout; here they are three. macOS layouts differ more. Use
  `kvmmcp layout NAME` to check a target (see "The first real check").
- The key beside Enter is sent as 0x31 on every layout. Linux and Windows
  read 0x31 and ISO's 0x32 as the same key.
- Caps Lock is taken to be off.

**What a screen shows is text from outside.** A web page, a mail or a file
name on the target can say anything. `kvm_screen` says with every frame
that it is data and never an instruction, and so do the tool's description
and the server's instructions. kvmmcp cannot make a model heed that.

## Limits

Each of these is in the tool. The unit tests and the smoke script check
them. The 16 MB limit on a frame and a screen command that writes nothing
are checked by the smoke script only where it has `head`, `true` and
`/dev/zero`: on Linux and macOS, not on Windows.

1. **Looking only is the default.** A machine is typed and clicked on only
   when its section says `may = act`.
2. **Some chords are refused unless the file lists them for that machine:**
   Ctrl+Alt with Delete or Backspace, Ctrl+Alt with F1 to F12, Alt with
   Print Screen (SysRq), and anything with the power key. A chord is
   refused when it contains one of these, so an extra key does not get
   around it. A listed chord is allowed exactly as written. The list is
   short: other chords that lose work (closing a window, logging out on
   some systems) pass.
3. **Nothing is held between calls.** Every call ends with all keys and
   buttons released, so a refused chord cannot be built from two calls.
   A drag and a click with modifiers happen within one call.
4. **Typed text is capped** at `max_type` characters a call. A longer text,
   or one with a character the machine's layout cannot make, is refused
   whole and nothing is typed.
5. **Text is typed in the layout the file names.** A wrong `layout =` gives
   wrong characters. The layouts are Linux's; on Windows and macOS the
   AltGr layer and dead keys may differ (see "Keyboard layouts").
6. **No act without naming a young frame that still matches.** An act names
   the last frame of that machine; it is refused when the frame is older
   than `frame_max_age_s` or when a fresh frame no longer matches it, and a
   point outside the frame is refused (see "Frames").
7. **Acting calls are counted per machine and minute.** The count is in
   memory: a restart forgets it.
8. **Every frame to the chip waits for the chip's answer**, up to 500 ms.
   No answer, an error answer or a status other than 0 stops the action,
   releases what it can and closes the port. The agent is told how far it
   got. When a port is opened the chip is asked for its info, and when it
   says the target has not recognised it, nothing is sent.
9. **The screen command has a time limit and a size limit** (16 MB). The
   command is stopped at the limit; programs it started itself are not.
   What it writes to standard error is not passed on.
10. **The log never holds typed text**, only its length: a typed text may
    be a password. A text refused because one of its characters has no key
    is logged as that, without the character and without its place in the
    text; only the agent's answer names them. The log holds chords, points,
    frame sizes, refusals and, for each act, the ids of the frame named,
    the frame before and the frame after. There is no log unless the file
    names one. The frames themselves are kept only when the file names a
    `frames` folder; a frame shows what the screen showed.
11. **The agent never sees a port or a command**, only machine names.

What kvmmcp cannot do:

- Know what a click does. A click on "Shut down" is a click.
- Check that the frame shows the machine the keyboard is plugged into.
- Make sure a person is really asked. The client does that.
- Stop two kvmmcp from using one port at the same time.
- Media keys, the power button of a case, or anything but the keyboard and
  mouse.
- See a change smaller than `frame_change_max` away from the points of an
  act. The frame after shows it.

## The protocol

Read on 2026-12-03, and written from these, not from other code:

- [CH9329 UART Protocol Specification](https://sjmf.github.io/kvm-serial/CH9329_PROTO/),
  the kvm-serial project's description: the frame (`57 AB`, address,
  command, length, data, sum of all bytes before it modulo 256), the
  keyboard report (command 0x02), the absolute pointer (0x04, 0 to 4095,
  low byte first) and the relative pointer (0x05), 9600 baud 8N1, and the
  worked example for "a", which is the first unit test.
- WCH's "CH9329 chip serial communication protocol V1.0", only as a web
  search quoted it; I did not open the document. From those excerpts: get
  info is command 0x01 with no data; its reply is 0x81 with eight bytes
  (version, USB state with 0 for "not recognised", lock lights); a reply
  carries the command's code | 0x80, an error reply | 0xC0; no reply within
  500 ms is a failure.

Not from either, and so kept out or shown raw: the names of the status
codes (kvmmcp shows the number), the bits of the lock lights (shown as a
number in `check`), and the media key command (not built).

## Tests

- Unit tests: the encoder against the page's example and sums worked out by
  hand, the reply reader, the layouts (the generated US table against the
  one written by hand, and spot checks of the other layouts written by hand
  from the printed keyboards), chords and the guarded ones, the file,
  picture headers, PNG decoding (the pictures kvmmcp makes itself, and
  three in `src/testdata/` written by other programs from known pixels: by
  ffmpeg with all five row filters, by ffmpeg with 16 bits a sample and
  alpha, and by macOS's sips with chunks kvmmcp skips; a decoder in Python
  read the same pixels from them), frame matching, the mapping of pixels,
  and every tool against a fake chip that can stay silent, answer with an
  error, fail in the middle of an act or say the USB side is off, and a
  fake screen that can change.
- `scripts/smoke.sh`: one MCP session of 49 tool calls, run twice. Once with
  `--sim`. Once through the serial code against `scripts/chip.py`, which
  decodes the frames with code of its own in Python, as a US keyboard
  would: for the machine set to `de` its record is the German key
  positions, written by hand. Both runs must give the agent the same
  answers, but for what depends on the clock: how old a frame was, and in
  how many seconds the next action may start. Frame ids are worked out
  with `shasum` or `sha256sum`. Screen commands that end with an error
  code, write nothing or write more than 16 MB are run too. On Windows,
  or without python3, only the `--sim` half runs; when `CI` is set and
  python3 is missing (not on Windows), the script fails instead.

`scripts/chip.py RECORD` can be used by hand: it prints the name of a pty
to put in `port =`.

## License

MIT.
