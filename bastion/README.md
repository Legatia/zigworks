# bastion

**Experimental.** bastion stands between an agent and the MCP servers it
uses, on your own machine. Every tool call goes through it: your rules
decide which calls pass, which are refused and which wait for your yes. A
tool whose description changed after you accepted it is held back. Each
decision is written to a log. Nothing is sent anywhere.

It works with any agent that starts MCP servers as commands (stdio): you
put `bastion mcp NAME --` in front of the server's command.

## What it is for

An agent calls tools because of text it read, and some of that text is
written by others: a web page, a mail, a file, a tool's own description.
bastion is the place where a call can be stopped whatever the agent was
talked into.

| What can go wrong | What bastion does |
|---|---|
| The agent is talked into a call you would not make (delete, send, pay) | Rules per server: allow, ask, deny, by tool and by argument |
| A call is fine in general and you want to see each one | `ask`: the call waits until you say yes at a terminal |
| A server changes a tool after you installed it, or adds one | The changed or new tool is left out of the list and its calls are refused until you take it |
| A tool's description carries instructions for the model | You see the description before the agent does, when it changes; the first set you can read with `bastion tools` |
| A server changes the instructions it gives the agent when a session begins | They are kept like a tool, under `(instructions)`, and left out of the server's answer until you take the new ones |
| A server asks the agent's model for text, or asks you a question through the agent | Refused unless the server's rules say `sampling = allow` or `elicitation = allow` |
| Two programs read one message two ways | Each line is read strictly (one key twice, text after the message: refused) and written out anew, so what was judged is what is sent |

## Use

In the agent's MCP settings, put bastion where the server's command is.
Before:

```json
{ "mcpServers": { "files": {
  "command": "npx",
  "args": ["-y", "@modelcontextprotocol/server-filesystem", "/work"] } } }
```

After:

```json
{ "mcpServers": { "files": {
  "command": "bastion",
  "args": ["mcp", "files", "--", "npx", "-y", "@modelcontextprotocol/server-filesystem", "/work"] } } }
```

`files` is the name the server has in your rules. Without a section for
it, every call waits for your yes.

An agent may start its servers with few variables, or with a home folder
of its own. bastion then cannot find your rules where you keep them; with
nothing that names your home folder it says so and does not start. To be
sure it reads the rules you wrote, give it both places in the agent's
settings for the server, as `bastion check` prints them at your terminal:
`BASTION_RULES` (the rules file) and `BASTION_STATE` (the folder with the
log, the tools you took and the questions that wait).

## Rules

One file: `~/.config/bastion/rules`, on Windows `%APPDATA%\bastion\rules`
(another place: `BASTION_RULES`). One section per server:

```ini
[files]
allow = list_directory
allow = read_file path=/work/*
ask   = write_file
deny  = delete_file
deny  = * */.ssh/*

[search]
default = allow
deny = * *password*
```

- `allow = TOOL` lets every call of the tool pass. `allow = TOOL KEY=PATTERN`
  lets a call pass when every value under the argument `KEY` fits the
  pattern letter for letter, and none has a `..` part.
- `ask = TOOL`, `ask = TOOL PATTERN`, `ask = TOOL KEY=PATTERN`: the call
  waits for your yes.
- `deny` is written the same way: the call is refused.
- A pattern of `ask` and `deny` fits when any value fits, anywhere in the
  arguments (under `KEY`, when one is named), in any case. `*` stands for
  any text, `?` for one character; the tool's name can be a pattern too.
- When several lines fit, the strictest counts: deny, then ask, then
  allow. When none fits, the section's `default` does: `ask` unless you
  write `default = allow` or `default = deny`.
- A tool that no call can reach (a plain `deny`, or `default = deny` and no
  other line for it) is left out of the list the agent sees.
- `sampling = allow`, `elicitation = allow`: the server may ask the
  agent's model for text, or put a question to you through the agent.
- `log = arguments`: the log holds the arguments' text (512 bytes of it).
  Without it, their size and a digest.
- What is no tool call and still makes the server do something is judged
  under its method's name: `allow = resources/read uri=file:///work/*`,
  `deny = prompts/get`.

`bastion check` reads the file and says what each server gets, or the line
that is wrong. With a rules file it can't read, `bastion mcp` does not
start.

## Your yes

A call that waits is answered to the agent like this, and does not reach
the server:

```
bastion: this call waits for the owner's yes. Ask them to run this in a terminal of their own:
  bastion yes K7QW3F
Then make the same call again, with the same arguments. Nothing was called.
```

`bastion yes K7QW3F` shows you the server, the tool and the arguments
(characters that could move or hide text on the screen are shown as `?`)
and takes `yes` typed at a terminal, nothing else and from nowhere else.
The yes is for that one call with those arguments, for ten minutes, and is
used up by it. `bastion pending` lists what waits; a question is kept for
an hour.

## Tools are taken once

The tools a server shows in its first session are taken as they are. From
then on bastion compares: a tool that differs in anything (description,
parameters) or is new is left out of the list the agent gets, its calls
are refused, and bastion says so on its error output and in the log. The
instructions a server gives the agent at the start of a session are kept
the same way, under the name `(instructions)`.

```
bastion tools files          # each tool: taken, CHANGED or NEW, with what is offered
bastion pin files            # at a terminal: take what is offered
bastion pin files upload     # only this tool
```

The saved tools are in `~/.local/state/bastion/pins/NAME.json`, on Windows
`%LOCALAPPDATA%\bastion\pins\NAME.json` (another place: `BASTION_STATE`).
Remove the file to take a server's tools anew.

## The log

`log.jsonl` in the state folder, one line per event:

```json
{"time":"2026-12-25T17:02:11Z","server":"files","event":"call","tool":"read_file","result":"allowed","rule":3,"digest":"9c1e0f6a2b7d4c55","size":27}
{"time":"2026-12-25T17:02:11Z","server":"files","event":"answer","tool":"read_file","is_error":false,"bytes":412,"ms":8}
{"time":"2026-12-25T17:02:30Z","server":"files","event":"call","tool":"write_file","result":"asked","rule":4,"code":"K7QW3F","digest":"41d0a3c2e88b7f10","size":58}
```

`result` is `allowed`, `approved` (your yes), `asked`, `denied`, `held`
(the tool is held back) or `unknown` (no such tool was shown). `rule` is
the line of the rules file that decided; without it the default did. When
the log can't be opened, `bastion mcp` does not start.

## What it does not do

- **It guards the way through MCP servers, no other way.** An agent with a
  shell or file tools of its own can act without any MCP server, and on
  the same account it could change the rules, the saved tools or a waiting
  question. bastion holds what goes through it; the agent itself in a box
  is the next piece and is not built.
- **The server runs with your rights.** bastion decides what the agent may
  ask of it. What the server's own program does is not limited yet.
- **What a server answers reaches the agent as it is.** Instructions
  hidden in a tool's result are not looked for.
- **Patterns look at text.** A `deny` pattern does not see a path behind a
  link or a value in another encoding. `allow` lines with `default = ask`
  are the stronger way round.
- **The first set of tools is taken unread.** Read it once with
  `bastion tools NAME`.
- **Only tools and the server's instructions are kept and compared.** The
  lists of resources and prompts a server gives pass as they are.
- **Servers started as commands only.** MCP servers reached over HTTP are
  not covered.

## Build and test

Zig 0.17.1. bastion uses one module of [harness](../harness/) (ending a
server and everything it started), so it is built inside this repository.

```
zig build                 # zig-out/bin/bastion
zig build test            # unit tests, then scripts/smoke.sh against a stand-in server
```

## Where it stands

This is the first piece (25 December 2026), and it is experimental.

- **Run on Windows 11 and on Linux** (Ubuntu under WSL 2): the unit
  tests and `scripts/smoke.sh` against a stand-in server, in the debug
  build and with `-Doptimize=ReleaseSafe`. Each of 26 protections taken
  out of the source in turn made a named test fail.
- **Your yes at a real terminal** was tried by hand on both, with the
  program as installed in a pseudo-terminal: `n` allows nothing, `yes`
  allows the one call once, and a pipe is refused.
- **Real servers:** two MCP servers of this repository (trigrep,
  headterm) were put behind it on Windows. Their first answer and their
  tools came through unchanged, a search the rules allow gave trigrep's
  own answer, and searches outside the allowed folder were refused.
- **A real agent's client:** harness, with a stand-in for the model that
  makes the calls it is told to, was run through bastion to the stand-in
  server on Windows. The allowed calls reached the server. The refused
  one and the one that waits came back to the model as failed tool
  results with bastion's words. After the yes the same call passed, once.
  A tool the rules deny was never offered. When the server then changed
  a description, added a tool and changed its instructions, harness was
  offered the three tools that had stayed as they were, until the others
  were taken.
- **A real small model showed nothing.** Gemma 4 E2B on this machine
  called no tool of the server at all and made up what the tool had
  returned, so there was nothing for bastion to decide.
- **Not run:** macOS. Agents that are not ours (Claude Desktop, Cursor
  and the like). Servers written by others.

Later pieces, not built: the server in a sandbox, the agent itself in a
box whose only way out is a door with rules, a check of arguments for
keys and secrets, and a baseline of what a server's calls usually look
like, from the log.
