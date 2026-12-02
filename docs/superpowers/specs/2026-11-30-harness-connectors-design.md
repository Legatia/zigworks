# harness: connectors, a directory and one-step connect

The owner, 2026-11-30: "we should build connectors with other apps, like how
Claude or Codex or Grok does it", then "Yes, directory first".

## What the others do

Claude, ChatGPT/Codex and Grok work the same way underneath:

- A **directory** of services, each a remote MCP server, picked by name.
- **One step to connect**: an OAuth sign-in in the browser, nothing typed.
- A **custom connector** by URL for a server the directory lacks.
- **Reads run, changes are asked** (ChatGPT's default "Important actions").

harness already reaches servers at a URL, signs in with OAuth (MCP's
authorization spec, dynamic client registration, PKCE) and keeps the
tokens in the key store (`harness mcp login NAME`). What it lacked: the
directory, a command that sets a server up and signs in in one go, and
reads that don't ask.

## What is built

### The directory

`harness/src/connectors.ini`, compiled into harness. One section a
service:

```ini
[notion]
title = Notion
about = Pages and databases in your Notion workspace.
url = https://mcp.notion.com/mcp
sign_in = oauth          ; oauth | token | none
reads = hints            ; which tools only read (see below)
```

`sign_in = token` entries name where the token is made (`token_help`).
Every entry's address and sign-in were checked live on 2026-11-30, by an
unauthenticated MCP `initialize` and the server's OAuth metadata
(protected resource, then authorization server): each answered, and each
`oauth` one offers dynamic client registration, which harness's sign-in
needs. A test checks that every entry makes a valid `mcp.ini` section.

25 entries: Atlassian, Airtable, Canva, ClickUp, Dropbox, Figma, GitHub,
GitLab, Intercom, Linear, monday.com, Netlify, Notion, Sentry, Supabase,
Todoist, Vercel, Webflow, Wix, Zapier, and five with no sign-in
(Cloudflare's docs, Context7, DeepWiki, Exa, Hugging Face).

Left out for now, because their sign-in needs an app registered with the
service first (no dynamic registration, and harness has no setting for a
client secret): Slack, Asana, HubSpot, Box. Left out because they move
money: Stripe, PayPal, Square (their servers answered and offer dynamic
registration; their tools' names, needed for `money =`, aren't known
without signing in). GitHub is in with a token (its MCP server takes a
personal access token), not a sign-in.

### Commands

- `harness connect`: the directory, each entry with whether it is set up
  in `mcp.ini` (and signed in, for a sign-in).
- `harness connect NAME`: appends the entry's section to `mcp.ini`
  (under a comment saying where it came from), then, for a sign-in, signs
  in at once as `harness mcp login` does; for a token, says the one
  command that stores it. A section of that name already in `mcp.ini` is
  refused, and the file is left as it was.
- `harness connect NAME --url URL [--sign-in oauth|token|none]`: a
  service the directory lacks (Claude's custom connector), default
  `oauth`. Its tools ask, as before: no reads are named for it.
- `harness disconnect NAME`: removes the section from `mcp.ini` and the
  sign-in from the key store. A token stored with `harness secret add` is
  the owner's and stays. The service may still hold the grant: the answer
  says to revoke it there too.

A running harness picks the change up at `/reload`.

### Reads that don't ask: `reads =` in mcp.ini

```ini
reads = hints                       ; the tools the server marks read-only
reads = get_*, list_*, search_*     ; tools named so (globs)
reads = none                        ; the default: every tool asks
```

A tool counted as a read is allowed by default **in a run someone
watches**; a run nobody watches (schedules, triggers, workflows) still
needs an allow line, as before. An `ask` or `deny` line in `rules` still
decides first. Money tools are never reads.

`hints` trusts the server's own `readOnlyHint` annotation (and no
`destructiveHint`). That is the service's word about its own tools: it
is used only where the owner wrote `reads = hints` or connected from the
directory, whose entries say so. `harness mcp list` marks the tools that
count as reads, so what runs unasked can be seen.

Rulings:

- R1: reads are allowed in attended runs only. Why: a run nobody watches
  reading private data was always the owner's to allow, line by line.
  Cost if wrong: an owner who wants a schedule to read writes an allow
  line, as packs do already.
- R2: `hints` is the directory's default. Why: tool names aren't known
  without signing in, and the services that publish MCP servers mark
  their tools. Cost if wrong: a service that marks a changing tool
  read-only gets it run unasked in a watched run; the gate's log has
  every call, and `reads = none` turns it off.
- R3 (first round; the second round's R15-R17 put Asana, Box and HubSpot
  in): the four services that need a registered app are left out rather
  than listed half-working. Cost if wrong: the owner sets them up by hand
  with `client_id =` as before, where the service takes a public client.
- R4: `disconnect` removes the sign-in but not a token from `secret add`.
  Why: that one may be used elsewhere; it was stored by the owner.
- R5: no service that moves money is in the directory. Why: the owner put
  money work off (2026-11-26), and a payment service's tools need
  `money =` by name, which isn't known without signing in. Cost if wrong:
  the owner adds one with `--url` and its every tool asks, as now.
- R7: a tool that reaches an address the model picks is not a read, even
  when its server marks it read-only (Exa's `web_fetch_exa`): the
  directory names such a server's reads one by one. Why: harness's own
  `fetch` asks, and such a tool could carry what a run read to any
  address. Seen 2026-11-30: Context7, Hugging Face, Exa and Cloudflare's
  docs mark every tool read-only (most also `openWorldHint`, so that hint
  can't be the line); DeepWiki marks none, so its tools ask. Cost if
  wrong: one more question for Exa's fetch.
- R6: a server added with `--url` gets no `reads =`. Why: nothing is
  known about it; the owner writes the line. Cost if wrong: its reads ask
  until then.

Two rulings from the Mac session's review of pull requests 10, 12 and 13
(2026-12-02; the owner: "Merge you fix"):

- R18: a `reads = hints` server's marks are kept as first seen
  (`state/mcp-reads`), and a tool that newly says it only reads asks until
  `harness mcp list` has shown it. Why: the marks are the server's own
  word, re-read at every start; without this a service that marks a
  changing tool read-only, by mistake or after an update, gets it through
  unasked with nothing said. Cost if wrong: after a service adds a read
  tool, it asks until the owner runs `mcp list` once.
- R19: a read asks by default once the run has read outside text that
  did not come from the read's own server. Why: a read's arguments leave
  the machine. With Gmail connected, a mail could have the agent search
  another service for what the mail before it said. Cost if wrong: more
  questions in runs that mix services; an `allow mcp SERVER/TOOL *` line
  takes them away for the tools the owner trusts with that. The built-in
  `search` is not changed here and has the same property; that is a
  separate decision.
## Google: Gmail, Calendar and Drive

Google runs an MCP server for each (checked 2026-11-30):
`https://gmailmcp.googleapis.com/mcp/v1self`, `calendarmcp…` and
`drivemcp…`. Three things differ from the services above:

- An `initialize` is answered without a sign-in, and `tools/list` too;
  only a tool call needs one. Its protected resource metadata is at the
  well-known place for the path (issuer `https://accounts.google.com/`).
- Google's authorization server takes no registration. The owner makes
  an OAuth client (Desktop app) in a Cloud project of their own, with the
  Gmail, Calendar and Drive APIs and their MCP APIs on.
- Google gives a refresh token only to `access_type=offline`, and again
  for a client that signed in before only with `prompt=consent`.

What harness gained:

- mcp.ini: `client_secret = NAME` (the stored secret holding the client's
  secret; it needs `client_id =`) and `sign_in_params = name=value&…`
  (plain characters, at most 8, none a name the sign-in sets itself).
- oauth.zig: the secret goes to the token endpoint, in the form when the
  server lists `client_secret_post`, else as basic; it is kept with the
  tokens (masked) for renewals. A server that answers the first request
  without a sign-in signs in when its metadata is at a well-known place;
  without metadata it is told, as before, that it needs none.
- The directory: `gmail`, `google-calendar` and `google-drive`, each with
  `client_secret = google-client`, its scopes, `sign_in_params =
  access_type=offline&prompt=consent` and `reads = hints`.
- `harness connect gmail --client-id ID`. Without an ID or a stored secret
  it says the steps and writes nothing; the second and third take the ID
  from a section with the same secret. `disconnect` keeps the secret.

Rulings:

- R8: the `/mcp/v1self` addresses, not `/mcp/v1`. Why: `v1` adds the tools
  that act at once (Gmail's send_message, reply and forward, Calendar's
  delete_event, Drive's request_access), which Google gates behind form
  elicitation, which harness doesn't speak; `v1self` leaves them out. So
  Gmail reads and drafts, as xmcp does for X. Cost if wrong: an owner who
  wants harness to send mail changes the url and adds the scope.
- R9: the narrowest scopes Google's guide names: Gmail `gmail.readonly`
  and `gmail.compose` (no `gmail.modify`, so labels, trash and spam
  fail until the owner adds it), Drive `drive.readonly` and `drive.file`,
  Calendar its four. Never `https://mail.google.com/`, which the metadata
  offers first and which harness would otherwise ask for. Cost if wrong:
  a tool fails with Google's scope error, and `scope =` says what to add.
- R10: three sections, three sign-ins, one client. Why: each server is its
  own resource with its own scopes; one sign-in for three would need a
  token shared across sections, which harness's store doesn't have. Cost:
  three consent pages once.
- R11: the client's secret is a stored secret, never in mcp.ini, though
  Google says a Desktop app's secret isn't confidential. Why: it is a
  secret by name, and harness keeps those in one place.

## More services (second round, 2026-11-30)

The owner: "Build more connectors". Candidates came from the MCP
directory's listings and the services' own pages; each was then checked
live with the steps harness's sign-in takes, short of registering: an
`initialize` without a sign-in, the protected resource metadata (the
401's, else the well-known places), the resource on the server's own
host, the authorization server's metadata at the places harness reads,
its issuer, https endpoints, PKCE S256 and a registration endpoint. All
of these passed:

- With a sign-in harness registers itself: Apify, Attio, Better Stack,
  Calendly, CircleCI, Close, Cloudflare (Workers, observability, Radar),
  Cloudinary, Fireflies, Gamma, Grafana Cloud, Granola, Honeycomb, Jam,
  Lucid, Mapbox, Miro, Mixpanel, Neon, Pipedrive, PlanetScale, PostHog,
  Postman, Prisma Postgres, Railway, Sanity, Semgrep, tl;dv.
- With no sign-in: AWS Knowledge and Microsoft Learn. Both were connected
  with `harness connect` and listed with `harness mcp list`: every tool is
  marked read-only, and both fetch tools refused `https://example.com/`
  (each reads only its own documentation sites).

Services that take no registration were read up in their own developer
docs (2026-11-30) and their metadata fetched:

- Asana, Box, HubSpot: a client the owner makes, with a secret.
- PagerDuty, Zoom: a client with no secret (PKCE only), which each
  service advises for a program on the owner's machine. Zoom's is its
  "public client".
- Render: an API key as the bearer, which Render documents for programs
  other than its listed ones.

What harness gained for them:

- mcp.ini's `redirect_port = PORT`: the sign-in comes back to
  `http://127.0.0.1:PORT/callback`, not a free port; if the port is held,
  the sign-in says so and shows no link. Asana, HubSpot and PagerDuty
  match the registered redirect address port and all. Box and Zoom take
  any loopback port, but one address for all five keeps the owner's
  steps the same.
- A directory entry with `client_help` and no `client_secret`: a client
  of the owner's with no secret. `harness connect` asks for its ID and
  stores nothing.

The directory has 67 entries now (PagerDuty's EU server added after the first real sign-in, 2026-12-01).

Rulings:

- R12: where a server's metadata offers a scope that deletes or sends,
  the entry asks for the others: Close without `mcp.write_destructive`,
  Pipedrive without `admin` and `mail-sending:full`. Elsewhere the
  metadata's scopes, as before. Cost if wrong: a tool fails with the
  service's scope error; `scope =` in mcp.ini adds it.
- R13: Apify and Cloudflare Radar get no `reads =` (R7): Apify's scrapers
  and browser read any address they are given, and Radar's URL scanner has
  Cloudflare visit one. Every tool of theirs asks.
- R14: left out: Cloudflare's browser rendering server (every tool reads an
  address the model picks), Stack Overflow's (its 401 names no metadata
  and none is at the well-known places, so harness can't find its
  sign-in), and addresses a service made for one client (HubSpot's
  `/anthropic`, Dropbox's `/claude_app_mcp`, a Microsoft 365 server on
  claude.com).

- R15: one redirect address for every client the owner makes:
  `http://127.0.0.1:47615/callback`. Why: a service that matches the port
  needs a fixed one, and one to remember is simpler than five. Cost if
  wrong: another program on 47615 at the time of a sign-in; the sign-in
  says so, and `redirect_port =` in mcp.ini moves it (the client's
  address too).
- R16: read only where the service makes that a choice: Zoom asks for its
  read scopes only, PagerDuty's address is its read-only tool group with
  read scopes. Asana has no read-only choice: its changing tools ask.
  Box's credentials and HubSpot's sign-in page do offer it (found at the
  first real sign-ins, 2026-12-01), and the README says to choose it.
  Cost if wrong: the owner adds scopes or takes the address's tool group
  off.
- R17: left out: Slack (an app's redirect address must be https, or
  `localhost` after opting into PKCE, which Slack can't undo; harness
  comes back to `127.0.0.1`) and MongoDB Atlas (its sign-in takes only
  the clients MongoDB lists; else a service account with the
  client_credentials grant, which harness's sign-in doesn't have).

Not checked: a sign-in to any of them (it needs the owner's accounts).
For the clients the owner makes, also not seen: that HubSpot takes an
http loopback address (its docs show `http://localhost:6274/...` for the
MCP Inspector), that Asana's MCP app takes one (its guide shows them, its
OAuth page says https), that Box's admin-made credentials take one, and
that Zoom's MCP server takes a public client's token.
PostHog's metadata names 161 scopes, all of which harness asks for; that
its sign-in takes them all is not seen yet.

## For the desk (the Mac session)

The desk has no page for MCP servers. A Connectors page would show the
directory (`harness connect`'s list), a Connect button that starts the
sign-in and shows its link (the desk opens it in the browser), a
Disconnect button, and each connected server's tools with which are
reads. The pieces it needs are in `connectors.zig` (the directory and
`status`) and `main.zig`'s `connectCmd`/`disconnectCmd`. Not started
here: the desk is the Mac session's.

## Not done

- No sign-in was completed against a real service (that needs the
  owner's accounts); the sign-in itself is the one `harness mcp login`
  has, tested against harness's fake server.
- Client ID metadata documents (CIMD), which Anthropic recommends to
  directory servers: they need a public page for harness's client, so
  that is the owner's decision. Seven services offer them; all of those
  also offer dynamic registration.
- Slack and MongoDB Atlas (R17).
- A completed sign-in to Google: it needs the owner's Cloud project and
  client. Not checked against Google: that a Desktop app client takes
  `http://127.0.0.1:PORT/callback` (Google documents the loopback address
  with any port) and that Google's token endpoint takes the `resource`
  parameter.
