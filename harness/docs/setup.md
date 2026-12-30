# Setup

## Quick start

```
harness init                      # writes ~/.local/share/harness; asks which model provider
harness secret add anthropic      # your key (typed, not shown); or set ANTHROPIC_API_KEY
harness run                       # keep this running
harness open                      # the desk
```

`harness init` asks which provider: Anthropic, OpenAI, OpenRouter, Ollama
on this computer, omnigate or Venice. It writes that provider and models it has
into `config.ini` (for Anthropic `claude-haiku-5-5`, with
`claude-haiku-4-5` for helpers and memory: their calls are small and
capped, and it thinks only when asked) and
says what comes next. Without a terminal it asks nothing: `harness init
--provider NAME` (anthropic, openai, openrouter, local, omnigate, venice) picks
one, and with none named the one whose key is in the environment is
written (with no such key, none is, and `harness doctor` says what is
missing). [A model key](keys.md) says where a key is made.

The key stays out of `config.ini`: store it with `harness secret add
NAME`, or leave it in `ANTHROPIC_API_KEY` (or `OPENAI_API_KEY`), which
harness reads when none is stored. With such a variable set and no
provider set up (omnigate with no address), harness uses that provider
and its models without asking. Ollama needs no key: `ollama pull
llama3.1:8b` and keep it running. For omnigate, init asks its address;
until the address and the key are there, commands say so and model calls
are refused. `harness config set SECTION.KEY VALUE` writes one setting
(see [Settings from the command line](data-folder.md#settings-from-the-command-line)),
`harness config set model.model NAME` another model.

A model name the provider doesn't have is said at the first message and
by `harness doctor`, with the command to change it.

Telegram is optional, for your phone. With no bot token stored, or
`[chat] telegram = off`, `harness run` runs with the desk as the only way
in, says so at start, and everything meant for you goes to the desk. To
add it:

```
harness secret add telegram       # the bot token from @BotFather
harness run                       # restarted
harness pair                      # then send the printed /pair CODE to your bot
```

The first Telegram account to send a valid
pairing code (valid 10 minutes) becomes the owner; messages from anyone
else are dropped and logged, and a pairing attempt from another account is
answered. To move the bot to another account, run `harness pair` again and
send the new code from that account; the old one is told.

`harness chat` does the same in the terminal, for trying it out. Ctrl-D
leaves (in a Windows console, Ctrl-Z and Enter, or Ctrl-D and Enter);
questions still waiting are withdrawn (not allowed).

## Coming from Hermes

`harness import hermes` brings over a Hermes setup's memory, skills and
MCP servers: `~/.hermes` (`%LOCALAPPDATA%\hermes` on Windows),
`HERMES_HOME`, or `--from DIR`. It follows `active_profile` as `hermes`
does; `--profile NAME` picks another. Hermes's files are only read.

It prints a plan first: Will import, Needs you, and Not imported, each
item with its reason. Then it asks: `--yes` from a script, `--dry-run`
for the plan alone. With neither and no terminal, it exits 2.

| Hermes | harness |
|---|---|
| `memories/MEMORY.md`, `USER.md` | memory items, one per entry, as the agent's words, dated 60 days back: they sit below what you said lately; a long entry is split at paragraph breaks |
| your skills | `skills/NAME/`, out of their category folders. A name with `.`, `_` or `--` is renamed; Hermes's own skills come only edited, or with `--bundled`; disabled ones, ones over the limits and ones holding a secret value are listed; a linked skill folder is listed with the `harness skill add` line for it. A skill Hermes installed from GitHub keeps its source, and its name there, for `harness skill update` |
| `mcp_servers` | `mcp.ini` sections. In `env`, a secret value or a `${VAR}` is `secret =`, a plain value `env =`; a bearer token is `token =`; `auth: oauth` is `login = oauth`. A secret in the command, an argument or the url (a key, a `.env` value, a password in an address) comes over commented out and masked, with its `harness secret add` line. A server with excluded tools, or `include: []`, comes over commented out until you add deny rules; an include list is yours to turn into rules |

Everything else is a checklist under Not imported, one line each, for
you to set up by hand: scheduled jobs (as schedules, see Triggers),
`SOUL.md` (in `persona.md`), the model and providers, `approvals.deny`
and `command_allowlist` (as rules, see The gate), the Telegram bot (one
bot can't serve two agents: make a new one), conversations, external
memory, plugins and the rest.

No key or token is copied. The plan lists each one as `harness secret
add NAME`, with where its value is in Hermes. Values from `.env` and
`config.yaml` are masked wherever they turn up (a memory entry, the
plan).

Before writing, the import copies `mcp.ini` to
`state/imports/hermes-TIME/before/`. It leaves `report.md` there: what
it did, the new memory ids, and how to undo it. A part it can't write
is listed there and in its output (exit 1); the rest is written. Run
again, it adds nothing twice, and a memory entry you forgot stays
forgotten (`state/imports/hermes-entries` keeps what came over). It
refuses while `harness run` runs, as `undo` does; `--dry-run` works
anyway. `harness init` says when it finds a Hermes setup.

## Setup files

A setup file is a data folder's settings as one file, to carry your
setup to another computer or hand it to someone:

```
harness setup export                    # writes NAME.harness-setup.json here (NAME: the data folder's)
harness setup export my.json            # or the file you name
harness setup import my.json            # shows what it would do, then asks
harness setup import my.json --yes      # from a script: shown all the same, not asked
```

Both are your commands at the terminal. Neither passes the gate, and no
tool of the agent's reaches them.

**What is in it.** `config.ini`, `rules`, `folders.ini`,
`environments.ini`, `triggers.ini`, `mcp.ini`, `persona.md`,
`standing.ini`, `goals.ini`, `connectors.ini`, and the files of
`agents/`, `skills/`, `workflows/`, `personalities/`, `tasks/` and
`tools/`. Text files only, each at most 256 KB, at most 2,000 of them,
the setup file at most 4 MB. It is one JSON text, a file a line, by path, with `/` between a
path's parts on every system:

```
{"harness_setup":1,"version":"0.5.1","files":[
{"path":"agents/coder.md","text":"---\nname: coder\n…"},
{"path":"rules","text":"deny shell rm *\n"}
]}
```

No time is written into it: the same data folder gives the same bytes.

**What is never in it.** Your stored secrets, `state/`, `log/`,
`memory/`, `workspace/`, people, household lists, `logins.ini`,
profiles, avatars, apps, and the files `/setup` writes for your home,
car and mail (`home.ini`, `car.ini`, `mail.ini`). The export has no
option that adds them.

**What is left out of a file that goes.** A line that holds a secret or
says who you are by its place is taken out and named in the export's
output, with its line number and never its value. In the setup file the
line reads `; left out of the setup file: KEY`, so the file still reads
and keeps its line numbers.

| File | Left out |
|---|---|
| `config.ini` | every `header =`; a `key`, `token`, `app_secret`, `verify_token` or `password` whose value is not a stored secret's name; `[model] hide`; `[whatsapp] phone_number_id`, `owner` and `members`; `[imessage] owner` and `members`; `[mail] owner`; `[butler] escalate`; the paths of programs and files on this computer (`[browser] path`, `[media] ytdlp`, `ffmpeg`, `gallerydl` and `cookies`, `[documents] pdftotext`, `[butler] homemcp`, `carcloud` and `calmcp`, `[mail] mailmcp`, `[voice] player`, `[imessage] db`); a value with a password in an address, or an address with what looks like a key; a `[worker NAME]` whose command holds what looks like a key, and a `[provider NAME]` whose url does, whole |
| `mcp.ini` | every `header =`; an `env =` whose name says secret (TOKEN, KEY, SECRET, PASSWORD, AUTH) or whose value looks like a key; a `token`, `client_secret` or `secret` that names no stored secret; a server whose `command` or `url` holds what looks like a key, whole |
| `triggers.ini` | a trigger whose address has a password or what looks like a key in it (a private feed's `?token=…`), whole; `escalate =` (members' names) |
| `persona.md` | `address:` (how you are addressed) |

What looks like a key: a known prefix (`sk-`, `ghp_`, …), or 24 or more
letters and digits in one word, as `harness mcp add` judges it; in an
address also a key as its user name (`https://ghp_…@host/`). So a long
id in an address (a channel's, say) is left out too; the export names
the line, and you add it again where you import.

Every line of every file is looked at so, comments too. In the three
files above such a line is taken out (`# old key: sk-…` as well as
`; token = 123:ABC…`); any other file with such a line (`rules`,
definitions, skills, workflows, instructions, tools, `connectors.ini`)
is left out whole and named with its line, since a file harness doesn't
read line by line is not cut into. A word whose parts are letters alone
or digits alone (`claude-sonnet-4-5-20250929`) is no key. A tool with a
file left out is left out whole. Files can still name people, places
and paths. A file that holds the value of a stored secret anywhere is
left out whole and named. The secrets looked
for are those your settings name (a provider's key, the bot's token, an
MCP server's, a folder's, a login's): harness can't list a key store. A
secret under 8 characters can't be told from ordinary text, and is not
looked for.
So is a file that does not read by harness's own parser, a link, a
hidden file, `skills/.sources` (where your skills came from), a file
that is not text, one with a name outside plain ASCII, and one over the
limits. Read the setup file before you give it to anyone: harness finds
secrets by where they are and by what they look like, not what a
sentence says.

A skill whose `SKILL.md` stays out stays out whole. When a file that
goes names one that stayed out (a trigger's definition, a schedule's
`tasks/NAME.md`, a workflow's trigger), the export says so: a data
folder without your other files would refuse the setup as it is.

The export ends with the stored secrets the setup expects, by name
(`anthropic`, `github-pat`), and the MCP servers it signs in to. No
value is written.

**Importing one.** The data folder is made first, by `harness init`:
that gives it its place for secrets. Then `harness setup import FILE`:

1. reads the file (at most 4 MB) and refuses it whole when a path is
   not one of the files above: `..`, a path from the root, `\`, a
   hidden file, `state/…`, `logins.ini`, a name in another case
   (`Config.ini`, `skills/x/skill.md`), a name with a space, `~` or a
   letter outside ASCII, a name Windows can't hold, the same file twice;
2. refuses when the way to a file is a link, or leads out of the data
   folder: harness writes through no link;
3. reads every file with harness's own parser for it (`config.ini`,
   `rules`, `folders.ini`, `environments.ini`, `mcp.ini`,
   `triggers.ini`, definitions, workflows, skills' `SKILL.md`,
   `persona.md`, personalities, `connectors.ini`), and checks what they
   name in each other and in your folder: a trigger's definition and
   its `tasks/NAME.md`, what a workflow names in `triggers.ini` and
   `agents/`, a skill's `SKILL.md`. One that does not read is named
   with its line, and nothing is written;
4. shows each file as `new`, `replaces yours` or `the same`, then what
   the setup lets happen, in harness's words: the rules that allow
   without asking and your denies it drops, the MCP servers with their
   addresses or commands and the stored secrets they get, the triggers
   and goals that start runs by themselves, each definition's tools,
   each tool's `run`, `check` and files, each skill's files, where
   commands run, the stored secrets folders give to commands, your
   folders' roles it drops or loosens, standing permissions and goals
   line by line and whole, where your conversations, searches and
   messages are sent, the outside agents it lets in, what `harness
   connect` would set up, and the settings of yours it keeps. A character that
   could hide or move a line is shown as its code (`\u{001B}`). It ends
   with "Import only a setup you made or have read.";
5. asks `Import? [y/N]`. With `--yes` it prints the same and goes on;
   with neither and no terminal it exits 2, nothing written.

**What stays yours.** An import never takes these from a setup's
`config.ini`; yours stay as they are, and the reading names each:
the programs and files on this computer (the paths export leaves out,
above), `[media] sandbox` and `cookies_from_browser`, and what you keep
from models and where private conversations go (`[model] hide`,
`hide_people`, `private_for`, `private_model`, and a `[route]` of
before). Nor does it write into a skill or a tool that is there with
other files (move it away first), or bring more tools than 20, yours
counted.

On a yes each new or changed file is written whole, readable by you
alone. A file it replaces is kept first, every one before any is
written, in `state/imports/setup-TIME/before/` (`setup-TIME-2/` for a
second import in the same second), under the same path;
`report.md` beside it says how to undo the import, and the log gets one
line (how many files, no value). Then it lists the
stored secrets the setup expects that are not here yet, each as
`harness secret add NAME`, the servers to sign in to (`harness mcp login
NAME`), and says to run `harness doctor`. A file it can't write stops
it, and what it had written is taken back: the files it replaced from
`before/`, the new ones removed (exit 1). What can't be taken back is
named, with where your files as they were are.

It refuses while harness holds the data folder (`harness stop` first),
as `harness import hermes` and `undo` do. An export works while harness
runs.

What an import does not carry: a script's executable bit (on macOS and
Linux, `chmod +x` a script a skill starts by its path), where a skill
came from (`harness skill update` knows nothing of an imported skill),
and everything in the list of what is never in it.

`standing.ini`, `goals.ini` and the files of `tools/` go in and out as
text within the same limits. An import reads each as harness itself
does: a line of `standing.ini` or `goals.ini` that does not read, or a
`tools/NAME/` that is no tool as the setup file has it (no `tool.ini`, a
line of it that does not read, more or larger files than a tool holds),
stops the import whole. A tool that comes in with a setup file was not
checked on this machine, so it is not offered until its check passed in
the sandbox here: `harness tool check NAME` runs it (a save by the agent
that passes its check does too). Its calls then run as every such
tool's do, in the sandbox without the network.

## Build

```
zig build                     # zig-out/bin/harness, and harness-fake (the stand-ins)
zig build test --summary all  # unit tests, then scripts/smoke.sh end to end
zig build browser-test        # only the unit tests that start a browser
```

The tests that start a browser (headless Chrome; Chrome or Edge on
Windows) run with the rest, and are skipped where there is none.
`zig build test -Dbrowser-tests=false` leaves them out; CI does, and runs
`zig build browser-test` as a job of its own.

The unit tests play 200 random sequences of runs, edits, undos, restores and
kills against the snapshot store, always the same ones. `zig build unit
-Dtest-filter=snapmodel -Dsnapshot-model=20000` plays 20,000 (`20000,500`: from
seed 500 on); a sequence that loses something is cut down to the steps it takes
and printed.

The end-to-end script's home and butler checks run when homemcp and
carcloud are built next to harness (`zig build` in `../homemcp` and
`../carcloud`), or `HOMEMCP_BIN` and `CARCLOUD_BIN` name the folders
holding `homemcp`, `homemcp-sim`, `carcloud` and `carcloud-sim`; without
them they are skipped, and the script says so.

Zig 0.17.1.
