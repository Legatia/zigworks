# harness: receipts, a signed record of one action

Builds on `2026-11-19-harness-design.md` (the action log and the gate).
Started on 2026-12-03 as one build job; the brief said "You make the detail
decisions; don't ask", and the choices below are mine, each marked **Call**
with why and what it costs if wrong.

## Intent

The action log already says, for every tool call, who started the run, what
the gate decided and why, and what came back. It is hash-chained, and it
stays on the owner's machine. Nothing lets the owner hand one action to
someone else in a form that person can check.

A receipt does. `harness receipt N` copies the log lines of one call out of
the log, as they are, and signs them with a key this install made. The file
stands on its own: it holds the lines, the public key and the signature.

It needs no model call, no network and no running harness.

## Commands

```
harness receipt N [--out FILE]        # the receipt of action N, as JSON
harness receipt verify FILE [--key HEX]
harness receipt key                   # this install's public key, hex
```

`N` is a line's number in the log (`seq`, as `harness log tail` and
`harness log session RID --json` show it). Exit codes: 0 done or verified,
1 not issued or a check failed, 2 the arguments are wrong.

## Which lines make an action

A tool call leaves these lines in its run (`agent.zig`, `callTool`):

1. the run's first line, with `by` (who started it) and usually `text`
   (what was asked);
2. a `gate` line: `tool`, `decision` (`allow`, `deny`, `ask`), `why` (the
   rule's line, the grant, the owner's answer, or the default), `arg`;
3. sometimes more `gate` lines of the same tool (a fetch's redirects);
4. a `tool` line with `arg`, `is_error`, `output`, `bytes`; for the `send`
   tool a `send` line.

A refused call ends at 2. Nothing in the log ties 2 to 4 by an id, so the
receipt pairs them by position:

- Tool calls of one run are made one after another. Going back from a
  result line, the gate lines of the same run and tool since that run's
  previous `model`, `turn`, `tool` or `send` line are its candidates.
- The decision is the first candidate that says `allow` with the same
  `arg`; without one, the first that says `allow`. That line and the
  candidates after it belong to the call. Earlier candidates are other
  calls (refused ones leave no result line).
- `N` may name the result line or any gate line. A gate line that a
  result line claims by the rule above gives that call's receipt. A gate
  line no result claims gives a receipt of the decision alone.
- Lines of no run (some of harness's own fetches write `run` and `by` and
  no `rid`) pair the same way among the lines with that `run` and no `rid`.
  They have no first line; the principal is the line's own `by`.

Roles in the receipt: `start` (the run's first line), `decision`, `also`
(the further gate lines), `result`.

- **Call: pair by position and `arg`, add no id to the log.** Why: a
  receipt must work for the log every install already has, and a new field
  would change every gate and tool line. Cost if wrong: two calls of one
  tool with the same `arg` in one model reply, the first refused and the
  second allowed, are told apart only by "the first that says allow"; a
  future change that runs one run's calls in parallel breaks the pairing
  and needs the id then.
- **Call: only `gate`, `tool` and `send` lines get a receipt.** Any other
  kind is refused with the line's kind named. Why: "an action an agent
  takes" is a tool call; config and chat lines are harness's own. Cost if
  wrong: a memory write or a job's step has no receipt of its own (its tool
  call has).
- **Call: for lines of no run, the nearest allowed gate line with that
  label is the decision, however far back.** Cost if wrong: after a crash
  between a gate line and its result, a later result with the same label
  and tool could claim the old gate line. Both lines are in the receipt
  with their times.

## What the receipt holds

One JSON object, format 1:

| Field | What |
|---|---|
| `format`, `what` | `1`, `"harness receipt"` |
| `action` | `N` as asked |
| `issued` | when it was signed, UTC |
| `principal` | the run's `by` |
| `run` | `id`, `label`, `agent`, `conversation`, `parent`, `started` |
| `asked` | the first line's `text`, as the log has it |
| `tool`, `arg` | as the log has them |
| `decision`, `why`, `basis` | the gate's line; `basis` is `rule`, `grant`, `owner`, `default` or `other`, read from `why` |
| `result` | `seq`, `kind`, `is_error`, `output`, `bytes`; `null` for a refused call |
| `times` | `asked`, `decided`, `done` |
| `lines` | each line: `role`, `seq`, `hash` (its SHA-256, which the next log line carries as `prev`), `line` (the log line, byte for byte) |
| `head` | the log's last line when signed: `seq`, `hash` |
| `algorithm`, `public_key`, `signature` | `"ed25519"`, hex, hex |

- **Call: the receipt carries the log lines whole, and every other field is
  read from them.** Why: a line's hash can only be checked against the
  line itself, and a verifier that rebuilds the fields from the lines
  cannot be shown a summary that says something else. Cost if wrong: the
  receipt is larger (texts appear in the line and in the field), and a
  line shows all its fields (`dir`, `env`, the names of outside sources),
  not a chosen few.
- **Call: `basis` is read from the words of `why`** ("rule on line", "a
  grant covers it", "by the owner", "default for this tool"). Why: the
  gate logs a sentence, not a code. Cost if wrong: a reworded reason in
  `gate.zig` or `agent.zig` shows as `other`; `why` itself is always there.
- **Call: the rule's text is not in the receipt.** `why` says "rule on
  line 12"; the rules file may have changed since, and the log never held
  the line's text. Cost if wrong: the reader knows a rule allowed it and
  not what the rule said.
- **Call: the log's last line at signing (`head`) is signed too.** Why: it
  fixes how far the log had got; lines cut from the log later are found
  against it. Cost if wrong: none seen; 80 bytes.

## What is signed

The signature is Ed25519 (`std.crypto.sign.Ed25519`, no extra noise, so the
same receipt signs the same way) over these bytes, each line ended by one
`\n` (0x0a), numbers in decimal, hashes and the key in lower-case hex:

```
harness receipt 1
action N
issued 2026-12-03T10:00:00Z
head SEQ HASH
key PUBLIC_KEY
line ROLE LOG_LINE          (once per line, in the order of `lines`)
```

`LOG_LINE` is the log's line without its line end. A log line is one JSON
object and holds no raw line break, so the form reads back one way only.

- **Call: sign a small text form, not the JSON file.** Why: signing JSON
  needs one agreed byte form of JSON; this needs none, and the fields
  outside it are rebuilt from the lines and compared. A receipt that was
  re-indented or had its keys reordered still verifies. Cost if wrong: a
  verifier in another language must build these bytes; it is six kinds of
  line.

## The key

`state/receipt-key` in the data folder: the 32-byte Ed25519 seed as 64 hex
characters and a line end. Made the first time `harness receipt N` or
`harness receipt key` needs it, as `log.zig` makes `state/log-key`: created
only if absent, so two processes can't each make one, and readable by the
owner only (mode 0600). On Windows the file also gets an access list of its
own with one entry, the user (`util.ownerOnly`, as `writeReplaceOwnerOnly`
gives `desk-token`).

- **Call: one key per install, with no rotation and no passphrase.** Why:
  the receipt says "this install's log had these lines"; whoever can read
  the data folder can already write the log. Cost if wrong: a copied data
  folder signs as the same install, and a lost key means older receipts can
  only be checked against a public key someone kept.
- **Call: `verify` never makes a key.** It only reads one.
- **Call: the Windows access list goes beyond what `useKey` does.** Why:
  `log-key` only hides guessable texts; this key signs. Cost if wrong: on a
  volume that keeps access lists and refuses this one, no key is made and
  the command says so.

## Issuing

`issue` reads the log file twice, line by line: once to check the chain
from the first line and find line `N` and the last line, once to collect
the call's lines up to that last line.

- **Call: no receipt from a log whose chain is broken.** Why: the receipt
  would sign lines the install itself can't vouch for. Cost if wrong: one
  damaged old line stops receipts for every later action until the owner
  deals with it; `harness log verify` names the line.
- **Call: it reads the file, not the running harness.** It takes no lock
  and works while `harness run` runs. A last line still being written (no
  line end yet) is left out.
- **Call: stdout, or `--out FILE`.** Why `--out`: a shell that re-encodes
  redirected output (older PowerShell) would break the file.

## Verifying

`harness receipt verify FILE [--key HEX]` prints one line per check and
exits 1 when one fails:

1. **Signature**, with the key given, else the key in the file. The line
   says which. With the file's own key it says: this shows the receipt is
   unchanged since that key signed it, not whose key it is. With `--key`,
   a file that names another key fails.
2. **Fields**: the receipt rebuilt from its lines equals the file (compared
   as JSON, so spacing and key order don't matter).
3. **Lines**: each line's hash is its own, lines are in order, and lines
   next to each other in the log chain (`prev`).
4. **Log**: when the data folder here has a receipt key and it is the
   receipt's, the log here must have the same bytes at each line's number
   and at `head`, in an intact chain. Otherwise it says the log was not
   checked and why.

- **Call: "this install" means the key matches.** Why: no other mark ties
  a receipt to a data folder. Cost if wrong: a restored data folder with
  another key reports "not checked" where the owner expected a check.
- **Call: a receipt of this install whose lines are not in the log fails.**
  The log was cut or replaced since, or the receipt was made from another
  copy of the folder.

## What a receipt proves, and what not

It proves that the holder of the key signed these log lines, in this order,
with the log at `head`. Checked on the issuing install, it also proves the
lines are still in that log.

It does not prove that the lines are true. Harness wrote them; someone who
can write the data folder can write a log and sign it. It does not prove
the tool did what its output says, and `output` is cut at 2 KB as in the
log. It proves whose key signed only when the reader got the public key
from the issuer some other way.

## Private conversations and secrets

The receipt's only inputs are the log file and the key. A private
conversation's lines hold labels (`tool`, `decision`, `why`, `by`, `run`,
`conversation`) and, for every other text, its size and keyed hash; the
receipt holds the same and nothing else. A secret masked in the log as
`[secret:NAME]` is masked in the receipt, since it is the same line.

- **Call: no second masking pass with today's secrets on the command
  line.** Why: masking after signing breaks the signature, and before
  signing it would make the line differ from the log. Cost if wrong: a
  value stored as a secret after the line was written is in the log in
  clear, and so in the receipt. The chat command refuses in that case
  (below).
- **Call: the keyed hash goes into the receipt as it is.** It can't be
  tested against a guess without `state/log-key`. Cost if wrong: two
  receipts show that two private texts were the same.

## In chat: `/receipt [N]`

The owner's command. `/receipt N` is the call line N belongs to. `/receipt`
alone is the last `tool` line of the last run that reported to this
conversation (as `/session` picks its run), because chat shows no line
numbers. It answers with the receipt as text when:

- the action's run reported to the conversation the command was sent in
  (a line of no conversation: only in `main`);
- the text fits one message (4096 bytes), since a split message can't be
  put back together byte for byte;
- today's secrets mask nothing in it.

Otherwise it says why and names `harness receipt N --out FILE`.

- **Call: only in the action's own conversation.** Why: a receipt sent to
  a group would show another conversation's lines to its readers. Cost if
  wrong: the owner must go to the right conversation or the command line.
- **Call: text, not a file attachment.** Sending files from a command has
  no path today. Cost if wrong: calls with long output have no receipt in
  chat.

## Not in this piece

Rotation of the key; a countersignature or timestamp by anyone else; a
receipt for a whole run; the rule's or grant's text; a page on the desk; a
verifier outside harness; receipts for lines of an archived log.

## Tests

Unit tests in `receipt.zig`, written first, each with a log written by
`log.zig` in a temporary folder: a receipt of an allowed call has the
start, decision and result lines and verifies; the same call asked by its
gate line gives the same lines; a refused call has no result; a refused
call before an allowed one of the same tool is not claimed by it; a
redirect's gate line is `also`; a changed field, a changed line and a
changed signature each fail; `--key` with the right key passes and with
another fails; a receipt of another install says its log was not checked;
on its own install it finds its lines, and fails once the log is cut; a
private conversation's receipt holds no text and a masked secret stays
masked; the key file is made once, 0600, and read back; a broken chain
issues nothing; a kind that is no call is refused. A test in `core.zig`
for `/receipt` and `/receipt N`: the text sent verifies against the log,
another conversation gets a refusal, a private conversation's shows sizes
only, a value stored as a secret since is not sent, and a receipt over one
message is not sent. The smoke script issues a receipt from the run's real
log, verifies it, verifies it with the key, and fails a changed copy.
