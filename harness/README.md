# Gweyn Harness

A personal agent that runs on your own computer. You talk to it in its
own window, the desk. It does research, sends a morning brief on the
topics you follow, runs scheduled tasks, uses the services you connect,
and remembers what you ask it to. You can talk to it in one
conversation about everything: it keeps the subjects apart itself, so a
new subject needs no new chat. Every action it takes passes one gate,
which asks you before anything risky, and is written to one log you can
check.

It is one program for macOS, Linux and Windows, by
[Gweyn Research](https://gweyn.si), under the MIT licence. It has no
account and no server of ours: it calls a model with a key of your own.
The command, its settings and its folders are named `harness`.

**State: 0.5.1, early.** It passes its own tests on the three systems,
and it has seen little real use yet: [what has met the real
thing](#what-has-met-the-real-thing) says exactly how little.
[Limits](docs/limits.md) says what it does not do, and
[the changelog](CHANGELOG.md) what each release changed.

Invited to test it? [Trying Gweyn Harness](docs/trying-it.md) walks through a first hour.

## Get it

**1. Download the desk app** for your system from
[gweyn.si](https://gweyn.si/#install) or from the
[releases](https://github.com/Legatia/zigworks/releases) (the newest
`harness-v…` entry). It is one download: harness itself is inside.

| System | File | The first start |
|---|---|---|
| Windows 10 and 11 | `harness-desk-VERSION-windows.zip`: unpack it anywhere, start `harness-desk.exe` | Not signed yet: "Windows protected your PC" › More info › Run anyway |
| macOS 12 and later | `harness-desk-VERSION-macos.zip`: move `harness-desk.app` to Applications | Not notarised yet: System Settings › Privacy & Security › Open Anyway |
| Linux, x86_64 | `harness-desk-VERSION-linux-x86_64.tar.gz` | Needs GTK 3 and WebKitGTK 4.1 from your system |

Every file has a `.sha256` beside it. [Desk apps](docs/desk-app.md) has
the details for each system.

**2. Have a model key ready.** Harness calls a model you choose and you
pay its provider for what you use. A Claude or ChatGPT subscription is
not a key: [A model key](docs/keys.md) says where one is made, in about
five minutes. A model on your own computer (Ollama) needs none.

**3. Start it.** The app shows "Set up": pick the provider, Continue, and
type the key into the field it opens. The key goes to your system's key
store. Then the desk opens, and you can write to it.

If the newest release is older than the version this page names, this
page is ahead of the download: read the docs at that release's tag on
GitHub (`harness-vVERSION`), or build from source. The desk downloads
carry the app, harness and the licence, no docs; the command-line
archives (`harness-VERSION-…`) have `README.md` and `docs/` inside.

## From the command line

The same without the app, from the `harness-VERSION-…` archive or your
own build:

```
harness init                       # asks which model provider (see below)
harness secret add anthropic       # your key, typed and not shown; or set ANTHROPIC_API_KEY
harness run                        # keep it running
harness open                       # the desk app (harness-desk), if it is beside harness
harness chat                       # or talk to it in this terminal
```

`harness init` offers Anthropic, OpenAI, OpenRouter, Ollama on this
computer, omnigate and Venice. Enter takes the one whose key variable is set,
else Anthropic. Without a terminal it asks nothing: `--provider NAME`
picks one (anthropic, openai, openrouter, local for Ollama, omnigate,
venice).
It then says the next steps itself, and `harness doctor` says what is
still missing.

To build it you need Zig 0.17.1 and nothing else:

```
zig build -Doptimize=ReleaseSafe   # zig-out/bin/harness; put it on your PATH
```

`zig build` makes harness alone; the desk app is built in desk-app/
([Desk apps](docs/desk-app.md)). More in [Setup](docs/setup.md).

Telegram is optional, for your phone: `harness secret add telegram` (the
bot token from @BotFather), restart `harness run`, then `harness pair`.
WhatsApp is optional too, through Meta's Business Cloud API:
[WhatsApp](docs/whatsapp.md). On a Mac, so is iMessage, through the Mac's
own Messages app: [iMessage](docs/imessage.md). All are experimental
(below).

## What it holds back

Harness acts for you, so what matters is what stops it.

- **One gate.** Every tool call is allowed, asked or refused by your
  rules before it runs ([The gate](docs/gate.md)). Out of the box its
  commands run in a sandbox without the network and it writes files only
  inside its own workspace. A command on your machine itself, a download
  and a change to its own setup are asked. A tool of a connected service
  is asked too, except a read: the directory's connectors say
  `reads = hints`, so a tool the service marks read-only runs without a
  question in a run you watch, until the run has read outside text from
  somewhere else ([Reads that ask no one](docs/mcp-and-connectors.md#reads-that-ask-no-one-reads-)).
  A tool that moves money is asked every time.
- **Purchases.** With the spendmcp connector (`harness connect
  spendmcp`), the agent records a purchase and keygate opens a checkout
  window on this computer, where keygate fills your card and you press
  Pay. Opening that window is asked every time, and refused while away
  mode is on. `web`'s `hand_over` gives the shop's cookies for one request
  to spendmcp, and the agent sees only how many. While the window is
  open, harness refuses its own desktop control (a live session's
  actions, and every call to kvmmcp, deskmcp and headsight). A picture
  that shows a card number is not sent to the model, nor any of its
  text ([Purchases](docs/mcp-and-connectors.md#purchases-spendmcp)).
- **Clouds.** AWS, Azure and Google Cloud through their own MCP
  servers, each as a read-only connector and a separate one for changes.
  Calls that may destroy or cost something are asked every time and
  refused where nobody watches; a `gcloud` command is asked every time
  unless it only reads. The `cloud-ops` skill finds idle and forgotten
  resources and proposes changes one at a time
  ([Clouds](docs/mcp-and-connectors.md#clouds-aws-azure-and-google-cloud)).
- **Text it did not get from you is not obeyed.** After the agent has
  read a page, a file or a mail, calls that could carry your data out or
  change your setup are asked or refused, whatever the text said
  ([Prompt injection](docs/security-and-injection.md)).
- **Check it yourself.** `harness audit` puts the calls a hostile page
  would ask for to the gate as your rules set it, and lists any that
  would run without a question. On a fresh install none does.
- **One log.** Every action and every decision of the gate is a line in
  a hash-chained log (`harness log verify`), and `harness receipt` gives
  a signed record of one call.
- **Yours.** No telemetry and no account. [Privacy](docs/privacy.md) says
  what leaves your computer and when; [SECURITY.md](https://github.com/Legatia/zigworks/blob/main/SECURITY.md) says
  how to report a flaw.

## What has met the real thing

Tests here run against stand-ins: small programs that answer as the real
service would. This table says what has also run against the real
service. "Experimental" means it has not: it may fail on first contact.

| Part | State |
|---|---|
| The gate, the log, the sandbox, memory, schedules, workflows | Unit tests and an end-to-end script on macOS, Linux and Windows, in CI on every change |
| The desk and `harness chat` with a real model | One day's use on Windows 11 with Anthropic's models, in November 2026, before the gate and memory were reworked. Not yet on macOS or Linux |
| The released packages | The Windows and Linux desk packages of 0.4.1 were each started once, up to the key field. No first conversation has been had on a released package yet |
| Connectors (131 services) | More than ten were signed in to for real and listed their tools (Notion, Cloudflare, Miro, Box, HubSpot, Asana, PagerDuty and Zoom among them). No tool of a connector has been called on a real account. Experimental |
| The proxy for other agents | Claude Code and Hermes connected and listed tools. No tool call. Experimental |
| Downloads (`download`) | Run with the real yt-dlp and gallery-dl |
| One conversation for every subject (matters) | Stand-in model only: no real model has filed a turn yet. Experimental |
| Lessons from your corrections, and goals in your own conversations | Stand-in model only: no real model has proposed a lesson or noted a goal from a conversation yet. Experimental |
| The agent's promises, putting things in order (`/order`), what it has earned (`/record`), how it writes to you, acting without being asked, and talking back (opt-in) | Stand-in model only: no real model has recorded a promise, done a review, marked what it did not check, acted unasked under these instructions or made an objection yet. Experimental |
| Telegram | Stand-in only: it has not met a real bot. Experimental |
| WhatsApp | Stand-in only: it has not met Meta's API. Experimental |
| Your phone rung for an urgent alert, calls to your number answered, and try calls for showing it (Twilio) | Stand-ins only: it has not placed or taken a real call or met Twilio's ConversationRelay. Experimental |
| iMessage (macOS) | Stand-ins only: a made-up Messages database and osascript; it has not met the real Messages app. Experimental |
| Your editor (`harness acp`) | Stand-in only: it has not met Zed or another editor. Experimental |
| Workers (other coding agents) | Five real agents were started and answered; none was signed in, so no job has run. Experimental |
| Voice notes, speech | Stand-ins only. Experimental |
| Purchases (spendmcp, keygate's checkout window, `hand_over`, card numbers in pictures) | Stand-ins for spendmcp and keygate only, and Chrome headless on a local test page: no real shop, card or checkout window. Experimental |
| Mail, calendar, parcels, planners | Stand-ins and recorded answers only. Experimental |
| The home butler (Home Assistant, a car, the door, emergencies, medication reminders) | Stand-ins only: no real home, lock, valve or car. Experimental, and not for anything your safety depends on |

[Overview](docs/overview.md) has the long form. If you try a part marked
experimental, a report of what happened is the most useful thing you can
send: `harness report` writes one file for it
([CONTRIBUTING.md](https://github.com/Legatia/zigworks/blob/main/CONTRIBUTING.md)).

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
- [A model key](docs/keys.md): where a key is made, what it costs.
- [Privacy](docs/privacy.md): what leaves your computer, what is kept
  on it, who can reach harness.
- [Setup](docs/setup.md): Quick start; Coming from Hermes; Setup files; Build.
- [Models](docs/models.md): Models and providers; Private conversations;
  Settings of before: `[route]`.
- [The data folder](docs/data-folder.md): The data folder; How the
  settings files read; Settings from the command line.
- [The gate](docs/gate.md): The gate; Sections.
- [Prompt injection](docs/security-and-injection.md): Prompt injection;
  Your own settings: `harness audit`; Receipts: `harness receipt`.
- [The log](docs/log.md): The log.
- [Conversations](docs/conversations.md): Conversations; One conversation, every subject; Topics; Inbox;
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
  Reads that ask no one; Money; Purchases: spendmcp; For other agents
  (the proxy).
- [Research, media and logins](docs/tools.md): Research; Media; Logins.
- [Deep research](docs/research.md): `/deep` and `harness research`: many searches, pages read in full, a cited report (phase 1, not yet run against a real search engine or model).
- [Documents](docs/documents.md): Documents; Reading; Text in pictures;
  Files that come in; Forms and packets.
- [This computer](docs/computer.md): The reading; A trigger for it;
  Staying awake; Waking for a set time; What `harness doctor` says.
- [Desktop use](docs/desktop.md): Desktop use (deskmcp).
- [Apps](docs/apps.md): Apps.
- [The desk](docs/desk.md): Desk; Speech; The desk's paths; Avatar
  packs; Fitting; What the desk's page needs; An eyes-closed version;
  Checking a pack; The head file; What isn't shipped yet.
- [Desk apps](docs/desk-app.md): Desk app (macOS); Desk app (Windows);
  Desk app (Linux).
- [Your phone](docs/phone.md): a call to your own number when an urgent
  alert has had no answer; What a call is; What it needs; Settings.
- [Voice](docs/voice.md): Voice notes; Home Assistant's voice; Saying
  things on the house's speakers; A voice on this computer.
- [Household](docs/household.md): Household.
- [The home butler](docs/butler.md): Home butler; The diary; Away and
  travel; The door; Emergencies; Health, habits and the evening;
  Birthdays.
- [Mail](docs/mail.md): Mail.
- [WhatsApp](docs/whatsapp.md): WhatsApp; Setup; How it works; The
  24-hour window; Not supported.
- [iMessage](docs/imessage.md): iMessage; What it needs; Setup; How it
  works; Questions; Privacy; What harness never does; Not supported.
- [Errands](docs/errands.md): Errands and upkeep; Lists; Reorders (from
  before); Deliveries; The errands skill; Upkeep.
- [Cases](docs/cases.md): Cases; Company agents.
- [Folders and environments](docs/folders-and-environments.md): Folders;
  Where commands start, and their variables; Snapshots; Undo;
  Environments.
- [Commands](docs/commands.md): Commands, in the chat and on the command
  line.
- [Limits](docs/limits.md): Limits.
- [Changelog](CHANGELOG.md): what each release changed.
