# harness: what is not built yet (2026-11-23)

Everything specced through 2026-11-23 is built and green in CI on Linux,
macOS and Windows (dcc2742): the platform gaps, the "close ones", the
butler's Parts 1–9. The butler's duties (emergencies, the diary, people)
and email are built and merged on harness-logins (2026-11-23), and so
are the household duties (away and travel, the door, errands, upkeep,
health, habits, the car's heating, the evening; 2026-11-24), not yet
pushed. This file lists what is not, in one place, with what each waits
on. Update it when something lands.

## Waiting on the owner's answers

| Gap | Question | Built meanwhile |
|---|---|---|
| Email | answered 2026-11-23: A (its own address) and C (your mailbox read-only + drafts, opt-in) | **built**: mailmcp, conversation `email`, `/setup mail`, `/setup mail mine` |
| Money from automation | Q2 answered 2026-11-24: "Move money with a budget" | **built (Part 1)**: a budget for routines (`budget_per_day`, `budget_per_month`), off until set; apps still asked; tool steps asked every time |
| Default environment for unattended runs | Q3 answered 2026-11-24: "Sandbox on priority" | **built (Part 2)**: a built-in `sandbox`; `[default] unattended`; refused, never the host, where no sandbox can be made |
| Apps opened from the phone | Q4: a TLS front (tailscale serve) or loopback only | loopback only |
| Hosted version | five questions in the hosted design (VMs, EU, one balance, support access, home connector) | design only |
| Messages to other people (WhatsApp, Signal, SMS) | Q5 answered 2026-12-03: Signal built; WhatsApp not (a personal account has no API, the business API needs a business account and a public server, unofficial clients break its terms and get accounts banned) | **built, against stand-ins only**: smsmcp. Text messages through the owner's own phone (2026-12-01) and Signal through signal-cli's daemon on the same machine (2026-12-03): contacts by name, asked per contact, limits, one contact on one channel, no fallback from Signal to a text message, groups and attachments not read. 2026-12-03 also a guest: a number that is not listed, texted once with `sms_guest` when the file says `guests = ask`, asked every time with the number and the text shown, text message only, replies read for 48 hours. Never run with a phone, signal-cli or a Signal account |
| Releases | tag one | release.yml for harness, homemcp, carcloud; nothing tagged |

## The butler, against a real one (Alfred)

| Duty | Status | Gap |
|---|---|---|
| Acting when the owner can't be reached | **built 2026-11-23** | — (escalation, the opt-in safe-direction fallback, smoke and CO watched) |
| Diary | **built 2026-11-23** | — (calmcp; agenda, leave-by, meeting preparation with what harness knows of the people, busy means quiet, changes asked) |
| People and occasions | **built 2026-11-23** | — (state/people, the people tool, occasions, keeping in touch, vCard import, calendar attendees) |
| Post and messages | email built (A and C); text messages and Signal built in smsmcp (asked per contact), against stand-ins only | a first run with a real phone and a real Signal account; WhatsApp (not built: no API for a personal account); groups and pictures |
| The door | **built 2026-11-24** | — (homemcp's doorbells, the Doorbell routine: who is there, the parcel the deliveries expect, urgent while away, [Unlock the door] only for a lock you let unlock) |
| Away and travel | **built 2026-11-24** | — (away mode: lived-in lights, doors urgent, the 20:00 line, the heating; trips from the calendar and travel mail, check-in, the airport's leave-by, the evening before, flight status only from a source) |
| Errands | **built 2026-11-24** | pay-per-call services (pay.sh, x402); a shop's website with a login (lists, reorders on the owner's tap, deliveries built) |
| A whole errand | **built 2026-12-03**, against stand-ins | work between turns; a reply read by itself; a payment linked to its errand; a first errand on a real phone line, text gateway, mailbox and calendar (the record, Contact them for exact calls, caps, the owner's choice or standing rule, waits, the diary entry linked: built; 2026-12-03 a candidate found by search is rung or texted as a guest, by number, asked at every call and never covered by Contact them: built, against stand-ins) |
| Learning from the owner's decisions | **built 2026-12-03** | patterns across calls; corrections said in plain chat or in a workflow's review; rules for members and schedules (repeats offered as an `[owner]` rule on Yes, correction notes in memory, `/learned`: built; no model is trained) |
| Habits | **built 2026-11-24** | — (one suggestion a week from the owner's own home_set calls, written only on Yes) |
| House upkeep | **built 2026-11-24** | manuals remembered (service dates by time and the car's distance, documents and warranties built) |
| Health | **built 2026-11-24** | wearable data (medication reminders with Taken, bedtime built) |
| Manner | **built 2026-11-24** | — (the butler preset, the evening message) |
| The car | partly | BMW CarData; an in-car box (research only); warming a Tesla built (carcloud through tesla-http-proxy, the warm-car routine) |
| Phone calls | rules built 2026-12-03 (`callmcp`), against a stand-in; the same day a carrier over SIP (UDP, G.711 µ-law) with speech through two HTTP services, and answering: REGISTER, an incoming call answered by the file's rules (hours, who, a ring delay, one call at a time), a fixed opening, a message taken by a fixed script with no model, or the call taken by the client through a resource it subscribes to (`call://incoming`, `call_take`). Run only against stand-ins on one machine | a first call, in either direction, through a real SIP provider with a real voice (none was ever tried); whether a real provider delivers calls to the registration and rings the owner's phone first; harness learning of a call and taking it (a trigger on `call://incoming` that calls `call_take` within `agent_s` was never tried; the default needs none, the tool takes the message itself); TLS and SRTP (signalling and sound go to the provider unencrypted); NAT cases beyond symmetric RTP and a registration kept open by an empty line (no STUN, no public address in the Contact); DTMF; summer time and days of the week for the hours; a run on Linux and Windows; the owner's check of recording, transcription and answering-machine law; a checked premium-rate table (2026-12-03: with `guests = ask` the agent brings numbers itself, and the table written from memory is what stands between it and a premium-rate number, after the owner's tap); guests on a real line (`call_guest`: built against stand-ins, never rung) |

## Platform pieces not finished

- **Apps (gap 8)**: the app server serves approved apps; their API (reads,
  acts, runs as `app:NAME`), `app_draft`/`app_save` and the review page,
  versions and forks, and the question bar are the Windows session's next
  item.
- **Hermes differentiators** (from the comparison): prompt-injection checks
  in the smoke script and a demo of the gate holding (built 2026-11-24:
  spec 2026-11-24-harness-injection-checks-design.md, plan
  2026-11-24-injection-checks.md); import of a Hermes setup and
  agentskills.io skills (built, below); the gate as an MCP proxy for
  other agents (built 2026-11-27: spec
  2026-11-27-harness-mcp-proxy-design.md, plan 2026-11-27-mcp-proxy.md;
  README, "MCP", "For other agents (the proxy)").
- **The gate tried against the owner's own settings** (2026-12-02).
  **Built:** `harness audit` (spec 2026-12-02-harness-audit-design.md).
  Added 2026-12-03: members', rooms', apps' and clients' runs, a
  definition's own environment, the budget for routines. Not built: a
  section for workers and jobs (another session's), an app's `run:` acts
  and files, a desk page, a schedule that runs it and tells the owner
  when something opens (doctor has its count in a line).
- **Receipts** (2026-12-03). **Built:** `harness receipt N`, `receipt
  verify FILE [--key HEX]`, `receipt key` and `/receipt [N]` in chat: one
  tool call's log lines, signed with a key the install makes (spec
  2026-12-03-harness-receipts-design.md). Not built: a signature or date
  from anyone else, rotation of the key, a receipt for a whole run, the
  rule's or grant's text, a page on the desk, a verifier outside harness.
- ~~Import of a Hermes setup and agentskills.io skills~~ **built
  (2026-11-24, platform/hermes-import)**: `harness import hermes` (memory,
  SOUL.md, skills, cron jobs, MCP servers, deny rules, the model; a plan
  first, no key copied) and `harness skill add|list|show|update|rm`
  (folders, GitHub repos, SKILL.md links). Plan
  `docs/superpowers/plans/2026-11-24-hermes-import.md`.
- **The router** (2026-12-03; the site: "decides, task by task, where the
  thinking happens"). **Built:** `[route]` in config.ini (places marked
  `own` or `hosted`, rules by private, outside text, unattended, who
  asked, a definition's model, size, a place not answering), listed
  values hidden before a hosted call and put back, `harness route`, the
  audit's "Where model calls go"
  (`2026-12-03-harness-router-design.md`). **Not built:** pairing devices
  with no account and a shared household machine (a place is a provider
  with an address); routing of calls outside a run (the memory writer,
  daily summaries, trigger checks, briefs); a tokenizer (size is bytes
  / 3); `[route]` in `harness config set`, `/status` and the desk's setup
  screen. Hiding is string matching: an inflected name is not caught.
  **Not tested in the world:** any real local model or second machine.
- **Personal memory models** (2026-12-03; the site: "a small model
  trained on your own devices … larger models ask it questions and never
  read the data themselves"). **Built:** the asking half: `[memory]
  keeper`, a model at an own place that reads the memory items and answers
  a run's questions (`memory_ask`), answers capped and counted
  (`2026-12-03-harness-memory-keeper-design.md`). **Not built:** training
  or adapting a model on the owner's data (none of it); a keeper over the
  log, the summaries or the people files; a limit across runs. A hosted
  model still learns what the answers say, and reads the pinned items.
  **Not tested in the world:** any real small model as the keeper.
- **`utc_offset` didn't follow daylight saving** (found by the Hermes
  import, 2026-11-24). **Built:** `[chat] utc_offset = auto` (the starting
  file's value) is the computer's zone at each use; a fixed `+HH:MM` is
  still one offset all year.
- **Private conversations on a local model** (from the fifteen-features
  list). **Built:** `[model] private_model = PROVIDER:MODEL`; every model
  call of a run in a private conversation goes there, with no fallback,
  and what was said while private is left out of what the other models
  are sent. Spec `2026-11-27-harness-private-model-design.md`, plan
  `docs/superpowers/plans/2026-11-27-private-model.md`. The desk app's
  "Provider and key…" screen sets it for a server of one's own that
  takes no key (the spec's "In the desk app's setup screen").

## Left out by builders (small)

Spoken replies (not built: Telegram's voice messages need Opus, and there
is no encoder in the tree); members' voice notes; the morning summary inside the
digest; ~~announcing on Echo or Nest; asking back in a room~~ (**built
2026-12-03**, spec 2026-12-03-harness-house-voice-design.md: an Echo as
homemcp's `kind = notify`, a Nest as a media player; nothing private said
aloud; a schedule's `announce`; one question back with a time limit;
against stand-ins only); ~~a voice in the house without Home
Assistant~~ (**built 2026-12-03**, spec
2026-12-03-harness-local-speaker-design.md: `[voice] here = on` says a
line on this computer's current sound output, so on a Bluetooth speaker
the system has selected, in `[desk] speak`'s voice, played by `afplay`,
`pw-play`, `paplay`, `aplay` or PowerShell; left out: choosing an output
device by name, a microphone, several speakers at once, volume; no real
player or provider was run, and nothing on Windows or Linux); sign-in from
chat and OAuth device or client-credential flows; OpenAI's Responses API,
Bedrock, Vertex, streaming, images; embeddings or an index for memory and
the log; trigger webhooks and websockets; snapshots around workflow tool
steps; `say` with files; Smartcar Connect in chat; routine times following
a later `/quiet`; listing the Keychain for `harness report`; a custom
Home Assistant integration; MCP sessions resumed after a dropped stream.

Emergencies: ~~`/setup` offering escalation (`[butler] escalate` is written
by hand)~~ (**built 2026-12-03**: `/setup escalate`, members only, asked
once; spec 2026-12-03-harness-setup-by-chat-design.md); a member reached in a group; members told what the fallback
did; a typed message without a reply as an acknowledgement; [I'm on it]
beside Undo; the fallback for a valve on a plain switch; `/alerts`.

Mail: `email` in `/conversations` and its own `/private`; files in the
email answer; ~~OAuth sign-in and token refresh for Gmail and Outlook (a
token from the environment)~~ (**built 2026-12-03**: `/setup mail signin`
with the owner's own OAuth client, tokens with the secrets, renewed by
harness; against the stand-in authorization server only, never Google or
Microsoft); a doctor line and report entry for mail.ini;
a harness smoke check against the real mailmcp; away mode beyond the
Leaving routine; a flight's times go to the calendar as the owner's (an
arrival in another zone is off by the difference); real servers' quirks
(Gmail labels as folders, no SPECIAL-USE or IDLE) untested.

Calendar: Microsoft 365 (no CalDAV); a Google refresh token through
setup (by hand; not shared with the mail sign-in of 2026-12-03: calmcp
renews its own token); new recurring events, moving a whole series, adding
attendees; past years' zone rules; the gate's question as a sentence; a
real maps server (a stand-in's travel time only).

People: the day's pass at the owner's own time (09:00 fixed); removing a
fact by the tool; importing while `harness run` runs; reminders for other
dates (name days kept, not reminded); a birthday missed while harness was
down; an [In touch] button; vCard 2.1's quoted-printable and `NOTE`,
`ADR`, `ORG`; people in the morning summary.

Away and travel, the door: a flight-status page as a source (an MCP
tool only); a calendar trip beyond tomorrow (calmcp's `cal://upcoming`);
lights at sunset (fixed evening minutes); away mode per person (the
house is empty or not); a delivery mail with no tracking number gives
the doorbell no hint (the hint is the deliveries', which keep only
parcels with a number).

Errands and upkeep: ordering through a shop's website with a login; a
room's speech adding to lists (it goes to the model, which has no list
tool); a list tool for the model; carriers' pages that need a browser
(DHL, UPS, Poczta Polska, FedEx give no status); a smoke check of a
carrier's page; with a Tesla, the daily odometer read (and the evening's
car line) get nothing while the car sleeps (`car_status` wakes it only
when asked).

Health, habits and the evening: reminders in the terminal's chat (main
only); a medication's history (by design); habits from tools other than
homemcp's `home_set`, across midnight, or of Home Assistant's own voice;
a weather MCP server (search and one model call instead); the evening's
leave-by from a maps server (`[butler] travel` only); ~~`/setup` status
lines for the evening and the manner~~ (**built 2026-12-03**); the preset in topics (main only).

The car's heating: signing Tesla's commands in Zig (tesla-http-proxy
does it); Tesla over BLE, Fleet Telemetry, `vehicle_data_cached`,
scheduled departure; `/setup car` for a Tesla (the car file and
`carcloud login` by hand; looked at 2026-12-03 and left: Tesla's sign-in
needs a client secret, a partner domain with a public key and the car
paired with it, none of which can be made or tried without the owner's
account); a harness smoke check of warm-car against the
real carcloud (unit tests with harness-fake's Tesla stand-in).

## The owner's direction on the app and hosting (2026-11-24)

- **The app is desktop first,** on the owner's own machine, where harness
  runs: "we don't rent server for clients". A design follows.
- **The phone is the chat:** Telegram now. WhatsApp as the owner's channel
  isn't built. Meta's Cloud API needs a public HTTPS webhook and a business
  account (the 0.2 design kept it for the hosted service). Without a server
  of ours, each owner would need a tunnel they run themselves, or an
  unofficial WhatsApp client. The unofficial client breaks WhatsApp's terms,
  and its accounts get banned. Open: which of the two, if any.
- **The hosted version** (`2026-11-22-harness-hosted-design.md`) is set
  aside: no servers rented for clients.

## The desk: decisions on 2026-11-24

- **A desktop app, not a page in a browser:** "It should be an desktop app,
  not on web." The design is being revised.
- **The female avatar is skipped for now:** "Skip female for now." Only her
  still exists (`Neon Butler Portrait (Female).jpg`).
- **Shipping the generated portraits and clips publicly** is the owner's call
  before a release.

## The desk: open after harness's side was built (2026-11-25)

- **The base head** (closed 2026-11-25): Face Cap's license was never
  verified, so the base head is now made from ICT-FaceKit (MIT) and
  committed (`harness/desk-assets/base-head.bin`, with `base-head-NOTICE.txt`). The fit
  is still checked by eye on few faces (the butler and one public-domain
  portrait).
- **The portraits' licensing** (the butler's stills): the owner's call before
  they ship in the release archive. Until then the butler is copied into
  `avatars/butler/` by hand for local use.
- **The female avatar** is skipped for now.
- **Exact lip-sync timing:** mouth shapes are estimated from the text and
  stretched to the voice; word-level timing is a later add-on.
- **An urgent alert's [I'm on it] on the desk. Built** for the desk as the
  only channel: the alert's message carries the button there. With
  Telegram set up it is pressed in Telegram, as every message's buttons
  are.
- **The fit's results** reach the page in the shape the desk expects
  (`head`, `eyes`, `eyemask`, `face.width`, `warnings`, `closed`), to be
  aligned with the avatar module when it lands.

## Fintech companies (2026-11-25): specced, nothing built

The owner asked what harness could be sold for to fintech companies and
to spec it: `2026-11-25-harness-fintech-design.md`. Three jobs (card
disputes, overdue invoices and failed subscription payments, business
customer onboarding), each prepared by harness and decided by a named
person. What harness lacks for them, in that file's build order: a run
against real providers; a payment connector and PDFs; scored runs on past
cases; more than one person with roles and sign-in, and a page for staff;
webhooks; PDFs and images read; register and screening connectors;
messages to customers under a plan approved once. Six questions for the
owner are at its end; none is answered. Revised the same night after a
search of what today's tools are said to get wrong: what is worth selling
is that a named person is shown the evidence and its gaps before anything
happens; self-hosting and the log support that; a scored run on real past
cases comes before any feature; a ledger connector is added for overdue
invoices.

## A business's money (2026-11-26): specced, nothing built

After the fintech research the owner concluded "it's not just for
fintech, rather a general b2b money tool" and asked for a spec:
`2026-11-26-harness-money-jobs-design.md`. Four packs on one runtime, in
the order earn, keep, save: a billing audit (what customers should be
paying and are not), disputes (from the fintech file), a payment-run
check (a wrong payment stopped before it leaves, past duplicates found),
and a bill watch (cloud and AI-model bills). One person uses it through
the desk app; every pack is read-only first; rules are code. What harness
lacks for it: findings with amounts and a page for them, file readers,
connectors for billing, accounting and cloud bills, and any run against a
real model or provider. Five questions for the owner are at its end.

## Business use (2026-12-03): three directions named, nothing built for them

The owner: "we should setup a potential about business use, not building
real features yet". The site has a "Business use" section that says these
are directions being weighed, not products:

- **A front office for one person** (a tradesperson, a small practice, a
  freelancer): calls placed, texts, mail, the diary, and what customers still
  owe (`paymcp`). The product as it stands. Lacks one real run of calls
  and texts, and answering calls that come in (not built).
- **Money checks**: `paymcp` (the money-jobs design, built). Lacks a run on
  a real business's accounts.
- **Proof of what agents did**: the gate, `harness audit`, `harness
  receipt`. Lacks several people with roles and sign-in.

Not decided: which of the three comes first, a price, who is asked first.

## Parked: AI avatar livestreams (owner, 2026-11-24: "not top priority")

Use case: a 24-hour AI avatar livestream that sells or chats.
Viewers' messages and gifts come in; the avatar answers aloud, moves,
changes outfits, and the picture goes out through OBS, RTMP or a
virtual camera to Douyin, Bilibili or YouTube. Projects the owner
pointed at:

- **lipku/LiveTalking** (Apache-2.0, 11k stars). The renderer, fully
  local: wav2lip, MuseTalk, ER-NeRF and Ultralight; a cloned voice;
  speech that can be interrupted; idle clips; WebRTC, RTMP or a virtual
  camera. It runs on an RTX 3060 for wav2lip, or 3080 Ti or better for
  MuseTalk. The HTTP API takes `POST /human {sessionid, text, type,
  interrupt}`, plus `/interrupt_talk`, `/is_speaking`, `/set_audiotype`,
  `/record`, and SSE events.
- **garycaogan/gary-ai-live-avatar** (MIT; macOS and Linux). The middle
  layer: it filters viewers' messages against a word list, queues them
  (gifts first), routes them by rules with no model (chat, outfit,
  action), keeps a topic pool for quiet moments, and holds a wardrobe of
  whole-image outfits (about 6 s to change). It has a dry run, a Vidu
  stand-in, a session budget and a time cap. Vidu S2 renders the
  picture, the voice and the reply, at about 169 RMB an hour. The HTTP
  API is in `WORKBENCH_API.md`: `/api/state`, SSE `/api/events`,
  `/api/session/start|stop`, `/api/danmaku`, `/api/manual`
  (`text_msg`, `text_dialog`, `text_action`, `interrupt`, `reset`) and
  `/api/safety`. Selling isn't built yet. Douyin chat must come through
  Douyin's open-platform live API, and its pages must not be scraped.
- **cyber-xiaoya/cyber-xiaoya-live** (AGPL-3.0; Windows first, with a
  `mac` branch). A whole stack: a stage page and a local FastAPI bridge
  (:8795); an OpenAI-compatible model that streams its reply sentence
  by sentence into local TTS (OmniVoice, needing at least 8 GB of VRAM);
  Vidu S2 for the lips and actions; viewers' messages and gifts turned
  into actions; songs with lyrics; outfits and props from reference
  images; recording. A companion repo collects viewers' messages from
  Douyin, Bilibili, YouTube and Channels. It is AGPL: talk to it over
  HTTP, never copy its code.

**Where harness would fit.** These projects are the avatar's face and
voice. harness would be the operator, and the brain that's safe to put
in front of strangers:

1. **`livemcp`**, a small Zig MCP server like homemcp:
   - backends for gary-ai-live-avatar's and LiveTalking's HTTP APIs, and
     a sim;
   - tools `live_state`, `live_say`, `live_action`, `live_outfit` and
     `live_interrupt`;
   - `live_start` and `live_stop` as money tools: Vidu bills by the
     second, so caps and asking apply;
   - viewers' messages as a resource that triggers subscribe to.
2. **Viewers are outside text, and their runs are unattended.** The
   injection checks already keep such a run from remembering, posting
   elsewhere or spending. A `[trigger:live]` rules section allows only
   the `live_*` speech and motion tools.
3. **Prices only from the owner's product list.** The avatar quotes a
   product through `live_product NAME`, which reads the owner's list.
   `live_say` text carrying a currency amount is refused. That's a fixed
   pattern, not a classifier.
4. **The operator side, on the owner's phone:**
   - alerts for a dropped session, a low budget or a gift;
   - streams started and stopped on a schedule (a one-tap start, since
     it costs money);
   - a summary after each stream: questions asked, products asked
     about, cost.

**Open before a design:**

- which renderer the owner would run (local GPU or Vidu);
- which platform, and whether they have Douyin's open-platform live
  access;
- the platforms' current rules on unattended AI streams. Keep the "AI
  generated" label the projects already show.

## Not tested in the world

Nothing has run against a real model provider (omnigate included),
Telegram bot, Home Assistant, Zigbee2MQTT, Smartcar, transcription
service, speaker, MCP server, authorization server, mail server (IMAP,
SMTP), CalDAV server or website: stand-ins only. `harness/TESTERS.md` is
for the people who will.

Two Telegram facts the persona-and-topics build leans on and nobody has
tried against Telegram yet:

- **Pins in private topics.** That a message pinned with `pinChatMessage`
  shows at the top of its topic in a private chat (each topic seems to keep
  its own pins: `unpinAllForumTopicMessages` accepts private chats), and
  whether pins there are limited. If a pin doesn't show, the card is still
  the topic's first message, edited in place.
- **Topic links.** That `https://t.me/<bot_username>/<thread>` (Bot API
  10.5) opens that topic for the owner, from a link entity in a message;
  and that `setMySettings` with `has_topics_enabled` switches topics on
  (setup explains the @BotFather switch when it fails).

## Infrastructure

**llmcheck hangs on Windows CI (2026-11-24).** It hung three times in one day:

- at 34db509, failed after 8 minutes;
- run 45414619782, 52 minutes with no log;
- run 45485959370, 59 minutes with no log.

None of those commits touched llmcheck, and the reruns passed. A test there
likely waits on something (a pipe or a child process) that can stall on
Windows. Look for an unbounded wait in llmcheck's Windows path before
releasing it.

GitHub cancels macOS jobs that wait about 15 minutes for a runner (most
pushes lose one or two); they pass when rerun. A paid plan or fewer macOS
jobs would end it.

Windows runners sometimes drop mid-job ("The hosted runner lost
communication with the server"): 2 of 5 harness runs on 2026-11-24,
with no log kept and nothing on githubstatus.com. Linux and macOS passed
the same code at the same time, and the rerun passed in the usual time
(Debug 8 min, ReleaseSafe 11). If it keeps happening, look for a Windows
test that starves the machine.

- ~~calmcp ignores tool fields it doesn't know~~ **done (2026-11-24, carheat)**: a field a tool doesn't take is refused, nothing read or written.
- ~~**Security (from a review, 2026-11-23): harness's own jobs share the `schedule:NAME` principal with user tasks, briefs and schedules.**~~ **Fixed (2026-11-24)**: harness's own jobs run as `harness:NAME` (`harness:people`, `harness:away`, `harness:trips`, `harness:warm-car`, `harness:habits`, `harness:evening`, `harness:lists`, `harness:reorder`, `harness:deliveries`, `harness:upkeep`), a who kind no settings file produces: rules sections `[harness:NAME]`, nobody to ask in them (as schedules), and only harness's own workflow of that name may name it in its start line. The shipped rules say `[harness:away]`; a task named `away` or `people` gets none of their lines (tests a_task_named_away_gets_none_of_harnesss_away_lines, a_task_named_people_gets_none_of_harnesss_people_lines).
- ~~Money from automation (question 2)~~ **built (2026-11-24, money-budget, Part 1 of the budget and sandbox design)**: `[money] budget_per_day`/`budget_per_month`, a money server's own in mcp.ini (`none`: nothing there); routines (schedules, triggers, workflows' agent steps, the reorder as `harness:reorder`) spend unasked only within the caps and the budget, with their switch on (now on by default), spending not paused, and no outside text but the paying server's own; no-amount tools (door unlock, water main) and `mail_send` never; anything else a skipped item with [Make this payment]; each spend told in main with [Pause automation spending]; `/money`, `/money budget`, `/money pause|resume`; the ledger's `auto:day`, `auto:month`, `all:month` lines; installs that spent get `budget_per_day` from `max_per_day`, told once; `/setup reorder` asks once how much routines may spend. Part 2 (unattended runs in a sandbox) is the Windows session's.
- ~~A persona, one chat filed into topics, helpers main manages~~ **built (2026-11-24, persona-topics)**: `persona.md` (butler, assistant, friend or the owner's words) after main's instructions, members and speech the preset and name only, helpers none; `/persona`; the butler manner migrated; SOUL.md → persona.md. Topics: [Use topics] (setMySettings or the BotFather switch), House, Travel, Errands, Mail and diary, Work; posts filed by subject (routines' `subject`, the owner's `to` wins, urgent in main with a record line); questions in their topic with a pointer in main; a digest per topic and main's line; a pinned card per topic built from state, edited at most once a minute; `/overview`, `/focus`, `/card`; the evening's and the morning's `{topics}` lines. `main` saves, changes and retires its own plain helpers without asking (a quiet line with [Remove]/[Undo]); a quiet Work post per `delegate` call built from the log (folded quotes, entities, no parse_mode); `/work`.
- ~~One errand carried from start to finish~~ **built (2026-12-03, errands)**: `state/errand-records/N`, the `errand` tool (gate kind `errand`) and `/errand`; an errand grants nothing; **Contact them** covers up to 4 exact calls once each; contacts counted by their target, 8 an errand and 6 a day; choosing is the owner's or their `book cheapest under X`; a callee's words fill an offer's fixed fields only; `errand start` asked after outside text; a wait wakes one turn; the diary entry linked when `cal_create` is made at the booking's time; a payment only noted. Not built: work between turns, a payment linked to its errand, a shop's website with a login. Not run on a real line.
- ~~The butler can't ring or text someone it found~~ **built (2026-12-03, guests)**: callmcp `call_guest` and smsmcp `sms_guest` (`guests = ask`, off by default): a number that is not a listed contact, in full international form, asked every time with the number shown, under every existing number rule, with a cap per day, never added to the contacts, never `+1`. harness errands count a guest's call as a contact; Contact them never covers it; harness asks about the two tools every time whatever mcp.ini says. Spec `2026-12-03-guest-contacts-design.md`. Not built: a checked premium-rate table, guests on Signal, a never-text list smsmcp writes, a wait for a guest's reply. Never run on a real line.
- ~~Learning from the owner's own decisions~~ **built (2026-12-03, learned)**: answers to gate questions counted by kind in `state/answers`; N the same in a row offer one rule, written under `[owner]` only on Yes, never for money, setup or anything that offers no "Allow 24 h"; a replaced `ask_owner` draft noted in memory by comparing words; `/learned`, `/learned rm N`. Counting by fixed rules, no trained model.
