# headsight on Linux: the screen and windows

2026-12-06. headsight on Linux saw only the camera. This adds the screen and
windows on X11, on wlroots Wayland compositors and on headdesk desktops, and
text recognition through tesseract. Choices I made without asking are marked
**Call**, each with why and what it costs if it is wrong.

## What changes for the user

The same commands and the same output as on the Mac: `snap`, `wait --change |
--still | --text`, `diff`, `text`, `windows`, with the screen (default) and
`--window TEXT`. Nothing new on the command line.

Where the pictures come from is chosen from the environment, in this order:

1. `HEADSIGHT_DESK=NAME`: the headdesk desktop NAME.
2. `WAYLAND_DISPLAY`: the Wayland compositor, if it offers screencopy.
3. `DISPLAY`: the X server.

With none of them set, headsight says so and names the three.

- **Call: the source is chosen from the environment, not a new flag.** Why:
  another branch changes headsight's command line at the same time, and a
  reference (`snap --name`) would have to remember the display; with the
  environment it is the display the command runs on, like any X or Wayland
  program. Cost if wrong: an agent on a desktop with both Wayland and X has
  to unset `WAYLAND_DISPLAY` to watch through X, and a headdesk desktop is
  named by a variable, not a flag. A flag can be added later without
  breaking this.

## X11

headsight speaks the X11 protocol over the server's Unix socket
(`/tmp/.X11-unix/XN`), in Zig, with no X library.

- Setup with `MIT-MAGIC-COOKIE-1` from `$XAUTHORITY` or `~/.Xauthority`
  (the entry for this host and display, or a wildcard entry); no cookie
  means connecting without one, which Xvfb accepts by default.
- The screen: `GetImage` (ZPixmap) of the root window, so all monitors of
  the X screen at once.
- Windows: `_NET_CLIENT_LIST_STACKING` from the window manager, front to
  back. Without a window manager: the root's mapped children (from
  `QueryTree`), and one level below for frames that hold a client. Title
  from `_NET_WM_NAME` or `WM_NAME`, app from `WM_CLASS`, position from
  `TranslateCoordinates`.
- A window: `GetImage` of the client window, so without the window
  manager's frame. The part of a window that is off screen is black; the X
  server refuses to read it.
- `MIT-SHM` when the server has it: the image comes through a shared memory
  segment instead of the socket.
- Pixels: depth 24 or 32 at 32 bits per pixel, least significant byte
  first. That is BGRA, headsight's frame format, with no conversion. Other
  formats are refused with a message.
- An X server resets when its last client leaves and drops connections
  meanwhile. headsight's own check (`hs_screen_access`) can be that last
  client on an empty Xvfb, so a connection closed during setup is tried
  again for up to a second. Found in the build: ReleaseFast was quick
  enough to hit it, Debug was not.

- **Call: only local displays (`:N`, `unix:N`).** `host:N` and ssh's
  forwarded `localhost:10` are TCP and are refused with a message. Why:
  GetImage of a whole screen over TCP is slow and ssh forwarding is rare
  for agents. Cost if wrong: an agent with X forwarding cannot use it.
- **Call: MIT-SHM is used.** Why: a 1920x1080 frame is 8 MB; through the
  socket each frame is copied twice more, and `wait` takes frames
  continuously. It is about 60 lines, and any failure falls back to plain
  GetImage. Cost if wrong: little; the fallback is the same code as without.
- **Call: a covered window is read as the X server has it.** Without a
  compositor the covered part shows what covers it (the X server keeps no
  hidden pixels); with a compositor the window's own pixels. No Composite
  redirect of our own. Why: redirecting changes how the desktop draws for
  as long as headsight runs. Cost if wrong: on a plain X server a covered
  window's changes are missed or another window's changes are reported;
  the README says so.
- **Call: no title bar is left out on Linux.** On the Mac the top 28 points
  of a window are its title bar and change with focus; here the picture is
  the client window without the window manager's frame.

## Wayland

- **Call: `zwlr_screencopy_manager_v1` only, not `ext-image-copy-capture`
  yet.** Why: Ubuntu 24.04 has sway 1.9 and wlroots 0.17, which offer
  screencopy and not the ext protocol, so the ext path could not be run
  here; wlroots compositors keep screencopy. Cost if wrong: a compositor
  that offers only the ext protocol (none known among wlroots ones today)
  gets a message instead of a picture.
- The Wayland client is written in Zig over the socket: registry, `wl_shm`
  with a memfd pool, `wl_output` (version 4 for the output's name),
  screencopy version up to 3. Formats XRGB/ARGB8888 are BGRA as they are;
  XBGR/ABGR8888 are swapped; `y_invert` is honoured.
- The screen is the first output. While waiting, frames are asked for with
  `copy_with_damage`, so the compositor answers only when something changed.
- **Call: windows on Wayland through sway's IPC (`$SWAYSOCK`), and on no
  other compositor.** Why: the Wayland protocols give no window positions
  to clients; sway's IPC gives the tree with each window's rectangle and
  output. The window is captured as that rectangle of its output
  (`capture_output_region`), so covering floating windows show. Cost if
  wrong: on Hyprland, river or Wayfire `--window` and `windows` say they
  need sway; the screen works.

### GNOME and KDE

- **Call: the xdg-desktop-portal ScreenCast is not built now.** Why: it
  asks a person to pick a screen in a dialog, which an agent cannot do
  (the restore token helps only after a first click); it needs a D-Bus
  client and a PipeWire stream client, each larger than the rest of this
  work; and it cannot be run headless here. Cost if wrong: agents on GNOME
  or KDE Wayland can't use the screen. headsight says why when the
  compositor offers no screencopy, names the desktop from
  `XDG_CURRENT_DESKTOP`, and does not fall back to XWayland, whose root
  window shows only X11 apps (on GNOME, a black screen).

## headdesk

headdesk desktops are not ordinary Wayland compositors: they offer apps no
screencopy. They have a control socket with `shot FILE [WINDOW]`, `windows`
and `hash`, which headsight uses.

- `snap`, `wait`, `diff`, `text`: `shot` into a private temporary file,
  which headsight reads (PNG, inflated with Zig's standard library) and
  deletes.
- While waiting, `hash` is asked each frame and `shot` only when it changes.
- `windows` and `--window TEXT`: headdesk's `windows` list (app id and
  title). The window is captured alone at full size, as headdesk does.
- **Call: a headdesk desktop is picked with `HEADSIGHT_DESK=NAME`.** Why:
  see the first Call. Cost if wrong: as there.
- The socket is found as headdesk finds it: `HEADDESK_DIR`, else
  `$XDG_RUNTIME_DIR/headdesk`, else `$TMPDIR/headdesk-UID`.

## Text

- **Call: `text` and `wait --text` on Linux run tesseract when it is
  installed, as a separate program.** Why: no OCR library to link, works
  wherever `tesseract-ocr` is a package, and the Mac path stays as it is.
  The region is written as a grey PGM file, scaled up 3 times (screen text
  is small for tesseract) and inverted when it is mostly dark, read with
  page segmentation 11 (sparse text), and read back as TSV; words are
  joined into lines with a box each, in source pixels. Lines with a mean
  confidence under 30 are left out (borders read as `|`). `HEADSIGHT_TESSERACT` names the
  program if it is not `tesseract` on PATH. Without it, `text` and
  `wait --text` say to install it, before capturing anything. Cost if
  wrong: slower than Vision (about a second a read) and weaker on small or
  styled text; `--accurate` scales 4 times instead of 3.

## Frame rate

- `--fps` (default 30) holds for X11 and headdesk; Wayland's damage-driven
  frames come when the screen changes, at most at that rate. Frames equal
  to the one before are passed on as "no change", as on the Mac.

## Messages when it cannot capture

- No display: "no display to capture: set DISPLAY (X11), WAYLAND_DISPLAY
  (sway and other wlroots compositors) or HEADSIGHT_DESK=NAME (a headdesk
  desktop)". Exit 4.
- A Wayland compositor without screencopy: names it and the portal gap.
  Exit 4.
- `--window` on a Wayland compositor other than sway: says windows there
  need sway's IPC. Exit 4.
- No tesseract: says to install `tesseract-ocr`. Exit 4.

## Code

New files, so the other branch's changes meet few of these:

- `src/linux/screen.zig`: picks the backend, the frame loop, and the C
  functions `capture.c` used to stub (`hs_screen_access`, `hs_windows`,
  `hs_shot`, `hs_ocr`) plus the screen half of `hs_stream`.
- `src/linux/x11.zig`, `src/linux/wayland.zig`, `src/linux/sway.zig`,
  `src/linux/desk.zig`, `src/linux/ocr.zig`, `src/linux/sys.zig`,
  `src/pngread.zig`.
- Shared files changed a little: `platform.zig` (capabilities and the
  reason a capture can't run), `main.zig` (the gap check takes reasons;
  title bars only on the Mac), `capture.c` (stubs out), `smoke.sh` and
  `live-linux.sh` (the new messages), `build.zig` (the screen tests in
  `zig build test` on Linux), README.

## Tests

- Unit tests (on Linux; PNG reading on every platform): DISPLAY names, X11
  setup reply and auth file parsing, the Wayland message encoder and
  decoder, sway's tree and output scales, headdesk's socket path and window
  lines, tesseract's TSV into lines, the PGM for it, PNG reading with every
  filter, the order of the sources, and the gap check passing reasons on.
- `scripts/screen-linux.sh`, run by `zig build test` on Linux: under Xvfb
  with xterm and xclock (X11), under sway headless with foot and xterm
  (Wayland), in a headdesk desktop when `HEADDESK` names its binary, and
  `text` when tesseract is installed. Each part is skipped, with a line
  saying so, when its program is missing.
- CI's Linux headsight job installs Xvfb, xterm, x11-apps, sway, foot and
  tesseract, and builds headdesk for the desk part.
