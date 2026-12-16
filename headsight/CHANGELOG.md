# Changelog

What each version of headsight changed, newest first. The binaries are on
the [releases page](https://github.com/Legatia/zigworks/releases) under
`headsight-vVERSION`.

## 0.3.0 (not released yet)

What the source has that the released 0.2.0 does not.

### Hands and the guard (macOS)

- `shot FILE.png [--window ID]`: the main display or one window as a PNG
  file at full size.
- `hash [--window ID]`: a number for how the display or a window looks.
- `tree` and `find TEXT`: what the apps say is on screen (Accessibility),
  by role and name, with the point to click.
- `act click|move|scroll|key|type|press|fill|focus`: input and actions.
  Three chords are never pressed (log out, lock, Force Quit), and pointer
  and keyboard input is refused while the screen is locked.
- `check`: whether Accessibility, Screen Recording and Input Monitoring
  are on, and how to turn them on. It never asks macOS for a prompt.
- `guard`: listens for the person at the Mac (Esc twice, their own keys
  and mouse) and prints a line for each; what `act` sends is not counted.
- The commands and their output lines are headdesk's, so deskmcp drives
  either. Of these, real runs so far: `check`, the refusals, `guard`'s
  listener and `act scroll` and `act key` on GitHub's Mac. The README
  says what has never run.

### Linux

- The screen and windows: X11, sway and other wlroots Wayland
  compositors, and headdesk desktops (`HEADSIGHT_DESK`). 0.2.0 had the
  camera only.
- Text recognition through tesseract, for `text` and `wait --text`.
- `text --file` reads PNG files.

### Windows

- New: `snap`, `wait`, `diff`, `drop`, `windows` and `text` on the main
  display and on windows, with Windows's own text recognition; `text
  --file` reads PNG files. No camera and no hands. No Windows binary is
  released yet.

### All systems

- `text --file IMAGE` reads an image file in place of a screen, a window
  or the camera (macOS: PNG, JPEG, GIF, WebP, HEIC, TIFF).
- `--no-prompt` on `windows`, `snap`, `wait`, `diff` and `text`: on macOS
  with Screen Recording off, exit 3 with the permission line and do not
  ask macOS to show its prompt. Without it nothing changed: macOS is
  asked.
- A lone `--` ends the options, so a name or a text may start with `--`:
  `find -- --force`, `act press -- --all`, `act fill -- FIELD --text`,
  `drop -- NAME`. `act type` and `act key` take their words as they are,
  as before. Changed by this: a lone `--` given as the text itself
  (`find --`) is no longer the text; write `find -- --`.
- Built with Zig 0.17.1.

### Fixed

- Linux: a camera device this user may not open is named again, with how
  to get access (exit 3). Since the screen came to Linux this case had
  exited 3 with no message. Not run on a Linux machine yet.
- `help text` names Windows; the message on a system other than macOS,
  Linux and Windows no longer says Linux has the camera only.

## 0.2.0 (2026-11-14)

- The camera on Linux (V4L2).
- The folder for crops is private to the user.
- Fixes.
