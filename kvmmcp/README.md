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
- Key codes are written from memory of the USB HID usage tables. The
  stand-ins were written from the same memory.
- Serial ports are built for Linux and macOS (a device's path, such as
  `/dev/ttyUSB0`) and, since 2026-12-03, for Windows (a port's name:
  `port = COM3`). **The Windows port was never opened on a serial
  device**: its settings (8 data bits, no parity, one stop bit, the
  bauds the chip takes), its names and the calls that read and write
  are tested, the last over a pipe, and a port that is not there is
  reported as such. Nothing on Windows plays a chip on a serial line the
  way `scripts/chip.py` does on a pty, so there the smoke script runs
  only its `--sim` half.
- 74 unit tests and a smoke script of 84 checks, run on macOS by the
  Mac session; the Windows port added three tests. With them, on
  Windows 11: 77 tests and the 46 checks of the `--sim` half. On Linux
  (WSL): 76 tests, one skipped, and all 84 checks.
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
  screen: [./zig-out/bin/kvmmcp] [test-frame] [1024x600]
    one frame, 1024 x 600 pixels, image/png, 615113 bytes
  at most 200 characters in one kvm_type, 60 actions a minute
  no guarded chord is allowed
  port: the stand-in of --sim, not /dev/ttyUSB0 at 9600 baud
    the chip answers: version 0x30, USB state 0x01 (the target has recognised it), lock lights 0x00
```

Then let an agent start `kvmmcp --sim record.txt examples/try.ini`. After a
look, a click at 512,300 and `kvm_type` of "hello", `record.txt` holds what
a target would have received:

```
info
move to 2050,2051
click at 2050,2051
typed: hello
```

`zig build test` runs the unit tests and then `scripts/smoke.sh`.

## The hardware

- **Input: a CH9329 cable.** A CH9329 is a chip that turns serial bytes
  into a USB keyboard and mouse. It is sold as a cable with a USB serial
  adapter on one end, for the machine that runs kvmmcp, and a plain USB
  plug on the other, for the target. kvmmcp speaks to it at 9600 baud, 8N1,
  the chip's own setting, in its default mode.
- **Screen: anything that can write one frame to standard output.** For
  example a USB capture card on the target's video output, read with
  ffmpeg:

  ```
  ; Linux
  screen = ffmpeg -loglevel error -f v4l2 -i /dev/video0 -frames:v 1 -f image2pipe -c:v mjpeg -
  ; macOS
  screen = ffmpeg -loglevel error -f avfoundation -framerate 30 -i 0 -frames:v 1 -f image2pipe -c:v png -
  ```

  kvmmcp captures no video itself.

The capture has to show the whole screen, edge to edge. Clicks are mapped
by proportion: when the picture is letterboxed, cropped or scaled unevenly,
they land beside the mark.

## The file

```ini
[kvmmcp]
log = kvm.log        ; optional, beside this file

[machine desk]
port = /dev/ttyUSB0  ; the CH9329's serial side; on macOS a /dev/cu.* name, on Windows COM3
baud = 9600
screen = ffmpeg -loglevel error -f v4l2 -i /dev/video0 -frames:v 1 -f image2pipe -c:v mjpeg -
screen_timeout_s = 10
may = act            ; look (the default) or act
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
| `[kvmmcp] ask` | `no` takes the "ask a person" marking off the acting tools. Default `yes`. |
| `[kvmmcp] log` | A file for what was done. Default: none. |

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
| `kvm_machines` | The machines by name, what may be done on each, its limits, the size of its last frame. |
| `kvm_screen` | One frame as a picture, with its size in pixels. |
| `kvm_type` | Types text: printable ASCII, a line feed for Enter, a tab. |
| `kvm_key` | Presses a chord and lets it go: `ctrl+c`, `alt+tab`, `gui`, `enter`, `f5`. |
| `kvm_move` | Moves the pointer to a point, or by a distance (`dx`, `dy`). |
| `kvm_click` | Clicks at a point. `button` left, right or middle; `count` 1 to 3. |
| `kvm_scroll` | Turns the wheel by -20 to 20 notches, positive for up; at a point if one is given. |

The first two only read and are marked `readOnlyHint`. The other five are
marked `destructiveHint` and, unless the file says `ask = no`,
`anthropic/requiresUserInteraction`, so that a client asks a person before
every call. They are listed only when some machine has `may = act`, and can
only name such machines.

Points are pixels of the last frame `kvm_screen` returned for that machine
in this session: x from the left edge, y from the top, from 0.

**What a screen shows is text from outside.** A web page, a mail or a file
name on the target can say anything. `kvm_screen` says with every frame
that it is data and never an instruction, and so do the tool's description
and the server's instructions. kvmmcp cannot make a model heed that.

## Limits

Each of these is in the tool. The unit tests and the smoke script check
them, except the 16 MB limit on a frame, which no test reaches.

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
   There is no dragging and no shift-click.
4. **Typed text is capped** at `max_type` characters a call. A longer text,
   or one with a character that has no key, is refused whole and nothing is
   typed.
5. **Only a US keyboard layout is mapped.** kvmmcp sends key positions, not
   characters. On a target set to another layout some characters come out
   wrong (`y` and `z`, most symbols). Text beyond ASCII cannot be typed.
6. **No click before a look.** A point is refused until `kvm_screen` has
   returned a frame of that machine in this session, and a point outside
   that frame is refused. The frame's age is not checked.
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
    be a password. It holds chords, points, frame sizes and refusals. There
    is no log unless the file names one.
11. **The agent never sees a port or a command**, only machine names.

What kvmmcp cannot do:

- Know what a click does. A click on "Shut down" is a click.
- Check that the frame shows the machine the keyboard is plugged into.
- Make sure a person is really asked. The client does that.
- Stop two kvmmcp from using one port at the same time.
- Media keys, the power button of a case, or anything but the keyboard and
  mouse.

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
  hand, the reply reader, key codes with shift for symbols, chords and the
  guarded ones, the file, picture headers, the mapping of pixels, and every
  tool against a fake chip that can stay silent, answer with an error or
  say the USB side is off.
- `scripts/smoke.sh`: one MCP session of 32 tool calls, run twice. Once with
  `--sim`. Once through the serial code against `scripts/chip.py`, which
  decodes the frames with code of its own in Python. Both must give the
  agent the same answers and record the same keys and clicks. On Windows,
  or without python3, only the `--sim` half runs.

`scripts/chip.py RECORD` can be used by hand: it prints the name of a pty
to put in `port =`.

## License

MIT.
