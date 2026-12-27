# The data folder

Everything for one instance is in one folder (`--home DIR`,
`HARNESS_HOME`, or `$XDG_DATA_HOME/harness`, by default
`~/.local/share/harness`; `%LOCALAPPDATA%\harness` on Windows). Copy it to
move the instance. On macOS and Windows the secrets are in the system's
key store under a name kept in `state/store-id`: `harness` for the
default folder and for a folder an earlier harness used, a name of its
own for a folder made since. So a copy keeps them, and each folder made
apart has its own. A copy you run as a second instance shares them; to
give it secrets of its own, make its folder with `harness init --home
DIR`, copy everything but `state/store-id` into it, and add its secrets
there. On Linux they are in `secrets/`, files only you can read, so a
copy carries them. With `HARNESS_STORE=DIR` they are files in DIR.

| Path | What |
|---|---|
| `config.ini` | models and providers, search, Telegram, limits, memory switches, the inbox, triggers, Home Assistant's voice agent |
| `rules` | gate rules; `rules.migrated`: the file as it was before the comments of rules learned from your answers stopped naming `/learned rm` |
| `triggers.ini` | what runs by itself: schedules, briefs, feeds, searches, pages, folders, MCP sources (see Triggers) |
| `tasks/` | a schedule's instructions in a file of their own (`do_file = NAME.md`); writable by you alone, like `workflows/` |
| `workflows/` | workflows, one file each (`NAME.wf`, see Workflows) |
| `mcp.ini` | MCP servers (optional) |
| `folders.ini` | roles on workspace folders: who may read, write and start commands there, their variables, snapshots (see Folders) |
| `environments.ini` | where commands can run: sandboxes on this machine, remote machines (see Environments) |
| `goals.ini` | optional: what you want reached over days, a section a goal; harness runs the agent on each on a schedule (see [Goals](self-change.md#goals)) |
| `principles.md` | optional: what you stand for, a line each, which the agent decides by (`/principle TEXT`; see [Your principles](conversations.md#your-principles)); what it objected to, where [talking back](conversations.md#talking-back-opt-in-experimental) is on, is in `state/objections.jsonl`; how you answered its questions for approval is counted in `state/earned.jsonl`; the shape of its replies, in numbers, in `state/replies.json`; what it said it would do later is in `state/promises.jsonl` ([The agent's promises](conversations.md#the-agents-promises-experimental)) |
| `standing.ini` | optional, written by you alone: what the agent may change about its own setup without asking, within limits (see [Standing permissions](self-change.md#standing-permissions)); without it every such change is asked |
| `logins.ini` | the agent's own logins: name, site, username (no secrets) |
| `profiles/` | each login's browser profile (its cookies) |
| `skills/` | saved skills, one folder each (`NAME/SKILL.md`); `skills/.sources`: where installed ones came from; `errands/`: the skill harness ships, written by `init --butler`, `/errands` and the first start of a home with `state/errand-records/` (see Skills) |
| `state/imports/` | each Hermes import's copy of `mcp.ini` and report (see Coming from Hermes); each setup file's import, `setup-TIME/`: the files it replaced and its report (see Setup files) |
| `agents/` | agent definitions, one file each (`NAME.md`) |
| `tools/` | the tools the agent wrote, one folder each (`NAME/tool.ini` and its files), installed only after its check passed in a sandbox and you allowed it (see [Self-change](self-change.md#tools-the-agent-writes)) |
| `memory/` | one file per memory item (Memory); an item file of before kept whole as `ID.md.migrated` once it was written in the new form; what is made from the items and may be deleted: `index.txt` (their words), `vectors.txt` (with embeddings), `last-prompt.txt`; `state/group-memory-told` says a home with groups was told once that they no longer get your memory |
| `workspace/` | where the agent's files and commands live |
| `snapshots/` | snapshots of folders: each content once, a file per snapshot |
| `apps/` | apps shown in your browser, a folder each with `app.ini` (see Apps); what was approved of each is in `state/apps/` |
| `log/actions.jsonl` | the action log; `actions.jsonl.index`, its words for `history` (made again when deleted) |
| `secrets/` | Linux: the stored secrets, a file each |
| `state/people/` | the people you deal with, for their birthdays, a file each (`NAME.txt`, see Birthdays); what of them was said, in `state/people-told`; a file of before kept as `NAME.txt.migrated` once its notes moved into memory, and that they moved, in `state/people-moved` |
| `state/errand-records/` | whole errands of before, a file each, no longer read; `.parked` says the open ones were named once (see The errands skill) |
| `state/meds.migrated`, `state/bedtime`, `state/habits`, `state/evening.migrated`, `state/evening-moved` | the medication reminders of before, kept once they became workflows (`workflows/med-N.wf`), the night bedtime's line was said, the week's look at your habits and its suggestions, the evening last said before it became a workflow, and that `[butler] evening` was moved (see Health, habits and the evening) |
| `state/` | grants, seen feed items, owner, the conversations (`conversations`), what waits for you (`inbox`), speech's calls waiting for you (`room-asks`), quiet hours' switch (`quiet`), status, lock, `commands/` (a file for each command of a run while it goes: the run, the conversation, the command's words with secrets masked, its process and harness's; what a killed harness leaves there says which may still be going), `upgrades/` (what a first start after an upgrade did: `notices.txt`, each thing it told you, with its time, kept after it was said), `notices` (what an upgrade moved, kept until it reached main) and `notices-told` (each such notice said, so none twice), `changes` (what the agent's own tools changed about its setup, a line each, see [Self-change](self-change.md)), the log's key, `store-id`, files the agent wrote since you last allowed a command, who wrote them and how (`written`: a path, who and the run, then `command`, `outside` and `printed` as they hold, as in `command printed` for a file a sandbox command changed whose own output was its run's first text you did not type), `mcp/NAME` (each MCP server's own folder), `agents/NAME/versions/` (each definition's earlier files), `tools/NAME/versions/` (each tool's replaced or removed folders, the last 10), `toolruns/` (the scratch folder of a tool's check or call while it runs; empty otherwise), `triggers/NAME/` (each trigger's state, seen items and queue), `goals/NAME/` (each goal's `state` and its `notes`, 16 KB of them), `goals-day` (today's goal runs; read once from `goals/day`, where earlier versions kept it), `env/NAME` (each environment's own: a sandbox's home and, on macOS, its temp; a remote's key), `workflows/NAME/` (each workflow's instances, `N/`, its starts waiting in line, earlier files in `versions/`, a removed file as `removed.wf`), `workflows/day.json` (today's agent steps), `mail/` (the butler's mail already handled, others' mail for the day's line) |

On macOS and Linux, `config.ini`, `rules`, `logins.ini`, `mcp.ini`,
`folders.ini`, `triggers.ini`, `environments.ini`, `standing.ini`, `goals.ini`, the folders `agents/` and `workflows/` and
their files are refused if any user can write them (world-writable; one
only its group can write, as Ubuntu's and Fedora's umask 002 makes them,
is read). Harness names a settings file it
refuses, and the line of one that does not read. Changes to the settings
files apply after `/reload`; harness tells you when it notices one.

## How the settings files read

`config.ini`, `mcp.ini`, `logins.ini`, `folders.ini`, `environments.ini`
and `triggers.ini` are read the same way, and so are the `home.ini` and
`mail.ini` harness writes for its servers: `[section]` (a word and a name
too: `[worker grok]`), `key = value` split at the first `=`, blank lines.
A BOM and Windows line ends read the same. There is no quoting: quotes
stay in the value for its own reader (`command` in mcp.ini).

| File | A comment is |
|---|---|
| `config.ini`, `mcp.ini`, `logins.ini`, `folders.ini`, `environments.ini`, `standing.ini` | `;` or `#` at the start of a line or after a space: `a;b` and `https://x.example/#part` stay whole, and `x = 1 ; note` is `1` |
| `triggers.ini`, `goals.ini` | a whole line starting with `;` or `#`, so `say = PR #{number}; done` keeps both |
| `rules` | a whole line starting with `#`; a `;` line does not read, and `# …` after a rule is part of its pattern |
| `persona.md`, `agents/*.md`, skills | a line of the header starting with `#`; in `persona.md` also ` #` after a value |
| `principles.md` | a line starting with `#` |
| `workflows/*.wf` | a line starting with `#` |

So in `config.ini` and `mcp.ini` a value ends at ` ;` or ` #`: write
`--tag=#x`, not `--tag #x`. `harness config set` and `harness mcp add`
refuse such a value.

What harness doesn't read is skipped and named, with its line, at start
and in `/reload`'s answer; the rest loads:

- `config.ini`: a section harness doesn't have (`[nope]`, a header with
  no keys too), a key a plain section (`[limits]`, `[chat]`, …) doesn't
  take, and a key set again further down (the last line counts). A value
  that doesn't read still stops the file, named with its line and what
  the setting takes. `harness config set` refuses a key that isn't there.
- `logins.ini`: a key other than `site` and `username` (but a password's
  or code's, see below).
- `persona.md`: a key other than `personality`, `name`, `address` and
  `language`.

A name that isn't a plain word (a pasted credential, say) is not said
back: the note says "a line" and its number.

Where a skipped line could leave something open, harness keeps refusing:

- `rules`: every line must read. A rule for a tool harness doesn't have
  (`deny shel rm *`, `deny edit_file notes/*`) is refused: it would match
  nothing and protect nothing. `edit_file` is `write_file` in rules.
- `folders.ini` and `environments.ini`: a key they don't take (a
  misspelt `write` would leave the folder open; a misspelt `network` would
  fall back to a looser default).
- `config.ini`'s `[worker NAME]`, `[client NAME]` and `[provider NAME]`:
  a key they don't take.
- `config.ini`'s `[model]`: a key it doesn't take, and a `[model]` key
  anywhere else (under a misspelt `[Model]`, another section or no
  section). A misspelt `private_model` or `[Model]` would send
  conversations to another provider.
- `config.ini`: a near miss of a setting (`[butler] escalte`, `[desk]
  ehco`, `[proxy] lisen`, `[Butler]`): one letter added, dropped, changed
  or two swapped, or another case, `_` or `-`. The error says which
  setting was meant.
- `logins.ini`: a password, code, token or secret key. It is stored with
  `harness login add NAME --site SITE`, never in the file.
- `mcp.ini`: a key a section doesn't take keeps that server out (a
  misspelt `money` would make a paying tool look ordinary); the others
  start, and `/reload` names it.
- `triggers.ini`, `agents/*.md` and `workflows/*.wf`: a key they don't
  take stops the file.
- `home.ini` read back by harness: a `guarded` it can't read counts as
  guarded.

## Settings from the command line

```
harness config set chat.utc_offset +02:00
harness config set provider local.url https://llm.example/v1
harness config get model.model
```

`config set SECTION.KEY VALUE` writes one setting in `config.ini`: the line
in use is changed where it is, with its comment; a key the section lacks
goes under it, a section the file lacks at its end. A named section is
`provider NAME.KEY`, as one quoted argument or two words. The
result is read first: a change that doesn't read is refused with one line,
exit 1, and the file stays as it was. Several `KEY VALUE` pairs in one call
go in together, for settings that only read together (a new provider's
`api` and `url`). A setting that names a secret (`model.key`,
`chat.token`) takes the secret's name; the secret itself goes in with
`harness secret add`. When harness is running, it says whether the change
waits for `/reload` or a restart (`chat.telegram`, `chat.token`,
`apps.on`, `apps.port`). `config get SECTION.KEY` prints the value in use,
harness's default when the file doesn't set it.

**Local time.** `[chat] utc_offset = auto` (what `harness init` writes)
is this computer's time zone, daylight saving included, read again each
minute; `+HH:MM` is that offset always. A time is shown, and a time you
name is taken, by the zone's offset on its own day: 10:00 in July stays
10:00 when you look in December. The answers to commands give it as
"2026-12-26 09:47"; the log's lines and the files under `state/` keep UTC.
When the zone can't be read, times are UTC
and harness says so once at start. A file without the line is UTC, as
before.

## Going back to an older version

The first start of a new version moves some files of before into new ones
and keeps each old one beside it (`NAME.migrated`). An older harness does
not read everything the new one writes, and refuses to start on it, one
file at a time: `private_for`, `hide` or `hide_people` under `[model]` in
config.ini, `small` under `[provider NAME]` there, a `late =` line in
`triggers.ini`, a workflow with a `remind` step (the medication reminders,
`workflows/med-N.wf`). To run an older
version on this folder, stop harness, copy the folder, then edit the copy:

- `triggers.ini`: delete the `late = …` lines, and the sections that
  start a workflow you move out below (`[med-N-HHMM]`, `[evening-at]`).
  Where you bring back `briefs.ini` or `tasks.ini`, delete the sections
  that came from them too (they follow a line `; from briefs.ini (kept as
  …)`).
- `workflows/`: move `med-*.wf` (and any other workflow with a `remind`
  step) out of the folder, and rename `state/meds.migrated` to
  `state/meds`. Move `evening.wf` out too when the first start wrote it
  (its first line says `added by /setup routines`): an older version
  refuses a workflow started by a schedule `triggers.ini` no longer has.
  Rename `state/evening.migrated` to `state/evening`; `[butler] evening`
  is still in config.ini, so the evening message comes back as it was.
- `briefs.ini.migrated`, `tasks.ini.migrated`: rename them back.
- `config.ini`: delete `private_for`, `hide` and `hide_people` under
  `[model]`; note them, to put them back when you return. A build
  between 0.4.1 and 0.5.0 still reads `[route]`: take the `; ` off its
  lines (below the line that says it was carried over), or its runs and
  hidden values go to the usual model. 0.4.1 refuses a `[route]`
  section: for it, leave those lines as they are (then the new version
  does not carry them over again). Delete `small = …` under
  `[provider NAME]` too: 0.5.1 and older refuse it.
- `memory/`, `rules`, `state/people/`: `ID.md.migrated`,
  `rules.migrated` and `NAME.txt.migrated` are the files as they were;
  rename them back for pins, mention counts and people's notes. The
  items the notes became ("About NAME: …") stay in `memory/`, and an
  older version reads them too.
- `state/evening-moved`, `state/people-moved`: delete them, so the next
  start of the new version moves the evening message and people's notes
  again (a note in memory already is not added twice).
- `state/written` needs no edit: an older version reads a file marked
  `outside` (or `command outside`) as one the agent wrote, named before
  a command only after outside text, and one marked `command printed` as
  any other file a sandbox command changed.

When you start the new version again, it moves them again. What it says
it did is said once: a text the chat was told before is not told again
(it is in `state/upgrades/notices.txt`).
