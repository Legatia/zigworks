# harness: text read from pictures on this computer (OCR)

Builds on `2026-12-06-harness-documents-design.md`. Started on 2026-12-15
after the owner asked how far the picture parts work without a model and
said to build what was missing. Every choice made here is marked **Call**:
what, why, and what it costs if wrong.

## Intent

Before this build harness read no picture itself:

- An image went to the model as it was. A photo of a stored secret could
  not be masked, because nothing read the picture before it left.
- A scanned PDF (pages that are pictures) gave no text. A model that takes
  no PDFs, a later turn and a conversation whose values are hidden got
  "no text could be taken from the PDF".
- An image's stand-in text, where the image is not sent (a model that takes
  no images, a later turn, values hidden), said only that it was an image.
- Nothing gave the owner a picture's text without a model.

After it, where a text recognition program is on the computer:

1. An image is read before it is shown. If its text holds a stored secret,
   the image is not sent; its text goes, masked.
2. An image's stand-in text is the text read from it.
3. A scanned PDF's text is read from its pages' pictures.
4. `harness ocr FILE` prints the text of an image or a PDF. No model, no
   network.
5. `harness doctor` says which program reads pictures, or that none does.

Where no such program is installed, everything is as before, and the
stand-in texts say so.

## 1. The program

- **Call: harness carries no recognition of its own. It runs a program that
  is on the computer.** Two are known: `tesseract` (all three systems), and
  on macOS `headsight`, which uses Apple's text recognition. Why: a
  recognition engine is tens of megabytes of models and its own field;
  harness's package is 16 MB. Cost if wrong: a tester without either gets
  none of this, and has to be told (doctor's line, the stand-in texts).
- **Call: found, not set, by default.** `[documents] ocr =` empty: on macOS
  `headsight` beside harness or on `PATH` when it reads files (`headsight
  text --file`, new in this build), else `tesseract` on `PATH`. `ocr = PATH`
  names the program (run as tesseract is unless its file name is
  `headsight`); `ocr = off` turns it off. Why not off until set, as
  `pdftotext` is: the secret check is a protection, and a protection that
  waits to be turned on protects few. Cost: each image read takes a
  recognition run (0.1 s with Apple's, up to a few seconds with tesseract).
- **Call: the program gets the file's path, a short list of environment
  variables and a time limit (30 s a picture), and nothing it prints is
  run.** Like `pdftotext`. It is not sandboxed: it is the owner's installed
  program reading a file the owner's agent was allowed to read. Its output
  is outside text like the document itself.
- **Call: `[documents] ocr_lang =` goes to tesseract as `-l` (default: none,
  so tesseract's own default, English).** headsight takes no language:
  Apple's recognition finds it.
- **Call (added that night, after the Windows session ran it on Windows 11
  and under WSL): a language the program can't read with is said by
  name, and only where someone asked.** The Windows session found that
  `harness ocr --lang ko` on a Windows without Korean, and `--lang deu`
  with a tesseract without German, both said only "the program that
  reads pictures did not read it". Now `harness ocr`, after a reading
  that failed, and `harness doctor` ask the program: Windows's script
  run with no file (exit code 3), and `tesseract --list-langs`, whose
  names are compared with the ones asked for (English when none is).
  "tesseract has no data for the language deu (it has eng, osd)". Why
  the list and not tesseract's own error text: the list is a documented
  option, the error's wording is not. In doctor a language set in
  `ocr_lang` that is not there counts as a fault of the settings. Not
  asked in a conversation: it is one more program start for each picture
  that failed, and the model can do nothing with the answer. Cost if
  wrong: a tesseract that prints its list another way gives no message,
  as before; the real tesseract is asked for a language nobody has in
  the test that reads the invoice, on the machines that have it.

- **Call (added the same day, after the owner asked about Windows):
  Windows's own recognition (Windows.Media.Ocr) is the third program, run
  through Windows PowerShell 5.1 with a script harness holds.** Every
  Windows 10 and 11 has both, so a tester on Windows needs to install
  nothing. PowerShell 7 can't reach it, so `powershell.exe` is taken from
  the system folder, never from `PATH`. The file's path and the language
  go in variables (`HARNESS_OCR_FILE`, `HARNESS_OCR_LANG`), never in the
  command line, and the script goes as `-EncodedCommand`. tesseract on
  `PATH` comes first: an owner who installed it meant it. Exit code 3
  means Windows has no language to read with, which `doctor` says (it
  asks; the start of harness does not, a PowerShell start is too slow for
  that). Cost if wrong: it was written on a Mac from Microsoft's reference
  and from how others call it; a mistake in the script means every
  picture goes as before there was a program, and `doctor` says the
  script did not run. Each picture costs a PowerShell start (not
  measured). First run, GitHub's Windows build machine (Windows Server
  2025), 2026-12-15: the test drew "Invoice 4821" with System.Drawing and
  the script read it back, in the plain and in the optimized build. On
  the next push the plain build's run timed out at 60 seconds in the
  PowerShell start that draws the picture (the first start on that
  machine), and the optimized build's read it. So a first start can take
  longer than the 30 seconds a picture gets, and that picture then goes
  unread. Not changed: a longer limit holds a turn up for as long. Not
  run: a person's machine, a photo, a Windows with no language for it.

## 2. Images

- **Call: an image is read only when there is something to gain**: a stored
  secret to look for, or always for the stand-in text. Both hold whenever a
  program is found, so every image `read_file` shows is read once.
- **Call: a secret is looked for in the read text twice: as written, and
  folded.** Recognition confuses `0` and `O`, `1`, `l` and `I`, and breaks
  a long value across lines. The folded search drops spaces and line ends,
  lowercases, and maps the look-alikes to one letter each, on both the text
  and the secret; values under 8 characters are not searched folded. A hit
  either way withholds the image. Why: a wrongly withheld picture costs a
  sentence; a secret sent costs the secret. Cost: an ordinary word that
  folds to a short secret withholds a picture now and then.
- **Call: what goes instead of a withheld image is its text with the secret
  masked where it was found as written**; where it was found only folded,
  the line that held it is left out, since its exact place is not known.
- **Call: headsight is asked for its fast reading, and for its accurate
  one only to look for a secret the first did not show.** Found by trying
  it (see Tests): on a clean printed page the fast reading kept every
  line, the accurate one lost a line in two pictures of five and
  garbled two words in a third; on a shrunk picture the accurate one read the headings and the
  fast one nothing. Neither reports a confidence that tells them apart
  (fast: 0.5 for every line). So the text shown is the fast reading, and a
  secret in either keeps the image back; where only the second shows it,
  the text is left out whole, since its place in the first is not known.
  Cost: a second run (about 0.7 s) for each image while secrets are
  stored.
- **Call: this is a guard against accidents, as `scrub.zig` is.** A secret
  in handwriting, in a font the program cannot read or at a slant is not
  found. `docs/limits.md` says so.
- **Call (added the same day, when the owner asked whether every gap was
  built): a picture an MCP server returns (a screenshot from deskmcp or
  headsight) is read first while a secret is stored, and only then.** One
  whose text holds a stored secret is not passed on; the tool's text gets
  "[a picture was not passed on: its text holds a stored secret (masked
  below)]" and the text, masked. Why only while a secret is stored: there
  is nothing else to gain (a tool's picture has no stand-in text; it goes
  in its own turn or not at all), and a desktop loop takes many. Measured
  on a text-dense 1920x1080 picture with Apple's recognition: 0.15 s for
  the first reading, 1.2 s for the second, so about 1.4 s a screenshot,
  beside a model call of several seconds. Cost if wrong: a desktop loop
  with a slow program (tesseract, Windows's own: not measured) gets
  slower by that for every look; `[documents] ocr = off` ends it, and the
  protection with it.
- **Not in this build:** a tool's picture gets no stand-in text for a
  model that takes no images. Lines without their places are of little
  use to a model that has to click.

## 3. Scanned PDFs

- **Call: a PDF is read as pictures only when its text layer is empty**
  (the test that today says "no text could be taken").
- **Call: harness's own reader takes a page's picture when it is a JPEG**
  (`/Filter /DCTDecode`, the stream is the file), the largest image of the
  page. Phone scans and most office scanners in colour or grey make these.
  Other encodings (JBIG2, CCITT, Flate) need a renderer: `[documents]
  pdftoppm = PATH` (poppler, like `pdftotext`) renders such pages at 200
  dpi. Without it those pages are counted and said: "3 pages hold pictures
  this reader does not take".
- **Call: at most 20 pages are read as pictures, and the text says when
  there were more.** A page takes up to a few seconds.
- A PDF whose read text holds a stored secret is not sent as a PDF, as with
  a text layer (the existing rule).

## 4. Without a model

- **Call: `harness ocr FILE [--lang L]`** prints what `read_file` would
  take as the file's text: an image's lines, a PDF's text layer or, when it
  has none, its pages read as pictures. What stood in the way goes to
  stderr, and the exit code is 1 when there is no text. It works while
  harness runs, with no data folder, and reads no settings but
  `[documents]`. Stored secrets are not masked here: the owner reads their
  own file on their own terminal.

## 5. headsight

- **Call: `headsight text --file IMAGE`** reads an image file in place of a
  screen, a window or the camera, on macOS (ImageIO loads PNG, JPEG, GIF,
  WebP, HEIC and TIFF). It needs no Screen Recording or Camera permission.
  On Linux it reads a PNG (headsight's own reader, then tesseract as for
  the screen); for other kinds it says to run tesseract on the file. Why
  in headsight: it already holds Apple's recognition, and harness stays
  free of Objective-C.

## Tests

Against a stand-in: `harness-fake` copied to `tesseract` prints the text
that follows `FAKE-OCR:` in the file, and as `headsight` the same as JSON.
Real, on this Mac on 2026-12-15, headsight built from source (Apple's
recognition): a made-up letter printed to PDF, rendered to PNG at 150 and
300 dpi, as a JPEG, shrunk to 620 pixels, and turned by 3 degrees; and a
PDF made of the JPEG alone. `harness ocr` gave the letter's seven lines
from the JPEG and from the PDF's page (taken by harness's own reader), in
about 0.1 s each. The letter's 28-character key (`0`, `O`, `l`, `I`, `1`,
`5`, `S` in it on purpose) was read wrongly in all eight readings that
showed it, five different ways, and each folds to the stored value; the
shrunk picture's two readings did not show the key. tesseract is not
installed here: the test `the_programs_installed_on_this_machine_read_a_real_picture`
reads a made-up invoice (`src/testdata/invoice.png`, three printed lines)
with whichever of tesseract and headsight is on `PATH`, and is skipped
where neither is; the Linux job on GitHub installs tesseract for it
(5.5.0 read the three lines there on 2026-12-15). A
stored secret in a real picture was not put through `read_file` with a
model: the reading and the search were checked apart.
