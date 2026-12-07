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
  changed it, the model gets the masked text and never the file.
- **Outside text.** A PDF or an image read marks the conversation
  `document NAME`, and so does any file read from the received folder
  (see Prompt injection).

```ini
[documents]
dir = documents            ; a folder in the workspace
max_mb = 10                ; per PDF shown to the model, 1 to 20 (images: 5 MB, the API's limit)
turn_mb = 20               ; files shown in one turn, 1 to 24
; pdftotext = /opt/homebrew/bin/pdftotext
```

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
