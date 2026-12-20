# Deep research

Phase 1. Not yet run against a real search engine or model: it passes
its tests against stand-ins for both, and nothing more.

A research run answers one question by searching widely, reading many
pages in full and writing a report in which each finding cites the pages
it came from. Harness drives the loop, not the model: the model does not
decide when it has enough.

## What a run does

One search engine's top results are one ranking of one wording of the
question. A run goes past that:

1. **Scope.** One model request splits the question into 3 to 8
   sub-questions and gives each 4 to 8 wordings: the plain one, a
   contrarian one ("criticism of", "problems with", "alternatives to"),
   one aimed at primary sources, dated ones (this year and last), and
   other languages where the topic calls for them.
2. **Gather.** Every wording goes to every engine. Brave is asked for up
   to `engine_pages` result pages of 20 results each; an MCP search tool
   named in `engines` is called with the wording. Addresses are
   normalised (scheme and host in lower case, no fragment, no tracking
   parameters) and de-duplicated. Each result keeps every engine,
   wording and rank it was seen at.
3. **Choose.** No model is involved. A round reads up to `per_round`
   pages, taken in turn across sub-questions, wordings and engines; at
   most `per_domain` pages from one domain in the whole run; at least a
   third of a round's reads from results ranked past 10; results seen by
   several engines or wordings first. A page is never read twice.
4. **Read.** Pages are read with `fetch`, up to `parallel` at once, and
   kept up to `page_bytes` of text.
5. **Extract.** One model request per page returns the claims that bear
   on a sub-question, each with a quote. Harness keeps a claim only if
   its quote is in the page's text. The model also names links worth
   following (a cited study, an official document, the source of a
   figure); those are read next, one hop out.
6. **Stop or go on.** A claim is new when no kept claim for that
   sub-question has the same quote or shares more than 0.8 of its words.
   A sub-question that gains fewer than `dry` new claims in a round has a
   dry round. When every sub-question has had two dry rounds in a row,
   gathering ends. Before that, one model request proposes new wordings
   for the sub-questions with the fewest sources and for any
   disagreement found, and the loop goes round again.
7. **Write.** See [The report](#the-report).

A run also ends when `minutes`, `pages`, `requests` or `searches` is
used up, when no search returned a result, when nothing found is left to
read, when a model request fails in a way that would fail the rest, when
every page's model request failed, or on `/stop`. The report says which,
under "How this was searched":

- `Stopped by you.`
- `Stopped: new pages stopped adding claims (2 rounds in a row with fewer than N new claims for every sub-question).`
- `Stopped: no search returned results.`
- `Stopped: nothing was left to read.`
- `Stopped: the time limit (N min) was reached.`
- `Stopped: the page limit (N) was reached.`
- `Stopped: the model request limit (N) was reached.`
- `Stopped: the search limit (N) was reached.`
- `Stopped: a model request failed (REASON).`

When the search limit is reached no more searches are made: the pages
already found are still read, but no gap step asks for new wordings, and
the run ends when nothing is left to read (or earlier, on saturation or
another limit).

### Searches

Every Brave result page and every MCP search call counts as one search
against `searches`. The first gather alone sends each wording to each
engine: sub-questions × wordings × (`engine_pages` + one per MCP engine)
searches, up to 8 × 8 × 3 = 192 with Brave alone at the defaults, and a
gap step adds up to 3 wordings per sub-question, each searched the same
way. A Brave page that comes back with fewer than 20 results ends that
wording's pages early.

When Brave answers 429 (too many requests) with a `Retry-After` of 10
seconds or less that fits in the run's time, the run waits that long and
asks once more. A second 429, or a longer or missing wait, is noted under
"How this was searched" and that search gives no results.

## Starting one

- **`/deep QUESTION`** starts a run with your words as the question.
  Nothing is asked: it is your own start.
- **`/deep on`** and **`/deep off`** set, for the conversation you send
  them in, whether the agent is offered the `research` tool. While it is
  on, the agent is told to use the tool for any question that needs
  outside information and to write the question so it stands alone, with
  no private details. `/deep` alone says whether it is on. The setting is
  kept per conversation; in main before an owner is paired (the desk
  alone) it is kept in `state/switches`, and main takes it when one is.
  On the desk, the **Deep research** switch at the chat's head sends
  `/deep on` or `/deep off` to the conversation open there.
- **The `research` tool** is asked every time. The question shows the
  exact question that will leave the machine and the limits: "Up to M
  minutes, P pages, S searches, R model requests". "Allow 24 h" is not offered, and an `allow research`
  rule does not lift the question: it is asked every time, whatever the
  rules say. In a run nobody
  watches (a trigger, a workflow, a goal's run) it is refused and never
  starts. Helpers and household members do not have it.
- **`harness research "QUESTION" [--minutes N] [--pages N]`** runs one
  in the foreground, with progress lines on stderr, and prints the
  report's whole path on stdout. It is your own start, so nothing is
  asked. The question is one argument, so it is quoted. Exit codes: 0 a
  report file was written, whatever ended the run (a stop or a model
  error included); 2 usage; 1 no report file (no search key and no
  `engines`, the run could not be made, or the file could not be written:
  the report itself is then printed on stdout instead of its path, and
  stderr says why). `--minutes` (1 to 240) and `--pages` (1 to 1000)
  replace `[research] minutes` and `pages` for that run. The first Ctrl-C
  stops the run and the report of what was kept is written; a second
  cuts that report's write, so harness writes its own plain report from
  the claims kept and prints its path; a third ends harness.

`/deep QUESTION`'s answer names the limits: "Researching: QUESTION Up to
M minutes, P pages, S searches; the report will come here." `/deep on`
and `/deep off` take any case, and `yes`/`no`, `true`/`false`, `1`/`0`
as `/private` does.

One run at a time per conversation; a second `/deep QUESTION` says one
is running. A research run does not take one of the background places
of `[limits] concurrent_runs`: briefs, tasks, schedules and apps' runs
start beside it as they would without it.

## What leaves the machine

The question, and nothing else of yours. It goes to the search engines
(Brave, and each MCP search server in `engines`), as the question and
its wordings, and to every site the run reads, as part of the search
that found it or, for a followed link, as the address alone. A model
request carries the question, page text and the claims kept.

Harness does not check the question for private details. Write it as
you would type it into a search engine. Names, addresses, numbers and
anything you would not want a search engine or a site's log to hold
should not be in it. For the agent's `research` call the ask shows you
the question before it leaves; for `/deep QUESTION` and the CLI it is
your own text.

## The clean room

A research run is a fresh run that holds only the question: no memory,
no conversation history, no files, no stored secrets, no household or
people data. Its tools are harness's own: search, page reads, and
writing the report. The model has no other tool.

Because it holds nothing private, an address it reads can carry only the
question and public text. So, inside a research run, a page read is not
asked, even after the run has read outside text. In a normal run that
read would be asked ([The gate](gate.md)); this is the one place the
gate makes that exception. The rest of the gate stays: `deny fetch`
rules still apply, and so do the hard limits (only http and https, no
address with a name before `@`).

Local and private addresses are refused. Only public addresses are read:
not loopback, private, link-local, shared (100.64.0.0/10) or reserved
ranges, not `localhost`, `.local`, `.internal`, `.lan` or `.home.arpa`
names, not single-word names. The check is made on the name and again
on the addresses the connection actually uses, and on every redirect,
so a page cannot send a run to your router or a service on this
machine, nor can a public name that resolves to one. The report lists
such a result under "Found, not read", with the reason `refused: not a
public address (HOST)`, HOST being the name or address in the link (or
in the redirect) that was refused, such as `refused: not a public
address (10.0.0.1)` or `refused: not a public address (router.example)`
for a public-looking name that resolves to a private address. A `deny
fetch` rule gives `refused by a deny rule (...)`.

## Settings

```ini
[research]
; model =            ; PROVIDER:MODEL for scope, extract, gap and write; default: the conversation's
minutes = 30         ; the whole run, 1 to 240
pages = 150          ; page reads in all, 1 to 1000
requests = 400       ; model requests in all, 10 to 5000
per_round = 24       ; page reads in a round, 1 to 100
per_domain = 4       ; reads from one domain in the whole run, 1 to 50
parallel = 6         ; reads at once, 1 to 16
engine_pages = 3     ; Brave result pages per wording (20 results a page), 1 to 10
; engines =          ; MCP search tools beside Brave: SERVER/TOOL, SERVER/TOOL
page_bytes = 60000   ; text kept per page, 2000 to 1000000
dry = 2              ; a round with fewer new claims than this for a sub-question is dry for it, 1 to 20
progress_s = 120     ; seconds between progress lines, 10 to 3600
searches = 300       ; search calls in all (a Brave result page or an MCP search each), 10 to 2000
```

`model` and `engines` are left out of the file when unset. `engines`
names tools of servers in `mcp.ini`, such as `exa/web_search_exa`; each
is called with `{"query": WORDING}` and its answer is read for the lines
that hold an address. A value out of range, or an `engines` part without
a `/`, is refused when the file is read, with the reason. Brave needs
the search key as for the `search` tool.

## The report

The report is Markdown in the workspace, at
`documents/research/YYYY-MM-DD-SLUG.md` (the documents folder is
`[documents] dir`; the date is your local day; SLUG is made from the
question, at most 48 letters, digits and hyphens; a name that is taken
gets `-2`, `-3`). It starts with `# Research: QUESTION` and the date.
Its sections:

- **Answer**: the answer to the question.
- **Findings**: one part per sub-question. Each finding cites sources as
  `[n]`.
- **Disagreements**: where sources contradict each other.
- **Gaps**: sub-questions with thin or no sources.
- **How this was searched**: why the run ended (the lines above), the
  wordings and engines used, searches and rounds, counts (found, read,
  failed, refused, cited), claims kept, quotes not found, model answers
  that were not JSON, sentences cut, and what was used of each budget.
- **Sources read and cited**, **Sources read, not cited**, and **Sources
  found, not read**, each with the reason (domain cap, budget, refused,
  failed). Harness writes these lists, not the model. A line looks like:

```
[3] Title of the page — https://example.org/a (brave, "problems with X", 14)
```

  that is the title, the address, and each engine, wording and rank the
  result was seen at (several, set off by `;`, when more than one search
  returned it). In "Found, not read" a line ends with the reason, such as
  `— skipped, domain limit: domain limit (4) reached`, `— skipped,
  budget: the page limit` (or the time, model request or search limit),
  `— not read: the run ended` (stopped, saturated or a model error first),
  `— failed: status 404` or `— refused: not a public address
  (10.0.0.1)`. A reason that says "refused" itself, such as a redirect
  a deny rule stopped, stands alone: `— the redirect to … was not
  followed: refused by a deny rule (…)`.

Harness checks the citations. Every `[n]` must be a source that was
read and has a kept claim, and every quote must be in that page's text,
matched at word boundaries (not in the middle of a word). A claim whose
quote is not found is dropped. A sentence that cites a source that was
not read is cut everywhere; a sentence that cites nothing is cut too,
except in the Answer, Disagreements, Gaps and How this was searched
sections. "How this was searched" says how many quotes and sentences
went.

If the write request fails, is stopped or returns something that is not
JSON, harness writes the report itself: the Answer says no answer was
written and why, Disagreements says "Not assessed.", and the kept claims
are listed by sub-question with their citations. If no claim was kept
there is no write request, and the Answer says why: `No page was read.`,
`No claim was taken from the pages read: the model requests for them
failed.`, or `No page read held a claim on this question.`

If the report file cannot be written, the report is not lost: in chat it
follows the summary whole, after "The report could not be written to
documents/research (REASON); here it is:"; the CLI prints it on stdout.

Chat gets a short summary: the answer's first paragraph, the counts, why
the run ended and the report's path.

## Progress and /stop

Every `progress_s` seconds the conversation (on stderr for the CLI)
gets a line such as `Research: round 3, 41 found, 18 read, 22 claims
kept.`

`/stop` (or `/stop research`) ends the gathering, and the report is
written from what was kept; it says `Stopped by you`. The write request
may take up to two minutes after a stop or the time limit. A second
`/stop` while the report is being written, or harness quitting, cuts
that write too, and harness writes its own plain report from the claims
kept (see above). In the CLI the first Ctrl-C is the first stop, the
second cuts the write as a second `/stop` does, and a third ends
harness. `/reload` is refused while a research run goes (the run reads
the settings, keys, rules and MCP servers as they are); `/stop research`
first.

Each model request of a run (scope, extract, gap, write) is logged as
its own line with the purpose `research`; so are each search (a Brave
search with the wording and the result page, never the key; an MCP
search with the wording) and page read. The log holds the question, the
addresses and the sizes, not the page text.

An MCP search engine's answer has your stored keys and secrets masked
out before it is read for addresses, so none reaches a site or the
model.

## Limits

- **No JavaScript pages.** A run reads pages with `fetch` only, not
  `browse`. A page that needs JavaScript to show its text is read as
  what the server sent. If the server answered, it counts as read, and
  gives no claims when that text holds none.
- **No resume.** A run is not continued after harness restarts; what it
  had gathered is not picked up again.
- **Quotes are checked by text match.** Harness confirms that a quote is
  in the page's text. It does not confirm that the page is right, that
  the quote supports the claim as worded, or that the model read it
  fairly. Read the sources you rely on.
- **Engines.** Brave, and MCP search tools you name in `engines`. No
  other engine, and no paid search API beyond those.
- **The question is not checked** for private details (above).
- **Not covered in phase 1:** logging in to sites, downloading files.
