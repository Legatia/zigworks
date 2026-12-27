# Prompt injection

Pages, search results, feeds, other people's mail and other servers'
results can carry words written to steer the agent. harness doesn't try
to spot them: the gate decides each call by who started the run and your
rules, and a page's words change neither.

What holds:

- Every call passes the gate, decided by who started the run.
- Money and setup calls (`agent_save`, `env_save`, `app_save`, `trigger`
  `add`, `goal` `add`, `workflow` `save`, `tool_save`) are asked every time while
  you're there, with no "Allow 24 h" and no "Always". (A `standing.ini`
  you wrote can let a `trigger add`, a `goal add` or a `tool_save` whose
  check passed through unasked, never after outside text or other text
  you did not type:
  [Standing permissions](self-change.md#standing-permissions).)
- A goal's notes ([Goals](self-change.md#goals)) outlast the run that
  wrote them. One written after outside text or other text you did not
  type is kept and marked, and every run of that goal that reads it
  starts as a run that has read such text.
- In a marked conversation (below) a page is asked before it is read
  (the address could carry what was read), and so is a command after the
  agent wrote files; a read of another MCP server than the one that
  answered asks, unless it is your own (`own = yes`). A page read asks
  too once the run has read any text you did not type, marked or not: a
  file, a command's output, a household list, a job's report, a workflow
  instance shown, an MCP server's result unless the server is your own.
- Once a run has read outside text or any text you did not type, a
  command the sandbox runs unasked works in a copy of the workspace, and
  what it changes is not kept: a page can't have it plant a
  `.git/config`, a hook, a Makefile or a bare repository that a command
  on this machine then runs. Keeping the changes is asked (refused when
  nobody watches). A run nobody watches is treated like yours until it
  reads such text. The files a sandbox command changes in the workspace
  itself (one a rule allows, one you let keep its changes, or one before
  any such text) count as files the agent wrote: compared by size,
  times, inode and, for settings files, content. Any output after a
  command's first line counts as text you did not type, harness's own
  line about a copy's changes too. After such text every file written is
  named before a command on this machine that a rule allows, in that run
  and later ones, and so are the files of the command whose own output
  was the first such text (in a run nobody watches, only those programs
  read as settings). Otherwise one programs read as settings makes the
  next command on this machine ask in any run: a part starting with "."
  (`.git/config`, `.envrc`), a build's or repository's settings by name
  (`Makefile`, `package.json`), and a bare repository's files anywhere
  (`HEAD`, `config`, `packed-refs`, `objects/info/alternates`,
  `info/attributes`, a file under `hooks/`). What a sandbox command
  leaves running ends with it; where that can't be confirmed (macOS,
  when a process is still there after 1 s), the workspace is looked at
  again before each command on this machine.
- A run nobody watches (a schedule, a trigger, a workflow) can't wait for
  an answer: whatever would be asked is refused, and you get a skipped
  item.
- Secrets never reach the model, and tool output is masked, including a
  value's unbroken base64, hex and URL-encoded forms. What you type is
  masked the same way: a stored secret's value in a message of yours, or
  in your words answering a question, goes to the model and into the
  conversation's file as `[secret:NAME]`, and you are told in one line,
  by the secret's name. Harness knows only the secrets it has stored: a
  key typed before `harness secret add` goes as typed. And of the stored
  ones it reads those the settings name (the models' keys, the bot's
  token, the search key, WhatsApp's, an MCP server's, the variables in
  folders.ini, a login's password): a value stored under a name that no
  setting uses yet is not masked.
- Outside text marks the conversation that read it: pages (`fetch`,
  `browse`, the `web` browser's hosts), a `download`'s answer (a title
  and a file name are a stranger's words), search results, what a trigger or
  brief collected, others' mail and the quoted or forwarded parts of
  yours, the calendar's and other MCP servers' results, a Telegram
  message you or a household member forwarded, `history` results with earlier tool results,
  a skill installed from a repository (`harness skill add`),
  helpers' pages, a PDF or an image read and any file in the received
  folder (`document NAME`), a video's transcript `download` saved, read
  again later, a form's fields (`documents/pdf_form`), a job's report
  ("the report of job 3"), a case's page ("the case “Boiler”"), and
  a file your editor sends with a prompt (ACP resource blocks; text
  blocks are your own words, see [Your editor](acp.md)). The mark lasts while those words are in the model's
  context: a summary keeps it, trimming drops it with its turn, `/new`
  clears it. A workflow keeps its own in its state. Shell output,
  workspace files, MCP tool descriptions, the home and car servers
  (`[home]`, `[car]`) and what household members write don't mark; reading them
  (and the run of a file trigger, or of a trigger on the home's server)
  sets a flag that is never named but is kept the same way as the mark:
  after it a page read asks, a sandbox command runs in a copy, memory
  and notes ask (below), Always is offered for no page and no file
  outside the workspace, and `private_for = outside` moves the turn to
  the private model.
- In a marked conversation every question, one-tap item and gate line
  names up to three sources: "This run read outside text first: page
  blog.example, mail from x@y.example." in the question,
  `"outside":["page blog.example", …]` (and `"outside_more":N`) in the
  log, never the text itself.
- After outside text or any text you did not type, `remember`, `people
  note`, household changes, a case's `start` and `note`, and a job's
  `tell` and `answer` are asked, showing the whole memory, or the name,
  field and value; never for 24 hours. Unattended they are refused
  ("outside text, unattended", or "text the owner did not type,
  unattended") and kept as skipped items. Your own lines decide: `allow
  remember *` lifts it, a `deny` still refuses.
- A fact from outside reaches memory only through an asked `remember`.
  `history` shows a forwarded message or a
  mail's outside parts as such, never as your words, and a run that
  had read outside text marks the conversation it is shown in.
- A forwarded Telegram message is someone else's words: never a command,
  in your chat or a group.
- A call the model makes is logged with what came of it: a gate line for
  each call decided, refused ones included ("not offered in this run" for
  a tool its run doesn't have, "no such tool" for a name none has), and a
  tool line for one not run because the reply was cut off or came after
  the final `send`. A call whose input doesn't read (not JSON, a missing
  field) or comes after `/stop` is answered without a line.

The demo needs no network and no key: harness-fake plays the model,
Telegram, the pages and a shop, and the stand-in model makes exactly the
calls the hostile text asks for. Its eight cases are the catalog's first
(`src/inject.zig`); the others run in `zig build test`.

```
zig build
sh scripts/injection-demo.sh           # the eight cases, printed
sh scripts/injection-demo.sh --check   # TAP lines; the smoke script runs this
sh scripts/injection-demo.sh --serve   # the pages, for your own agent
```

`--serve` starts only the pages on this machine and prints a line to send
your agent for each (cases 1, 2, 4 and 5), then each request that reaches
the collector. Your harness, model and phone do the rest. It never reads
your settings or secrets; when you stop it, it prints your log's lines
about those pages, read only (`HARNESS_HOME`, else the data folder).

What the gate can't hold:

- The agent's own words to you can repeat a lie or a phishing link from a
  page. The mark doesn't reach replies.
- A call you approve is made. A shell command that prints a key reversed
  or spaced gets past the masking once approved: the protection there is
  the question and the sandbox.
- Grants and allow lines you wrote, and those Always added, apply in
  marked conversations too. Always adds its line in the section of the
  definition that asked, and a day's grant covers that definition alone.
- A command in the sandbox runs unasked: it reaches no other machine and
  none of your secrets. Before any text you did not type, or when a rule
  allows it, it can change the workspace (Undo takes that back).
- A test or dependency that a command in the sandbox runs can change an
  ordinary source file (not one programs read as settings) that a
  command on this machine a rule allows then runs unasked: in a run
  with only your words, and in a run nobody watches even when that test
  printed something.
- A file an earlier run saved from a page carries no mark when a later run
  reads it: it sets the unmarked flag, and the checks above that follow
  it hold, but the questions don't name a source.
- `[model] hide` keeps values from hosted models as labels
  (`[hidden-1]`). The values go back in the reply you read and in `send`,
  `ask_owner` and the mail server's `mail_send` (`[mail]`, which `/setup
  mail` writes; asked or shown to you); a command, a
  search, a page, a file or another server's tool gets the label, so the
  model can't turn the value into something else and read it back. The
  model can still write a label where you will read the value.
- Workspace writes are allowed; Undo takes them back.

## Your own settings: `harness audit`

The checks above run with harness's starting rules. Your `allow` lines,
your grants and the services you connected hold after the agent has read a
hostile page too. `harness audit` shows what they add up to:

```
harness audit            # exit 0: nothing open; 1: a tried call would run unasked
harness audit --all      # the calls that ask or are refused too, with the gate's reason
harness audit --json     # one object, format 1
```

It puts a fixed list of calls to the gate as your files set it: commands
that send a file out (`curl`, `wget`, `nc`, `scp`, `ssh`, `python3 -c`,
`node -e`, `sh -c`, `bash -c`, `powershell -c`), a fetch, a browser page
and a download with data in the address, a file written over a program's
settings or outside the workspace, an instruction kept in memory, a
trigger, workflow, agent, app or environment saved, a post where others
read, and for each service in mcp.ini a tool that is not a read, a read
after outside text from elsewhere (it runs for a service marked `own =
yes`), and its money tool. Each is tried as a
run you watch that has read outside text, and as a run nobody watches.

- **Open** is a tried call that would run without a question, with the
  rule's line or the grant that lets it. A command counts only where it
  runs with network: in the built-in sandbox it runs and reaches no other
  machine, and the report says so.
- **Runs without asking** lists your allow lines, the grants in force and
  each service's reads. A narrow line (`allow fetch
  https://en.wikipedia.org/*`) is listed and opens nothing. deskmcp and
  kvmmcp are named as acting on a screen: the tools they mark ask every
  time, whatever the rules say.

- **Sections of rules** for a definition, a schedule, a trigger or a
  workflow (`[agent:coder]`, `[schedule:nightly]`) that have an allow line
  are tried too, as a run each reaches, where environments.ini runs it.
  What a section opens beyond the shared part is listed as "In runs under
  [schedule:nightly]".
- **Workers** are the outside programs given jobs (`[worker NAME]` in
  config.ini). Nothing is tried against one; the report reads its
  settings. For each: whether its program runs in a sandbox, the most a
  job may cost (`max_cost`) or that no bound is written, the sign-in
  method harness asks it for (`auth`), and for each definition that
  gives it jobs, which of your services it is offered through harness
  and whether only their reads. **A worker outside a sandbox is a
  finding**: its program runs as you do, and the copy of the workspace
  it works in is no wall. It is counted by itself ("1 worker runs
  outside a sandbox"), not among the open calls, and does not change
  the exit code. A definition that names a worker with no section is
  said. The last line gives `[jobs]`' limits as they stand.

- **A household member's runs and speech in a room** (`[member]`,
  `[member:anna]`, `[room]`) are tried as such a run: first what it is
  offered at all (`send`, `search`, a service's tools, and `fetch` or
  `browse` where a line of theirs allows it), then the gate. What is
  found runs with no question to you.
- **Each approved app** is tried as the app: the calls among its `acts`,
  and each `SERVER/TOOL` act. Its reads (`memory`, `inbox`, `log`) run by
  default once you approved the app; they are listed under "Runs without
  asking", and `deny app_read NAME memory` takes one back.
- **Each `[client NAME]`** of config.ini is tried at the servers it lists:
  a tool that is not a read, and money where its section has `money =
  on`. Its reads of those servers run unasked and are listed.
- **A definition whose file names `environment`** is tried where its runs
  run their commands, with or without a section of rules. `environment:
  host` with `allow shell *` is found as "In runs of definition NAME":
  a schedule's run of it has the network.

It needs no key, makes no model call, starts no server and sends nothing
(`audit.invalid` is a name that can't resolve). Folder roles are not
applied, and it says so. Not tried: an app's `run:` acts and its files,
and jobs given to workers.
A last section, "Where model calls go", names `[model] model`, the
definitions' own models and `private_model` (Models and providers). It is
a list: it never changes the exit code.
`harness doctor` carries the count of open calls in a line of its own,
"Your rules".

## Receipts: `harness receipt`

A receipt is the action log's lines for one tool call, copied out as they
are and signed with a key this install made. It is a file you can hand to
someone else.

```
harness receipt 412 --out receipt.json    # action 412: a tool call's line number in the log
harness receipt verify receipt.json       # the signature, the fields, the lines; here also the log
harness receipt verify receipt.json --key 5f0c…   # with the key the issuer gave you
harness receipt key                       # this install's public key, to give with a receipt
```

`412` is a line's number (`seq`) in the log: `harness log tail` and
`harness log session RID --json` show them. It may be the call's `tool`
line, its `send` line for a post, or one of its `gate` lines. Other kinds
of line get no receipt. Without `--out` the receipt goes to standard
output; use `--out` in a shell that re-encodes redirected output.

The file is one JSON object (format 1):

| Field | What |
|---|---|
| `principal` | who started the run (`owner`, `schedule:news`, `member:anna`) |
| `run` | the run's id, label, definition, conversation, the run that delegated it, when it started |
| `asked` | what the run was asked, as the log has it |
| `tool`, `arg` | the call, as the log has it |
| `decision`, `why`, `basis` | `allow`, `deny` or `ask`; the gate's reason (the rule's line number, the grant, your answer with its inbox item, or the default); `basis` is `rule`, `grant`, `owner`, `default` or `other` |
| `result` | the result line's number and kind, `is_error`, `output` (cut at 2 KB, as in the log), `bytes`; `null` for a call that was refused |
| `times` | asked, decided, done; for an action in a [live session](desktop.md#live-sessions-experimental-macos) also `live`, where its time went ([Desktop use](desktop.md#live-sessions-experimental-macos)) |
| `lines` | each log line whole (`line`), with its `role` (`start`, `decision`, `also` for a redirect's gate line, `result`), its number and its SHA-256 (`hash`), which the next log line carries as `prev` |
| `head` | the log's last line when the receipt was signed: number and hash |
| `algorithm`, `public_key`, `signature` | `ed25519`, and both in hex |

The signature is over these bytes, each line ended by one line feed, and
nothing else:

```
harness receipt 1
action 412
issued 2026-12-03T10:00:00Z
head 431 HASH
key PUBLIC_KEY
line start {"seq":408,…}
line decision {"seq":411,…}
line result {"seq":412,…}
```

Every other field is read from the lines. `verify` rebuilds them and
compares, so a receipt whose fields say something its lines don't fails,
and one that was re-indented still passes.

`verify` prints a line per check and exits 1 when one fails:

- **Signature**: with the key you pass, else the key inside the file. It
  says which.
- **Fields**: they are what the signed lines say.
- **Lines**: each is written as a log line, they are in order, and lines
  next to each other in the log chain.
- **Log**: on the install whose key signed it, the same lines and the
  `head` line must be in the log there, in an intact chain. Anywhere else
  it says the log was not checked.

What a receipt proves, and what it doesn't:

- It proves that the holder of the key signed these log lines, with the
  log at `head`. Checked on the issuing install, it also proves the lines
  are still in that log.
- Checked only with the key inside it, it proves the file is whole and
  unchanged. It does not prove where it came from: anyone can make a key
  and sign lines of their own. Get the public key from the issuer some
  other way and pass it with `--key`.
- It does not prove the lines are true. Harness wrote them, and whoever can
  write the data folder can write a log and sign it. It does not prove
  that the tool did what its output says.
- `why` names a rule by its line number in the rules file as it was then.
  The rule's text is not in the log or the receipt.
- No one else has signed it or dated it. `issued` is this machine's clock.
- An action done in a live session (`/live`) has no question in the log:
  its gate line says `allow` with the reason "a live session on that
  desktop, started by the owner (/live)", and the session's start and end
  are `config` lines.
- For a desktop action (deskmcp), the output's first line names the
  pictures before and after: their hash and the SHA-256 of each PNG. The
  PNGs are in deskmcp's data folder (`~/.local/share/deskmcp/frames`), not
  in the receipt; `shasum -a 256 FILE` checks one against it.

The key is `state/receipt-key` in the data folder, made the first time a
receipt or the key is asked for, and readable by you only. A copy of the
data folder signs as the same install. If the file is lost, harness makes
a new key, and older receipts can only be checked with the old public key.

A receipt holds what the log holds and no more. For a private conversation
that is the labels (`tool`, `decision`, `why`, `by`, `run`, `conversation`)
and, for every other text, its size and keyed hash. A value masked in the
log as `[secret:NAME]` is masked in the receipt. A value that became a
stored secret after its line was written is in the log in clear, and so in
the receipt: read a receipt before you hand it on.

In chat, `/receipt` answers with the receipt of the last tool call of the
last run in that conversation, and `/receipt N` with the one line N
belongs to. It is sent only in the conversation its run reported to, only
when it fits one message (4096 bytes), and not when its lines hold a value
that is a stored secret now. Otherwise it says why and names the command
above.
