# harness: deep research (design)

2026-12-20. Owner's request: "agents and LLMs usually stop fast, or don't
even use the internet to look for new information beyond what they were
trained on, when I ask them to research a topic. harness should have a
deep research toggle that digs out everything related instead of just
the top of the list (whoever made the list)." The owner then said to
keep building, so the open choices below are the Mac session's calls.

## Why

Today harness's `search` asks one engine (Brave), one query, and takes
the top 8 results. `fetch`/`browse` read pages, and `delegate` runs up
to 8 helpers. Nothing makes the model keep going: it decides when it has
enough, and it usually stops after a page or two, or answers from what
it was trained on. The results it does see are one engine's ranking of
one wording of the question.

## What it is

A **research run**: harness, not the model, drives a loop that searches
widely, reads deeply, follows citations, and stops only when new sources
stop adding anything (or a budget runs out). It ends in a **written
report** in the workspace where every finding cites the pages it came
from, plus the full list of what was searched and read. Chat gets a
short summary and the report's path.

## Goals

1. Breadth past the top of any one list. Many wordings of the question,
   including contrarian ones ("criticism of", "problems with",
   "alternatives to") and searches for primary sources. More than one
   engine where configured. Result pages past the first. Reads spread
   across domains rather than taken in rank order.
2. Depth. Pages are read in full and their claims are taken with a
   verbatim quote. One hop of citations is followed toward primary
   sources.
3. Knowing when to stop. Rounds continue until two rounds in a row add
   (almost) no new claims for any sub-question, or the time, page or
   model budget runs out. The report says which.
4. A report a person can check. Every finding cites sources, and
   harness checks that each cited quote is in that page's text. It has
   a section on disagreements and a section on gaps (sub-questions with
   thin or no sources), and lists every source read (cited or not) and
   every result found but not read, with the reason.
5. Safe. The run holds nothing private (below), so it needs no question
   per page.

Non-goals (phase 1): a desk-app control (the desk app's pages are the
Windows session's; it gets a handoff note), resuming a run after harness
restarts, paid search APIs beyond what is configured, logging in to
sites, and downloading files.

Anti-goals: a report with a claim no read page supports; a run that
silently read only the first results; a run that could carry the
owner's private data to a site.

## The toggle

- `/deep on` / `/deep off` in a conversation: while it is on, the agent
  is offered a `research` tool and told to use it for any question that
  needs outside information. `/deep` alone says whether it is on.
- `/deep QUESTION` starts one run now, with the owner's own words as the
  question.
- `harness research "QUESTION"` runs one from the command line and
  prints the report's path.
- A `research` call from the agent is asked every time (not allowed for
  24 h, never in a run nobody watches). The question shows the exact
  question that will leave the machine, and the budget. `/deep QUESTION`
  and the CLI are the owner's own words and the owner's own start, so
  they aren't asked.

## The clean room

A research run is a fresh run with no memory, no conversation history,
no files, no secrets, no household or people data. Its only input is
the question. Its only tools are harness's own (not the model's):
search, page reads, and writing the report through harness. Because it
holds nothing private, a page address can only carry the question and
other public text. So inside a research run, page reads go unasked even
after outside text, which is the gate's one exception for it. Also:

- **Local addresses are refused.** Only public http(s) addresses are
  read. Loopback, private, link-local, CGNAT and `.local` addresses are
  refused, before and after DNS, so a page can't send the run to the
  router or to a local service.
- **`deny fetch` rules still apply.** The gate's hard limits are
  unchanged.
- **The question is shown before it leaves.** The ask above, or the
  owner typed it.

## The loop

1. **Scope** (one model request): sub-questions (3–8), and for each, 4–8
   search wordings: plain, contrarian, primary-source, dated (this year
   and the last), and in other languages where the topic calls for it.
   Also what would count as covered.
2. **Gather**: every wording is sent to every engine. Brave asks for 20
   results a page and up to `pages` pages (`offset`). An MCP search tool
   named in `[research] engines` (e.g. Exa's `web_search_exa`) is called
   with the wording. Addresses are normalized (scheme, host lower-case,
   no fragment, no tracking parameters) and de-duplicated. Each result
   keeps every engine, wording and rank it was seen at.
3. **Choose what to read** (no model): a round reads up to `per_round`
   pages:
   - round-robin across sub-questions, then wordings, then engines;
   - at most `per_domain` reads per domain for the whole run;
   - at least a third of a round's reads from results ranked past 10;
   - results seen by several engines or wordings first within a slot.
   Already-read addresses are never read again.
4. **Read**: `fetch` in parallel (up to `parallel`), falling back to
   `browse` when the text is nearly empty. Each page's text is kept (cut
   at `page_bytes`) with its SHA-256.
5. **Extract** (one model request per page, the `[research] model`):
   claims relevant to a sub-question, each with a verbatim quote. Also
   links worth following: cited studies, official documents, the
   primary source of a quoted figure. harness keeps a claim only when
   its quote is found in the page's text (whitespace- and case-folded).
   Followed links join the queue at one hop.
6. **Saturation**: a claim is new when no kept claim for that
   sub-question has the same normalized quote, or more than 0.8 word
   overlap. After each round, a sub-question with fewer than `dry` new
   claims counts a dry round. When every sub-question has two dry rounds
   in a row, gathering ends. Before that, a **gap step** (one model
   request) proposes new wordings for the sub-questions with the fewest
   sources and for any disagreement found, and they go to step 2.
7. **Write** (one model request with the kept claims and their source
   numbers): the answer, findings per sub-question, disagreements, gaps.
   harness checks every `[n]` against a source that was read and holds a
   kept claim. A sentence citing nothing that exists is cut, and the
   report says how many were. Then the source list is appended, written
   by harness rather than the model:
   - read and cited;
   - read and not cited;
   - found but not read (domain cap, budget, refused, failed), with the
     engine, wording and rank of each.
8. **Done**: the report goes to `documents/research/YYYY-MM-DD-SLUG.md`
   in the workspace. Chat gets a short summary (the answer's first
   paragraph, the counts, why it stopped, the path). Progress lines go
   to the conversation every `progress_s` seconds while it runs (rounds,
   found, read, kept claims). `/stop` ends a run; the report is then
   written from what was kept, and says it was stopped.

## Budget and settings (`[research]`)

```ini
[research]
model =            ; a model of [models] for extract, gap and write; default: the conversation's
minutes = 30       ; the whole run
pages = 150        ; page reads in all
requests = 400     ; model requests in all
per_round = 24
per_domain = 4
parallel = 6
engine_pages = 3   ; Brave result pages per wording (20 a page)
engines =          ; MCP search tools beside Brave: server/tool, comma-separated
page_bytes = 60000
dry = 2
progress_s = 120
```

The ask before an agent's `research` call states these limits. The
report states what was used.

## Where it lives

- `harness/src/research.zig`: the loop, the choice of what to read,
  saturation, citation checks and the report.
- The search call is made reusable from `tools.zig`, with count/offset
  and the result's rank.
- The gate: a research run's page reads are allowed unasked, and its
  local addresses are refused (`gate.zig` with a `research` flag on the
  run context).
- `core.zig`: `/deep` and the conversation toggle. `agent.zig`: the
  `research` tool (asked every time, refused unattended).
- `main.zig`: `harness research`. `config.zig`: `[research]`.
- Docs: `docs/research.md`, a line in `docs/tools.md` and
  `docs/commands.md`, and README.

## Tests (no real search API, no real model, ever)

The existing fake Brave route in `fake.zig` gets ranks and offsets, and
fake pages are added, some citing others. A scripted model drives the
tests. They cover:

- breadth: reads include ranks past 10, the domain cap holds, and
  several engines are used;
- a quote not in the page is dropped;
- a report sentence citing a missing source is cut;
- saturation stops the run, and budget stops say why;
- a local address is refused, before and after a redirect;
- a page read in a research run isn't asked, while the same read in a
  normal run after outside text is asked;
- an agent's `research` call is asked, and refused unattended;
- the report file holds the source lists;
- `/stop` writes a partial report.

## Calls made without the owner

- Written report rather than a better chat answer.
- 30 min / 150 pages / 400 requests by default.
- A clean-room run rather than asking for each page.
- Asked every time when the agent starts it.
- Brave plus configured MCP search tools rather than new paid engines.
- No restart resume in phase 1.
