# harness: documents that come in, and forms that go out

Builds on the fintech spec's Part E (`2026-11-25-harness-fintech-design.md`,
"documents") and closes three rows of "What harness lacks" in
`harness/research/helpers-and-transfer-agents.md`: reading documents that
come in, filling an institution's PDF form with a printable packet, and
part of the owner's own tasks (where to sign). Started on 2026-12-06 as one
build job; the brief said to decide without asking, and every choice made
here is marked **Call**: what, why, and what it costs if wrong.

## Intent

A helper that carries a case with a transfer agent, a bank or an insurer
works on paper: the institution's forms and letters, and the owner's scans
and photos. Today harness reads text files only, a photo sent in Telegram is
dropped, a mail's attachments are listed and never read, and nothing fills
a third party's PDF form.

After this build:

1. `read_file` on a PDF or an image hands it to the model as the
   provider's own document or image content, within limits, with a text
   fallback; every such read marks the conversation as having read outside
   text, named by file.
2. A photo or file the owner sends in Telegram, and a mail's attachment
   fetched through mailmcp, is saved in the workspace with its SHA-256
   recorded, and is never run.
3. A harness-own MCP server, `documents`, lists a fillable PDF's fields,
   fills a copy, and makes a printable packet: the filled forms, a cover
   letter and a checklist.
4. The owner signs. No tool draws, types or inserts a signature; the
   checklist says where the owner signs.

## 1. Reading

`read_file PATH` looks at the file's first bytes, not its name:

- `%PDF-`: a PDF.
- PNG, JPEG, GIF or WebP signatures: an image.
- Anything else: text, as before (1 MiB, masked, cut to the tool output
  limit).

For a PDF or an image the tool result is a short text line plus the file as
media:

```
document scan.pdf: PDF, 3 pages, 412 KB, sha256 3f2a…
```

The text line is what the log keeps; the bytes never reach the log.

### How each format gets it

| Provider format | Image | PDF |
| --- | --- | --- |
| Anthropic Messages | `image` block inside the `tool_result` content | `document` block inside the `tool_result` content |
| OpenAI Chat Completions | a user message after the tool messages with `image_url` data URLs | text fallback; a `file` part with `files = images, pdf` |
| Gemini (speech only) | not sent | not sent |

A tool message in Chat Completions carries text only, so the image goes in
the user message that follows the tool results, one line saying which call
it belongs to.

- **Call: `[provider NAME] files = images, pdf | images | pdf | none`,
  default by format (Anthropic: images and PDFs; OpenAI: images).** Why:
  the brief's table, and local OpenAI-format servers often take neither;
  a section can say so. Cost if wrong: a local model without vision gets a
  400 on the first image until its section says `files = none`; the turn
  says the request was refused, as any 400.
- **Call: a document is sent within its own turn only.** In later turns its
  tool result carries the text line and, for a PDF, the extracted text;
  the agent reads the file again when it needs to see it. Why: a 10 MB PDF
  sent with every later message would cost its tokens every time and the
  conversation's size limit is in bytes of text; harness already sends the
  model's thinking within its own turn only. Cost if wrong: the model can't
  look at a page again without a second `read_file`, and the prompt cache
  misses once at the turn after.
- **Call: limits in `[documents]`: `max_mb = 10` per PDF (1 to 20), images
  at most 5 MB (the Anthropic API's own limit), `turn_mb = 20` of media in
  one turn (1 to 24).** Past one of them the tool result is the text
  fallback with the reason. Why: Anthropic takes 32 MB per request and
  base64 adds a third. Cost if wrong: a large scan is read as text only;
  the owner can raise `max_mb`.
- **Call: the text fallback is extracted in Zig; `pdftotext` is used only
  when `[documents] pdftotext` names it.** The Zig reader takes the pages'
  text from simple PDFs (literal and hex strings, standard encodings,
  ToUnicode maps, Flate streams, object and xref streams) and adds the
  form's filled-in values. Why: Part E wanted `pdftotext` in the sandbox,
  and running a parser of hostile files on the host without one is what
  the sandbox is for; no new C dependency. Cost if wrong: a PDF with
  unusual fonts gives little or no text where the model takes no PDFs; the
  fallback says "no text could be taken from it", and the owner can name
  `pdftotext`. This differs from Part E: there, `pdftotext` was the
  default.
- **Call: the fallback says what is missing**: "pictures in it were not
  read" for a PDF, "this model takes no images" for an image. Part E asked
  for the first.
- **Call: a PDF whose text holds a stored secret is not sent as a PDF.**
  The extracted text is masked like any tool output; when masking changed
  it, the model gets the masked text and the reason, never the file. Why:
  harness's rule is that secrets never reach the model, and the file's
  bytes can't be masked. Cost if wrong: a statement that happens to hold a
  stored value is read as text only. An image can't be checked this way;
  Limits says so.
- **Call: when the router hides values (`[route]`), a document goes as
  its text fallback with the values hidden.** Same reason.
- **Call: an encrypted PDF is still sent to the model as a PDF when the
  format takes PDFs**; its text fallback is "encrypted: no text taken".
  Why: providers decrypt the common no-password case themselves; harness
  doesn't implement RC4 or AES. Cost if wrong: a password-protected file is
  refused by the provider with a 400 and the turn says so.

### Outside text

- **Call: every PDF or image read marks the conversation `document NAME`**
  (the file's base name), and so does any file read from the received
  folder (below), text included. Part E: "A document is outside text."
  Other workspace files still don't mark. Cost if wrong: the owner's own
  scan of their own letter makes `remember` ask for the rest of that
  context, as a page would.
- The `documents` server's `pdf_form` marks `document NAME` too: a form's
  field names, tooltips and values are the institution's words.

## 2. Getting documents in

Files land in `[documents] dir` (default `documents`, a folder in the
workspace):

```
documents/received/2026-12-06-142233-scan.pdf
documents/received/received.jsonl     one line per file
documents/filled/…                    pdf_fill's copies
documents/packets/NAME/…              packets
```

`received.jsonl` holds `{"at":…,"from":"telegram"|"mcp SERVER/TOOL",
"path":…,"name":…,"type":…,"bytes":…,"sha256":…}`; the log gets a
`document received` line with the same fields.

- **Call: the saved name is `DATE-TIME-NAME`, NAME made of letters,
  digits, `.`, `-` and `_` from the sender's name (others become `_`, at
  most 80 bytes), never overwriting (`-2`, `-3`).** Files are written
  without any execute permission. Why: the sender's file name is outside
  text and must not reach past the folder or replace a file. Cost if
  wrong: odd names are less readable.
- Nothing harness does runs a received file. A `shell` command could, and
  the gate decides it as any command.

### Telegram

A photo or a file (`document`) in the owner's private chat or a topic of it
is fetched (at most 20 MB, Telegram's own cap for bots), saved, and starts a
turn whose message is:

```
[The owner sent a file: documents/received/2026-12-06-142233-scan.pdf (PDF, 412 KB, sha256 3f2a…). Read it with read_file.]
CAPTION
```

- **Call: a file message is never a command, and its caption is the
  owner's text.** A forwarded file is someone else's: the turn is marked
  forwarded, as a forwarded text message is.
- **Call: the largest photo size Telegram offers is taken.**
- **Call: the file is fetched on the polling thread.** Why: it is one
  call of at most 20 MB, and a worker for it would need a new queue item
  kind in `core.zig`, which other builds change at the same time. Cost if
  wrong: a large file holds other messages for the seconds it takes.
- A member's file, and files in groups, are dropped and logged; members'
  voice notes are treated the same way today.

### Mail

- **Call: mailmcp gets one read-only tool, `mail_attachment {mailbox, uid,
  index, folder}`, that returns the attachment as an MCP embedded resource
  (`blob`, base64) at most 10 MB; harness saves any blob an MCP result
  carries into the received folder** and the model sees only the saved
  path, type, size and SHA-256. Why: harness owns the workspace and its
  names, mailmcp doesn't know where it is; the same path serves any MCP
  server that returns a file. Cost if wrong: a server that returns a large
  blob writes a file in the workspace without a question (the call itself
  was decided by the gate).
- `index` is the attachment's place in `mail_read`'s list, from 1.

## 3. Forms

The `documents` server is inside harness (no process), like `here`. Its
tools are MCP tools to the gate (`documents/pdf_form`, …): asked unless a
rule or grant allows them; `pdf_form` is a read.

| Tool | Does |
| --- | --- |
| `pdf_form {path}` | The fields of a fillable PDF: full name, type (text, checkbox, radio, choice, signature), current value, options, required, read-only, page. |
| `pdf_fill {path, values, out}` | Writes a filled copy; returns its path, SHA-256, what was set, the required fields still empty and where the owner signs. |
| `packet {name, to, letter, forms, checklist, sign}` | A folder with the cover letter and checklist as PDF and the forms, in order, with a list of SHA-256s. |

- **Call: the server is always there, with no switch; a server named
  `documents` in mcp.ini keeps the name.** Why: its tools ask before they
  write, and a switch would be one more step before a form can be filled.
  Cost if wrong: three more tools in every run's list (`pdf_form`'s
  description says what the others need); tests that count mcp.ini's
  servers count around it.
- **Call: `pdf_fill` reads the form again in the same call rather than
  trusting the model's copy of `pdf_form`'s list.** Cost: none known.

### Reading the form

- Pure Zig (`pdf.zig`): the xref table or xref streams with their `/Prev`
  chain, object streams, Flate with PNG predictors; a file whose xref
  doesn't read is scanned for its objects.
- **Call: refused with the reason:** no `/AcroForm` or no fields ("not a
  fillable form: print it and fill it by hand, or ask the institution for
  a fillable one"); an XFA-only form ("made for Adobe Reader only"); an
  encrypted file ("encrypted; harness does not change encrypted files").
- **Call: a hybrid form (XFA and AcroForm) is filled through its AcroForm
  and the copy's `/XFA` entry removed**, as pdftk's `drop_xfa` does. Why:
  Adobe Reader otherwise shows the XFA data and ignores the values. Cost if
  wrong: a form whose scripts compute totals loses them in the copy.

### Writing the copy

- **Call: an incremental update.** The original bytes come first,
  unchanged; then the changed field and widget objects, new appearance
  streams, the AcroForm with `/NeedAppearances true`, and a new xref
  section (a table after a table, an xref stream after a stream) with
  `/Prev`. Why: the smallest change, and any signature already in the file
  stays valid. Cost if wrong: none known; the file grows by the update.
- **Call: appearances are generated for text and choice fields whose value
  fits WinAnsi and whose `/DA` font is in `/DR`** (left, centred or right,
  multiline wrapped, comb cells); otherwise `/NeedAppearances` asks the
  viewer to draw them. Checkboxes and radio buttons get `/V` and `/AS`
  set to the existing on state. Why: Chrome, Preview and printers don't
  all honour `NeedAppearances`; a font of our own would have to be
  embedded. Cost if wrong: a value in Greek or Chinese shows only in a
  viewer that draws appearances.
- **Call: the original is never written; the copy goes to `out` (in the
  workspace) or `documents/filled/NAME-filled.pdf`, never over an existing
  file.**
- Values: a string for a text or choice field; `true`, `false` or a state
  name for a checkbox; an option for a radio group or a list. An unknown
  name, a read-only field, an option not offered, or text past `MaxLen` is
  refused with the reason and nothing is written.
- **Call: the copy is read back and every value checked before the tool
  says it's done**; a mismatch removes the copy.

### The packet

- **Call: a folder, not one merged PDF.** `documents/packets/NAME/` holds
  `00-cover.pdf` (letter and checklist), the filled forms as
  `01-NAME.pdf`, … and `packet.txt` (each file's SHA-256 and the order to
  print). Why: merging page trees would have to merge AcroForms too, and
  the forms must stay fillable for the institution. Cost if wrong: the
  owner prints three files instead of one.
- **Call: the cover is harness's own HTML printed by Chrome**
  (`--print-to-pdf`, the same headless browser `browse` uses, a throwaway
  profile, every host lookup refused). The code had no print path before
  (Part E's was designed, not built). Without a browser the packet keeps
  `00-cover.html` and says it was not printed. Cost if wrong: none known.

## 4. Signatures stay the owner's

- No tool takes an image, and none writes a signature field.
- **Call: `pdf_fill` refuses a signature field (`/FT /Sig`) and a text
  field whose name or tooltip says signature** (`signat`, `sign here`,
  `unterschrift`, `firma`, `podpis`, `handtekening`). Why: typing the
  owner's name into such a field signs for them. Cost if wrong: a field
  called "signatory's title" must be filled by hand.
- The checklist lists every signature place it found (form, page, field)
  and each `sign` note the agent gives ("page 2, Signature of holder"),
  with a box to tick. Medallion stamps and posting the originals are
  checklist items the agent writes.

## Limits

- Images are sent as they are: a photo of a secret can't be masked.
- The Zig text reader skips fonts without a usable encoding and text drawn
  as pictures; no OCR.
- Forms with JavaScript calculations, barcodes drawn from field values, or
  rich text (`/RV`) are filled as plain values.
- An encrypted PDF can't be filled.
- A document's bytes stay in memory with its turn until the conversation
  trims that turn.

## Not built

A merged one-file packet; drawing appearances in fonts outside WinAnsi;
decrypting PDFs; OCR; files from the desk or the terminal; files from
household members; sending a packet by post.
