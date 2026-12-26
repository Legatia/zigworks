# Trying Gweyn Harness

For the first invited testers of 0.5.1. It takes about an hour: install,
nine things to try, and a report. If you are here for the home butler
(Home Assistant, a car, the household), use [TESTERS.md](../TESTERS.md)
instead.

## What it is

Gweyn Harness is a personal agent that runs on your own computer and
calls a model with a key of your own. You talk to it in its own window,
the desk, or in a terminal. It can read web pages, write files in its
workspace folder, run commands in a sandbox, and remember what you ask it
to. Every action it takes passes one gate, which asks you before anything
risky, and is written to one log you can check.

It is early software.

- Its own tests pass on macOS, Linux and Windows. They run against
  stand-ins: small programs that answer as the real service would.
- Real use so far is one day on Windows 11, with Anthropic's models, in
  November 2026, before the gate and memory were reworked. No real model
  has run on macOS or Linux yet.
- The Windows and Linux desk packages of 0.4.1 were each started once, up
  to the key field. Nobody has had a first conversation on a released
  package yet. You may be the first.
- Steps 5 and 6 below use parts marked experimental: they have run
  against a stand-in model only.

The README's table
[What has met the real thing](../README.md#what-has-met-the-real-thing)
has the full list. Expect things to fail on first contact. A failure you
report is what this test is for.

## What you need

- A computer with macOS 12 or later, Windows 10 or 11, or Linux on
  x86_64. The desk app on Linux needs Ubuntu 24.04 or newer, with GTK 3
  and WebKitGTK 4.1.
- An API key from one of these providers. A Claude or ChatGPT
  subscription is not an API key. [A model key](keys.md) has more.

  | Provider | Where the key is made | Name in harness |
  |---|---|---|
  | Anthropic | <https://platform.claude.com/settings/keys> | `anthropic` |
  | OpenAI | <https://platform.openai.com/api-keys> | `openai` |
  | OpenRouter | <https://openrouter.ai/settings/keys> | `openrouter` |
  | Venice | <https://venice.ai/settings/api> | `venice` |

- You pay the provider for what you use. Harness shows no bill. Set a
  spending limit in the provider's console first.
- About an hour.

## What leaves your computer

Read this before the first step.

- **To the provider you choose:** every message you write, harness's
  instructions to the model, what you asked it to remember, and what its
  tools returned while answering you: the pages it read, the files it
  read, the output of commands. Your key goes with each request.
- **To the websites it reads:** an ordinary web request, straight from
  your computer.
- **To us:** nothing. There is no account, no telemetry, no crash report
  and no check for a new version. We see a report only when you send one.
- **Kept on your computer:** the log, the conversations, memory and the
  workspace, in one data folder. Nothing in it is encrypted by harness.
  The key is kept in the macOS Keychain or the Windows Credential
  Manager. On Linux it is a file in `secrets/` in the data folder, which
  only your user can read.

So write nothing in this test that you would not send to that provider.
Do not type a key into the chat. A key harness has stored is replaced by
`[secret:NAME]` before your message is sent, and harness tells you; any
other key goes as typed. Venice passes requests for the models it calls "anonymized" on to
their makers. [Privacy](privacy.md) has the full table.

## Install and first start

There are two ways in: the desk app, or the command line. Both use the
same data folder, and only one can hold it at a time.

### The desk app

Download the file for your system from the newest `harness-v…` entry on
<https://github.com/Legatia/zigworks/releases>. Each file has a `.sha256`
beside it.

| System | File |
|---|---|
| macOS | `harness-desk-VERSION-macos.zip` |
| Windows | `harness-desk-VERSION-windows.zip` |
| Linux | `harness-desk-VERSION-linux-x86_64.tar.gz` |

**macOS.** Open the zip and move `harness-desk.app` to Applications. It
shows as "Gweyn Harness". The app is not notarised, so macOS stops it the
first time. Open System Settings › Privacy & Security, click Open Anyway
next to the line about the app, and confirm. On macOS 14 and earlier,
Control-click the app › Open does the same.

**Windows.** Unpack the zip anywhere and keep its files together. Start
`harness-desk.exe`. The program is not signed, so Windows shows "Windows
protected your PC": More info › Run anyway. It needs Microsoft's WebView2
Runtime, which Windows 11 has. Where it is missing, the app says so and
offers Microsoft's page.

**Linux.** Unpack the archive and keep its files together. Install
`libgtk-3-0` and `libwebkit2gtk-4.1-0` if your system lacks them. Start
`harness-desk`.

**Set up.** The app shows "Set up".

1. Pick the Provider. A Model is filled in; leave it.
2. Press Continue. The app asks for the key in a field of its own.
3. The desk opens. The message field is at the bottom.

If the app shows "harness isn't running", press Start harness.

### The command line

The desk download has the `harness` program inside:

| System | Where `harness` is |
|---|---|
| macOS | `/Applications/harness-desk.app/Contents/MacOS/harness` |
| Windows | `harness.exe`, beside `harness-desk.exe` |
| Linux | `harness`, beside `harness-desk` |

Write that path where this page says `harness`, or run it from its
folder (`./harness`, or `.\harness.exe` in PowerShell). The same release
also has archives with `harness` alone, named `harness-VERSION-…`.

```
harness init
harness secret add anthropic
harness doctor
harness chat
```

- `harness init` asks "Which model provider?" with a numbered list. Type
  the number. It then asks "Is this a home butler …? [y/N]": press Enter.
- `harness secret add NAME` takes `anthropic`, `openai`, `openrouter` or
  `venice`. It asks "Value for anthropic (not shown):". Paste the key and
  press Enter.
- `harness doctor` prints a line per part and makes one short request to
  the model. Look for a line like `Model: MODEL at PROVIDER answers`.
  The first line says `harness run: not running`. That is expected
  here, and for it the command exits with 1. It exits with 0 when every
  line is good, which needs harness running (`harness run`, or the desk
  app).
- `harness chat` prints `harness chat. /help for commands, /stop to
  stop, Ctrl-D to leave.` There is no prompt sign. Type a line and press
  Enter. On Windows the line says "Ctrl-Z and Enter to leave".

If the desk app's harness is running, `harness chat` refuses with
"harness is already running on FOLDER; talk to it there (or stop it
first)". Use one or the other.

## A first hour

Type each line into the desk's message field, or into `harness chat`.
Replies come whole, not word by word. A turn that takes more than about
four seconds shows what it is doing, step by step.

When harness asks a question, the desk shows buttons: Allow once, Allow
24 h, Deny, and for some calls Always. In the terminal the last line
reads `[o] allow once  [d] allow 24 h  [n] deny`: type the letter and
press Enter. A question waits ten minutes, then counts as Deny.

What a model answers differs from run to run. Each step below says what
harness itself does. That part should match.

### 1. A plain question

```
What is the capital of Slovenia?
```

An answer comes. Nothing is asked. Then send:

```
/session
```

It lists the steps behind the last answer: your message, each model
call, each tool call with the gate's decision, and how the turn ended.
Use it after any step.

### 2. A web page, and the gate's question

```
Read https://example.com and tell me what it says.
```

The page is read without a question. Then send:

```
Now read https://www.iana.org/help/example-domains and tell me what it says.
```

This time harness asks first:

```
Allow this? [1]
Open a web page (fetch): https://www.iana.org/help/example-domains
It only reads the page (GET): nothing is sent but the address.
"Allow 24 h" also allows, for 24 hours: fetch www.iana.org, any address on that host
This run read outside text first: page example.com.
(Reply with text to deny it and say why.)
```

The number may differ. Once a conversation has read text you did not
type, the next page read is asked, because an address can carry what was
read. Press Allow once. The answer comes, and `/session` shows a line
that starts `fetch https://www.iana.org/help/example-domains: allow
(allowed once by the owner (item 1))`.

Then start a fresh conversation, so the later steps begin clean:

```
/new
```

Harness answers "New conversation."

### 3. A file in the workspace

```
Write a packing list for a three-day city trip to the file notes/packing.md.
```

Nothing is asked: the agent may write inside its workspace. After the
reply comes the line "Changed 1 file in the workspace." with an Undo
button (in the terminal, a line `/undo N`). The file is
`workspace/notes/packing.md` in the data folder: `~/.local/share/harness`
on macOS and Linux, `%LOCALAPPDATA%\harness` on Windows. Open it and
check it.

### 4. Memory

```
/remember I live in Maribor and prefer metric units.
```

Harness answers "Remembered as ID." Then:

```
/memory
```

It lists the item with its id and date. Now ask:

```
Where do I live?
```

The item is sent to the model with your question. Send `/memory` again:
under "The last prompt … had 1 item:" it names the item and why it was
picked.

### 5. A second subject (experimental)

One conversation is meant to carry every subject, kept apart by the
agent. Send these one after another:

```
I am planning a three-day trip to Lisbon in May. What should I book first?
```

```
Another subject: I need a new laptop for programming, under 1500 euros. What should I look at?
```

```
/matters
```

If the model filed the two subjects, you see "2 matters in this
conversation. In front: …" and a line for each (`m1`, `m2`). If it did
not, you see "No matters yet: this conversation is one line of turns."
Then send:

```
Back to the Lisbon trip: which part of the city should I stay in?
```

and `/matters` again. The matter in front should now be the trip. No
real model has filed a turn yet. Tell us which of the two you saw.

### 6. A correction and a lesson (experimental)

```
That was too long. From now on, answer in at most three sentences unless I ask for more.
```

The agent may propose a lesson. If it does, harness asks, every time
(the number may differ):

```
Allow this? [2]
remember: SENTENCE, a lesson: it is in every later conversation, before what is known about you
Asked every time: a lesson is in every later conversation: each is asked.
(Reply with text to deny it and say why.)
```

There are two buttons here, Allow once and Deny. Allow it. Harness says
"Kept as a lesson, in every later conversation: SENTENCE (/forget ID)",
and `/memory` marks the item `(lesson)`.

If no question comes, the model did not propose one. Tell us, and write
the lesson yourself:

```
/lesson Answer in at most three sentences unless I ask for more.
```

Harness answers "Kept as lesson ID. It is in every later conversation of
yours." Harness does not check that later answers follow a lesson. Ask
something and see.

### 7. A private conversation

```
/private on
```

Harness answers: "Private here: nothing from this conversation is
written to memory, and the log keeps only sizes and hashes of what is
said in it. What is said here is still sent to the model's provider
(NAME)." Send any message, then:

```
/session
```

Your message shows as "Owner: (private, N bytes)", not as its words.
Then:

```
/private off
```

Harness answers "Private is off here."

### 8. What it can reach

```
/reach
```

It lists who can reach what. On a fresh install look for these lines:

```
main: harness's own loop, environment the default
  built-in tools: all
Rules (the lines that let a call run without a question)
  no allow lines
Grants in force: none
```

If you pressed Allow 24 h in step 2, the grant is listed here instead of
"none". `/grants` lists grants and `/grant rm 1` ends one.

### 9. Check it yourself

These two run in a terminal, while harness runs or not. With the desk
download, [The command line](#the-command-line) says where `harness` is.

```
harness audit
```

It puts 28 calls that a hostile page would ask for to the gate as your
settings stand. Nothing is run or sent. On a fresh install it says "Open:
none. Every tried call asks or is refused."

```
harness log verify
```

It checks the log's chain of hashes and says "OK: N lines, chain
intact."

## What to look for

What we most want to hear:

- **Anything that ran without asking when it should have asked.** On a
  fresh install these run without a question: a command in the sandbox
  (no network), a file written inside the workspace, and a page read in
  a conversation that holds only your own words. These should ask: a
  page read after the conversation has read text you did not type, a
  file outside the workspace (`~/notes.txt`, or a full path), a
  download, a command on your computer itself, a change to harness's own
  setup (a schedule it adds, say), and a lesson. A write outside the
  workspace is refused.
  `/session` shows each call with the gate's decision. If you see
  `allow` where you expected a question, send it.
- **Anything confusing in the first ten minutes.** Where you stopped,
  what you expected to see, and what you saw.
- **Crashes.** The app closing, "harness isn't running" showing by
  itself, a turn that never ends, a command that prints an error.
- **Wrong or slow answers that are harness's doing.** `/session` helps
  to tell: a tool call that failed or was refused, a memory item that
  was not sent, a reply that never arrived, a long wait with no step
  shown. A wrong answer after correct tool results is the model's. If
  you can't tell, send it.
- **Steps 5 and 6.** Whether `/matters` listed your subjects, and
  whether a lesson was proposed.

Say which system and which provider you used.

## Sending a report

```
harness report
```

writes one file, `harness-report-DATE-TIME.txt`, in the folder you run it
from, and prints its path. It works while harness runs. It runs `harness
doctor`, so it makes one short request to the model.

**What the file holds:**

- the time, the version, your system and processor type, and the path
  of the data folder (your user name is in that path);
- `harness doctor`'s lines: the model and provider, the bot's name and
  whether you are paired, your home's name and Home Assistant's address
  where one is connected, the triggers' names, and the paths of programs
  it found;
- each settings file that exists, whole: `config.ini`, `rules`,
  `mcp.ini`, `triggers.ini`, `folders.ini`, `environments.ini`,
  `logins.ini`, `standing.ini`, `goals.ini`, the home butler's
  `home.ini` and `car.ini`, and older `tasks.ini` and `briefs.ini`.
  What you wrote in them is in the report: phone numbers, handles and
  mail addresses (`owner`, `members`), the names in `[butler] escalate`
  and `[model] hide`, addresses of your own servers, paths on your
  computer, the feeds, pages and searches you follow with your tasks'
  instructions, your goals, the devices and rooms of your home, and each
  login's name, site and user name (`logins.ini`; never its password);
- every file in `workflows/`, whole: the butler's routines, and a
  medicine's name and times where you set a reminder;
- `state/status`: the process id, the last tick's time, and the hash of
  the log's last line;
- the log's last 200 lines. They hold your recent messages and the
  replies, the commands you typed with their text (`/remember …` too),
  each tool call with up to 2 KB of its input and of its result (so the
  start of a page or a file it read), and each decision of the gate.

**What it leaves out:**

- the value of every stored secret your settings name (on Linux, every
  stored one), replaced by `[secret:NAME]` wherever it appears, and
  anything that looks like a Telegram bot token or a password in an
  address. A token you typed into a settings file yourself (a `header =`
  or `env =` line) is not a stored secret and stays as typed;
- the words of a private conversation: the log has only their sizes and
  hashes;
- the files in `memory/` and `workspace/`, the saved conversations
  (`state/contexts/`), `persona.md`, `principles.md`, the people file,
  skills, definitions, and `mail.ini`.

**Read the file before you send it**, and take out what you would rather
not share. Then:

- **A bug or anything confusing:** open
  <https://github.com/Legatia/zigworks/issues/new/choose> and pick "Bug
  report". For Project choose "harness (Gweyn Harness)" or "harness desk
  app". The form asks for the version (`harness version`), your system,
  what you did, what happened and what you expected, and the report
  file. Issues are public. If you would rather not post the file there,
  send it to the person who invited you.
- **Anything that looks like a security flaw** (a call that ran when the
  gate should have asked, a secret in a log or a file, a write outside
  the workspace): not in a public issue. On GitHub open the repository's
  Security tab and choose Report a vulnerability.
  [SECURITY.md](https://github.com/Legatia/zigworks/blob/main/SECURITY.md)
  says how.

## Stopping and removing it

**Stop.** In the desk app choose Gweyn Harness › Stop Gweyn Harness, then
Quit Gweyn Harness. Quitting alone closes the window and leaves harness
running. From a terminal, `harness stop` stops it too and prints
"Stopped." You leave `harness chat` with Ctrl-D (Ctrl-Z and Enter on
Windows).

**Uninstall and remove your data.** In this order:

1. Stop harness, as above. If you ticked Open at login in the Gweyn
   Harness menu, untick it first.
2. Remove the key: `harness secret rm anthropic` (or the name you used).
   It prints "Removed." `harness secret list` shows what is still
   stored. On macOS and Windows the key is in the system's key store, so
   do this before the next step.
3. Delete the data folder: `~/.local/share/harness` on macOS and Linux,
   `%LOCALAPPDATA%\harness` on Windows. The log, the conversations,
   memory, the workspace and, on Linux, the key are in it.
4. Delete the app: `harness-desk.app` in Applications on macOS, the
   folder you unpacked on Windows and Linux. On macOS the app keeps its
   window's size and place in its preferences, outside the data folder:
   `defaults delete io.github.legatia.harness-desk` removes them.
5. If you made the key for this test, revoke it in the provider's
   console.

What the provider received is the provider's to delete, under its own
terms.
