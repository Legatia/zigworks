# Privacy

What harness keeps, where, and what leaves your computer. This is a
description of the program as it is built, not a legal policy: harness
runs on your machine, and its makers run no service it reports to.

## In short

- Harness has no account with us and sends us nothing: no telemetry, no
  analytics, no crash reports, no check for a new version.
- With no key stored and nothing set up, it contacts no one.
- Everything it keeps is in one folder on your computer, the data
  folder. Deleting the folder (and the stored secrets) removes it all.
- What you say to it goes to the model provider you chose, because a
  model has to read it to answer. That is the main thing that leaves.
- The desk is a page served by harness to this computer alone
  (127.0.0.1). It loads nothing from the internet.

## What leaves your computer, and when

Each row happens only after you set that thing up.

| To | What goes | When |
|---|---|---|
| Your model provider (Anthropic, OpenAI, OpenRouter, opencode, Venice, an omnigate or gateway of yours; Venice passes its "anonymized" models' requests on to their makers, [Models](models.md)) | The conversation, harness's instructions to the model, what tools returned (pages read, files read, command output), and pictures or PDFs you allow it to read. Your key, as a header | Every model call, once a provider and its key are set |
| A model on your own computer (Ollama, or another server at 127.0.0.1) | The same, and it stays on the machine | If you choose it, or for private conversations ([Models](models.md)) |
| Brave Search | The search words | When the agent searches, with a search key stored |
| The sites the agent reads | An ordinary web request, straight from your computer | `fetch`, `browse`, `download`, feeds and pages your triggers watch. Each passes the gate |
| Telegram | Every message between you and the bot, buttons, files, voice notes. By default also a quiet echo of what you type on the desk (`[desk] echo`) | With a bot token stored |
| Meta (WhatsApp Business Cloud API) | Every message on that channel | With `[whatsapp]` set up and its secrets stored |
| Apple (iMessage, through this Mac's Messages app) | Every message on that channel, as any iMessage. harness reads this Mac's Messages database, which Full Disk Access opens with every other file of your account ([iMessage](imessage.md)) | With `[imessage] on`, on macOS |
| A transcription service (`[voice] provider`) | The audio of a voice note or of the desk's microphone | Off by default. A local whisper server keeps it on the machine ([Voice](voice.md)) |
| A speech provider (`[desk] speak = openai` or `gemini`) | The text of the reply to be read aloud | Off by default. `browser` uses your system's own voices |
| A connector or MCP server (GitHub, Notion, Google and the rest) | What each tool call carries, to that service only | After `harness connect NAME` or an entry in `mcp.ini` |
| Your mail and calendar servers, Home Assistant, your car's cloud | What the tools for them send | After `/setup mail`, `/setup calendar`, `/setup home`, `/setup car` |
| A parcel carrier (InPost, DPD, GLS) | The tracking number | For parcels you asked it to follow, or found in your mail once a mailbox is set up |
| An embeddings service (`[memory] embeddings`) | The text of memory items and of your message, to rank memory | Off by default ([Memory](memory.md)) |
| GitHub | A download of the repository you named | `harness skill add` with a GitHub link |
| A worker you start (Claude Code and other agents over ACP) | The task you give it. The worker then talks to its own model with its own settings | When you hand a job to a worker ([Helpers](helpers.md)) |

The connectors directory, the desk's page, its fonts and its scripts are
inside the program. None is fetched.

**Private conversations.** `/private on` keeps a conversation out of
memory and leaves only sizes and keyed hashes of it in the log. It holds
for what is sent after it: a message sent before it, even one that still
waits in line, is in the log with its words. The words you deny a call
with there are in no file, a workflow's or a job's own record included;
of an "Always" the log keeps that it was given, and the line itself is
in `rules`. What is said there still goes to your model provider, unless
you set `private_model`: then every model call of that conversation goes
to that model alone, with no fallback. Transcription, speech and tool
calls are not rerouted by it. [Models](models.md#private-conversations)
has the exact rules, and `hide`, which swaps names you list for
placeholders before a call leaves.

**What the gate has to do with it.** A page or a mail the agent reads can
ask it to send your data somewhere. The gate is what stands in the way:
after text you did not type, calls that could carry data out are asked
or refused. [Prompt injection](security-and-injection.md) says what is
held and what is not.

## What is kept on your computer

The data folder is `%LOCALAPPDATA%\harness` on Windows and
`~/.local/share/harness` elsewhere ([The data folder](data-folder.md) has
the full list).

| What | Where | Holds |
|---|---|---|
| The log | `log/actions.jsonl` | Every action: your messages, the answers, each tool call with its input and result, each decision of the gate. Fields are cut at 2 KB. Lines are chained by hash, so a change shows (`harness log verify`). Private conversations leave sizes and keyed hashes only |
| Conversations | `state/contexts/` | Each turn, so a conversation continues after a restart. Private turns are not kept |
| Memory | `memory/` | What you asked it to remember, one plain file per item |
| Settings | `config.ini`, `rules`, `triggers.ini`, `mcp.ini` and the others | No secrets |
| The record of changes | `state/changes` | What the agent changed about its own setup, and how it was allowed |
| Browser profiles | `profiles/` | Cookies of the logins you gave the agent |
| Secrets (keys, tokens, passwords) | The macOS Keychain, Windows' Credential Manager. On Linux, files in `secrets/` that only your user can read; they are not encrypted | Never written to the log or to a settings file. Masked wherever they would appear |

The audio of a voice note is not written to disk.

Nothing here is encrypted by harness itself. Someone with your user
account on the computer can read the folder. Disk encryption (FileVault,
BitLocker, LUKS) is what protects it when the computer is off.

## Who can reach harness

- The desk's server listens on 127.0.0.1 only. There is no setting that
  opens it to the network. It refuses requests that name another host or
  come from another site, and a visit needs a code made at each start.
- The proxy for other agents on this machine listens on 127.0.0.1 only.
- Two listeners can be given an address on your home network, and are
  off until you set them up: Home Assistant's voice agent and WhatsApp's
  webhook. `0.0.0.0` is refused for both.
- WhatsApp's webhook must be reachable from the internet: Meta posts to a
  public https address, so you put it behind a tunnel or reverse proxy of
  your own ([WhatsApp](whatsapp.md)). Anyone can then send it requests;
  harness takes only posts signed with your app secret, and answers only
  your numbers and your members'.
- In Telegram, only the account you paired is heard, and the people of
  your household you add ([Household](household.md)). Messages from
  anyone else are dropped and logged.

## Removing your data

Stop harness (`harness stop`), then delete the data folder. On macOS and
Windows the secrets are in the system's store: `harness secret list`
names the ones your current settings use (the model, bot and search keys,
providers' keys, MCP servers' secrets and sign-ins) and `harness secret
rm NAME` removes each one; `harness login list` and `harness login rm
NAME` do the same for the agent's own logins. Do that before deleting the
folder. A secret stored for a setting you have since removed is not
listed: remove it by its name, or find it in the Keychain (service
`harness` or `harness-…`) or the Credential Manager (`harness:NAME` or
`harness-…:NAME`). On macOS the desk app keeps its window's size and
place in its preferences, outside the data folder: `defaults delete
io.github.legatia.harness-desk` removes them
(`~/Library/Preferences/io.github.legatia.harness-desk.plist`). If you
turned on Open at login, turn it off first (`harness autostart off`): it
is a file or a registry value outside the data folder ([The
desk](desk.md) names it). What a provider, Telegram or a connected
service received is theirs to delete, under their own terms.

## What we have not checked

- The web views the desk app uses (WebView2 on Windows, WebKit on macOS
  and Linux) and the headless Chrome behind `browse` are other people's
  programs. Harness gives them only its own page or the page asked for;
  whatever they send on their own account is outside what we tested.
- With `[desk] speak = browser`, the voice is one your system offers.
  Some systems offer voices that are computed online.
- The companion programs (mailmcp, calmcp, homemcp, carcloud, planmcp,
  xmcp, smsmcp, callmcp, paymcp, yieldmcp) and the download programs (yt-dlp,
  gallery-dl) contact the services they are for. With callmcp and a
  hosted speech service, both voices of a call go to that service.

## The website

gweyn.si is a static site with no analytics script; its host sees the
requests any web server sees. Its assistant runs in your browser: a key
you type there stays in that browser and goes only to the provider you
choose.
