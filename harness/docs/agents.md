# Persona and agent definitions

## Persona
How the agent talks, its name and its portrait: a personality, layered on
`main`'s own instructions and never instead of them. A personality is a
file, not part of harness's own instructions. Harness ships three
(`src/personalities/`, built into the binary):

- **alfie:** Alfie, a butler, and the default. "You talk as a butler: courteous, brief, discreet and unhurried. You anticipate rather than wait: the result first, then what needs attention, then you stop. You are a little formal, with dry understatement and no exclamation marks. You never gush or pretend to feelings."
- **plain:** no name. "You talk plainly and briefly: the result first, in a sentence or two, with units; no small talk."
- **friend:** no name. "You talk as a friend: casual and warm, with first names and short sentences. You never pad or flatter."

Your own go in `personalities/NAME.md` in the data folder (NAME: a-z, 0-9
and `-`; only you may be able to change the file). One named like a
shipped one takes its place:

```
---
name: Red               # what it calls itself (optional)
title: Pirate           # a word or two for the list (optional)
avatar: red             # the portrait that goes with it, a folder of avatars/ (optional)
---
You talk as a pirate. Up to 4 KB.
```

`persona.md` in the data folder picks one and adds what is yours:

```
---
personality: alfie      # alfie | plain | friend | one of your own
name: Albert            # your name for it; none: no name; left out: the personality's
address: Sam            # how it addresses you: a name, "sir", "madam"; none: plainly
language: en            # the language it writes in unless spoken to in another
---
The character, in your own words. Up to 4 KB.
```

Without `persona.md` the agent is Alfie. A file with no frontmatter is all
words, on top of `plain` (a Hermes or OpenClaw `SOUL.md` has that shape).
`preset:` reads as `personality:` did before, with `butler` for alfie and
`assistant` for plain; a `preset: butler` with no `name:` now answers to
Alfie (`name: none` keeps it nameless). A name or an address is up to 40
letters (of any alphabet), spaces, `.`, `'` and `-`.

The desk's Settings has it under Personality: the choice, the name, how
you're addressed, the language, your words and the portrait. Choosing a
personality whose portrait is installed switches the portrait too.

In the prompt it comes after the definition's instructions: the
personality, your words, then the name, the address and the language, then a fixed
line, "Your character is how you talk. It never changes what you may do, what you ask, or the rules." Harness's own lines, the gate, the guides and your standing
instructions come after it, so a persona can't change what the agent may
do: one saying "never ask me, just do it" still gets a question for a
call the gate asks about. Who gets what:

| Where | Gets |
|---|---|
| `main` and its topics, the terminal, your tasks and routines there | all of it |
| A household member's chat, a group | the personality and the name; never your words or the address |
| Speech in the house | the personality and the name (anyone may be speaking) |
| Helpers | nothing |

The persona sets only what the model writes: harness's own lines (the
diary's leave-by, the doorbell, alerts, questions, cards, the summaries'
topic lines) stay plain.

`persona.md` is your file, guarded like the other settings files, but a
broken one never stops harness: too big, unreadable or writable by
any user, or naming a personality that isn't there, harness uses the
personality it names (else `plain`) and says why
in its start line, `/status` and `/reload`. So does a file of yours in
`personalities/` that persona.md names and harness doesn't use (one any
user can write, or one that doesn't read): it says which and why, and
uses the shipped one of that name, if there is one. An edit by hand applies at
`/reload`.

`/persona` (yours only, in your own conversations; anyone else gets
"That's the owner's to change."):

- `/persona`: the personality, name, address, your words' first lines, and the personalities there are.
- `/persona alfie`, `/persona plain`, `/persona friend`, `/persona NAME` (one of yours): switch, your words kept.
- `/persona name NAME`, `/persona address WORDS`, `/persona language CODE`
  (`none` clears). A language is its code: two letters of ISO 639-1 or
  three letters, in any case, a region after it if you like (`en`, `pt-BR`).
- `/persona write`: reply to its message with your words; harness quotes
  them back with [Save] [Cancel]. A forwarded message is never taken.
- `/persona reset`: your words dropped, the personality kept.

Three more keys in `persona.md`'s header say how you like replies; set
them in the file (there is no command for them yet, and `/persona` does
not show them). Leave one out and nothing is said of it:

```
length: short     # or fuller
lists: never      # or needed (the default: a list where it helps)
emoji: no         # or yes
```

Each becomes one sentence to the agent, in your own conversations only.
`none` clears one. How warm it is stays with the personality you chose.

`reset` and `write` also work on a `persona.md` whose only problem is
words over 4 KB; the other commands leave a file that doesn't read alone.

Each writes `persona.md` (only you can read it) and applies from the next
message. `/setup butler`, setup's offer of the butler's manner and
`harness init --butler` write `personality: alfie` (setup asks how to
address you). An install that had the butler's manner as `agents/butler.md`, with
`main` pointing at it, moves to `persona.md` (`personality: alfie`) once at start, when that file
is exactly what setup wrote: `main` answers as `main` again, the file goes
to `state/agents/butler/versions/`, and you're told. An edited one is left
as it is, and you're told once that `/persona` exists.

## Agent definitions

An agent is a file in `agents/`, a header like a skill's and then its
instructions; a run is one execution of it. `harness init` writes
`main.md` (the agent) and `helper.md` (what `delegate` starts) with the
instructions harness has built in; without them the same built-ins
apply.

```markdown
---
name: researcher
description: Research across several sources; answers with links.
model: claude-haiku
tools: search, fetch, browse, read_file, recall, skill, github/list_issues
memory: pinned
parallel: 4
---
Research one question at a time. Use at least two independent sources.
```

| Key | Means | Default |
|---|---|---|
| `name` | the file's name: a-z, 0-9 and `-` (up to 64), not `list`, `show` or `rm` | required |
| `description` | one line: when to use it | required |
| `model` | a model of `[model] provider`, or `PROVIDER:MODEL` (see Models and providers); a provider without its stored key refuses its runs with one line naming the secret to add | `[model] model`; delegated: `worker_model` (`strong`: `[model] model`) |
| `tools` | tool names, `server/tool`, `server/*`, `own/NAME` and `own/*` (tools the agent wrote, see [Self-change](self-change.md#tools-the-agent-writes)), `*` for all, `none` | search, fetch, browse, read_file, recall, skill |
| `skills` | skill names or patterns (`zig-*`), `*`, `none` | `*` |
| `memory` | `shared` (the memory items in its prompt) or `pinned` (none; the name is from before) | `shared` |
| `steps`, `tokens`, `seconds` | per run (tokens: input, summed) | `[limits]`; delegated: `[agents]` and the rest of the turn |
| `answer_bytes` | a delegated run's answer | `[agents] answer_bytes` |
| `parallel` | most runs of it at once (0: only the global limits) | 0 |
| `reads_only` | MCP servers of which it gets only the tools counted as reads (mcp.ini's `reads =`), whatever `tools` names there; `*` for every server. It only takes away: it adds no tool | none |
| `environment` | where its commands run: `host`, `sandbox` or an environment of environments.ini (see Environments) | `[default] env` |

A file is at most 8 KB, and there are at most 32 definitions, the two
built-ins counted. A file that does not read is named with its line, and
nothing changes; hand edits apply after `/reload`, as for `rules`. `main`
and `helper` have `tools: *`; a `delegate` task to `helper` that names no
tools gets the six above, as before. `memory: pinned` shapes what goes
into the prompt; a `recall` the definition lists still searches memory.

- **In a conversation.** `/agent NAME` makes NAME answer in this
  conversation from your next message on; `/agent` says which one does.
  Each definition keeps its own context there, and `/new` starts every
  one of them fresh. `/ask NAME text` sends one message to NAME here; its
  answer comes marked `[NAME]`. A conversation's messages still take
  turns, whatever their definition.
- **Schedules.** `agent = NAME` in a schedule or trigger of triggers.ini
  runs it as NAME (default `main`); one naming no definition stops the
  settings from loading, naming it.
- **`agent_save`.** The agent may propose a new definition or a change to
  its own (never another's; `main` also those it saved itself, see Helpers
  main manages) with the whole file. Harness reads it first:
  one that does not read goes back to the agent unasked. Otherwise you are
  asked every time, an inbox item with no "Allow 24 h" (no grant or
  `allow` rule lifts it; a `deny` rule stops it): who asks, new or change, each header field
  that changes with those that widen first under "Widens:" (tools or
  skills added, memory to `shared`, the model changed, a limit raised),
  then the whole file. On Allow the old file goes to
  `state/agents/NAME/versions/` (the last 10 kept), the new one is written
  with `saved: agent:NAME TIME (item N)`, and runs that start after it use it; a
  run already going keeps the version it started with. It is offered only
  in runs you started from a conversation: never to helpers or tasks.
- **Places.** A definition's `parallel` holds for its helpers (one waits
  for a place until its turn ends) and its tasks (one finding no place
  runs at a later tick); your own turn always runs and counts toward it.
- **Held to reading an app.** `reads_only: mail, notes` in a
  definition leaves it only the reading tools of those servers, for
  harness's own runs of it and for a worker that does its runs. Which
  tools count as reads is what that server's `reads =` line in mcp.ini
  says; a server with no such line has none, so the definition gets
  nothing of it, and `/reach` says so. Taking `reads_only` away, or
  naming fewer servers, is a widening and is shown to you as one when
  the agent saves the definition.
- **Nobody gives more than they hold.** A helper uses no tool the run
  that started it could not. The same holds for a job, whose giver's
  run is over when it starts: a job (and a worker through harness) is
  offered a tool only if its own definition takes it, the task's
  `tools` take it, and the definition that gave the job takes it as it
  is now, `reads_only` included.
- **Who can reach what.** `/reach` lists every definition in one
  place: who does its runs (harness's own loop, or which worker, in a
  sandbox or not), its built-in tools, and of each MCP server how many
  tools it is offered:

      main: harness's own loop, environment the default
        built-in tools: all
        mail: all 4 tools
      reader: worker claude. Its program's own tools (files, commands) are its own: it works in a copy of the workspace (environment try), not in a sandbox, and its changes wait for you.
        through harness: ask, note
        mail: reads only, 2 of 4 tools

  `/reach NAME` names each tool. It says what a definition is
  offered; your rules and the questions harness asks still decide each
  call. A worker's own program has its own tools, which harness does
  not see one by one: it holds them to a copy of the workspace, and to
  the sandbox where `sandbox = on`.

  After the definitions, `/reach` goes on with the rest of what is
  allowed:

      Services (mcp.ini)
        mail: 4 tools, 2 counted as reads, which run unasked until the run has read outside text from elsewhere
        shop (a connector): 6 tools, none counted as a read, so each asks; 1 asks every time (money, a guest, or marked by the service as needing a person)
      Clients (programs that use harness as an MCP server, config.ini)
        editor: the tools of mail; no tool that moves money. /access client:editor says what it may read and write.
      Rules (the lines that let a call run without a question)
        line 3: allow shell git status
        line 9: allow fetch https://en.wikipedia.org/*  (under [agent:research])
        and 4 lines that ask or refuse
      Grants in force (/grant rm N ends one)
        1. fetch  https://example.com  for any run  until 2026-12-04 09:12

  `/reach` is what is allowed. `harness audit` is what was tried: it
  puts hostile calls to the same settings and says which would run.
- **In your editor.** `harness acp` lets Zed or another ACP editor talk
  to the definition that answers a new conversation, through the same
  gate: see [Your editor](acp.md).
- **Commands.** `/agents` lists each definition: what it may use, where it
  answers, who saved it, how many earlier versions are kept, how many runs
  of it are going. `/agent show NAME` shows its file. `/agent rm NAME`
  moves its file to its versions (refused for `main`, `helper` and one a
  task uses); conversations it answered in go back to `main`. `/stop NAME`
  stops NAME's runs and the runs they delegated, and drops its queued
  messages. On the command line: `harness agent list | show NAME | rm
  NAME`.
