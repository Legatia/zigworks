# headrun phase 1 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A Zig CLI, `headrun`, that runs one computer-use task on a target (deskmcp + headterm over MCP) from a request to a verified result, with NOCA's five controls.

**Architecture:** A file-backed task store (atomic `task.json`, hash-chained `events.jsonl`, artifacts by SHA-256, a lock) is the only source of truth. A runner drives planner → executor steps → assessor through two seams, `model.Client` and `tools.Server`, so unit tests script both; the real implementations are HTTP model clients and an MCP stdio client.

**Tech Stack:** Zig 0.17.1 (std only; libc on macOS only, as spendmcp), Python 3 stand-ins for the smoke test.

**Spec:** `docs/superpowers/specs/2026-12-20-headrun-design.md` (read it first; it is the authority).

## Global Constraints

- Zig: `~/.local/zig/zig-aarch64-macos-0.17.1/zig`. Project layout, build.zig and smoke-script conventions as `spendmcp/` (copy its `build.zig` shape: `unit` and `test` steps, test options carrying stand-in paths).
- Copy `spendmcp/src/ini.zig` and `spendmcp/src/jv.zig` into `headrun/src/`; port `canonical`/`writeCanonical` from `harness/src/jv.zig` into headrun's jv.zig (no `util.zig` dependency: inline the JSON string writer).
- No test ever calls a real model API or uses a real key. Tests use a temp `HEADRUN_HOME` (`mktemp -d`), never `~/.config/headrun`.
- A key is read only from the environment variable `key_env` names, at request time. It is never written to `task.json`, `events.jsonl`, stdout or an error message.
- Typed text is never stored: in observations, requests and events, a tool argument named `text`, `value` or `keys` is replaced by `{"length":N}` (`store.redactArgs`). `args_sha256` is over the real canonical arguments.
- Every command prints exactly one JSON object on stdout. Exit codes: 0 ok, 1 usage, 2 refused, 3 failed.
- States: `planning running paused awaiting_input interrupted succeeded failed stopped`; final: `succeeded failed stopped`.
- Defaults: `max_steps` 50, `max_turns` 40, `max_requests` none; replans ≤ 3; plan corrections ≤ 2; assessor corrections ≤ 2; unattended reconciles ≤ 3; model retries ≤ 4 within 120 s; assessor pictures ≤ 8; stored tool text ≤ 65536 bytes.
- Copy rules: plain words in messages and README, no slogans.
- Commits on branch `harness-logins`, local only (the controller pushes at the end), message trailer:
  `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>` and `Claude-Session: https://claude.ai/code/session_01LRd9ysiExbunyd7Zje5Zjv`.
- Don't touch other projects' files except `.github/workflows/ci.yml` and the root `README.md` (Task 8).

## Review Focus

1. A model that wraps its JSON in a ```json fence or adds a sentence before it: the plan/assessment is still read (first `{` to matching last `}`), and only truly invalid JSON costs a correction round. (Task 5)
2. The MCP server dies (EOF / broken pipe) during an act: the observation becomes `uncertain`, the step stops, nothing is retried. (Task 6)
3. A task id like `../x`, `a/b`, empty or 65 chars: refused with exit 2, nothing written outside `tasks/`. (Task 2)
4. A tool result of several MB (a big accessibility tree): stored and sent capped at 65536 bytes with `[cut: N bytes]`, the task goes on. (Task 6)
5. `respond` to a request that isn't open, or the same response twice: exit 2, task unchanged, revision unchanged. (Task 7)

---

### Task 1: Scaffold, configuration, CLI skeleton

**Files:**
- Create: `headrun/build.zig`, `headrun/build.zig.zon` (version `0.1.0-dev`), `headrun/LICENSE` (copy spendmcp's), `headrun/src/main.zig`, `headrun/src/config.zig`, `headrun/src/ini.zig`, `headrun/src/jv.zig`, `headrun/scripts/smoke.sh` (placeholder that prints `smoke: all ok`; Task 8 fills it)
- Test: tests inside `config.zig` and `main.zig`

**Interfaces:**
- Produces (config.zig):
  - `pub const Api = enum { anthropic, openai };`
  - `pub const Model = struct { api: Api, url: []const u8, model: []const u8, key_env: []const u8, max_tokens: u32 = 8192 };`
  - `pub const Target = struct { name: []const u8, desktop: ?[]const u8, desk: ?[]const u8, terminal: ?[]const u8 };` (command lines as written; `desk` required when `desktop` is set)
  - `pub const Config = struct { planner: Model, executor: Model, targets: []const Target };` (executor defaults to planner)
  - `pub fn parse(arena, text: []const u8) error{BadConfig, OutOfMemory}!Config` plus `pub fn lastError() []const u8`-style reason (or return a `Parsed = union { ok: Config, bad: struct { line: u32, why: []const u8 } }` — pick one, use it consistently).
  - `pub fn target(c: Config, name: []const u8) ?Target`
  - `pub fn configSha(arena, c: Config, t: Target) ![64]u8` — hex SHA-256 over api/url/model of both models and the target's fields, not key_env.
  - `pub fn home(arena, env) ![]const u8` — `$HEADRUN_HOME` or `~/.config/headrun` (Windows: `%APPDATA%\headrun`).
- Produces (main.zig): `pub fn out(w, value)` writing one JSON object + newline; exit codes as constants `exit_ok=0, exit_usage=1, exit_refused=2, exit_failed=3`; dispatch for `run status result list events respond resume pause stop replan verify version help` (unimplemented ones print `{"error":"not yet"}` exit 3 until later tasks).

- [ ] **Step 1: Write failing tests** in config.zig: `test "a_config_with_a_planner_and_a_target_parses"` (executor == planner; target `lab` has desktop `deskmcp`, desk `lab`, terminal null); `test "a_bad_config_names_its_line"` for each of: unknown section kind, `api = gemini`, missing `model`, `desktop` without `desk`, a target with neither desktop nor terminal, `key_env` with a lowercase or `=` char; `test "the_config_sha_ignores_key_env_and_changes_with_the_model"`.
- [ ] **Step 2:** `zig build unit` → fails (no code).
- [ ] **Step 3:** Implement config.zig; main.zig with `version` (`{"version":"0.1.0-dev"}`) and usage errors (`{"error":"..."}`, exit 1).
- [ ] **Step 4:** `zig build unit` passes; `zig build && ./zig-out/bin/headrun version` prints the version JSON.
- [ ] **Step 5:** Commit `headrun: scaffold, configuration, CLI skeleton`.

### Task 2: The task store

**Files:**
- Create: `headrun/src/store.zig`
- Modify: `headrun/src/main.zig` (status, result, list, events, pause, stop, verify use the store)

**Interfaces:**
- Produces:
  - `pub const State = enum { planning, running, paused, awaiting_input, interrupted, succeeded, failed, stopped };` `pub fn final(s: State) bool`, `pub fn canMove(from: State, to: State) bool` (table from the spec's state diagram: planning→running|paused|awaiting_input|failed|stopped|interrupted; running→planning (replan)|paused|awaiting_input|succeeded|failed|stopped|interrupted; paused→running|planning|stopped; awaiting_input→running|planning|stopped|failed; interrupted→running|planning|awaiting_input|stopped|failed).
  - `pub const ObsStatus = enum { read, in_flight, done, failed, denied, uncertain };`
  - `pub const Obs = struct { id: []const u8 ("obs-N"), step_id, tool, args_redacted_json, args_sha256: [64]u8, text, artifacts: []const [64]u8, status: ObsStatus, frame_before: ?[]const u8, frame_after: ?[]const u8, history: bool };`
  - `pub const StepRec = struct { id, description, profile: []const u8, depends_on: []const []const u8, status: enum{pending, running, done, failed, interrupted}, state_left: []const u8, facts_json: []const u8, turns: u32, transcript_json: []const u8 };` (transcript = the executor's message list so far, for resume)
  - `pub const Request = struct { id ("req-N"), kind: enum{approval, question, recovery, assessment_invalid}, step_id, call_id, tool, args_redacted_json, args_sha256, frame, plan_version: u32, text, open: bool, answer: ?enum{approve, deny, text}, answer_text };`
  - `pub const Limits = struct { max_steps: u32 = 50, max_turns: u32 = 40, max_requests: ?u32 = null };` `pub fn stricter(a, b) Limits`
  - `pub const Task = struct { id, state: State, revision: u64, request, target, approve_tools: bool, unattended: bool, config_sha: [64]u8, limits: Limits, requests_used: u32, plan_version: u32, plan_json: ?[]const u8, requirements_json: ?[]const u8, steps: []StepRec, observations: []Obs, human: []Request, replans: u32, reconciles: u32, plan_corrections: u32, assess_corrections: u32, result_json: ?[]const u8, failure: ?[]const u8, created, updated };`
  - `pub const Store = struct { io, gpa, home }` with:
    - `pub fn validId(id: []const u8) bool` — `[A-Za-z0-9_-]{1,64}`, not starting with `-`.
    - `pub fn newId(s, arena) ![]const u8` — `YYYYMMDDThhmmssZ-xxxx` (4 random hex).
    - `pub fn create(s, arena, t: *Task) !void` — error.Exists when the folder exists; writes task.json revision 1 and event `created`.
    - `pub fn load(s, arena, id) !Task`; `pub fn save(s, arena, t: *Task) !void` — error.Stale if disk revision ≠ t.revision; refuses a state move `canMove` rejects (error.BadMove, nothing written); bumps revision; atomic (tmp, fsync, rename, fsync dir).
    - `pub fn event(s, arena, id, kind: []const u8, data_json: []const u8) !u64` — line `{"seq":N,"time":"...","kind":...,"data":...,"prev":"<hex>"}`, prev = SHA-256 of the previous line's bytes (without newline); for seq 1, SHA-256 of the id. fsync after append.
    - `pub fn events(s, arena, id, after: u64, limit: u32) ![]const []const u8`
    - `pub fn putArtifact(s, id, bytes) ![64]u8`; `pub fn artifactOk(s, id, sha: [64]u8) bool` (re-hashes).
    - `pub fn lock(s, id) !Lock` (exclusive, non-blocking: error.Busy); `Lock.release()`. `pub fn locked(s, id) bool` (try-lock and release).
    - `pub fn writeControl(s, id, c: enum{pause, stop}) !void`; `pub fn takeControl(s, id) ?enum{pause, stop}` (reads and deletes).
    - `pub fn verify(s, arena, id) !struct { ok: bool, bad_seq: ?u64, bad_artifact: ?[64]u8 }`
    - `pub fn list(s, arena) ![]struct{ id, state, updated }`
    - `pub fn redactArgs(arena, args_json) ![]const u8` — replaces `text`/`value`/`keys` string values (any depth) with `{"length":N}`.

- [ ] **Step 1: Failing tests:** `test "a_task_round_trips_and_its_revision_guards_a_stale_save"`; `test "a_move_the_table_refuses_changes_nothing"` (succeeded→running: error.BadMove, revision and file bytes unchanged); `test "bad_task_ids_are_refused"` for `../x`, `a/b`, `""`, 65×`a`, `-x`, `a b`; `test "events_chain_and_verify_finds_an_edited_line"` (append 3, edit line 2's data on disk, verify → ok=false, bad_seq=2); `test "verify_finds_a_changed_artifact"`; `test "a_second_lock_is_busy"`; `test "control_is_taken_once"`; `test "redaction_keeps_only_lengths"` (`{"text":"héllo","x":{"keys":"ab"},"n":1}` → `{"text":{"length":6},"x":{"keys":{"length":2}},"n":1}`).
- [ ] **Step 2:** `zig build unit` fails.
- [ ] **Step 3:** Implement store.zig; wire `status ID` (`{"id","state","revision","steps":[{id,status}],"open_request":...}`), `result ID` (result_json or failure), `list`, `events ID [--after N] [--limit N]` (`{"events":[...],"next":N}`), `pause ID`/`stop ID` (refused exit 2 on a final task; on a task with no runner: pause moves running/planning→paused directly; stop moves to stopped), `verify ID`. A bad id → exit 2 `{"error":"bad task id"}`.
- [ ] **Step 4:** `zig build unit` passes.
- [ ] **Step 5:** Commit `headrun: the task store, its states and its hash-chained events`.

### Task 3: Tool servers over MCP stdio

**Files:**
- Create: `headrun/src/tools.zig`, `headrun/scripts/standin_desk.py`
- Modify: `headrun/build.zig` (test option `standin_desk` = path to the script)

**Interfaces:**
- Produces (tools.zig):
  - `pub const Tool = struct { name, description, schema_json: []const u8, read: bool };` read = `annotations.readOnlyHint == true and destructiveHint != true`.
  - `pub const Image = struct { png: []const u8 };`
  - `pub const CallResult = struct { text: []const u8, images: []const Image, is_error: bool };`
  - `pub const CallError = error{ Transport, Timeout, OutOfMemory };` — Transport: the server's pipe closed or the reply was unreadable *after* the request was written (the caller marks uncertain); `error.NotSent` when writing the request itself failed (caller may treat as not done).
  - `pub const Server = struct { ctx: *anyopaque, vt: *const VTable, pub fn list(..) ![]const Tool, pub fn call(s, arena, name, args_json, timeout_ms: u32) CallError!CallResult, pub fn close(s) void };`
  - `pub fn startMcp(io, gpa, argv_line: []const u8) !*Mcp` and `pub fn (m: *Mcp) server() Server` — spawns the command line (split on spaces, `"` quoting), MCP `initialize` (protocolVersion `2025-06-18`), `notifications/initialized`, `tools/list` (follows `nextCursor`), `tools/call`; JSON-RPC lines on stdin/stdout; stderr inherited to a file in the task folder is fine but optional.
  - `pub const Scripted = struct { tools: []const Tool, replies: []const ScriptedReply, calls: std.ArrayList(...) }` with `server()` — for unit tests of later tasks; a `ScriptedReply` is `union { ok: CallResult, transport, not_sent }`, consumed in order.
- standin_desk.py: an MCP stdio server with deskmcp's tool shapes: `desk_look` (read; returns text `frame: F1` and a 2×2 PNG image content), `desk_find` (read), `desk_click`/`desk_type`/`desk_key` (acts: require `frame` equal to the current frame, else `isError` text `stale look: ...`; on success the frame advances F1→F2… and text `frames: before F1 ... after F2`), `desk_wait` (read). Env `STANDIN_DESK_LOG` = file it appends each call's JSON to; `STANDIN_DESK_DIE_ON=TOOL` makes it exit(1) after reading that call, before answering.

- [ ] **Step 1: Failing tests:** `test "tools_are_listed_with_reads_marked"` (desk_look read, desk_click not); `test "a_call_returns_text_and_a_picture"`; `test "a_stale_frame_comes_back_as_an_error_not_a_crash"`; `test "a_server_that_dies_after_the_request_is_a_transport_error"` (STANDIN_DESK_DIE_ON=desk_click → error.Transport); `test "a_command_line_that_does_not_start_is_refused"`. Tests skip (`error.SkipZigTest`) when `python3` isn't on PATH.
- [ ] **Step 2:** `zig build unit` fails.
- [ ] **Step 3:** Implement; reuse spendmcp's spawn pattern (`spendmcp/src/keygate.zig` `start`) and Windows notes (`spendmcp/src/winspawn.zig`) only if needed for pipes.
- [ ] **Step 4:** `zig build unit` passes.
- [ ] **Step 5:** Commit `headrun: tool servers over MCP stdio, and a stand-in desktop`.

### Task 4: Model clients

**Files:**
- Create: `headrun/src/model.zig`, `headrun/scripts/standin_model.py`
- Modify: `headrun/build.zig` (test option `standin_model`)

**Interfaces:**
- Produces:
  - `pub const Block = union(enum) { text: []const u8, image_png: []const u8 (raw bytes), tool_use: struct { id, name, input_json: []const u8 }, tool_result: struct { id, text, images: []const []const u8, is_error: bool } };`
  - `pub const Message = struct { role: enum { user, assistant }, content: []const Block };`
  - `pub const ToolDef = struct { name, description, schema_json: []const u8 };`
  - `pub const Request = struct { system: []const u8, messages: []const Message, tools: []const ToolDef, max_tokens: u32 };`
  - `pub const Reply = struct { content: []const Block, stop: enum { end, tool_use, max_tokens, other }, input_tokens: u64, output_tokens: u64 };`
  - `pub const Client = struct { ctx, vt, pub fn send(c, arena, req: Request) Error!Reply };` `pub const Error = error{ Http, BadReply, NoKey, OutOfMemory, BudgetSpent };`
  - `pub fn anthropicBody(arena, model, req) ![]const u8`, `pub fn parseAnthropic(arena, body) !Reply`, `pub fn openaiBody(arena, model, req) ![]const u8`, `pub fn parseOpenai(arena, body) !Reply` (pure, unit-tested).
  - `pub const Http = struct { ... }` client: `pub fn init(io, gpa, m: config.Model, env, on_request: *const fn(ctx) error{BudgetSpent}!void, ctx) Http` and `client()`. `on_request` is called before every HTTP try (the runner counts and enforces `max_requests` there). Retries: status 429/500/502/503/504/529 and connection errors, ≤4 retries, all within 120 s of the first try, backoff 1 s·2^n with ±20% jitter, a numeric `Retry-After` honoured if it fits the window. Headers: anthropic `x-api-key`, `anthropic-version: 2023-06-01`; openai `Authorization: Bearer`. URLs: anthropic `{url}/v1/messages`, openai `{url}/v1/chat/completions` (url without trailing slash).
  - `pub const Scripted = struct { replies: []const Reply, requests: std.ArrayList(Request) }` with `client()` — for later tasks' unit tests; error.BadReply when the script runs out.
- standin_model.py: an HTTP server on 127.0.0.1 port 0 printing `PORT N` first (bind without the host-name look-up, as `smsmcp/scripts/phone.py`'s `QuickHTTPServer`), serving both paths; answers come from a JSON-lines script file (`--script FILE`), one reply per request in order, each `{"api_reply": <body>, "status": 200}` with optional `"retry_after"`; it appends every request body to `--log FILE`; checks the key header equals `--key`.

- [ ] **Step 1: Failing tests:** `test "anthropic_body_has_tools_images_and_tool_results"` (golden JSON compare after canonical); `test "openai_body_has_tools_images_and_tool_results"` (tool results become `role:"tool"` messages; images as `data:image/png;base64,` parts in a user message); `test "both_replies_parse_text_and_tool_calls"` (two fixed reply bodies each); `test "a_429_then_200_is_one_send_with_two_tries"` (against standin_model.py; on_request called twice); `test "a_missing_key_is_NoKey_and_no_request_is_made"`; `test "the_key_is_never_in_an_error_message"` (standin answers 401 with a body echoing the key; the returned error/message text lacks it).
- [ ] **Step 2:** `zig build unit` fails.
- [ ] **Step 3:** Implement with `std.http.Client`.
- [ ] **Step 4:** `zig build unit` passes.
- [ ] **Step 5:** Commit `headrun: Anthropic and OpenAI-compatible model clients`.

### Task 5: The plan and the planner

**Files:**
- Create: `headrun/src/plan.zig`, `headrun/src/runner.zig` (planning part), `headrun/src/prompts.zig`

**Interfaces:**
- Consumes: store.Task/Store (Task 2), model.Client/Scripted (Task 4), tools.Tool (Task 3).
- Produces:
  - plan.zig: `pub const Requirement = struct { id, text }; pub const Step = struct { id, description, profile, depends_on: []const []const u8 }; pub const Plan = struct { requirements: []const Requirement, steps: []const Step };`
  - `pub fn extractJson(text: []const u8) ?[]const u8` (first `{` … its matching `}`, string-aware).
  - `pub fn parse(arena, text, profiles: []const []const u8, max_steps: u32) union { ok: Plan, bad: []const []const u8 (reasons) }` — rules from the spec (ids `[a-z0-9_-]{1,32}`, unique, deps known, acyclic, profile in `profiles`, ≥1 requirement, 1..max_steps steps).
  - `pub fn order(arena, p: Plan) ![]const usize` — a topological order, ties by plan order.
  - runner.zig: `pub const Env = struct { io, gpa, store: *store.Store, planner: model.Client, executor: model.Client, servers: struct { desktop: ?tools.Server, terminal: ?tools.Server }, desk: ?[]const u8 };`
  - `pub fn plan(env: *Env, arena, t: *store.Task, extra: ?[]const u8) !void` — one planner request (prompts.planner), up to 2 corrections with the reasons, then `failed` with failure `plan_invalid`. On success: `plan_json`, `requirements_json`, `steps` (pending), `plan_version += 1`, state `running`, event `plan`. Keeps done steps whose id and description are unchanged in a replan (status stays done).
  - prompts.zig: `pub fn planner(arena, request, profiles_text, tools_text, extra) ![]const u8` etc. — plain instructions; the planner is told the exact JSON shape and that requirements must be checkable on the target.

- [ ] **Step 1: Failing tests:** `test "a_fenced_plan_with_a_sentence_before_it_is_read"` (Review Focus 1); `test "a_plan_with_a_cycle_an_unknown_profile_or_no_requirement_is_bad_with_reasons"`; `test "two_bad_plans_then_a_good_one_runs"` (Scripted: 3 replies; task running, plan_corrections 2); `test "three_bad_plans_fail_the_task_with_plan_invalid"`; `test "a_replan_keeps_done_steps_that_did_not_change"`.
- [ ] **Step 2:** `zig build unit` fails.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** passes.
- [ ] **Step 5:** Commit `headrun: plans and the planner`.

### Task 6: Steps: observations, approvals, reconciliation, budgets

**Files:**
- Modify: `headrun/src/runner.zig` (executor), `headrun/src/prompts.zig`

**Interfaces:**
- Consumes: Tasks 2–5.
- Produces:
  - `pub fn runSteps(env: *Env, arena, t: *store.Task) !void` — runs pending steps in `plan.order` until all done, one fails (task `failed`, failure `step_failed:<id>`), a person is needed (`awaiting_input`), a control file says pause/stop, or a budget runs out (`failed` with `step_budget_exhausted`/`request_budget_exhausted`).
  - Executor tools: the profile's server tools + `finish_step`, `ask_person`, `step_details` (schemas in prompts.zig).
  - Observation lifecycle exactly as the spec: read → `read`; act → (approval if needed) → write obs `in_flight` + `save` + event `act_sent` → call → `done`/`failed` (isError) / `uncertain` on error.Transport (step → interrupted, task → `awaiting_input` with a `recovery` request; unattended → replan path in Task 7). error.NotSent → `failed`, the model is told.
  - Approval: an act with `approve_tools == false`, or any call whose args have `"irreversible": true`, opens a request (kind approval) with `call_id`, `tool`, `args_redacted_json`, `args_sha256` (canonical), `frame` (the args' `frame` if any), `plan_version`; task `awaiting_input`; the executor transcript is saved so resume continues with exactly that pending call. `pub fn applyApproval(env, arena, t) !void` (used by Task 7's resume): runs the pending call only if tool, args_sha256 and plan_version match the open answered request; deny → tool_result "the person did not allow this".
  - Text cap: tool text over 65536 bytes is stored and sent as the first 65536 bytes + `\n[cut: N bytes]`.
  - `step_details {step_id, page}`: pages of 6000 characters over that step's observations; its result is marked `history` and is not citable.
  - Pause/stop: `takeControl` before every model request; pause → `paused`; stop → `stopped`.
  - Budgets: turns per step (`max_turns`), steps (`max_steps` counts started steps across replans), requests via the Http `on_request` hook and the Scripted client's count.

- [ ] **Step 1: Failing tests** (Scripted model + Scripted tools): `test "a_step_reads_then_acts_with_approval_then_finishes"` (pauses awaiting_input with an approval request whose args show `{"length":N}` for text; after an approve answer and applyApproval the act runs once; obs statuses read, done); `test "approve_tools_runs_acts_but_irreversible_is_still_asked"`; `test "an_approval_does_not_cover_other_arguments"` (answered for args A, the transcript's pending call is changed to args B → refused, a new request opens); `test "a_transport_error_on_an_act_is_uncertain_and_never_resent"` (Review Focus 2; Scripted tools record exactly one call); `test "a_huge_tool_result_is_cut"` (Review Focus 4); `test "pause_and_stop_are_honoured_before_the_next_request"`; `test "the_turn_budget_fails_the_step"`; `test "the_request_budget_fails_the_task"`; `test "step_details_is_history_and_cannot_be_cited"` (checked in Task 7's gate too, here: obs.history = true).
- [ ] **Step 2:** fails.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** passes.
- [ ] **Step 5:** Commit `headrun: steps, approvals bound to the exact call, uncertain acts`.

### Task 7: Assessment, recovery, respond, resume

**Files:**
- Create: `headrun/src/assess.zig`
- Modify: `headrun/src/runner.zig`, `headrun/src/main.zig` (`respond`, `resume`, `replan`)

**Interfaces:**
- Consumes: Tasks 2–6.
- Produces:
  - assess.zig: `pub const Verdict = struct { conclusion, items: []const struct { id, status: enum{satisfied, unmet, unknown}, reason, evidence: []const struct { step_id, observation_id } } };` `pub fn parse(arena, text) ?Verdict`; `pub fn check(t: *const store.Task, s: *store.Store, v: Verdict) []const []const u8` (problems; empty = acceptable): every requirement exactly once, no unknown ids, each satisfied cites ≥1 eligible observation (exists, its step is in the current plan and done, status read/done, not history, artifacts verify).
  - runner.zig: `pub fn assess(env, arena, t) !void` (≤8 newest pictures; corrections ≤2 then `awaiting_input` with request kind `assessment_invalid`; any unmet/unknown → replan with the reasons, ≤3 replans then `failed` `requirements_unmet`; all satisfied and no uncertain/in_flight obs → `succeeded`, `result_json` = verdict + citations).
  - `pub fn drive(env, arena, t) !void` — the loop: planning→plan, running→runSteps→assess, until final/paused/awaiting_input.
  - `pub fn recover(env, arena, t) !void` — for a task found in planning/running with no lock holder: state `interrupted`, every `in_flight` obs → `uncertain`, `approve_tools = false`, open approval requests closed unanswered; then (not unattended) a `recovery` request listing each uncertain call (tool, intent arg, frame); (unattended) replan with "verify first", `reconciles += 1`, >3 → `failed` `reconcile_exhausted`.
  - `pub fn respond(env, arena, t, req_id, answer) !void` — only the open request; same answer twice or a closed request → error.NotOpen (exit 2, no save).
  - `pub fn resume(env, arena, t, cfg_sha) !void` — error.ConfigChanged when the sha differs (exit 2); limits := stricter(saved, given); an answered recovery → replan with the answer + "verify the target first"; an answered approval → applyApproval then drive.
  - main.zig: `run` takes `--target T [--id ID] [--approve-tools] [--unattended] [--max-steps N] [--max-turns N] [--max-requests N] -- REQUEST`, builds Env from config (Http clients, startMcp per target server), creates the task, takes the lock, drives, prints status; `resume` takes the lock (Busy → exit 2), recovers if needed, resumes, drives; `respond`; `replan ID -- TEXT` (sets a pending replan text the next drive consumes).

- [ ] **Step 1: Failing tests:** `test "success_needs_every_requirement_cited_by_an_eligible_observation"`; `test "a_citation_of_a_missing_history_or_failed_observation_is_refused"`; `test "two_bad_assessments_then_a_good_one_succeeds"`; `test "an_unmet_requirement_replans_and_three_replans_fail"`; `test "an_uncertain_observation_blocks_success"`; `test "a_crashed_task_is_interrupted_and_asks_what_took_effect"` (obs in_flight on disk + free lock → recover → uncertain, approve_tools false, recovery request open); `test "unattended_recovery_replans_to_verify_at_most_three_times"`; `test "respond_to_a_closed_request_or_twice_changes_nothing"` (Review Focus 5: revision unchanged); `test "resume_with_another_config_is_refused"`; `test "resume_takes_the_stricter_limits"`.
- [ ] **Step 2:** fails.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** passes.
- [ ] **Step 5:** Commit `headrun: evidence-gated completion, recovery, respond and resume`.

### Task 8: Smoke test, README, CI

**Files:**
- Modify: `headrun/scripts/smoke.sh`, `.github/workflows/ci.yml` (add `headrun` to the `test` matrix projects, a `windows-latest` include if the matrix lists Windows per project as for spendmcp, and to the macOS `servers` group), root `README.md` (one line in the tools list)
- Create: `headrun/README.md`, `headrun/examples/headrun.ini`

**Interfaces:**
- Consumes: the built `headrun` binary, `standin_model.py`, `standin_desk.py`.

- [ ] **Step 1:** smoke.sh (TAP-ish `ok N - ...` lines like spendmcp's, temp HEADRUN_HOME, python3 required; on CI missing python3 is a failure) covering: (1) a run to `succeeded` with both APIs (anthropic then openai config), result cites `obs-*`; (2) an approval round: run → exit with state awaiting_input, `respond --approve`, `resume` → succeeded; standin_desk log shows the act exactly once; (3) a refused citation: the assessor cites a missing observation twice → state awaiting_input request kind assessment_invalid; (4) a crash: `STANDIN_DESK_DIE_ON=desk_click` → the runner records uncertain and asks; `resume` with an answer → replan; the act is not in the log twice; plus `kill -9` of a runner during a slow `desk_wait` (stand-in sleeps 5 s when asked) then `resume` → interrupted handled; (5) `pause` then `resume`; `stop` → stopped, `resume` refused exit 2; (6) changed model in the ini → `resume` exit 2; (7) `verify` ok, then edit one event line with sed → verify reports its seq; (8) no key in `task.json`, `events.jsonl` or any output (grep for the test key); (9) typed text (`desk_type` text "secret-typed-text") nowhere in the task folder.
- [ ] **Step 2:** `zig build test` passes on the Mac.
- [ ] **Step 3:** README: what it is (one plain sentence), how it compares with NOCA (a short table: the five controls and where each lives), install/build, the ini, the commands, the state machine, what was run and what wasn't ("never run against a real model or a real desktop" until it is), limits, layout. examples/headrun.ini with a `lab` target.
- [ ] **Step 4:** CI rows added; `zig build test` still passes.
- [ ] **Step 5:** Commit `headrun: smoke test, README and CI rows`.
