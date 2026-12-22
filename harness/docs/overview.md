# Overview

By Gweyn Research. The command, its settings and its folders are named
`harness`, and the text below calls it that.

A personal agent you talk to on the desk, its own window, or in the
terminal. Telegram, WhatsApp and your code editor are further ways in,
still experimental (see State below); in Telegram it answers in your
chat with the bot or in a topic of it per subject, in writing or with
voice notes. It does research, hands
parts of a job to helpers that work in parallel, sends a morning brief on
the topics you follow, runs scheduled tasks, watches feeds, pages, folders
and MCP servers with triggers, runs workflows (steps with their state on
disk, waiting for a time, an event or your approval), uses MCP servers
(programs it starts, or servers at a url with a token or a sign-in) and
saved skills, remembers what you ask it to, and can search every earlier
turn.
During quiet hours what is not urgent comes without a sound.
People of your household you add can ask it too, in their own chat with
the bot or a group, within what you allow ([Household](household.md)), anyone
at home can speak to Home Assistant's voice satellites and hear it
answer ([Home Assistant's voice](voice.md#home-assistants-voice)), and with Home Assistant (through
homemcp) and a car on Smartcar (through carcloud) it runs a home: set up
in the chat, with routines that ask with one tap before a lock or a valve
([Home butler](butler.md#home-butler)); an urgent alert you don't answer goes to your
household in turn ([Emergencies](butler.md#emergencies)). With your calendar (through
calmcp) it keeps the day: today's events in the morning summary, when to
leave, a note before a meeting, and changes
only when you say ([The diary](butler.md#the-diary)). While you're away it watches the
doors, makes the house look lived in and says one line at 20:00, and your
trips get their check-in, the time to leave for the airport and the
evening before ([Away and travel](butler.md#away-and-travel)); a ring at the door says who it
probably is ([The door](butler.md#the-door)). It keeps the household's shopping
lists, follows your parcels, and reminds you of the boiler's service and
the car's insurance ([Errands and upkeep](errands.md)). It reminds you of your
medication with one tap to mark it taken, suggests at most once a week to
do by itself what you ask the home for every day at the same time (and
does it only after your Yes), and in the evening says what tomorrow holds
([Health, habits and the evening](butler.md#health-habits-and-the-evening)).
Every action it takes, and every
action of its helpers, passes one gate and is written to one log you can
check.

```
the desk ⇄ ┐
terminal ⇄ ┤                          ┌─ shell, files, fetch, browse, web, search
Telegram ⇄ ┼─► agent ─► gate ─► tools ┼─ MCP servers (money tools: asked every time)
triggers ──┘    │  ▲  ▲   │           └─ delegate ─► helpers ─► gate ─► tools
                ▼  │  │   ▼
          models   memory skills  action log
```

WhatsApp and an editor (`harness acp`) come in where Telegram does.

What the agent is, and what each helper is, is a file you can read and
change: `agents/main.md`, `agents/helper.md`, and any others you add
([Agent definitions](agents.md#agent-definitions)).

One binary for macOS, Linux (x86_64, arm64) and Windows (x86_64), about
8 MB stripped, nothing beyond the Zig
standard library (and the system's Security framework on macOS). Models
are reached with a key of your own at Anthropic, OpenAI, OpenRouter or
OpenCode Zen, at Ollama on your computer, or through
[omnigate](https://github.com/Legatia/omnigate) or any gateway that
speaks the Anthropic Messages or OpenAI Chat Completions format (see
[Models and providers](models.md), and [A model key](keys.md) for where a
key is made).

## State

0.5.1 is early software. In short: the desk and the terminal with a
model key of your own are the part that has had real use, one day of it.
Telegram, WhatsApp, the editor, workers, voice, mail, the calendar and
everything of the home butler have met only stand-ins of their
services; connectors have been signed in to and not yet used. All of
these are experimental. The README's table [What has met
the real thing](../README.md#what-has-met-the-real-thing) is the short
form; the long form follows.

**Tested by its own tests: 2,246 unit tests, on macOS, Linux and
Windows (some are for one system only, or need a browser or the
network, and are skipped elsewhere), among them the browser
and login tests against headless Chrome and local pages, and an
end-to-end script (159 checks in a run on macOS with no companion
program built; a few are skipped on Windows) that drives the real binary against
stand-ins for omnigate and the other model providers, Telegram (voice
notes and their files too), a transcription service, feeds, search, three
MCP servers run as programs (one a shop's money tool, asked every time), and MCP
servers at a url with a token or a sign-in (with a stand-in authorization
server and browser); with homemcp and carcloud built (HOMEMCP_BIN,
CARCLOUD_BIN), 28 more: an event pushed by homemcp, and the butler's
setup in the chat and each routine (the leak's fallback turned on, a
smoke alarm going off and answered with I'm on it, a ring at the door,
away mode with a door and a ring while away), against homemcp-sim and
carcloud-sim (stand-ins for Home Assistant and Smartcar), and Home
Assistant asking the voice agent (a test client sending what its
llama.cpp integration sends); with calmcp built (CALMCP_BIN), 5 more:
`/setup calendar` and a change asked and made, against calmcp-sim (a
stand-in CalDAV server). The diary has not met a real calendar yet, nor
mail a real mail server (mailmcp's own tests run it against its
stand-in); errands and upkeep (lists, parcels, the car's odometer) have
met only stand-ins: no real carrier's page or car.
Medication reminders, bedtime, habits, the evening message and the
butler's manner are tested by unit tests with a fake clock, a written log
and the stand-ins only: no real household or week of habits yet. Away
mode, trips and the doorbell are tested against stand-ins only (no real
doorbell, trip or airline yet). CI runs the tests on macOS, Linux and
Windows on every change. Emergencies
(escalation to the household, the leak's fallback, the smoke routine)
are tested against stand-ins only: no real household, alarm or valve
yet. Warming the car is tested against a stand-in of carcloud with a
Tesla (and carcloud's Tesla backend against its own stand-ins of Tesla's
API and tesla-http-proxy): no real Tesla yet. On Windows 11 the browser
and login tests also run, against Chrome 157, and the console, lock,
Credential Manager and process-cleanup checks were run by hand. With environments, apps, clones and safe state files
added, Windows 11 and Linux (WSL, bubblewrap 0.9, OpenSSH 9.6) pass their
unit tests and the end-to-end script; on macOS 15.7 the sandbox
(sandbox-exec) and APFS clone tests run with the rest. One day's use on
Windows 11, in `harness chat` and the desk app, was with a real model
(Anthropic's), in November 2026, before the gate and memory were
reworked; no real model has run on macOS or Linux. WhatsApp and
`harness acp` are tested by unit tests against stand-ins of Meta's API
and of an editor. Workers: five real coding agents were started on
Windows and answered, none signed in, so no job has run on one. Claude Code 2.1.322 and Hermes 0.21.3 have connected to
the proxy on macOS (Hermes listing its tools), with no model turn and no
tool call; Codex has not been tried. Of the connectors' 131 services,
more than ten were signed in to for real and listed their tools; no tool
of one has been called on a real account. Nothing has run
yet against a real omnigate, Telegram bot, WhatsApp number,
transcription service, Home Assistant, Smartcar or mail server; mail (the butler's address and your
mailbox) is tested against a stand-in of mailmcp, and mailmcp against
its own stand-in IMAP and SMTP server.** See [Limits](limits.md).
