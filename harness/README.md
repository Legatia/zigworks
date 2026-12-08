# Gweyn Harness

A personal agent you talk to on the desk, in Telegram or in the terminal,
in writing or with voice notes. It does research, sends a morning brief
on the topics you follow, runs scheduled tasks, triggers and workflows,
uses MCP servers and skills, and remembers what you ask it to. Every
action it takes passes one gate and is written to one log you can check.
It is one binary for macOS, Linux and Windows, by Gweyn Research. The
command, its settings and its folders are named `harness`.

State: 0.4.1. It is tested by its own unit tests and an end-to-end script
against stand-ins for the model providers, Telegram, MCP servers and the
other services; little has run yet against the real ones.
[Overview](docs/overview.md) says what is tested and how, and
[Limits](docs/limits.md) what it does not do.

## Setup

You need Zig 0.17.1 to build it.

```
zig build -Doptimize=ReleaseSafe   # zig-out/bin/harness; put it on your PATH
harness init                       # asks which model provider, and whether it runs a home
harness secret add anthropic       # your key, typed and not shown; or set ANTHROPIC_API_KEY
harness run                        # keep it running
harness open                       # the desk app (harness-desk; see below)
```

`zig build` makes harness alone. `harness open` needs the desk app,
harness-desk, beside it: it is in the release archive, or build it in
desk-app/ ([Desk apps](docs/desk-app.md)). Until then use `harness chat`
in the terminal, or Telegram.

`harness init` offers Anthropic, OpenAI, OpenRouter, Ollama on this
computer and omnigate. Enter takes the one whose key variable is set,
else Anthropic. Without a terminal it asks nothing: `--provider NAME`
picks one (anthropic, openai, openrouter, local for Ollama, omnigate).
It then says the next steps itself.

The key is stored under the provider's name (`harness secret add openai`
for OpenAI). With no key stored, harness reads `ANTHROPIC_API_KEY` or
`OPENAI_API_KEY` from the environment of each command, so set it where
`harness run` starts. `harness doctor` says what is still missing.

Telegram is optional: `harness secret add telegram` (the bot token from
@BotFather), restart `harness run`, then `harness pair`. The release
packages on GitHub are a second way to get the binary. More in
[Setup](docs/setup.md). WhatsApp is optional too, through Meta's
Business Cloud API: [WhatsApp](docs/whatsapp.md).

## Three things to try

**A morning brief.** Add a section to `triggers.ini` in the data folder:

```ini
[morning]
at = 07:00
topic = Zig | https://ziglang.org/news/index.xml | search: zig release
```

Then send `/reload` in the chat. Or send `/trigger add` with the section
on the next lines. The `search:` part needs a Brave Search API key:
`harness secret add search`. More in
[Triggers and workflows](docs/triggers-and-workflows.md).

**A home butler.** With Home Assistant and homemcp: build
[homemcp](https://github.com/Legatia/zigworks/tree/main/homemcp) (or take
it from its release archive) and put it next to harness or on your PATH;
for a car, carcloud the same way.

```
harness init --butler     # quiet hours on, the butler's manner, the errands skill
harness secret add ha     # a long-lived access token from Home Assistant
harness run
```

Then send `/setup home` in the chat, and `/setup car` if your car is on
Smartcar (after `harness secret add smartcar`). More in [The home butler](docs/butler.md) and
[TESTERS.md](TESTERS.md).

**Planners.** Build [planmcp](https://github.com/Legatia/zigworks/blob/main/planmcp/README.md) and put it on your
PATH. Then:

```
harness mcp add plan -- planmcp
harness skill add PATH/planmcp/skills
```

Add `reads = hints` to the `[plan]` section of `mcp.ini` by hand, never
`own = yes`, and send `/reload`. More in
[Skills and planners](docs/skills.md#planners).

## Reference

Each file names the sections it holds.

- [Overview](docs/overview.md): what harness does, the diagram, and what
  is tested.
- [Setup](docs/setup.md): Quick start; Coming from Hermes; Setup files; Build.
- [Models](docs/models.md): Models and providers; Private conversations;
  Settings of before: `[route]`.
- [The data folder](docs/data-folder.md): The data folder; How the
  settings files read; Settings from the command line.
- [The gate](docs/gate.md): The gate; Sections.
- [Prompt injection](docs/security-and-injection.md): Prompt injection;
  Your own settings: `harness audit`; Receipts: `harness receipt`.
- [The log](docs/log.md): The log.
- [Conversations](docs/conversations.md): Conversations; Topics; Inbox;
  Quiet hours.
- [Agents](docs/agents.md): Persona; Agent definitions.
- [Self-change](docs/self-change.md): The record of changes; Standing
  permissions; Goals; Tools the agent writes.
- [Helpers](docs/helpers.md): Helpers; Jobs; Workers; Races; An agent in
  an Epeaky den; Helpers main manages, and the Work topic.
- [Your editor](docs/acp.md): `harness acp`, harness as an agent of Zed
  or another editor that speaks ACP.
- [Memory](docs/memory.md): Memory.
- [Triggers and workflows](docs/triggers-and-workflows.md): Triggers;
  Workflows; Instances; The gate (of a workflow); Commands and the tool.
- [Skills and planners](docs/skills.md): Skills; Planners.
- [MCP](docs/mcp-and-connectors.md): MCP; Adding servers: `harness mcp
  add` and `harness mcp import`; Servers at a url; Signing in;
  Connectors: the directory; Services with a client you make; Google;
  Reads that ask no one; Money; For other agents (the proxy).
- [Research, media and logins](docs/tools.md): Research; Media; Logins.
- [Documents](docs/documents.md): Documents; Reading; Files that come
  in; Forms and packets.
- [Desktop use](docs/desktop.md): Desktop use (deskmcp).
- [Apps](docs/apps.md): Apps.
- [The desk](docs/desk.md): Desk; Speech; The desk's paths; Avatar
  packs; Fitting; What the desk's page needs; An eyes-closed version;
  Checking a pack; The head file; What isn't shipped yet.
- [Desk apps](docs/desk-app.md): Desk app (macOS); Desk app (Windows);
  Desk app (Linux).
- [Voice](docs/voice.md): Voice notes; Home Assistant's voice; Saying
  things on the house's speakers; A voice on this computer.
- [Household](docs/household.md): Household.
- [The home butler](docs/butler.md): Home butler; The diary; Away and
  travel; The door; Emergencies; Health, habits and the evening;
  Birthdays.
- [Mail](docs/mail.md): Mail.
- [WhatsApp](docs/whatsapp.md): WhatsApp; Setup; How it works; The
  24-hour window; Not supported.
- [Errands](docs/errands.md): Errands and upkeep; Lists; Reorders (from
  before); Deliveries; The errands skill; Upkeep.
- [Cases](docs/cases.md): Cases; Company agents.
- [Folders and environments](docs/folders-and-environments.md): Folders;
  Where commands start, and their variables; Snapshots; Undo;
  Environments.
- [Commands](docs/commands.md): Commands, in the chat and on the command
  line.
- [Limits](docs/limits.md): Limits.
