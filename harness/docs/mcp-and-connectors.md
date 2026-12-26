# MCP

```ini
[github]
command = npx -y @modelcontextprotocol/server-github
secret = GITHUB_PERSONAL_ACCESS_TOKEN:github   ; env var : stored secret

[broker]
command = /opt/broker-mcp/server
secret = BROKER_KEY:broker
money = place_order, cancel_order              ; tools that move money
amount = place_order:notional_usd, cancel_order:none   ; or one field for all: amount = notional_usd
```

Servers start together with `harness run`, `chat` and `task run` and on
`/reload`, each within its own `start_seconds` (default 60, up to 600;
the time to start and list its tools; it begins once their secrets are
read, however long macOS asks for one), each program in a folder of its own
(`state/mcp/NAME`, never the workspace), with only PATH, HOME, LANG, TERM
and its named secrets (`harness secret add github`; `/reload` picks up
one added or changed meanwhile, and while the system's store can't be read
it gets the newest value harness has had). Their tools appear as `github__list_issues` and ask
by default; a 24 h grant covers that tool with any input; rules match
`mcp github/list_issues *` (the server, the tool, then the whole input as
JSON). The input is matched, shown to you and sent to the server in one
form, however the model wrote it: keys sorted, no spaces
(`{"command":"lock","percent":95}`). So a rule about one field is written
`ask mcp car/car_command *"command":"lock"*`, which holds wherever the
field sits; a rule on how the input starts (`{"command":"lock"*`) misses a
call with a field sorted before it. An input that names a field twice is
refused. Server names use a-z, 0-9, - and _, up to 32 (no `__`); secret
names follow `harness secret add`. A plain variable a program needs is
`env = NAME=VALUE`, a line each; a server whose `env` value is a stored
secret is not started (use `secret =`), and a name with TOKEN, KEY,
SECRET, PASSWORD or AUTH in it is read but pointed out at start,
in `/status`, `harness mcp list` and `harness doctor` (a secret belongs
in the store). A tool whose `server__tool` name is
over 64 characters, or that another tool already has, is left out;
`/status` says which, and what started.

A section that doesn't read is left out, named with its line at start and
in `/status` and `harness doctor`; the other servers start. A server that
fails to start is tried again in the background after 30 s, 2 min, then
every 10 min, until `/reload`; when it comes up its tools are offered
from the next run on (`/status` says "started on a try again"). A server
that says its tools changed (`notifications/tools/list_changed`) is
listed again and its new tools offered from the next run on, its money
list checked again; with `reads = hints`, a tool that is new since the
server was first seen asks until `harness mcp list` has shown it to you,
as any newly marked read does (a server at a url says so on its event
stream, which is open when it takes subscriptions). A program's calls go
to it at once, each answer matched to its call by id; a server at a url
takes one request at a time (one connection), each waited for within
the call's own time.

A picture in a tool's answer (`image` content: PNG, JPEG, GIF or WebP)
goes to the model as a picture in that turn, up to about 5 MB a call
(Anthropic's format: in the tool result; OpenAI's: in a user message
after the results, as the tool message takes text only); the text keeps
"[image]" where it was, and the conversation keeps the text only. A
bigger one is said as "[image TYPE, N KB: too big to pass on]". A model
that refuses a request with a picture gets it once more without, and
that conversation sends no pictures from then on.

Every MCP tool a run may use is offered in each of its requests, up to
`[limits] mcp_tools_inline = 40` (and 128 tools in all). Past that the
model gets `find_tools` instead: it gives a few words (or a server's
name) and gets up to 10 matching tools with their inputs, which it can
call from its next step on; the conversation keeps them offered (the
newest 100), after the rest so what comes before them stays the same
for the prompt cache. Their calls are decided by the gate as any MCP
call, by server and tool; `/reach` says when a run is sent `find_tools`.

**A server in a sandbox.** A program's section may name a sandbox of
[environments.ini](folders-and-environments.md#environments):

```ini
[weather]
command = /opt/weather-mcp/server
secret = WEATHER_KEY:weather
environment = weatherbox   ; kind = sandbox, network = hosts, hosts = api.weather.example
```

It then starts inside that sandbox: its own folder (`state/mcp/NAME`)
read-write, whatever the environment's `workspace` says (a server never
sees the agent's workspace), its home in that folder (not yours), its
secrets and `env =` lines, and the environment's `network`, `hosts` and
`read =` folders (its program's own folder among them, unless it is in
the system's). Its door's log lines name the run `mcp NAME`. A remote, a
name environments.ini lacks, or a machine where no sandbox can be made
leaves the server not started, with the reason in `/status`; it never
starts outside instead. `harness mcp list` starts it the same way. A
server at a url takes no `environment =`: harness makes its requests
itself, no program of the service's runs here; so the connectors below
need none. A server started with `npx` finds an empty package cache in
its own home and downloads its package again on its first start, which
needs `registry.npmjs.org` on the list and may take longer than the 20 s
a start has; give it its folder with `read =` instead, or install it.

## Adding servers: `harness mcp add` and `harness mcp import`

```
$ harness mcp add notes -- npx -y @acme/notes-mcp --vault "/home/me/My Notes"
$ harness mcp add github --secret GITHUB_PERSONAL_ACCESS_TOKEN:github --env LOG_LEVEL=info -- docker run -i --rm ghcr.io/github/github-mcp-server
$ harness mcp add mine --url https://mcp.example.com/mcp [--sign-in oauth|token|none]
$ harness mcp import ~/Library/Application\ Support/Claude/claude_desktop_config.json [--replace]
```

`mcp add NAME -- CMD ARGS...` writes a section for a program, as `claude
mcp add` does: `--env K=V` a plain variable (repeated), `--secret
ENV:STORED` a stored secret as `secret =` names it. A value that looks
like a secret (a key's shape, a password in an address, a `${VAR}`, or a
value harness stores) is refused and nothing is written: store it with
`harness secret add NAME` and give it with `--secret`. `--url` sets up a
server at a url as `harness connect NAME --url` does. `mcp import FILE`
reads the common JSON form (`{"mcpServers": {NAME: {command, args, env,
url, type, headers}}}`: Claude Desktop's config, `.mcp.json`, Cursor's
`mcp.json`; VS Code's `servers` too). A name becomes one mcp.ini takes
(lower case, `-`); one mcp.ini has already is skipped, said, unless
`--replace`. A `${VAR}` and a value that looks like a secret become `secret
= ENV:NAME` (an `Authorization: Bearer` header, `token = NAME`), and the
command prints the `harness secret add NAME` lines to run: no secret value
is written into mcp.ini. A header that holds a secret is left out (mcp.ini
has no secret header), said; a server with a secret in its arguments is
skipped, said. The name `mail` is kept for the server `/setup mail` sets
up (its `mail_send` is the one call that gets [hidden](models.md) values
back): `mcp add`, `mcp import` and `connect --url` refuse it. Both add a comment above the section saying where it came
from, keep mcp.ini's comments, and refuse to write when mcp.ini doesn't
read. `harness disconnect NAME` takes a section out again.

## Servers at a url

```ini
[github]
url = https://api.githubcopilot.com/mcp/
token = github                 ; a stored secret, sent as Authorization: Bearer
header = X-MCP-Toolsets: issues,pull_requests   ; repeatable

[atlassian]
url = https://mcp.atlassian.com/v1/mcp
login = oauth                  ; sign in once: harness mcp login atlassian
```

A section with `url` instead of `command` is a server reached over MCP's
Streamable HTTP (MCP 2025-06-18, or 2025-03-26 when the server answers
with it). `url` is https, or http to this machine (localhost, 127.0.0.1,
[::1]). `token` names a stored secret (`harness secret add github`), sent
as `Authorization: Bearer`. `header = Name: value` lines are sent as
written; they may not set Authorization, Host, Content-*, Mcp-* or
MCP-Protocol-Version, nor the headers harness writes itself (Accept,
Accept-Encoding, Connection, Transfer-Encoding, User-Agent,
Last-Event-ID). `command` and `url` exclude each other, and so do `token`
and `login = oauth`; `secret =` is for programs; `client_id` and `scope`
are for a sign-in. A bad line is named with its number at start and in
`/status`.

Its tools are a program's for the gate, rules, grants, money and the log
(`mcp github/list_issues *`), and what it answers is masked the same way,
a token it says back too. A server that ends its session gets a new one
once and the call is sent again (a call answered 404 did not run); a call
whose connection was lost is said as failed, never sent twice (it may
have run). With
subscriptions, its resource updates come on an event stream kept open
and opened again with backoff; its session is deleted when harness stops
or reloads. Redirects are not followed. What goes wrong is said with what
to do, as for model providers: "atlassian refused the sign-in: harness
mcp login atlassian", "github refused the token stored as github: store
the right one with harness secret add github"; 403 refused, 5xx an
upstream error, a 429 is waited for as told, once, within the turn's
time.

A server at a url that is a company's own agent, attached to one case
(`guest_of`, `company`), is fenced as [Company agents](cases.md#company-agents) says.

## Signing in

`harness mcp login atlassian` (in a terminal, with `harness run` going or
not) signs in with OAuth as MCP's authorization spec says: harness asks
the server where its sign-in is, registers itself with the authorization
server (unless `client_id =` names a client registered beforehand) and
prints a link, and opens it in your browser where there is a desktop to
show it on (Windows, macOS, Linux with a display; never over SSH, nor with
`HARNESS_NO_BROWSER` set). Open the link in a browser on this
machine within 15 minutes: the authorization server sends the browser back
to `http://127.0.0.1:PORT/callback`, where harness takes that one answer
and exchanges its code (PKCE S256, a state, the server as the resource).
`scope =` asks for other scopes than the server names. A service that
takes no registration (Google's) needs a client you make: `client_id =`
names it and `client_secret =` the stored secret holding its secret, which
goes to the token endpoint only (a client with no secret, PKCE only, has
no `client_secret =`). `sign_in_params = name=value&name=value`
adds to the link (Google gives a refresh token only to
`access_type=offline`). `redirect_port = PORT` brings the sign-in back to
`http://127.0.0.1:PORT/callback` instead of a free port, for a service that
takes only the redirect address registered with it. A server that answers without a sign-in, as
Google's answer an `initialize`, still signs in when its metadata is at the
well-known place.

On a machine without a browser (one you reach over SSH), forward the port
the command prints, then open the link on your own machine:

```
ssh -L 53682:127.0.0.1:53682 you@harness-machine
```

The tokens and the client are kept as the secret `mcp-atlassian` in the
secret store (the Keychain, the Credential Manager, or a file only you
can read; never in the data folder), masked in all output, renewed before
they expire and once after a 401. A running harness takes a new sign-in
at its next request to that server, and `/reload` starts a server that
was not signed in; `/status` names the servers that need a sign-in.
`harness mcp logout atlassian` forgets it (a running harness stops using
it on `/reload`). `harness mcp list` shows each server, its kind
(program, token, sign-in or url), whether it is signed in, and its tools
as `SERVER/TOOL`, the names rules and workflows use (programs are started
to list theirs, then stopped).

From a conversation, `/connect NAME` (yours, in your own conversations
only, never a shared one) signs in to a server of mcp.ini with `login =
oauth` the same way and posts the link there. The sign-in still comes
back to `127.0.0.1` on the computer harness runs on, so open the link in
a browser on that computer (or forward the port, as above); a browser on
your phone can't finish it. The tokens go to the secret store, never
into the conversation; harness says when it is signed in.

Not built: client-credential and device sign-ins, a redirect address
other than this computer's, a stored secret sent in another header than
Authorization.

## Connectors: the directory

```
$ harness connect                  # the directory, and what is set up already
$ harness connect notion           # into mcp.ini, and signed in at once
$ harness connect mine --url https://mcp.example.com/mcp [--sign-in oauth|token|none]
$ harness disconnect notion        # out of mcp.ini, the sign-in forgotten
```

harness carries a directory of services that run an MCP server of their
own (`src/connectors.ini`):

- **Work and notes:** Airtable, Atlassian (Jira, Confluence), Attio,
  Calendly, Canva, ClickUp, Close, Dropbox, Fireflies, Gamma, Gmail,
  Google Calendar, Google Drive, Granola, Intercom, Linear, Lucid, Miro,
  monday.com, Notion, Pipedrive, tl;dv, Todoist, Zapier.
- **Building and running software:** Better Stack, CircleCI, Cloudflare
  (Workers, observability, Radar), Cloudinary, Figma, GitHub, GitLab,
  Grafana Cloud, Honeycomb, Jam, Mapbox, Mixpanel, Neon, Netlify,
  PlanetScale, PostHog, Postman, Prisma Postgres, Railway, Sanity,
  Semgrep, Sentry, Supabase, Vercel, Webflow, Wix, and Apify's scrapers.
- **Social data:** Monid (Reddit, TikTok and YouTube posts, comments and
  transcripts; free up to a daily limit, then each call is paid from your
  Monid balance, so every one of its tools asks first).
- **With a client you make** (see below): Asana, Box, HubSpot, PagerDuty
  (read only), Zoom (read only), and Gmail, Google Calendar and Google
  Drive (their own section).
- **With a token you make:** GitHub, Render.
- **No sign-in:** AWS Knowledge, Cloudflare's docs, Context7, DeepWiki,
  Exa, Hugging Face, Microsoft Learn.
- **A program on this computer:** deskmcp (desktops, see [Desktop
  use](desktop.md#desktop-use)). Its section is `command = deskmcp`, with no sign-in.
  spendmcp (purchases, see [Purchases](#purchases-spendmcp) below).
  shopmcp (planning a purchase: the parts a project needs, whether they
  fit, and whole baskets compared as delivered; see
  [Skills and planners](skills.md#planning-a-purchase)).

`harness connect` lists them all, as does the desk's Settings, under
Connectors. Each address and its sign-in page were checked on 2026-11-30
(Monid's on 2026-12-08); more than ten of the services were signed in
to for real and listed their tools. No tool of a connector has been
called on a real account yet, so the directory is experimental. `harness
connect NAME` writes the service's section into mcp.ini (under a comment
saying where it came from) and signs in as `harness mcp login` does: the
link is printed, you open it, the tokens go to the secret store. GitHub
takes a token you make instead (it says where, and the one `harness
secret add github` to store it). `--url` adds a service the directory
lacks, as Claude's custom connectors do. A name mcp.ini has already is
refused, and mcp.ini is left as it was. `harness disconnect NAME` takes
the section out and forgets its sign-in; a token you stored with `harness
secret add` stays, and the service may still list harness among the apps
you allowed (take it off there too). A running harness picks either up
at `/reload`.

Your own `connectors.ini` in the data folder (the same form as
`src/connectors.ini`: `title`, `about`, `url`, `sign_in`, and the rest)
goes over harness's: an entry of a name harness has takes its place, a new
one is added after harness's. One that doesn't read, or that any user can
write, is said and harness's own directory is used.

Not in the directory yet: services that move money (harness's money work
waits); Slack, whose apps take a redirect address over https (or
`localhost` after a change Slack can't undo); and MongoDB Atlas, whose
server takes only the clients MongoDB lists, or a service account harness
has no sign-in for.

## Services with a client you make: Asana, Box, HubSpot, PagerDuty, Zoom

```
$ harness secret add asana-client                  # its secret (asked for, not shown)
$ harness connect asana --client-id 1234567890
$ harness connect zoom --client-id AbCdEf123       # a client with no secret: nothing to store
```

These services register no app by themselves. You make a client once
with the service, as `harness connect NAME` says, and give it this
redirect address, exactly:

```
http://127.0.0.1:47615/callback
```

harness's sign-in for them comes back to port 47615 (`redirect_port =`);
if something else holds that port, the sign-in says so. What to make:

- **Asana:** an app of the kind *MCP app* at
  https://app.asana.com/0/my-apps. Its secret: `harness secret add
  asana-client`. Asana has no read-only scope: every tool is yours, and
  those that change things (including deleting a task) ask.
- **Box:** a Box admin adds credentials to the *Box MCP server*
  integration in the Admin Console (Integrations). Its secret: `harness
  secret add box-client`. The admin also chooses which of its tools are on.
  For read only, leave *Write all files and folders* off; Box AI's
  *Manage AI Requests* turns it back on, so leave that off too.
- **HubSpot:** an MCP connector, under Development, MCP Connectors. Its
  secret: `harness secret add hubspot-client`. At the sign-in, HubSpot
  asks what harness may use: *View-only* keeps it to reading. Otherwise
  its tools that publish pages, blog posts or social posts ask, as every
  changing tool does.
- **PagerDuty:** an app under Integrations, Developer Tools, App
  Registration, with Scoped OAuth, *Confidential client* off (no secret)
  and read scopes. The directory's address takes the server's read-only
  tools only. An account in PagerDuty's EU region (its address ends in
  `eu.pagerduty.com`) connects as `pagerduty-eu`: the sign-in is the
  same, but the US server refuses an EU account's token.
- **Zoom:** a General app at https://marketplace.zoom.us (Develop, Build
  app), user-managed, with *Use Public Client OAuth* on and the redirect
  address in *PKCE OAuth Redirect URL* (the field that takes a loopback
  address). Under Scopes, add the read scopes `harness connect zoom`
  prints. Give harness its public client ID (no secret). harness asks
  for Zoom's read scopes only: no meeting is made, changed or deleted.

Render takes an API key instead (`harness connect render` says where):
choose *Read only* if harness should only look.

## Google: Gmail, Calendar and Drive

```
$ harness secret add google-client                 # your client's secret (asked for, not shown)
$ harness connect gmail --client-id 1234-abc.apps.googleusercontent.com
$ harness connect google-calendar                  # the same client, taken from [gmail]
$ harness connect google-drive
```

Google runs an MCP server for each, at `https://gmailmcp.googleapis.com`,
`calendarmcp` and `drivemcp`. Google registers no app by itself, so the
sign-in uses an OAuth client of your own, made once in the Google Cloud
console:

1. A project (a new one is fine) with these APIs on: Gmail API, Gmail MCP
   API, Google Calendar API, Calendar MCP API, Google Drive API, Drive MCP
   API.
2. Google Auth Platform: the audience External, with the Google account
   you will sign in with as a test user; while the app is in testing,
   Google blocks every other account (Internal, in a Google Workspace
   organization).
3. Clients, Create client, of the kind **Desktop app** (it may ask whether
   the client is for an AI agent: it is). Keep its ID and its secret.
4. `harness secret add google-client` stores the secret; `harness connect
   gmail --client-id ID` signs in. Calendar and Drive take the ID from the
   section that has the same secret, and each signs in on its own page.

What each may do is the scopes its section asks for, and the tools of the
`/mcp/v1self` addresses, where Gmail has no tool that sends and Calendar
none that deletes:

- **Gmail:** reading (`gmail.readonly`) and drafts (`gmail.compose`). The
  label, trash and spam tools need `gmail.modify`: add it to `scope =` and
  `harness mcp login gmail` again. Google's scope for drafts would also let
  a program send mail through Gmail's own API; harness only calls the
  server's tools.
- **Calendar:** your calendars and events, reading and writing.
- **Drive:** reading every file, and changing only the files harness made
  (`drive.file`).

Their reads (`reads = hints`) run without a question in a run you watch;
everything else asks. Google may end a sign-in of a client still in
testing after 7 days: `harness mcp login NAME` signs in again.
`harness disconnect gmail` forgets its sign-in; `google-client` stays for
the others (`harness secret rm google-client` removes it), and Google lists
the client under your account's third-party connections. Google's free
usage tier applies.

## Reads that ask no one: `reads =`

```ini
[notion]
url = https://mcp.notion.com/mcp
login = oauth
reads = hints                       ; the tools the server marks read-only
; reads = get_*, list_*, search_*   ; or tools named so (* for any characters)
; reads = none                      ; the default: every tool asks
```

A tool counted as a read runs without a question **in a run you
watch**. A run nobody watches (schedules, triggers, workflows) still
needs an `allow mcp` line, as before; an `ask` or `deny` line in rules
decides first, and a money tool is never a read. `hints` takes the
server's own `readOnlyHint` (and not `destructiveHint`) at face value:
the directory's entries say `reads = hints`, a server you add with
`--url` gets no `reads =` line. `harness mcp list` marks the tools that
count as reads with `(read)`.

Two limits on that:

- **A service's marks are its own word, and can change.** harness writes
  down which tools a `reads = hints` server marked read-only the first
  time it sees it (`state/mcp-reads`). A tool that says so only later asks
  like any other, and `/status` says which, until you run `harness mcp
  list`: that shows it to you and writes it down. `harness disconnect`
  forgets a server's list.
- **A read asks once the run has read outside text from somewhere else.**
  What a read is asked (a search's words) goes to its server. So after a
  mail, a page or another server's result, a read on a different server
  asks first, and says why. Reads on the server the text came from go on
  unasked, and an `allow mcp` line of yours decides before any of this.
  A server of your own (your notes, your home box) whose reads should
  never ask for this gets `own = yes` in its section (default no: a
  search or someone else's service is told what the run asks it).
## Money

Tools listed under `money =` are asked every time, with no "Allow 24 h"
button; no grant or `allow` rule lifts that (a `deny` rule still applies).
Helpers never get them. `/dryrun on` stops money calls from being made:
the agent is told what would have been sent. It applies at once, to a
call waiting for your answer too; the money question says whether it is
on.

A tool its own server marks as needing a person each time
(`_meta["anthropic/requiresUserInteraction"]`, as callmcp's `call_start`,
smsmcp's `sms_guarded`, calmcp's `cal_reply` and kvmmcp's and deskmcp's acting
tools are) is treated the same way, whether or not mcp.ini lists it: asked
every time, no "Allow 24 h" or "Always", never for a helper or a run
nobody watches. The calendar's changes to your own events (`cal_create`,
`cal_move`, `cal_cancel`) are not: see Home butler.
It moves no amount unless `amount =` names a field for it. The mark can
only make harness ask more; a server cannot use it to be asked less.

**A guest's call or text.** A tool named `call_guest` or `sms_guest`
(callmcp's and smsmcp's call and text to a number that is in no contact
file, a guest) is asked every time by its name alone, marked or not and
whatever mcp.ini says: the question shows the whole call, with the
number, who it is said to be and the purpose or the text. No "Allow
24 h", no "Always", no grant and no `allow` rule lifts it; a run nobody
watches never makes the call; a `deny` rule and `/dryrun` still decide.
What a guest says is outside text: another number it names is asked on
its own, and so is the same call a second time.

There are no caps or budgets: every money call is yours to allow, with
the whole call (and its amount) in the question.

- **Never in a run nobody watches** (a schedule's, a trigger's, a
  workflow's agent step, harness's own jobs). The call is refused and
  waits in your inbox as a skipped item with the whole call and **Make
  this payment**: your tap makes exactly that call as your own, through
  your rules again. A tool that names no amount (`home_guarded`'s door
  unlock, the calendar's changes) and `mail_send` offer Dismiss only.
- **Apps never** move money, nor the runs they start (see Apps); a
  client of the proxy only with its section's `money = on`.
- A workflow's tool steps' money calls are asked in the inbox (see
  Workflows).

`amount =` names the field holding a money tool's amount (a skipped call
is offered as Make this payment only with one): one field for all, or
per tool (`place_order:notional_usd, cancel_order:none`). It needs a
`money =` line in the same section and names only tools listed there. A
server whose `money =` names a tool it does not have is not started.

Settings of before are read past and said at start: config.ini's whole
`[money]` section, and `max_per_call`, `max_per_day`, `budget_per_day` and
`budget_per_month` in mcp.ini. `state/money` and `state/money-paused` are
no longer read and can be deleted.

## Clouds: AWS, Azure and Google Cloud

Every service of the three reaches harness through the providers' own
servers or their command lines (checked 2026-12-20), sorted by risk the
same way: reads unasked or asked as any call, changes asked, and what
may destroy or cost asked every time.

### How each cloud is reached

| Cloud | Every service through | Read entry | Change entry | Services with a server of their own |
|---|---|---|---|---|
| AWS | the AWS CLI: AWS Labs' AWS API MCP server 1.6.2, tool `call_aws`, which takes any command of the latest AWS CLI | `aws`: the server in read-only mode (`READ_OPERATIONS_ONLY`: only operations AWS's Service Authorization Reference lists as reads), AWS profile `harness-read` | `aws-change`: AWS profile `harness-change`; a command that only reads is asked as any call, every other one every time | `aws-scripts`: AWS's hosted AWS MCP Server (`run_script`, Python with AWS API access; every script asked every time); `aws-knowledge`: documentation |
| Azure | Microsoft's Azure MCP Server 3.0.3 with every namespace (`--mode all`, no `--namespace` limit); for a service it has no tools for, the `az` command in harness's shell | `azure`: `--read-only`, your Azure CLI login | `azure-change`: write tools; destructive, create, deploy and scale asked every time | the server's namespaces (compute, storage, monitor, Key Vault, AKS, Cosmos DB, SQL, App Service, Functions, Event Hubs, Service Bus, Backup and more: `azmcp tools list` names them) |
| Google Cloud | Google's Cloud CLI server (`gcp-cli`): any `gcloud` or `bq` command but those it refuses (auth, config, init, components, alpha and beta variants among them) | each product's server: reads where Google marks them so | the same server; deletes, creates and inserts asked every time; for IAM, Organization Policy, Billing and Resource Manager every change every time; API keys every call | 57 products, `gcp-NAME`: Compute Engine (with a read-only and a change entry), GKE, Cloud Run, Cloud Storage, BigQuery, Cloud SQL, Spanner, Firestore, Bigtable, AlloyDB, Pub/Sub, Logging, Monitoring, Trace, IAM, Resource Manager, Billing and more (`harness connect` lists them) |

The AWS entries need uv (`uvx`). The Azure ones need Node.js (`npx`)
and the Azure CLI. The Google ones need a Desktop OAuth client of yours,
stored as `google-client` (the one Gmail uses; Google's MCP servers take
no registration), each product's API on in your project, and the IAM
roles the actions need; the Cloud CLI server also wants the role MCP Tool
User (`roles/mcp.toolUser`). Many of Google's servers are in Preview.

### Commands in harness's shell

A shell command that runs `az`, `aws`, `gcloud`, `bq` or `gsutil`
anywhere in it is sorted by the gate itself, wherever it runs:

- the program first and a command that only reads (`az vm list`, `aws
  ec2 describe-instances`, `gcloud compute instances list`, `bq ls`;
  "Which commands only read" below): decided as any command (asked on
  this machine, or allowed by a rule or a grant);
- anything else (`az vm delete`, `aws s3 rm`, `gcloud projects delete`,
  `bq rm`, a cloud command after `;` or `|`, a secret's read): asked
  every time, no grant or `allow` rule lifts it, and a run nobody
  watches doesn't run it ("a cloud command that may change or cost
  something is not run in scheduled runs"). A `deny` rule still refuses
  first.

This is how Azure services without tools in the Azure MCP Server are
reached, and any service of the three from the command line.

### The two mcp.ini keys

Any server can use them:

- `always_ask = destructive, writes, delete_*`: these tools are asked
  every time, as money tools are: no "Allow 24 h", no "Always", no
  `allow` rule lifts it, and a run nobody watches refuses them (the
  gate's answer says so as for money). `destructive` names every tool
  the server doesn't mark read-only and doesn't mark `destructiveHint:
  false`, which is MCP's default for a tool that writes; `writes` every
  tool it doesn't mark read-only; `*` alone every tool.
- `commands = TOOL:FIELD`: the tool runs a command line given in its
  input's FIELD (Google's `run_gcloud_command:command`, AWS's
  `call_aws:cli_command`, which may also take a list of commands: each
  must only read). A call whose command only reads is asked as any call,
  so it may be allowed for 24 h or by a rule; every other command is
  asked every time. Which command only reads is told by the rules of its
  CLI: the one the line names first (`aws ec2 describe-instances`), else
  the one the tool's name or its server's says (`call_aws`,
  `run_gcloud_command`, `run_bq_command`, a server named `gcp-…` or
  `azure-…`); a line that names none, for a tool that says none, is no
  read. See "Which commands only read" below.

### Which commands only read

The same rules sort a command tool's line and a cloud command in
harness's shell:

- The verb decides: AWS's operation (the word after the service: `ec2
  describe-instances`, `s3 ls`), gcloud's and az's first word after
  their groups (`compute instances list`, `storage account show`), bq's
  and gsutil's first word. It reads when it is `list`, `describe`,
  `get`, `show`, `ls`, `read`, `head` (bq), `du` and `stat` (gsutil),
  `logs tail` (AWS), or starts with `list-`, `describe-`, `get-`,
  `show-` (az), `search-`, `filter-`, `lookup-`, `batch-get-`, `head-`
  (AWS). A word after the verb never makes a read: `gcloud compute
  instances suspend list` suspends a machine named list. A verb that
  changes anything (suspend, link, submit, call, scp, upgrade, failover,
  sync, rsync, mb, load and the like) makes none.
- A gcloud or az group harness doesn't know, before the verb, is no
  read; nor is any of the CLI's own options before the verb but those it
  lists (`aws --region R`, `gcloud --project P`, `--format`, `--output`,
  `--query`). AWS's first word is its service, never a verb or a word
  that changes something (`rm get-data` is no read); `deploy`,
  `connect` and `transfer` are services all the same.
- What may hold a secret's value is no read, in the verb or a group: a
  secret, a key, a password, a token, a credential, access, a connection
  (a connection string, a VPN connection's shared key), an SSM
  parameter, a web app's settings, a publishing profile, a CLI's own
  settings (`aws configure`, `gcloud config`, `gcloud auth`), an IoT
  hub's policies, App Configuration's values. Reads of names and
  settings whose words only look like a secret's are reads: `kms
  list-keys`, `kms describe-key`, `iam list-access-keys`, `ec2
  describe-key-pairs`, `s3api get-public-access-block`,
  `secretsmanager list-secrets`, `ssm describe-parameters`, gcloud's
  `kms keys list` and `secrets list`, and a policy (`iam
  get-account-password-policy`).
- An argument or an option naming a secret, a password, a token, a
  credential or a decryption (`--with-decryption`, `--secret-id`,
  `aws_secret_access_key`) makes none; so does an option that has the
  CLI print its credentials or send them elsewhere (`--debug`,
  `--log-http`, `--apilog`, gsutil's `-D`, `--endpoint-url`, a
  certificate check off), act as another account
  (`--impersonate-service-account`) or read options or a token from a
  file (`--flags-file`, `--access-token-file`). `aws s3api get-object`
  and the other operations that write a body to a file here are no read.
- Characters: no `;`, `|`, `&`, `$`, backticks, `<`, `>` or
  backslashes anywhere, quoted or not. The words up to the first option
  are plain (letters, digits, `-_.:/@,+=`). In an option's value quotes
  may hold spaces, brackets and stars (`--query
  'Reservations[].Instances[].InstanceId'`, `--format="value(name)"`).
  In the shell, also no `%`, `^` or `!` (Windows' cmd reads them inside
  quotes), and brackets, stars, `?`, `#` and `~` only inside quotes; a
  command tool may have brackets, stars and parentheses unquoted too
  (`--query Reservations[*].InstanceId`), braces never. On Windows
  harness's shell is cmd, where `'` is no quote: only `"…"` keeps
  spaces in a word there, and the words inside `'…'` count one by one
  (`--query 'x --endpoint-url …'` is no read).

### Known gaps

- AWS: a service the AWS CLI doesn't cover yet, and the few commands
  AWS Labs' server refuses (`deploy install`, `deploy uninstall`, some
  `emr` commands). AWS Labs says AWS's hosted server supersedes theirs;
  the hosted one reaches services through Python scripts, which harness
  asks every time.
- Azure: what neither the Azure MCP Server nor the `az` command
  covers; `az` runs in harness's shell, so it needs the Azure CLI on this
  computer and asks as shell commands do.
- Google: commands the Cloud CLI server refuses (auth, config, init,
  components, alpha and beta variants; Google says its list changes);
  products whose server is regional only (Security Operations, Managed
  Airflow, Secure Source Manager, the Agent Platform's servers) are
  reached through `gcloud`.
- The shell: harness sees `aws`, `az`, `gcloud`, `bq` and `gsutil` only
  when the command names them, quotes, backslashes, backticks and carets
  taken out (`a''ws`, `a\ws` count), and a backtick also read as where
  one word ends (`` echo x`aws s3 rm …` `` counts). A script or program that calls them
  itself (`./cleanup.sh`, a name in a variable, `python -c` that builds
  the command) is asked as an ordinary shell command, so a 24-hour grant
  or a rule for it lets such a change through unasked. The credential is
  the real limit: give the shell a read-only profile, and keep the
  credential that can change things for the change entries.

### Safety comes from the credential first

AWS Labs' server sends usage data to AWS unless `AWS_API_MCP_TELEMETRY=false`;
both `aws` entries set it.

Give the read-only entries a credential that can only read (AWS
ViewOnlyAccess or ReadOnlyAccess, Azure Reader, Google roles/viewer),
and the change entries one with only the actions you want made. The
gate's questions come on top of that. A read can still show
configuration; a policy like ViewOnlyAccess leaves out data and secret
reads.

The skill `cloud-ops` (`harness skill add PATH/harness/examples/cloud/skills`)
makes an inventory across the three, finds what is likely waste (stopped
or idle machines, disks attached to nothing, old snapshots, unused
addresses), proposes changes one at a time with the expected saving, a
snapshot before a delete and how to undo, and changes nothing without
your yes. With paymcp's `bills_watch` connected it says yesterday's
spend beside the inventory.

None of this has met a real account yet: the servers' tools, their
marks and the sign-ins are as the providers' documents describe them.
## Purchases: spendmcp

spendmcp keeps the agent's purchase requests and opens keygate's checkout
window, where keygate fills your card on the shop's page and you press
Pay (spendmcp's and keygate's READMEs). harness holds no card and reads
none.

```
$ harness connect spendmcp
```

writes this section (spendmcp and keygate on `PATH`):

```ini
[spendmcp]
command = spendmcp serve
reads = spend_request, spend_status, spend_list
money = spend_checkout
```

spendmcp runs in `state/mcp/spendmcp` in the data folder, which is its
state folder: its `spend.ini` goes there (or name another with
`env = SPENDMCP_RULES=PATH`). harness knows the section as spendmcp's by
its command, whatever the section is called: its program, or the one a
launcher runs (`npx -y spendmcp`, `npx -p spendmcp spendmcp`, `uvx
spendmcp`, `uv run spendmcp`, `pipx run spendmcp`, `python -m spendmcp`,
`timeout 30 spendmcp`, `env -u X spendmcp`), a script of spendmcp's
(`spendmcp.js`, or `main.js` or `index.js` in a folder named spendmcp or
its `dist`: `node /opt/spendmcp/main.js`), or a shell's command string
by its own words (`sh -c "spendmcp serve"`, `cmd /c "C:\tools\spendmcp.exe
serve"`: then it is asked without the shell). A section named spendmcp
whose program is another (a script of yours) is asked as that program
with spendmcp's words after it, so it should pass them on; one that
starts with a launcher but shows none of these can't be asked whether a
checkout window is open: desktop control is refused, saying so, until
mcp.ini says which program is spendmcp.

- **The tools.** `spend_request`, `spend_status` and `spend_list` are
  reads. `spend_checkout` is a money tool: asked every time, and refused in
  a run nobody watches. Its question names the request as spendmcp has it
  (`spendmcp status ID --json`): "42.50 EUR to shop.example; outside
  your rules: over your budget per payment; payee named "Shop"", or
  "within your rules". The payee's name is the shop's own words, so it
  comes last, with bidi marks and invisible characters taken out.
- **Away mode.** While away mode is on, `spend_checkout` is refused
  (listed under `money =` or not): "a
  checkout needs you at this computer; away mode is on". The window needs
  you there to press Pay.
- **The shop's cookies.** The agent fills the cart with `web`, then calls
  `web` with `hand_over` and the request's id, in the same turn (the
  browser ends with the turn; `spend_checkout` can come later). harness
  asks spendmcp for the request's domain (`spendmcp status ID --json`, run
  as its server is: its command up to the word that is spendmcp, every
  `--state` and `--rules` after it wherever they stand, its `env =`),
  refuses a domain that is a public suffix or one label (every site under
  it would be handed over), takes the
  browser's cookies on that domain, under it, or on a parent of it a shop
  can have (`.shop.example` for `www.shop.example`; never a public suffix
  such as `co.uk`), and writes them to
  spendmcp's `handover/ID.json`: readable by you only (0600), written
  whole, never through a link. A hand-over file spendmcp never took (no
  checkout followed) is deleted a day later: when the next is written,
  when harness starts, and once an hour while it runs. The cookies read
  from the browser are zeroed in harness's memory once the file is
  written. The
  public suffixes harness knows are keygate's list (about 56: `co.uk`,
  `com.au`, `github.io`, `myshopify.com` and such), about a hundred more
  platforms anyone gets a subdomain of (`webflow.io`, `gitlab.io`,
  `bigcartel.com`, `run.app`, `s3.amazonaws.com`), and every country's
  second level of the usual kinds (`co.at`, `com.tw`, `org.br`,
  `gov.pl`), not the whole public suffix list: a request whose domain is
  a suffix none of these covers is handed the cookies on that name, which
  every site under it shares. spendmcp's requests name a shop's own
  domain, so this matters only for a request made for such a name.
  The checkout window then opens with that
  cart. The agent is told "handed over N cookies for DOMAIN", and the log
  says the same; no cookie's name or value is shown or logged.
- **While a checkout window is open**, harness refuses its own desktop
  control: the acting calls of a live session (see [Desktop
  use](desktop.md#live-sessions-experimental-macos)), and every call to
  a server that runs kvmmcp, deskmcp or headsight (by its section's name
  or any word of its command, a launcher's such as `npx kvmmcp` or `node
  /opt/deskmcp/index.js` included; a command harness can't read counts
  as one), reads too, a trigger's polls included: "a checkout window is
  open; desktop control waits until it closes". A click there could press Pay, and a look could carry
  the filled card. harness asks spendmcp (`spendmcp checkout-status`, run
  as its server is; it runs the keygate its `spend.ini` names), at most
  every 2 seconds, and anew for every call while `spend_checkout` runs
  and right after it returns: after an `opened`, and after a call that
  got no answer (it failed, timed out or was stopped once sent), its
  "none" counts as no answer for up to 30 seconds, until keygate shows
  the window. Only its "none", or no keygate program to run, counts
  as no window: when it can't tell (keygate or spendmcp failing, or no
  answer in 10 seconds), desktop control is refused all the same, saying
  why, until it answers; such an answer is kept twice as long each time
  in a row (up to 30 seconds), so a spendmcp that hangs holds one call
  up, not each. One question is asked at a time: calls that come
  meanwhile take its answer. A desktop call the owner was asked about
  is checked again once they answer, asked afresh (no answer kept from
  before) with the call already counted as under way, and refused if a
  window opened meanwhile. A desktop call under way holds `spend_checkout` back up to
  10 seconds (then it is refused: "a desktop tool's call is still
  running"), and none starts while a `spend_checkout` runs. Without a
  spendmcp connector harness asks
  `keygate checkout status` itself, from keygate beside harness or on
  `PATH`. Another program that controls this desktop is not stopped by
  this.
- **Stopping spendmcp leaves the window.** spendmcp starts keygate apart
  from its own process group (on Windows outside its job, which harness
  lets spendmcp's server alone leave when it asks: every other server's
  programs end with it), so `/reload` or quitting
  harness doesn't close a checkout window the owner is using; that
  checkout's outcome is then in keygate's log only.
- **On Linux** harness gives every MCP server it starts (not one in a
  sandbox) the desktop's `DISPLAY`, `WAYLAND_DISPLAY`, `XDG_RUNTIME_DIR`
  and `XAUTHORITY`, so keygate's window can open.
- **Pictures.** While spendmcp is in mcp.ini, every picture an MCP server
  returns is read for a card number, and one that shows one is not passed
  to the model, nor any of its text (see [Text in
  pictures](documents.md#text-in-pictures)).

Experimental: run against stand-ins for spendmcp and keygate only.

## For other agents (the proxy)

Another agent on this machine (Claude Code, Codex, Hermes, a script) can
be given harness as its one MCP server instead of your servers and their
keys. Each of its calls is decided by the gate as a call of that agent,
asked of you where a rule or the default says ask, logged, and only then
passed to the real server. The other agent never holds the server's key.

```ini
; config.ini
[proxy]
listen = 127.0.0.1:8766     ; off: no proxy

[client claude-code]
servers = github, notes     ; mcp.ini's servers this client may reach
; token = client-claude-code  ; the stored secret holding its token
; money = off                 ; on: it may call tools that move money (asked every time)
```

```
harness secret add client-claude-code     # a token of 32 characters or more, yours to make up
```

The proxy runs inside `harness run`, at `http://127.0.0.1:8766/mcp`
(Streamable HTTP, a bearer token, this machine only: an address that is
not 127.0.0.1 or ::1 is refused when the file is read; an agent on
another machine reaches it through an SSH tunnel). harness never prints
the token; you paste it into the other agent's settings:

```
# Claude Code
claude mcp add --transport http harness http://127.0.0.1:8766/mcp \
  --header "Authorization: Bearer THE-TOKEN"
```

```toml
# Codex: ~/.codex/config.toml, with the token in the variable HARNESS_TOKEN
[mcp_servers.harness]
url = "http://127.0.0.1:8766/mcp"
bearer_token_env_var = "HARNESS_TOKEN"
tool_timeout_sec = 660
```

```yaml
# Hermes: ~/.hermes/config.yaml
mcp_servers:
  harness:
    url: "http://127.0.0.1:8766/mcp"
    headers:
      Authorization: "Bearer THE-TOKEN"
    timeout: 660
```

- **What a client sees.** The tools of the servers its section names,
  under the names harness's own agent sees (`github__list_issues`), with
  their descriptions and input schemas. A server that is not named is not
  there for it, and there is no `servers = *`: a new server in mcp.ini
  reaches no outside agent until you name it. harness's own tools (files,
  shell, web, send, memory) are not offered. Tools that move money are
  listed only with `money = on`.
- **A call is that client's.** It runs as `client:NAME`, with no agent
  definition, no model call and no conversation of its own: hard limits,
  deny rules, grants, the default for MCP tools (ask), allow and ask
  rules. Rules for it go in `[client:NAME]` or `[client]` sections of
  `rules` (see The gate); `/access client:NAME` answers as `/access
  app:NAME` does.
- **Asking.** A call the gate asks about is an approval in your inbox
  (conversation `main`), its text starting `[client:NAME] `. The other
  agent's request waits for your answer, at most `[limits]
  approval_seconds`. "Allow 24 h" covers that tool for that client only.
  A denial, no answer in time, or a refusal comes back as the tool's
  result with `isError` and the gate's sentence ("refused by the gate:
  ...").
- **The other agent's own timeout.** Set it above `approval_seconds`
  (10 minutes unless you changed it), as `tool_timeout_sec = 660` and
  `timeout: 660` do above: Codex waits 60 seconds for a tool by default
  and Hermes 300, Claude Code long enough as it is. When the other agent
  gives up first or you stop it, it hangs up: the approval is withdrawn
  ("its run stopped") and the call is not made, also when you press
  "Allow once" a moment later. `/stop` ends waiting calls too. The log
  says of such a call "stopped (its client hung up, or /stop)": harness
  can't tell which of the two it was.
- **Money.** Without `money = on` a money tool is refused for a client.
  With it, each call is asked every time (there is no "Allow 24 h").
- **What goes back** is the server's answer as text, with your stored
  secrets masked, as harness's own agent would get it.
- **The log** has each decision and call with `"run":"client NAME"`,
  `"by":"client:NAME"`, never the token. While `main` is private
  (`/private on`), a client's calls are logged as every run's are then:
  the tool, the decision and who, with sizes and hashes in place of the
  arguments and the answer.

A client's name uses a-z, 0-9, - and _, up to 32; at most 16 clients. A
client whose token is not stored, is shorter than 32 characters, or is the
same as an earlier client's is not served: `/status` says which and why
on its `Proxy:` line (with the servers a client names that mcp.ini doesn't
have), and you are told once. With no `[client NAME]` section nothing
listens. `harness config set client claude-code.servers "github, notes"`
works as for the provider sections.

`/reload` applies changes: the proxy restarts, and its connections end,
only when its address or a served client's name, token, servers or money
changed. While a client's call goes or waits for your answer, `/reload`
answers "Busy; send /reload again when nothing is running." and
`/status`'s `Proxy:` line ends "Clients' requests going or waiting: 1.";
a request
that arrives while the servers restart waits up to 3 seconds, then is
answered with an error to ask again. After a reload that changes the
tools, a client learns of it when it lists again. A client may have 4
calls going at once; the proxy takes 32 connections, bodies up to 1 MiB,
and refuses a request a web page sends (one with a foreign `Origin`).
MCP resources and prompts are not passed.
