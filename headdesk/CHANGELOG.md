# Changelog

What each version of headdesk has that the one before did not, newest
first. Released binaries are on the
[releases page](https://github.com/Legatia/zigworks/releases) under
`headdesk-vVERSION`.

## 0.2.0 (not released yet)

Everything in the source since the 0.1.0 release. The README's
[What was run when](README.md#what-was-run-when) says which of it has been
tried with real apps.

### New

- **Any text on any keyboard layout.** `start --layout L` gives apps an XKB
  layout read from the system's files (`de`, `fr`, `si`, `de(nodeadkeys)`,
  ...; `us` is built in). `type` takes any UTF-8 text, not only ASCII: the
  layout's own keys where it has the character, spare keys for the rest.
  `key` takes characters and keysym names (`ä`, `altgr+q`, `adiaeresis`).
- **Clipboard and primary selection.** `copy NAME TEXT [--mime TYPE]
  [--primary]` and `paste NAME [--mime TYPE] [--primary] [--types]`; apps
  copy and paste among themselves through `wl_data_device` and
  `zwp_primary_selection_device_manager_v1`.
- **Drag and drop.** `drag NAME X1 Y1 X2 Y2 [--window N] [--steps K]`, and
  drags between apps on the desktop.
- **X11 apps.** `start --x11` and `exec --x11` start Xwayland, with headdesk
  as its window manager: every X window is a window here.
- **GPU buffers.** `zwp_linux_dmabuf_v1` version 3, for buffers the CPU can
  map (one LINEAR plane); others are refused and `status` says why.
- `box diff` no longer lists new directories that hold nothing.
- A lone `--` ends the options in every command but `start` and `exec`
  (where it comes before the program): `find NAME --role button -- --force`,
  `fill NAME -- FIELD --text`, `copy NAME -- --x`. Before, text that began
  with `--` could not be given to `find`, `press`, `fill` or `copy`.
- `help` lists `box snapshots`.
- `zig build` for a system other than Linux stops with one line that says
  so. The version comes from `build.zig.zon` alone.
- `scripts/smoke.sh` ends with one line that counts the groups of checks it
  skipped and says why.

### Changed

- `fill` hands text to the app directly only when the field says it offers
  AT-SPI's EditableText; a field that does not is typed into, and the answer
  says so (`typed into ... (it does not offer EditableText)`). Before, every
  thing picked was asked, against the rule that an app is asked only about
  what it says it offers.
- A number that is not one is a wrong command (exit 2) in `wait --idle`,
  `wait --timeout`, `wait --windows`, `step N`, `log --since` and
  `record --fps`. Before, the default was used without a word: `wait NAME
  --timeout 5s` waited 10 s.
- `output NAME` exits 4 when no desktop of that name is running (before, it
  printed what a desktop that had ended left behind), and `start` begins the
  file empty (before, it went on after what earlier desktops of the same
  name had printed).
- After a lone `--`, arguments of commands other than `start` and `exec`
  are read; before, they were dropped without a word.

## 0.1.0 (19 November 2026)

The first release: a Wayland display server with windows, pictures, clicks,
keys and ASCII typing, `wait`, freezing and stepping, recordings and replay,
boxes with snapshots, and buttons and fields by name where apps speak AT-SPI.
