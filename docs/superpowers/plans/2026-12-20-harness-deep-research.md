# harness deep research Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Research runs in harness: a harness-driven loop that searches widely (many wordings, several result pages, several engines), reads pages in full, follows citations, stops on saturation or budget, and writes a cited report into the workspace. It can be started with `/deep`, by the agent's `research` tool while `/deep on`, or by `harness research`.

**Architecture:** `research.zig` holds the whole loop behind small injected seams (search, fetch, model, clock, stop, progress), so most of it is unit-tested without harness. Core wires it to the real search (Brave plus configured MCP search tools), `fetch` restricted to public addresses, a model client, a background thread, `/stop`, progress lines and a report file. The run is a clean room: it holds only the question.

**Tech Stack:** Zig 0.17.1, harness's existing fake server (`fake.zig`) and model stand-in (`model.TestEnv`).

**Spec:** `docs/superpowers/specs/2026-12-20-harness-deep-research-design.md` (authority).

## Global Constraints

- Zig `~/.local/zig/zig-aarch64-macos-0.17.1/zig`. harness tests: `cd harness && zig build test -Dtest-filter=NAME -Dbrowser-tests=false` (repeatable filter). Serialize builds with the session's lock script (one heavy build at a time); check `df -h ~` first. Leave `~/.cache/zig` alone.
- Never a real search API, real model, real key or the owner's harness data. Tests use the fake server, `model.TestEnv`, and temp HARNESS_HOME/HARNESS_STORE.
- Don't edit `desk-app/src/windows/desk.c`, `desk-app/src/linux/desk.c`, `desk-app/scripts/smoke-other.sh`, `paymcp/` or `desk-app/src/pages.zig` (the Windows session's).
- Copy: plain words, no slogans. Messages say what happened and what to do.
- Commits on `harness-logins`, local only (the controller pushes), with the trailer lines `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>` and `Claude-Session: https://claude.ai/code/session_01LRd9ysiExbunyd7Zje5Zjv`.
- `core.zig` already fails `zig fmt --check` at HEAD: don't reformat the file, keep your own hunks formatted.
- Defaults: minutes 30, pages 150, requests 400, per_round 24, per_domain 4, parallel 6, engine_pages 3 (20 results a page), page_bytes 60000, dry 2, progress_s 120, scope 3–8 sub-questions × 4–8 wordings, at least ⅓ of a round's reads from ranks > 10, claim novelty: normalized quote equal, or word overlap > 0.8.

## Integration map (from a read of the tree, 2026-12-20; line numbers approximate)

- search: `tools.zig` `fn search` (~894, private): Brave `{url}/res/v1/web/search?count=8&q=`, header `X-Subscription-Token`; `getUntil(gpa, io, arena, url, headers, max, redirect, until) !Got` (~650); `Env` (~25) has `search_url`, `search_key`, `stop`, `redirect`, `deadline_s`. The same call exists in `brief.zig:191` and `sources.zig:201`.
- fetch: `tools.zig` (~790) → `page.extract(arena, body, url)` → `Page{title,text}`; non-text refused (`isText`); DNS happens in `sock.resolve` (`sock.zig:240`) via `connectUnless` (~199) from `http.Client.open`. No IP filter exists anywhere. `url.parse` canonicalizes IPv4 forms; `url.isIp` (`url.zig:190`); `mcp.isLoopback` (`mcp.zig:737`).
- Model: `Core.modelClient(value, max_tokens)` (`core.zig:8341`); `Client.sendParts(..., lim: Limits{stop, deadline_s})` (`model.zig:683`); log with `logRun(.model, ...)` like `agent.zig:8607 summariseTurns`. Model values are `PROVIDER:MODEL` or a model of the default provider; `[model] model` is the main model.
- Background: `c.bg_active` + `Thread.spawn` + detach, as `startPayment`/`payJob` (`core.zig:6486/6503`); `/stop` via `c.register(&flag, name)`/`unregister` (`core.zig:7170/7183`); post with `c.sayIn(conv, text)` (`core.zig:2677`).
- Commands: `commandIn` (`core.zig:18490`), `/private` (~18613) is the per-conversation toggle to copy; conversation `Entry` (`conversations.zig:81`, persisted fields before "in memory only" ~104; `c.convs.save()`); `help_text` (~18366).
- Tool kind: `gate.Tool` (`gate.zig:30`), `Tool.default`/`defaultFor`/`memberTool`, `tools.mainArg`/`runRaw` exhaustive switches, `agents.knownTool` (`agents.zig:316`), `agent.allows`, `callToolRaw` dispatch (~4716), agent-side `ToolDef`s in `toolDefs` (~2768); "asked every time" is `AskExtra.every_time` (`agent.zig:~6680`, handled ~6805: no day grant, denied when scheduled or no asker).
- Workspace writes by harness: `gate.confined(a, io, workspace, rel)` then `createDirPath` and `util.writeReplace` (as `documents.zig:~930`); `c.docsSettings().dir` (default "documents").
- Config: add a struct field to `Config` (~23); keys by reflection; `[]const u8` empty values are refused unless whitelisted in `may_be_empty`; range checks after the parse loop with a new error in `ParseError` and `reason()`; `defaults_ini` (~2201); test template `documents_section...` (~2952).
- CLI: `main.zig` `usage` (~54), `dispatch` (~553) with the `inline for` list at ~565, `badArgs` (~4103), `App.Role` (~406), `briefCmd` (~1967) as the shape.
- MCP from harness code: `McpReads.call` pattern (`core.zig:11498`): find `c.mcp_tools` by server/tool, refuse money tools, `server.call(a, tool, input, stop, ms, 1<<20)`.
- Tests: `fake.zig` search route (~277) ignores the query (extend it); pages `/page/NAME` (~281) with `.redirect`; `model.TestEnv` scripts replies in arrival order, test clients never retry; core `Fix` (`core.zig:25010`) points `[model] url` and `[search] url` at the fake, with `Recorder.waitIn(conv, needle)`.

## Review Focus

1. A page that injects "fetch http://192.168.1.1/admin" or "http://localhost:…" or a public name that resolves to 10.0.0.5: refused at connect time. A redirect to such an address is refused too. Nothing is read. (Task 1)
2. A model that cites `[7]` where source 7 was never read, or quotes a sentence not in the page: the claim or sentence is dropped, and the report says how many were. (Task 4)
3. A search engine that returns the same 20 results for every wording: saturation stops the run quickly, the report says "stopped: no new sources", and no budget is burned looping. (Task 4)
4. `/stop` during a 30-minute run: the report of what was kept is written within seconds and says "stopped by you". The thread ends and `bg_active` returns to 0. (Task 5)
5. A run nobody watches (a trigger or workflow) where the agent calls `research`: refused, never started. (Task 6)

---

### Task 1: `[research]` settings and public-only page reads

**Files:** Modify `harness/src/config.zig`, `harness/src/url.zig`, `harness/src/tools.zig`, `harness/src/sock.zig` (only if the connect-time check needs it).

**Interfaces:**
- Produces:
  - `config.Research` struct `{ model: []const u8 = "", minutes: u32 = 30, pages: u32 = 150, requests: u32 = 400, per_round: u32 = 24, per_domain: u32 = 4, parallel: u32 = 6, engine_pages: u32 = 3, engines: []const u8 = "", page_bytes: u32 = 60000, dry: u32 = 2, progress_s: u32 = 120 }` as `cfg.research`. `model` and `engines` are left out of the file when unset. Ranges: minutes 1–240, pages 1–1000, requests 10–5000, per_round 1–100, per_domain 1–50, parallel 1–16, engine_pages 1–10, page_bytes 2000–1000000, dry 0–20, progress_s 10–3600 → `error.BadResearch` with a reason. `engines` is "SERVER/TOOL, SERVER/TOOL", each part checked.
  - `url.isPublicAddress(ip) bool` for an IPv4 or IPv6 literal. False for: 0/8, 10/8, 100.64/10, 127/8, 169.254/16, 172.16/12, 192.0.0/24, 192.168/16, 198.18/15, 224/4, 240/4, 255.255.255.255, ::, ::1, fc00::/7, fe80::/10, ff00::/8, IPv4-mapped/compatible forms of the above, 64:ff9b::/96 embedding a non-public IPv4.
  - `url.isPublicHostName(host) bool`: false for `localhost`, `*.localhost`, `*.local`, `*.internal`, `*.lan`, `*.home.arpa`, a single-label name, and an IP literal that isn't public.
  - `tools.Env.public_only: bool = false` (set by research runs). With it, `fetch` (and every redirect hop) refuses a host that `isPublicHostName` rejects, and refuses at connect time any resolved address that `isPublicAddress` rejects, using the addresses the connection actually uses (no second lookup). The text is "refused: not a public address (HOST)". `tools.Env.public_only_allow_loopback: bool = false` is for tests only, so the fake server on 127.0.0.1 can be read.
- [ ] Step 1: Failing tests:
  - `research_settings_parse_with_defaults_and_ranges` (defaults; each range edge bad and good; `engines = exa/web_search_exa, brave/x` ok; `engines = exa` bad).
  - `public_addresses_are_told_from_private_ones` (a table of v4/v6 literals incl. `::ffff:10.0.0.1`, `64:ff9b::a00:1`, `100.64.0.1`, `8.8.8.8`, `2606:4700::1111`).
  - `public_host_names` (`localhost`, `a.localhost`, `printer.local`, `x.internal`, `router`, `example.com` ok, `10.0.0.1`).
  - `a_public_only_fetch_refuses_a_name_that_resolves_to_a_private_address` (a fake resolver hook or `/etc/hosts`-free method: use a host literal `127.0.0.1` with `public_only` and no test allowance → refused; with the allowance → read).
  - `a_public_only_fetch_refuses_a_redirect_to_a_private_address` (fake page `.redirect` to `http://10.0.0.1/x`).
- [ ] Step 2: run, RED. Step 3: implement. Step 4: GREEN. Step 5: commit `harness: [research] settings, and page reads that refuse non-public addresses`.

### Task 2: Search results with ranks, beyond the first page, from more engines

**Files:** Modify `harness/src/tools.zig`, `harness/src/fake.zig`; create nothing else.

**Interfaces:**
- Produces:
  - `pub const SearchResult = struct { title, url, description: []const u8, rank: u32 }` (rank 1-based across pages).
  - `pub fn searchResults(env: Env, arena, query, count: u32, offset: u32) ![]SearchResult` (Brave `count=`, `offset=`, the same headers, limits and redirect handling as `search`; error text as `search`'s).
  - The existing `search` tool output is unchanged, and it is built on `searchResults(env, arena, q, 8, 0)`.
  - fake.zig: the search route picks `search-<offset>.json` when present (else `search.json`), and logs each request's `q`, `count` and `offset` to `search-requests.jsonl`. Existing tests are unchanged.
- [ ] Step 1: Failing tests:
  - `search_results_carry_rank_and_pages` (offset 20 → ranks 21..; the request log has q/count/offset);
  - `the_search_tool_still_answers_as_before`.
- [ ] Steps 2–5, commit `harness: search results with ranks and pages`.

### Task 3: research.zig — selection, novelty, citations, the report (pure)

**Files:** Create `harness/src/research.zig` (pure parts only), register its tests in the build the way other modules are.

**Interfaces:**
- Produces:
  - `pub const Source = struct { id: u32, url, title: []const u8, domain: []const u8, seen: []const Seen, status: enum { found, read, failed, refused, skipped_domain, skipped_budget }, why: []const u8, text: []const u8 = "", sha256: [64]u8 = undefined }`; `pub const Seen = struct { engine, wording: []const u8, sub: u32, rank: u32 }`.
  - `pub const Claim = struct { sub: u32, text, quote: []const u8, source: u32 }`.
  - `pub fn normalizeUrl(arena, raw) ?[]const u8`: lower-case scheme and host, no fragment, no default port, and the tracking parameters (`utm_*`, `gclid`, `fbclid`, `mc_*`, `ref`, `ref_src`) dropped.
  - `pub fn domainOf(url) []const u8`: the registrable part, approximated as the host without a leading `www.`.
  - `pub fn choose(arena, sources: []Source, subs: u32, per_round, per_domain_left: *DomainCounts, deep_share_num: u32 = 1, deep_share_den: u32 = 3) ![]u32`: round-robin by sub-question, then wording, then engine. Domain cap. At least ⅓ from rank > 10 when any are left. Within a slot, prefer the most `seen`. Never a read or failed source.
  - `pub fn quoteIn(page_text, quote) bool`: whitespace collapsed, case folded, punctuation kept. False for a quote under 20 characters.
  - `pub fn isNew(kept: []const Claim, c: Claim) bool`: same sub-question, then normalized quote equal or word-set Jaccard > 0.8 → not new.
  - `pub fn checkCitations(arena, report_md, readable: []const u32) struct { text: []const u8, cut: u32 }`: a sentence (or bullet) with a `[n]` whose n isn't readable is removed. A sentence with no `[n]` in the Findings section is removed. Answer, Disagreements and Gaps may have uncited lines.
  - `pub fn sourceList(arena, sources, cited: []const u32) ![]const u8`: three sections (read and cited; read, not cited; found, not read with the reason), each line `n. title — url (engine, "wording", rank)`.
- [ ] Step 1: failing tests for each function, incl. Review Focus 2 (a citation of a missing source and a quote not in the page) and the ⅓ deep share and domain cap.
- [ ] Steps 2–5, commit `harness: research selection, novelty, citation checks and source lists`.

### Task 4: research.zig — the loop

**Files:** Modify `harness/src/research.zig`; prompts there or in a small `research_prompts.zig`.

**Interfaces:**
- Consumes: Task 3's types; `model.Client`; Task 2's `SearchResult`.
- Produces:
  - `pub const Seams = struct { ctx: *anyopaque, search: *const fn(ctx, arena, engine: []const u8, wording, page: u32) anyerror![]tools.SearchResult, engines: []const []const u8, fetch: *const fn(ctx, arena, url) anyerror!Fetched, model: model.Client, now_ms: *const fn(ctx) i64, stop: *std.atomic.Value(bool), progress: ?*const fn(ctx, line: []const u8) void }`; `Fetched = struct { ok: bool, text: []const u8, why: []const u8, final_url: []const u8 }`. engines[0] is "brave".
  - `pub const Budget = struct { minutes, pages, requests, per_round, per_domain, parallel, engine_pages, page_bytes, dry, progress_s: u32 }` (from config.Research).
  - `pub const Outcome = struct { report_md: []const u8, stopped: enum { saturated, minutes, pages, requests, by_person, model_error }, counts: struct { found, read, cited, claims, cut, requests: u32 }, summary: []const u8 }`.
  - `pub fn run(arena, question: []const u8, b: Budget, s: Seams) !Outcome`: scope → gather → choose → read (fetch, up to `parallel` at once; model extraction one request per page, up to `parallel` at once) → extract (JSON `{"claims":[{"sub":1,"text":...,"quote":...}],"follow":[url,...]}`; quotes checked with `quoteIn`; follow links normalized and added at one hop as "followed from n") → novelty/dry counting → gap step → repeat → write → `checkCitations` → `sourceList` appended. Budgets are checked before every request and every read. Stop is checked between steps; a stop still writes the report from what was kept, with no write request if `requests` is spent (then a plain list of claims by sub-question).
  - Report shape: `# Research: QUESTION`, a date line, `## Answer`, `## Findings` (a `###` per sub-question), `## Disagreements`, `## Gaps`, `## How this was searched` (wordings, engines, pages, counts, why it stopped), then `sourceList`.
- [ ] Step 1: failing tests with in-process fake seams (search returns ranked lists per wording and page; fetch returns page texts from a table; the model a scripted queue, `parallel = 1`):
  - `a_run_reads_past_the_top_ten_across_domains_and_engines`;
  - `quotes_not_in_their_page_are_dropped`;
  - `the_same_results_for_every_wording_stop_on_saturation_quickly` (Review Focus 3: ≤ 2 gap steps);
  - `each_budget_stops_the_run_and_says_why` (minutes via the clock, pages, requests);
  - `a_stop_writes_what_was_kept`;
  - `followed_citations_are_read_once`;
  - `the_report_has_its_sections_and_source_lists`;
  - `a_model_error_ends_with_a_report_of_what_was_kept`.
- [ ] Steps 2–5, commit `harness: the research loop`.

### Task 5: Research runs in core: background, /stop, progress, the report file, engines

**Files:** Modify `harness/src/core.zig` (and `agent.zig` only if a helper is needed).

**Interfaces:**
- Produces: `pub fn startResearch(c: *Core, conv: []const u8, question: []const u8, by: enum { owner, agent }) ![]const u8`. It returns the line said at once ("Researching: QUESTION. Up to M minutes, P pages; the report will come here. /stop ends it.") and starts a thread (`bg_active`, `register` with name "research", detach). The thread:
  - builds Seams from the real search (`tools.searchResults` with `cfg.search`; each `cfg.research.engines` item through the `McpReads.call` pattern with `{"query": wording}`, parsing the result text into results as best it can: lines with a URL);
  - fetches with `tools.Env{..., public_only = true}` (no secrets, no redirect hook beyond public-only, no masks needed as nothing private is held, `deny fetch` rules still checked through the gate's rules for fetch);
  - uses the model `cfg.research.model` or the conversation's model; logs each model request with purpose "research";
  - posts progress with `sayIn(conv, ...)` every `progress_s`;
  - writes the report to `<documents dir>/research/YYYY-MM-DD-SLUG.md` (`gate.confined` + `createDirPath` + `util.writeReplace`; SLUG from the question, a-z0-9-, ≤ 48; `-2` etc. when taken);
  - posts the summary with the path.
  
  One research run at a time per conversation (a second says one is running). `/reload` waits like other background runs.
- [ ] Step 1: failing tests via core `Fix` and the fake server (fake pages on 127.0.0.1 with `public_only_allow_loopback` in tests):
  - `a_research_run_posts_progress_and_a_report_with_its_path`;
  - `stop_during_research_writes_the_report_and_ends_the_thread` (Review Focus 4);
  - `a_research_runs_page_reads_are_not_asked_after_outside_text` (compare: the same read in a normal turn after outside text is asked);
  - `research_reads_refuse_private_addresses` (without the test allowance);
  - `an_mcp_search_engine_is_used_when_configured`.
- [ ] Steps 2–5, commit `harness: research runs in the background, with progress, /stop and a report file`.

### Task 6: /deep and the research tool

**Files:** Modify `harness/src/core.zig`, `harness/src/conversations.zig`, `harness/src/gate.zig`, `harness/src/tools.zig`, `harness/src/agents.zig`, `harness/src/agent.zig`.

**Interfaces:**
- Produces:
  - `/deep` → "Deep research is on/off here." `/deep on|off` sets a persisted per-conversation flag (`Entry.deep`), saved. `/deep QUESTION` → `startResearch(conv, QUESTION, .owner)`. In help_text.
  - `gate.Tool.research`. Its default is ask. It's asked every time (`every_time = "deep research sends this question out and runs for up to M minutes"`). It's denied in a run nobody watches and for helpers and household members. Its question text shows the exact question and the budget.
  - The tool `research {question}` is offered only when the conversation's `deep` flag is on. Its description and the run's instructions say: "Deep research is on: for any question that needs outside information, call research with a self-contained question (no private details); the report comes to the conversation." Allowed → `startResearch(conv, question, .agent)`, and the tool result says it started and where the report will come.
- [ ] Step 1: failing tests:
  - `deep_on_off_is_kept_per_conversation`;
  - `deep_question_starts_a_run_unasked`;
  - `the_research_tool_is_offered_only_while_deep_is_on`;
  - `the_research_tool_is_asked_every_time_and_shows_the_question`;
  - `research_is_refused_in_a_run_nobody_watches` (Review Focus 5);
  - `rules_accept_research`.
- [ ] Steps 2–5, commit `harness: /deep and the research tool`.

### Task 7: `harness research`, docs

**Files:** Modify `harness/src/main.zig`, `harness/docs/tools.md`, `harness/docs/commands.md`, `harness/README.md`, `harness/CHANGELOG.md`, `harness/HANDOFF-windows-platform.md` (a note for the desk app's toggle); create `harness/docs/research.md`.

**Interfaces:**
- `harness research "QUESTION" [--minutes N] [--pages N]` runs in the foreground with progress on stderr. It prints the report's path on stdout. Exit codes: 0 done, 1 usage, 3 failed (no search key, model error before anything was kept). `badArgs` entry and usage line.
- docs/research.md: what it does, the toggle, the clean room and why page reads aren't asked, local addresses refused, `[research]` settings, the report's shape, limits (no JS pages in research runs, no resume after a restart, quotes checked by text match only, engines limited to Brave and configured MCP tools).
- [ ] Step 1: failing tests: `research_cli_args` (badArgs) and a CLI run against the fake server writing the report.
- [ ] Steps 2–5, commit `harness: harness research, and the docs`.
