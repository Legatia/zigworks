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

Members', rooms', apps' and clients' sections; the environment a
definition's own file names; the budget
for routines (money is refused unattended without one, and the audit does
not read the budget); a check of the action log (`harness log verify`);
starting the servers to learn every tool's name; the same report on the
desk.

## Tests

Unit tests in `audit.zig`, written first: the starting rules give nothing
open; `allow shell *`, `allow fetch *`, `allow mcp NAME/*`, a grant for a
`curl` command and an `allow send *` each give the finding that names
them; a narrow line gives none and is listed; a read after outside text
asks; a money tool is never open. The smoke script runs the command on a
fresh home (exit 0) and on one with `allow shell *` (exit 1, the line
named).
