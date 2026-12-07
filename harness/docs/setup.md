# Setup

## Quick start

```
harness init                      # writes ~/.local/share/harness; asks which model provider
harness secret add anthropic      # your key (typed, not shown); or set ANTHROPIC_API_KEY
harness run                       # keep this running
harness open                      # the desk
```

`harness init` asks which provider: Anthropic, OpenAI, OpenRouter, Ollama
on this computer, or omnigate. It writes that provider and models it has
into `config.ini` (for Anthropic `claude-haiku-5-5`, with
`claude-haiku-4-5` for helpers and memory: their calls are small and
capped, and it thinks only when asked) and
says what comes next. Without a terminal it asks nothing: `harness init
--provider NAME` (anthropic, openai, openrouter, local, omnigate) picks
one, and with none named the one whose key is in the environment is
written.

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

The end-to-end script's home and butler checks run when homemcp and
carcloud are built next to harness (`zig build` in `../homemcp` and
`../carcloud`), or `HOMEMCP_BIN` and `CARCLOUD_BIN` name the folders
holding `homemcp`, `homemcp-sim`, `carcloud` and `carcloud-sim`; without
them they are skipped, and the script says so.

Zig 0.17.1.
