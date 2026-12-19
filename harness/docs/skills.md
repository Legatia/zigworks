# Skills and planners

## Skills

Skills are folders in the agentskills.io format (`skills/NAME/SKILL.md`
with `name` and `description`). The agent sees their names and
descriptions (those its definition's `skills` take), loads one with
`skill` when it fits, and can save one with
`skill_save` (asked, showing its name, description and body; the file a
save replaces is kept in `state/skills/NAME/versions/`, the last 10). `/skills`
lists them, `/skill rm NAME` removes one.

harness ships one: `errands` (Errands and upkeep: The errands skill),
written to `skills/errands/` by `harness init --butler`, by `/errands` and
at the first start of a home that kept whole errands before, when there is
none, and never over one you changed. Its source is
`examples/butler/skills/errands/` in the repository. Written so, it has
no source to update from: `harness skill list` shows it as saved by the
agent.

A loaded skill starts with "Base directory for this skill: PATH" (its
folder's absolute path) and ends with the other files in its folder and
the folders in it (200 at most; past that it says how many there are), read
with `skill`'s `file`. `shell` may start in a skill's folder (`dir` set to
it, or a folder in it), on this machine only: that is decided as a
command in the workspace is (the same rules, the same questions; a
skill's script may write anything a command may, so nothing in it is
taken as read-only).

At the terminal, `harness skill add SOURCE` installs one:

- from a folder (a folder of skills installs each of them, or the one
  `--skill NAME` names);
- from GitHub: `OWNER/REPO[/PATH][@REF]`, the names skills.sh lists, or a
  github.com link. The repo comes as one archive (no `git` needed),
  pinned to the commit it names;
- from an https link to a `SKILL.md`: that file alone.

It shows the skill first: its description and source, its files and
scripts, its license, what it asks for (`allowed-tools`: shown, then
ignored; the gate decides) and the variables it expects. Then it asks
(`--yes` from a script). A name already installed is refused.
`skills/.sources` keeps each one's source, commit and hash:

- `harness skill list`: each skill and its source ("saved by the agent"
  for the agent's own; "edited" when changed since it was installed);
- `harness skill show NAME`: its whole `SKILL.md`;
- `harness skill update [NAME]`: fetches again, shows what changed and
  asks. One you edited needs `--force`; the old one is kept in
  `state/skills/NAME/versions/`;
- `harness skill rm NAME`: removes it.

Limits, per skill: 300 files, 10 MB, 64 KB for `SKILL.md`, 256 KB a
file; no links, absolute paths or `..`. A skill over them is listed and
the rest of a repo still installs. A download stops past 50 MB. Fetching is
your command, not the agent's: https only (plain http only to this
machine). An installed skill's scripts run only through `shell`, which
the gate decides. A skill you installed marks the run as outside text
when it is loaded (questions name its source); one you or the agent
wrote marks nothing. What its text asks for is asked, or refused in a
run nobody watches, as any call (injection case 32).

## Planners

[planmcp](../../planmcp/README.md) is an MCP server for planning trips and
days: public transport with live delays (Transitous), walking, cycling
and driving times (OSRM), sights, offices and their opening hours
(OpenStreetMap), travel guides (Wikivoyage, Wikipedia), the weather
(Open-Meteo) and public holidays (Nager.Date), all free services with no
key or account. Its tools only read. Add it to mcp.ini as `[plan]` with
`reads = hints`, never with `own = yes`: its answers are other people's
data, and it sends your place names and dates to those services.

Its skills (`harness skill add PATH/planmcp/skills`) plan a trip, an
outing, a week of meals, an errand at an office and a visitor's
arrival, and set up a commute watch: a workflow
(`examples/butler/workflows/commute.wf`) that checks your usual
connection each weekday morning with no model call and writes only when
it is late, cancelled or not running, or when the check failed.
Bookings, purchases, messages to others and calendar entries stay
yours: the skills only propose them, and harness asks unless you
allowed that tool.

The planner skills mark a run as outside text when they are loaded, so
planmcp's reads ask after them. To let them run unasked in your own runs
only, add to rules:

    [owner]
    allow mcp plan/*
    [all]

and send /reload. Then, in your own runs, words a page or a mail put in
the run can reach these services through planmcp without a question.
Still never `own = yes`.

## Planning a purchase

[shopmcp](../../shopmcp/README.md) is an MCP server for planning a
purchase for a purpose: the parts a project needs, with the facts each
must have and the parts that must match; whether the offers found work
together (requirements, pins used twice, a power budget, a connector
both sides share); and whole baskets compared as delivered, with
shipping once a seller, import VAT for goods from outside the EU and a
flag where customs duty may apply. It reaches no network: the agent
reads shops' pages with `browse`, `fetch` or `web` and records each
offer. It buys nothing. Add it to mcp.ini as `[shop]` with
`reads = hints`, never with `own = yes`: its offers are copied from
shops' pages.

Its skill, `plan-a-build` (`harness skill add PATH/shopmcp/skills`),
asks what the build is for, writes the needs, finds and records offers,
checks the fit, shows two or three baskets and stops.

shopmcp also keeps guides for putting the parts together, step by step,
and its `guide-a-build` skill takes a person through one: steps written
from the makers' documents (each step names its source), safety steps
first, and a check for each step that the agent runs with `shell` on the
machine the parts are on. A step is marked done only by its check's
output, or, for a safety step, by the person's word; failed attempts are
kept for troubleshooting. A purchase is the
owner's call, seller by seller through spendmcp ([Purchases](mcp-and-connectors.md#purchases-spendmcp)).
