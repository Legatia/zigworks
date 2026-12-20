# Documents

PDFs and images go to the model, files come in from Telegram and mail,
and a PDF form is filled as a copy. The owner signs; nothing in harness
draws, types or inserts a signature.

### Reading

`read_file` looks at a file's first bytes. A PDF or a PNG, JPEG, GIF or
WebP image is shown to the model as the provider's own content; anything
else is read as text, as before.

| Provider format | Image | PDF |
| --- | --- | --- |
| Anthropic Messages | an `image` block in the tool result | a `document` block in the tool result |
| OpenAI Chat Completions | a user message after the tool results, with `image_url` | its text; a `file` part with `files = images, pdf` |

The tool result itself is one line, which is all the log keeps:

```
document scan.pdf: PDF, 3 pages, 412 KB, sha256 3f2a91c0d1e2b3a4
```

- **Its own turn only.** A file is sent within the turn that read it. In
  later turns the result carries that line and, for a PDF, its text; read
  the file again to see it.
- **Text when it can't be a file.** For a provider that doesn't take
  PDFs (`files` in its section), a PDF over `[documents] max_mb`, a turn
  past `turn_mb`, or a conversation the router hides values in, the model
  gets the PDF's text, with a line saying pictures in it were not read.
  harness takes the text itself (pages' text, then the form's filled-in
  values); with `[documents] pdftotext = PATH` it runs that instead.
- **Secrets.** The PDF's text is masked like any tool output. If masking
  changed it, the model gets the masked text and never the file. An
  image's text is known only where a program on this computer reads
  pictures: see Text in pictures.
- **Outside text.** A PDF or an image read marks the conversation
  `document NAME`, and so does any file read from the received folder
  (see Prompt injection).

```ini
[documents]
dir = documents            ; a folder in the workspace
max_mb = 10                ; per PDF shown to the model, 1 to 20 (images: 5 MB, the API's limit)
turn_mb = 20               ; files shown in one turn, 1 to 24
; pdftotext = /opt/homebrew/bin/pdftotext
; ocr = off                ; the program that reads text in pictures: found by default; a path; off
; ocr_lang = pol+eng       ; tesseract's language; default: its own (eng)
; pdftoppm = /opt/homebrew/bin/pdftoppm   ; renders a scanned page that is not a JPEG
```

### Text in pictures

harness holds no text recognition of its own. Where a program for it is on
this computer, harness runs it on the file and takes what it prints.
Nothing is sent anywhere for it.

| Program | Where | Found |
| --- | --- | --- |
| headsight (Apple's text recognition) | macOS | beside harness or on `PATH`, when it reads files (`headsight help text` names `--file`) |
| tesseract | macOS, Linux, Windows | on `PATH` |
| Windows's own text recognition | Windows 10 and 11 | always there, run through Windows PowerShell 5.1; used when no tesseract is installed |

Windows's own needs a language to read with: Windows installs text
recognition for some languages with the language itself, and for others it
is one of the language's features to add in Windows's settings. `harness
doctor` says when there is none. `[documents] ocr_lang = pl` picks one;
by default it reads in your Windows languages.

tesseract reads with the languages it has data for: English when
`ocr_lang` is empty, else the ones named (`ocr_lang = pol+eng`). Asked
for one it has no data for, it reads nothing. `harness ocr` and `harness
doctor` then name the language and the ones tesseract has ("tesseract has
no data for the language deu (it has eng, osd)"); in a conversation the
picture goes as if there were no program.

`[documents] ocr = PATH` names the program (run as tesseract is, unless its
file name starts with `headsight` or `powershell`); `ocr = off` turns it off. `harness
doctor` says which one is used, under "Text in pictures". The program gets
the file's path, `PATH` and `LANG`, 30 seconds a picture, and is not
sandboxed.

With a program:

- **An image is read before it is shown.** If its text holds a stored
  secret, the image is not sent: the model gets the text, the secret
  masked. The text is searched as written and with the letters
  recognition confuses folded together (`0` and `O`; `1`, `l` and `I`;
  `5` and `S`; `8` and `B`; `2` and `Z`; `6` and `G`; spaces and line ends
  dropped), for values of 8 characters and more. A line that only reads
  like a secret is left out whole. headsight reads a second way too, and a
  secret only that reading shows keeps the image back as well. A stored
  secret is one the settings name, here as in every mask: the models'
  keys, the bot's token, the search key, WhatsApp's, an MCP server's, the
  variables in folders.ini, a login's password. A value put in with
  `harness secret add` that no setting names yet is not read when harness
  starts and is not looked for.
- **An image's text stands in for it** where the image is not sent: a
  model that takes no images, a later turn, a conversation whose values
  are hidden.
- **A picture an MCP server returns is read first too** (a screenshot
  from deskmcp or headsight). One whose text holds a stored secret is not
  passed on: the tool's answer says so and carries the text, masked. They
  are read while a secret is stored, or while spendmcp is in mcp.ini (for
  card numbers, below); with neither they are not read. On a text-dense
  1920x1080 picture Apple's recognition took 0.15 s for the first reading
  and 1.2 s for the second, so a screenshot costs about 1.4 s while
  secrets are stored, and about 0.15 s (one reading) with spendmcp alone
  (tesseract and Windows's own: not measured).
- **A card number keeps a picture back too**: written as cards and
  forms write one (13 to 19 digits in one run or in groups, every group
  but the last of 4 digits or more, so 4-4-4-4, 4-4-4-3, 4-6-5 and a
  reading that dropped a space, 4242 4242 42424242, all count; between
  the groups one kind of separator: a dash, a dot, or one to three
  spaces or line ends, so a number broken over lines counts; no-break
  and narrow spaces, en dashes and full-width digits as the plain ones),
  starting with 2 to 6 (with 2: 2200 to 2720, Mir's and Mastercard's),
  whose last digit is right by the Luhn check (every card number's is).
  The letters a reading puts for digits among digits count as them (O,
  o, l, I, i, |, Z, z, S, s, G and b for 6, B), and such a letter at
  either end may be a border instead (`I4242 4242 4242 4242`). A
  calendar's or a table's numbers, in groups of 1 to 3 digits, never
  count, nor with a year before them, nor years in a row (2021 2022
  2023 2024), nor an IBAN (`DE89 3704 0044 0532 0130 00`, one that
  passes its own check and is as long as its country's IBANs are, so a
  card number written right after it still counts). Any 16 digits in fours that start with 3 to 6
  and pass the Luhn check do count, one in about twenty at random. headsight's second reading
  is searched too where it runs (while secrets are stored). Such a
  picture is not sent, and none of its text is either, since the expiry
  and the security code stand near the number: the model is told only
  that it shows a card number, and the log says "a picture kept back: a
  card number in its text". An image read with `read_file` is the same;
  a scanned PDF with such a page is not sent, and that page's text is
  left out. A run that fails the
  check passes, and so does one cut by a letter. Other long numbers pass
  the check by chance one time in ten for each stretch of 13 to 19 digits
  in them, so an IBAN or an order number in groups may keep its picture
  back too.
- **A scanned PDF is read by its pages' pictures** when it has no text of
  its own: up to 20 pages, 2 minutes in all. A page whose picture is a
  JPEG is read as it is (phone scans, most scanners in colour or grey).
  Other pages (JBIG2, CCITT, Flate) need `[documents] pdftoppm = PATH`,
  which renders them at 200 dpi; without it the text says how many pages
  were not taken.
- **`harness ocr FILE [--lang LANG]`** prints an image's or a PDF's text
  with no model: a PDF's own text, or its pages read as pictures when it
  has none. It works while harness runs and without a data folder. Stored
  secrets are not masked there: you are reading your own file.

Without one, an image goes to the model as it is, a scanned PDF gives no
text, and the stand-in texts say so.

Read text holds misreadings, and a secret in handwriting, in an unusual
font, small or at a slant is not found. It is a guard against accidents.
Checked with Apple's recognition on a made-up printed page, five pictures
of it read two ways each: eight readings showed its 28-character key, none
of them as written, and all eight were found folded. The two readings of
the picture shrunk to 620 pixels did not show the key at all. tesseract
has not been run on the Mac this was written on: a test reads a made-up
invoice picture with whichever of tesseract and headsight is installed
(`zig build unit -Dtest-filter=the_programs_installed`). On GitHub's Linux
machine tesseract 5.5.0 read its three lines on 2026-12-15, and under WSL
(Ubuntu 24.04, tesseract 5.3.4) the same day `harness ocr` read them from
the PNG, from a JPEG, from a PDF whose page is a JPEG, and with
`[documents] pdftoppm` set from a PDF whose page is not; a picture took
0.2 seconds.
Windows's own recognition was written on a Mac from Microsoft's reference
and the way others call it from PowerShell. On GitHub's Windows machine
(Windows Server 2025) it read a picture drawn there, the same day, in
three runs of four: in the fourth, Windows PowerShell had not finished
within 60 seconds, the first time it was started on that machine. harness
gives a picture 30 seconds, so the first picture after Windows starts may
go unread, as if there were no program. On one Windows 11 machine, the
same day, it read the invoice's three lines from a PNG and a JPEG in about
a second each, PowerShell's start included (a cold start after the
machine starts was not measured). There, in a conversation with a
stand-in model, a picture showing a stored secret was not sent, by
`read_file` and as a picture an MCP server returned, and its text came
masked. It has not run on a photo from a phone, or on a Windows without a
language for text recognition; asked for a language Windows has no
recognition for, `harness ocr` says so.

### Files that come in

```
documents/received/2026-12-06-142233-scan.pdf
documents/received/received.jsonl     one line per file: at, from, path, name, type, bytes, sha256
```

- **Telegram.** A photo (its largest size) or a file you send in your
  chat or a topic of it, up to 20 MB, is saved there and starts a turn:
  "[The owner sent a file: documents/received/…pdf (PDF, 412 KB, sha256
  …). Read it with read_file.]" and your caption. It is never a command.
  A file you forward is someone else's and the turn is marked so.
  Members' files and files in groups are dropped and logged.
- **Mail.** mailmcp's `mail_attachment` returns an attachment as a file
  (an MCP embedded resource). harness saves any file an MCP result
  carries (up to 10 MB) in the received folder and the model sees only
  the path, type, size and SHA-256.
- Names are the sender's, made safe: letters, digits, `.`, `-` and `_`,
  at most 80 bytes, with the date and time first, never over a file, and
  never with execute permission. A known kind keeps its extension. The
  log gets a `document received` line with the path and SHA-256.

### Forms and packets

`documents` is an MCP server inside harness (like `here`): its tools are
`documents/pdf_form`, `documents/pdf_fill` and `documents/packet` to the
gate. `pdf_form` is a read; the other two ask unless a rule allows them.
A server called `documents` in mcp.ini keeps the name.

| Tool | Does |
| --- | --- |
| `pdf_form {path}` | The fields of a fillable PDF: full name, type (text, checkbox, radio, choice, signature), value, options, required, read-only, page. |
| `pdf_fill {path, values, out}` | Writes a filled copy to `out` or `documents/filled/NAME-filled.pdf`, never over a file; the original is unchanged. Says what was set, the required fields still empty, and where the owner signs. |
| `packet {name, to, subject, letter, forms, checklist, sign}` | `documents/packets/NAME/`: `00-cover.pdf` (the letter, then a checklist), the forms as `01-NAME.pdf`, … and `packet.txt` with each file's SHA-256 and the order to print. |

```
documents/pdf_fill {"path":"documents/received/2026-12-06-142233-transfer.pdf",
  "values":{"holder.name":"Ann Lee","lost":true,"delivery":"drs"}}
```

- **Values:** text for a text field or a list, `true`/`false` or a state
  for a checkbox, an option for a radio group. An unknown name, a
  read-only field, an option not offered, or text past the field's length
  is refused with the reason, and nothing is written.
- **The copy** is an incremental update: the original bytes, then the
  changed objects and a new cross-reference section. harness draws each
  text field's value in its own font where it is in WinAnsi, and sets
  `NeedAppearances` so a viewer draws the rest. The copy is read back and
  every value checked before the tool says it is done. A form made for
  both Adobe's XFA and plain PDF is filled as plain PDF and its XFA part
  dropped from the copy.
- **Refused:** a PDF with no form fields ("print it and fill it by
  hand"), an XFA-only form ("made for Adobe Reader only"), an encrypted
  file.
- **Signatures:** a signature field, and a text field whose name or
  tooltip says signature (`signat`, `sign here`, `unterschrift`, `firma`,
  `podpis`, `handtekening`), is never filled. The packet's checklist lists
  each such place (form, page, field) and each `sign` note, with a box to
  tick; medallion stamps and posting the originals are checklist items.
- **The cover** is harness's own HTML printed to PDF by the headless
  browser `browse` uses (a throwaway profile, every host lookup refused).
  Without a browser the packet keeps `00-cover.html` and says so.
