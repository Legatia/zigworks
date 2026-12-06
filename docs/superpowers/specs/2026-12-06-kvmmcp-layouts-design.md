# kvmmcp: keyboard layouts, dragging, and acts that name their frame

2026-12-06. Closes three gaps of kvmmcp 0.1.0-dev (see
`2026-12-03-kvmmcp-design.md` and the README's "Limits"): only a US layout,
no dragging or modifier-click, and a frame whose age is not checked. Choices
I made without asking are marked **Call**, each with why and what it costs
if it is wrong. Nothing here has met a real chip, capture card or machine.

## 1. Layouts

kvmmcp sends key positions (USB HID usages), not characters. The target
turns a position into a character with its own layout. So kvmmcp must know
the target's layout to type text, and it is told so in the file:

```ini
[machine desk]
layout = de
```

Names: `us` (the default), `uk`, `de`, `fr`, `it`, `es`, `si`, `hr`, `ba`
(also written `bs`), `cz`, `pl`, `se`, `no`, `dk`, `fi`, `ch-de`, `ch-fr`.

A character is one entry: a key, its modifiers (Shift, AltGr), and, where
the layout has no key for it, a dead key with its modifiers before it
(`^` then `e` for `ê`). A text with a character the layout cannot make is
refused whole before anything is sent, as before; the message names the
character's position, its code point and the layout.

- **Call: the tables are generated from xkeyboard-config, the layouts as a
  Linux machine has them, by `scripts/layouts.py`.** The script runs on
  Ubuntu 24.04 (xkb-data 2.41, libxkbcommon 1.6.0, libX11's Compose table)
  and asks libxkbcommon, key by key, what each key gives with no modifier,
  Shift, AltGr and Shift+AltGr, pressing the keys in an xkb state as a
  target does when the chip's report arrives. Dead keys are followed by a
  letter or a space through the Compose table, as an input method does.
  Why: these are published definitions on disk, read by the library that
  reads them on real machines; I had no network for Microsoft's or Apple's
  tables, and writing tables from memory is what the task forbids. Cost if
  wrong: see the next Call.
- **Call: Windows and macOS targets are not checked against the tables.**
  The letters, digits and the Shift layer of these layouts are, as far as I
  know, the same on Windows; the AltGr layer and some dead keys are not
  (xkb adds many AltGr characters that Windows lacks, and a few keys differ:
  on xkb's `si` the key left of 1 gives `¸` and `¨` as plain characters).
  macOS layouts differ more (Option is not AltGr, and some keys move). I did
  not leave these characters out, because I cannot tell from here which
  ones differ, and leaving out the whole AltGr layer would leave out `@`
  and `{` on most of these layouts. Cost: on a Windows or macOS target a
  character from the AltGr layer or a dead key can come out as another
  character. `kvmmcp layout NAME` prints every character of a layout, so
  the owner can have it typed into an editor on the target once and compare
  (README, "The first real check").
- **Call: `si`, `hr` and `ba` are three tables, not one.** On Windows the
  three are one layout; in xkb they differ in a few keys (the key left of 1;
  hr swaps the third and fourth level on four keys). I followed xkb. Cost:
  none for the letters; the differences are on AltGr.
- **Call: `fi` is xkb's `fi`, the Finnish multilingual layout (SFS 5966)**,
  which has more on AltGr than Windows' Finnish. `ch-de` is xkb's `ch`,
  `ch-fr` is `ch(fr)`. `pl` is xkb's `pl`, the programmers' layout.
- **Call: which way is kept when there are several.** A key without a dead
  key before a dead key; a key of the main block before the key between
  left Shift and Z; fewer modifiers first. On `us` and `pl` that key is not
  used at all: those are typed on ANSI keyboards, which do not have it.
- **Call: the key beside Enter is sent as 0x31 on every layout**, also on
  ISO keyboards whose HID usage for it is 0x32. Linux and Windows read the
  two as the same key. Cost if wrong: on a target that does not, `#` on
  `uk` (and that key on others) is wrong.
- **Call: a dead key is followed only by an ASCII letter or a space, and
  only results up to U+017F are kept** (Latin-1 and Latin Extended-A). Why:
  these are the accented letters of the European languages these layouts
  are for; Compose has many more that Windows' dead keys do not make. Cost:
  `ǎ`, `ẽ` and the like cannot be typed.
- **Call: Caps Lock is taken to be off**, as before. The chip's lock-light
  byte is still not read (its bits were not in what I read).
- **Call: `kvm_key` reads a single character with the machine's layout.**
  `ctrl+z` on a `de` machine presses the key labelled Z there (the US Y).
  A character that needs AltGr or a dead key is not a chord key and is
  refused. `plus` names the key that gives `+` on that layout, without
  Shift. `allow_keys` is read with the machine's layout too.
- **Call: `--sim` and the unit tests' decoder read keys back with the
  machine's layout**, dead keys included, so a record says `typed: Grüße`.
  `scripts/chip.py` stays a US decoder and names the right Alt `altgr`: its
  record of a `de` machine is the key positions, written by hand in the
  smoke script from the published layout. That is the independent check.
- **Call: the US table is generated too, and a unit test holds it equal to
  the US table written by hand before.**

## 2. Dragging and modifier-click

- **`kvm_drag`**: `x`,`y` to `to_x`,`to_y`, pixels of the frame named.
  The pointer moves to the start, the button is pressed, the pointer moves
  in `steps` straight steps (1 to 100, default 10) with the button held,
  and the button is let go at the end, all in one call. `button` left (the
  default), right or middle.
- **`mods` on `kvm_click` and `kvm_drag`**: `shift`, `ctrl`, `alt`, `cmd`
  (also `gui`, `win`), joined by `+`. They are pressed before the pointer
  moves and let go after the button.
- Both are acting tools: `may = act`, the per-minute count, the asking
  marks, and the refused chords (a chord of modifiers alone is never one of
  them today, but it goes through the same check).
- **Call: nothing is held after the call**, as before: the last report of
  every call releases all keys and buttons, also when the call breaks off.
- **Call: `cmd` is the GUI key (Windows key, Command on a Mac).**
- **Call: no pause between the steps** beyond the chip's reply to each
  report (about 20 ms at 9600 baud). Cost: a target that needs a slower
  drag sees a jump; `steps` can be raised.
- The record (`--sim`, `chip.py`) gets `drag to X,Y` for a move with a
  button held, `release at X,Y` when a button is let go after one, and a
  modifier prefix on mouse lines: `shift+click at 514,515`.

## 3. Acts name the frame they looked at

Every acting tool (`kvm_type`, `kvm_key`, `kvm_move`, `kvm_click`,
`kvm_scroll`, `kvm_drag`) takes `frame`: the id `kvm_screen` returned. The
act is refused, and nothing is sent, when:

1. no frame of that machine was returned in this session, or `frame` is
   not the last one returned for it;
2. the frame is older than the machine's `frame_max_age_s`;
3. a fresh frame, taken now, no longer matches it.

When 3 refuses, the fresh frame is returned with the refusal and becomes
the last frame, so the agent can look at it and act on it without another
call. When the act goes through, the answer holds the id of the fresh
frame taken before it, and a new frame taken after it (with its id), which
becomes the last frame. The log line of the act holds the three ids.

- **Call: a frame's id is the first 16 hex digits of the SHA-256 of its
  bytes.** The same picture has the same id. Why: anyone can recompute it
  from a kept frame (the smoke script does, with `shasum`). Cost: none.
- **Call: only the last frame of a machine may be named.** Why: points are
  in that frame's pixels, and an older one was replaced for a reason. Cost:
  an agent that looked twice must name the second.
- **Call: `frame_max_age_s`, 1 to 600, default 60.** Why: the fresh frame
  is the real check; the age stops an act on a look from long ago when the
  screen happens to look the same. 60 s leaves a model time to think. Cost:
  a slow model looks again.
- **Call: what "matches" means.** Equal bytes match. Two PNGs (8 or 16
  bits a sample, not interlaced) are decoded and compared pixel by pixel; a
  pixel differs when a channel differs by more than 24 of 255. They match
  when at most `frame_change_max` percent of all pixels differ (default
  0.5, from 0 to 100, one decimal) and, around each point the act uses, at
  most 10 percent of the pixels in a 41 by 41 box differ. Anything else
  (JPEG, an interlaced PNG, another size) matches only with equal bytes.
  Why: a blinking text cursor or a clock changes a few pixels and must not
  refuse every act; a dialog that opened, or a button that changed under
  the point, must. kvmmcp has no JPEG decoder and I did not write one.
  Cost if wrong: a change smaller than the limit away from the point is
  not seen (the after-frame shows it); a JPEG capture refuses an act
  whenever anything at all changed; a playing video refuses every act
  unless the owner raises `frame_change_max`. The README says to have the
  capture write PNG.
- **Call: the after-frame is taken `after_ms` after the act, 0 to 5000,
  default 500.** Why: a target needs a moment to draw what the act did.
  Cost: half a second on every act.
- **Call: the frame before is a fresh grab, not the named frame.** Its id
  can differ from the named one when a few pixels changed. Both are given.
- **Call: when the after-frame cannot be taken, the act is still reported
  as done**, with why there is no frame, and the machine has no last frame
  until the next look.
- **Call: a frame refused for not matching uses up no action of the
  minute**; the fresh grab is the cost.
- **Call: `[kvmmcp] frames = DIR` keeps every frame kvmmcp takes, named
  `MACHINE-ID.png` (or `.jpg`), beside the log.** Optional, off by default.
  Why: the log's ids say what was on screen only if the frames are kept.
  Cost: disk, and a screen can show what the log never holds (a typed text
  that is not hidden); the README says so.
- **Call: `kvmmcp test-frame WxH --count FILE`** draws a square that moves
  each time (the number in FILE is read and raised). It is a screen that
  changes, for the smoke script.

## What changes in the tools

`kvm_screen` adds `Frame id: ID.` to its text. `kvm_machines` gives each
machine's layout and frame age limit. Every acting tool requires `frame`.
The acting tools' answers carry the after-frame as a picture. `kvm_type`
counts characters, not bytes, against `max_type`.

## Not in this piece

- A real chip, capture card or machine; Windows' and macOS' own layout
  tables; a JPEG decoder; keys held between calls; media keys; Caps Lock
  read from the lock lights.

## Built

2026-12-06: all of the above. `src/layouts.zig`, `src/layout_tables.zig`
(generated, 17 layouts, 95 to 333 characters each), `scripts/layouts.py`,
`src/frame.zig`, PNG decoding in `src/image.zig`, `kvm_drag`, `mods`,
`frame` on every acting tool, `kvmmcp layout`, `test-frame --count`.
105 unit tests (one skipped) and 112 smoke checks pass on macOS; the smoke
script's 112 also on Ubuntu 24.04 (arm64) in a VM, pty half included.

Changed from the plan above, or found while building:

- An age is given to a tenth of a second ("1.3 s old"), so a limit of 1 s
  does not read "1 s old, and its file allows 1 s".
- `--sim` had one stand-in for all machines: a port opened later took over
  the record's machine name for earlier ones. Each machine now has its own.
- The PNG decoder was checked against five PNGs that ffmpeg wrote (grey,
  palette, RGB, RGBA, 16-bit RGB) and a decoder written in Python for it.
- xkb's `si`, `hr` and `ba` differ in a few keys; the task said they are
  the same, which holds for Windows. Three tables.
