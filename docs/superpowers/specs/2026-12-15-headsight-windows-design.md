# headsight on Windows: the screen, windows and text

Started on 2026-12-15, after the owner asked whether every gap around
reading pictures without a model was built. One was not: headsight did not
exist on Windows at all. Every choice made here is marked **Call**: what,
why, and what it costs if wrong.

It was written on a Mac. Nothing here has run on a person's Windows
machine: the tests and `scripts/smoke-windows.sh` run on GitHub's Windows
build machine and say what each part gave. The Windows session has a
Windows machine and is asked to run it there
(`harness/HANDOFF-windows-platform.md`).

## Intent

Before: `headsight` did not compile for Windows. An agent on Windows had
no way to wait for something on screen, to list windows or to read text
from the screen without sending pictures to a model.

After, on Windows 10 and 11 (x86_64):

1. `snap`, `wait --change | --still | --text`, `diff`, `drop` and
   `windows` work on the main display and on windows.
2. `text` reads the screen, a window or a PNG file with Windows's own
   recognition.
3. The camera and the hands (`shot`, `tree`, `find`, `act`, `hash`,
   `check`) say they are not there.

## 1. What is in and what is not

- **Call: the same scope as Linux had first: watching and reading, no
  hands.** The capture layer is one small interface (`src/mac/capture.h`,
  ten functions); `src/windows/screen.zig` gives the Windows side of it,
  and everything above it (regions, comparing, references, output) is
  unchanged. Cost if wrong: none to the other systems, the file is
  compiled for Windows only.
- **Not in this build: the camera** (Media Foundation: a COM interface of
  its own size) **and the hands** (input through `SendInput` is small;
  the tree of controls is UI Automation, again COM). Both say so with
  exit code 4. Without hands deskmcp has no Windows backend either.
  Reason: neither can be tried from a Mac, and a mouse that clicks in the
  wrong place is worse than none. They are the Windows session's if the
  owner wants them.

## 2. The screen and windows

- **Call: the screen is read with GDI (`BitBlt` with `CAPTUREBLT` from the
  screen's device context into a 32-bit bitmap).** Why not
  Windows.Graphics.Capture or Desktop Duplication: both are COM and
  Direct3D, a great deal of code that can't be tried here; GDI is five
  calls and has read screens since Windows 95. Cost: no HDR colour, a
  protected window (a film) is black, and it is slower than duplication
  (not measured; `wait` asks for at most 30 pictures a second and passes
  on only the changed ones).
- **Call: the process asks for per-monitor DPI awareness (version 2)
  before its first size is read,** so sizes and places are real pixels at
  every monitor scale. It falls back to `SetProcessDPIAware`.
- **Call: the main display only,** as on the Mac.
- **Call: a window is drawn by itself with `PrintWindow` and
  `PW_RENDERFULLCONTENT`,** so a covered window is still read, as on the
  Mac. Where Windows refuses, the picture is what the screen shows at the
  window's place. The picture is cut to the frame the desktop window
  manager reports (`DWMWA_EXTENDED_FRAME_BOUNDS`): Windows 10 and 11 keep
  an unseen border around a window for resizing, which is in the window's
  rectangle but not in what a person sees.
- **Call: `windows` lists what a person would call a window:** shown, not
  minimized, with a title, not a tool window, not the desktop itself, and
  not "cloaked" (another virtual desktop, a suspended store app). Front
  to back, the order `EnumWindows` gives. The id is the window's handle;
  `app` is the owning program's file name without `.exe`.
- **Call: no title bar is left out of `wait` and `diff`** (the Mac leaves
  out 28 points because its title bar shows a recording mark). Cost: a
  focus change counts as a change of a window.
- **Call: the lock screen is told by whether the desktop that takes input
  can be opened** (`OpenInputDesktop`). headsight prints the same note as
  on the Mac. What a capture shows meanwhile was not tried.

## 3. Text

- **Call: Windows's own recognition (Windows.Media.Ocr) through Windows
  PowerShell 5.1,** as harness does for files
  (`2026-12-15-harness-ocr-design.md`). The region is written as a 24-bit
  BMP in the temporary folder (a format with no compression to get
  wrong), a script headsight holds reads it and prints each line as
  `X TAB Y TAB W TAB H TAB text`, and the file is removed. The file's
  path goes in a variable (`HEADSIGHT_OCR_FILE`), the script as
  `-EncodedCommand`, and `powershell.exe` is taken from the system
  folder, never from `PATH`. Why not call the recognition directly: it
  is a Windows Runtime interface, which from Zig means COM activation by
  hand. Cost: one PowerShell start a reading (not measured on a person's
  machine), so `wait --text` reads perhaps one picture a second where the
  Mac reads ten.
- **Call: a line's box is the union of its words' boxes,** since the
  recognition gives a box for a word and none for a line. A picture
  larger than the recognition takes is scaled down and the boxes scaled
  back.
- **Call: every line's confidence is 0.5,** since Windows gives none.
  Apple's fast reading says 0.5 for every line too.
- **Call: `--accurate` changes nothing here.** There is one way to read.
- **Call: the language is the user's Windows languages, or
  `HEADSIGHT_OCR_LANG`.** Exit code 3 from the script means Windows has
  no language to read with, and `text` says so.
- **Call: `text --file` reads PNG files** (headsight's own reader), as on
  Linux. harness reads files of every kind itself on Windows and does not
  go through headsight.

## 4. Crops and references

- **Call: under `%TEMP%\headsight`.** `%TEMP%` is inside the user's own
  profile, so the owner and mode checks the Unix store makes (a shared
  `/tmp`) are left out on Windows.

## Tests

On every system: the BMP writer, the parsing of the script's lines, the
script being ASCII with its file in a variable. On Windows only
(`windows/screen.zig`, `windows/ocr.zig`): the screen captured and the
windows listed, the first window captured, and the made-up invoice
(`src/testdata/invoice.png`) read. These print what the machine gave and
skip where it gave nothing, since a build machine may have no desktop and
no language for recognition. `scripts/smoke-windows.sh` fails on what
needs no desktop (help, usage errors, the camera's and the hands'
messages) and says the rest line by line.

First run, GitHub's Windows build machine (Windows Server 2025, 1024x768
at 100%), 2026-12-15, commit `9066ba1`: 124 tests passed and 9 were
skipped, in both the plain and the optimized build. The screen was
captured at 1024x768; `windows` listed two windows (Windows Terminal and
a System Properties dialog) and the first was captured by itself at
1030x628; `snap`, `snap --name` and `diff --since` worked; `text --file`
gave the invoice's three lines exactly ("Invoice 4821" at 32,28 185x30)
in under a second; `text --region 0,0,600,300` on the screen gave
thirteen lines of the terminal there, with `0` and `4` read as `U` in
places; `wait --still --timeout 5` timed out while that terminal was
printing. So the script, the BMP file, the boxes and the capture calls
are right in the main. Not run: everything a build machine does not
have (another scale, a second monitor, a covered or minimized window,
the lock screen, a person typing for `wait --text`).
