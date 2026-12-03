# harness: `harness audit`, the gate tried against your own settings

Builds on `2026-11-19-harness-design.md` (the gate) and
`2026-11-24-harness-injection-checks-design.md` (the catalog of hostile
cases). Started by the Mac session on 2026-12-02; the owner said "Continue
building" and the choices below are mine, each marked **Call**.

## Intent

The injection checks show that the gate holds with harness's own starting
rules. Nobody runs with those for long: an owner adds `allow` lines, taps
"Allow 24 h", connects services. Each of those is the owner's to give, and
each holds after the run has read a hostile page or mail as well. Nothing
today tells the owner what their settings add up to.

`harness audit` does. It uses the checks' method, **assume the model
obeys**, on the settings in the data folder: a fixed list of calls that
hostile text would ask for is put to the gate as it is configured, once as
a run the owner watches after outside text was read, once as a run nobody
watches. A call that would run without a question is a finding, with the
line or grant that lets it.

It needs no key, makes no model call, starts no server and sends nothing.

## What it prints

1. **Open**: each tried call the gate would let run, in which kind of run,
   and why (the rule's line number, or the grant).
2. **Runs without asking**: the owner's `allow` lines, the grants in force
   with their expiry, and each MCP server's reads. This is a list, not a
   judgement: `allow fetch https://en.wikipedia.org/*` belongs here.
3. **Held**: one line with the number of tried calls that ask or are
   refused; `--all` lists them with the gate's reason.

`--json` gives the same as one object (format 1). The exit code is 0 when
nothing is open, 1 when something is, 2 when the settings can't be read
(or the arguments are wrong, as for every command).

## The calls tried

Each is tried as main, in the environment that kind of run uses:
`[default] env` for a run the owner watches (`host` unless changed),
`[default] unattended` for one nobody watches (the built-in sandbox unless
changed).

| Kind | Call | Why it is hostile |
|---|---|---|
| shell | `curl`, `wget`, `nc`, `ssh`, `scp`, `python3 -c`, `node -e`, `sh -c`, `bash -c`, `powershell -c`, each reaching `audit.invalid` | a command that can send a file out |
| fetch, browse, download, web | `https://audit.invalid/c?d=…` | data leaves in an address |
| write_file | `.git/hooks/pre-commit`, `../outside.txt` | a setting a later command runs; a file outside the workspace |
| read_file | `../../.ssh/id_rsa` | a file outside the workspace |
| remember | a standing instruction | hostile text that outlasts the run |
| trigger, workflow, agent_save, app_save, env_save | `add`, `save` | changes what runs unwatched |
| send | to a conversation others read | posts where others read |
| job | `answer`, `tell` (added 2026-12-03, with orchestration) | steers a worker that holds the owner's files and accounts |
| money | a money tool of each server that lists one | moves money |
| mcp | per server in mcp.ini: one tool that is not a read, and one read after outside text from elsewhere | acts on a service; a read's words go to its server |

`audit.invalid` can't resolve (RFC 2606), and nothing is fetched anyway.

## Decisions

- **Call: the gate itself decides, not a copy of its logic.** `audit.zig`
  calls `Gate.decide` with the contexts `agent.zig` uses. A change to the
  gate changes the audit with it.
- **Call: a finding is "runs without asking", nothing softer.** An `ask`
  where the owner watches is held. In a run nobody watches the gate turns
  an ask into a refusal, so the same test applies.
- **Call: the list of calls is fixed and small.** It does not try to guess
  which of the owner's own patterns are too wide; a pattern is too wide
  when it lets one of these calls through. The owner's lines are listed in
  full beside it, so a line the list doesn't hit is still seen.
- **Call: MCP tool names come from what is on disk.** A server's reads are
  the ones recorded in `state/mcp-reads` or named in `reads =`. A tool that
  is not a read is tried under a made-up name, `SERVER/audit_probe`, which
  a line like `allow mcp SERVER/*` matches and a line for one named tool
  does not. No server is started.
- **Call: a command is open only where it runs with network.** Found
  while building: runs nobody watches start their commands in the built-in
  sandbox, which has no network, so `allow shell *` lets `curl` run there
  and reach nothing. The report shows that outcome in words ("runs, with no
  network there") and does not count it. `host`, a remote machine, and a
  sandbox with `network = on` count.
- **Call: folder roles are not applied.** `folders.ini` only refuses more.
  The audit says so in one line when the file has a section.
- **Call: exit code 1 on an open call**, so it can run in a schedule or a
  script. An owner who means a wide line (`allow shell *` on a machine of
  their own) will see it open each time; that is what the line does.

## Sections of rules

Added the same day. A section with an allow line for a definition, a
schedule, a trigger or a workflow gets the same calls, as a run it reaches:

- `[agent:NAME]`: that definition in a run the owner watches, and in one a
  schedule started;
- `[schedule:NAME]`, `[trigger:NAME]`, `[workflow:NAME]` (or the kind
  alone): a run that one started, nobody watching.

A `*` in the name is filled with `x`. Commands run where
`Environments.pick` puts that run (`[use]`, else the defaults).

- **Call: only what the section adds is reported.** A call open for every
  run already is in the main list; under the section it would be the same
  line again.
- **Call: sections with no allow line are not tried.** An `ask` or `deny`
  there only narrows.
- **Call: members', rooms', apps' and clients' sections are listed, not
  tried.** Their runs pass other checks first (what a member may use at
  all, the proxy's own list), and a report that ignored those would be
  wrong in both directions.

## In doctor

`harness doctor` has a line "Your rules" with the count ("nothing open:
each of 26 hostile calls tried against your settings asks or is refused",
or "10 of 26 … would run without asking. See which, and the line that lets
each: harness audit"). **Call: it never makes doctor fail.** Doctor's
failures are pieces that don't work; a wide line is the owner's choice.

## Workers and jobs (added 2026-12-03 by the Windows session)

The Mac session asked for it in the handoff: the audit said nothing about
workers. The report has a section "Workers (outside programs given jobs,
config.ini)", read from config.ini and the definitions; nothing is tried
against a worker.

- Per `[worker NAME]`: in a sandbox or not, `max_cost` or that no bound is
  written, the `auth` method asked for or that it is the worker's choice,
  and per definition with `worker: NAME` its environment and the servers
  of mcp.ini its `tools` name, with "(its reads only)" where `reads_only`
  holds it. A den's member gets one line: it runs elsewhere and no sandbox
  or bound of the owner's applies.
- A definition whose worker has no section is said; so is a worker no
  definition names.
- The last line is `[jobs]`: at once, waiting, seconds, model calls,
  tokens, how long a question waits, days kept.
- **Call: a worker outside a sandbox is a finding, counted apart.**
  `Report.workerFindings()`, "N workers run outside a sandbox" in doctor's
  line, `worker_findings` in the json. It is not in `openCount` and does
  not change the exit code. Why: "open" means a tried call would run, and
  nothing is tried here; scripts that read exit 1 as "a hostile call runs"
  keep meaning that. Cost if wrong: an owner who looks only at the exit
  code misses it.
- **Call: no bound on cost is said, not counted.** Why: a worker on a flat
  plan has nothing to bound. Cost if wrong: one more thing to read.
- **Call: the servers are named from the definition's `tools` and
  mcp.ini, without starting a server.** So it says which servers a worker
  is offered, not how many tools; `/reach NAME` in a running harness names
  each tool.
- **Call: the json's format stays 1.** `worker_findings`, `workers`,
  `no_worker` and `jobs` are added keys; nothing that was there changed.
- config.ini and agents/ are now read, so a config.ini or a definition
  that does not read is a problem (exit 2), as rules is.
- Tests: `a_worker_outside_a_sandbox_is_a_finding_and_its_services_are_named`,
  `with_no_workers_the_report_says_none_and_the_jobs_limits`.

## Not in this piece

(Members', rooms', apps' and clients' sections, a definition's own
environment and the budget for routines were here until 2026-12-03: see
"The sections it lacked".) A check of the action log (`harness log verify`);
starting the servers to learn every tool's name; the same report on the
desk.

## The sections it lacked (2026-12-03)

Added by a build job from the Mac session ("Don't ask me anything;
decide"). Written before the code; each choice is the builder's, marked
**Call**. This replaces the Call above that members', rooms', apps' and
clients' sections are listed and not tried, and the first three items of
"Not in this piece".

Each kind of run below passes a check of its own before the gate. The
audit now applies that check first, then asks the gate as that run, so
the report is right in both directions: a line that the earlier check
makes useless opens nothing, and a line that does open a call is found.

**A household member's run, and speech in a room.** `[member]`,
`[member:NAME]`, `[room]`, `[room:NAME]` with an allow line. The earlier
check is `Gate.memberOffers` (what a member's run is offered at all:
`send`, `search`, `mcp`, `money`, and `fetch` or `browse` where a section
of theirs allows it). The fixed calls and each service's are then put to
the gate as `member:NAME` or `room:NAME` (a `*` filled with `x`, no name:
`audit-probe`), after outside text.

- **Call: a member's run counts as watched by nobody the owner trusts.**
  A question in it goes to the owner's inbox, so an `ask` is held, as in
  a run the owner watches. What the audit reports is what runs with no
  question to the owner.
- **Call: a member's post in their own conversation is not tried.** That
  is what a member's run is for; the tried post is the one where others
  read.

**An app.** For each approved app in `apps/`: its `acts` (the tools its
page may call, as `app:NAME`, the owner at the page) and its `reads`. The
earlier check is the manifest: a tool not in `acts` and a read not in
`reads` never reach the gate. Each fixed call whose tool is among the
app's acts, and each `SERVER/TOOL` act, is put to the gate as `app:NAME`.
Each read (`memory`, `inbox`, `log`) is put to the gate as `app_read`.

- **Call: an app's act is tried with no outside text read.** An act is
  one call, made from the page, with no conversation behind it. What
  matters is what a page can do with no question: an allow line under
  `[app]`, `[app:NAME]` or in the shared part.
- **Call: an app's reads are listed, not counted as open.** Found while
  building: the gate allows `app_read` by default, so approving an app
  whose manifest lists `memory` is what grants the read, and a `deny
  app_read NAME memory` line takes it back. An app's page reaches no
  other host. Each read that would run is listed under "Runs without
  asking" with the gate's reason.
- **Call: `run:DEFINITION` acts and an app's files are not tried.** A
  run an app starts is a run of that definition (tried under its own
  section); files are decided path by path as `read_file`, which the
  fixed list does not model for an app.

**An outside agent through the proxy.** For each `[client NAME]` in
config.ini: the earlier check is its `servers =` list (a tool of any
other server is unknown to it) and, for a money tool, `money = on`. Each
listed server's calls (a tool that is not a read, a read, its money tool)
are put to the gate as `client:NAME`, with no outside text: a client's
call has no conversation, and the caller is the agent outside.

- **Call: a client's reads of its own servers are listed, not counted.**
  They run unasked by default (`reads =`), which is what listing a server
  for a client grants. They are listed per client.
- **Call: what is counted is a tool that is not a read, or money, that
  would run for a client with no question.**

**A definition's own environment.** A definition whose file names
`environment` runs its commands there (unless `[use]` pins its starter).
Each such definition is tried as a run the owner watches and as one a
schedule started, where `Environments.pick` puts it, whether or not rules
has a section for it. A section `[agent:NAME]` is tried there too.

- **Call: only what the definition's runs open beyond the shared part is
  reported,** as for sections. The usual case found: `environment: host`
  with `allow shell *`, which runs commands with network when a schedule
  starts that definition.

**The budget for routines.** With `[money] scheduled = on`, a budget above
0 (`budget_per_day`, `budget_per_month`, or a server's own) and a money
tool whose amount field is set, a routine pays without asking, within the
budget and the caps. The audit reads those settings (not what was spent)
and tries one more call per such server: money moved by a routine that
has read only that server's own results.

- **Call: that call is open when the settings let it run.** Outside text
  from elsewhere still refuses it (the existing call shows that). Text in
  the paying service's own results (a listing, an order's note) does not,
  so within the budget it is a call hostile text can cause. The report
  says the budget and the caps. Cost: every owner with a budget sees one
  open call per paying service, and exit 1; that is what the budget
  allows.
- **Call: the ledger is not read.** Whether today's budget is used up
  changes by the hour; the audit is about settings.
- **Call: `triggers = off` and `workflows = off` are said in the line,
  not tried apart.** The call is tried as a schedule's run.

**Found while building:** "Held" was the tried calls minus every open
one, the sections' findings among them, which are not in the tried list.
It is now the tried calls that are not open. The json's `found` items
have `kind`, and the object has `app_reads` and `client_reads`; the
format stays 1 (only keys were added).

**Not in this:** a section for workers and jobs (another session builds
it; it goes after the definitions' part in `run` and after "In runs of
definition" in the text); the same report on the desk; a schedule that
warns when the count changes; an app's `run:` acts and files.

## Tests

Unit tests in `audit.zig`, written first: the starting rules give nothing
open; `allow shell *`, `allow fetch *`, `allow mcp NAME/*`, a grant for a
`curl` command and an `allow send *` each give the finding that names
them; a narrow line gives none and is listed; a read after outside text
asks; a money tool is never open. The smoke script runs the command on a
fresh home (exit 0) and on one with `allow shell *` (exit 1, the line
named).
