# headrun

headrun runs a computer-use task on a deskmcp desktop or a headterm terminal: it plans the request, runs the steps, and reports success only when the final check cites observations it kept.

It is a runtime in the style of NVIDIA's [NOCA](https://github.com/NVIDIA/NOCA) (task state, approvals, recovery, completion on evidence), written as one Zig binary that drives deskmcp and headterm over MCP.

**State: 0.1.0-dev. Never run against a real model or a real desktop.** What has run: the unit tests and `scripts/smoke.sh` on macOS (Apple silicon) with two stand-ins, `scripts/standin_model.py` (a model server answering from a script, both APIs) and `scripts/standin_desk.py` (a desktop MCP server with deskmcp's tool shapes). Whether a real model plans and cites well enough is not known.

## Compared with NOCA

NOCA names five controls. Where each lives:

| Control | In headrun | In deskmcp |
|---|---|---|
| Separation of authority | The runner holds the task and the model key; the target's server holds the desktop. The key is read from an environment variable at request time and is never written to a file or sent to a target. The target's servers start with headrun's environment minus the `key_env` variables, since headterm hands its environment to the programs it runs. | The desktop is reached only through its tools. |
| Observation-bound actions | An act is sent only with the frame of the look it was decided on. | Compares the frame with the desktop's pixels and refuses a stale one. |
| Reconciliation instead of replay | An act is written `in_flight` before it is sent. After a crash or a lost answer it is `uncertain`, and is never sent again: the person says what took effect (or with `--unattended` a replan verifies, 3 times at most). A call id the model leaves empty or uses twice in a step is replaced by a unique one before anything is recorded under it. | |
| Exact-call approvals | An approval names one call by tool and the SHA-256 of its arguments, the plan version and the frame. A changed call needs a new approval. | `irreversible: true` is always asked, even with `--approve-tools`. |
| Evidence-gated completion | `succeeded` only when every requirement is `satisfied` and cites at least one observation of the current plan that was read or done, with pictures that still hash to their names, and nothing is uncertain. | |

Where it differs from NOCA:

- Exact observations. deskmcp freezes the desktops it starts, so the frame an action names is the frame on screen when it runs. NOCA uses a 30-second lease and a live preflight.
- A tamper-evident record. Each line of `events.jsonl` carries the SHA-256 of the line before it, and `headrun verify` checks the chain and every picture's hash. NOCA's SQLite log can be edited without a trace.
- One binary. NOCA needs Go, Python, uv, Docker and OpenShell; headrun is one binary and the deskmcp and headterm you already run.
- Targets NOCA has no counterpart for: Wayland desktops (headdesk) and, in a later phase, a machine behind a hardware keyboard and capture card (kvmmcp).

## Build

Zig 0.17.1.

```
cd headrun
zig build -Doptimize=ReleaseFast     # zig-out/bin/headrun
zig build test                       # unit tests, then scripts/smoke.sh (needs python3)
```

## headrun.ini

`$HEADRUN_HOME/headrun.ini`; `$HEADRUN_HOME` defaults to `~/.config/headrun`. Tasks are kept in `$HEADRUN_HOME/tasks/ID/`. See [examples/headrun.ini](examples/headrun.ini).

- `[model planner]`: `api` (`anthropic` or `openai`, a chat completions server), `url` (required for `openai`), `model`, `key_env` (the variable holding the key), `max_tokens` (default 8192, sent with each of its requests). The assessor uses it too, with the same `max_tokens`.
- `[model executor]`: optional, the same keys; the planner's model (and its `max_tokens`) when absent. Its `max_tokens` goes with each step request.
- `[target NAME]`: `desktop` (command line of an MCP server with deskmcp's tools), `desk` (its name in deskmcp's desks.ini; required with `desktop`), `terminal` (command line of headterm's MCP server). At least one of `desktop` and `terminal`.

A task records a hash of its models (api, url, model) and its target (commands, desk). `resume` with a different one is refused. Keys are not part of it.

## Commands

Each prints one JSON object. Exit 0: done, or waiting for the person, or paused or stopped. 1: usage. 2: refused (a bad id, a state that doesn't allow it, a busy task, a changed configuration, a `key_env` variable that is unset or empty, a task store error before a runner starts). 3: the task failed, or headrun could not do it (a tool server that did not start, a task store error once a runner has started, which leaves the task for `resume`, an error in `list`, `verify` found a change).

`run` and `resume` check that every `key_env` variable is set and not empty before anything starts: `run` makes no task, `resume` leaves the task as it was.

| Command | Does |
|---|---|
| `run --target T [--id ID] [--approve-tools] [--unattended] [--max-steps N] [--max-turns N] [--max-requests N] -- REQUEST` | Makes a task and runs it in the foreground until it ends, pauses or asks. Defaults: 50 steps, 40 turns per step, no request limit. |
| `status ID`, `result ID`, `list` | The saved state, the result, the tasks. No model call. |
| `events ID [--after SEQ] [--limit N]` | The event log, paged. |
| `respond ID --request R (--approve \| --deny \| --answer TEXT)` | Answers the open request. Approve and deny are for approvals, `--answer` for the other kinds. A request that is not open, or already answered, is refused and changes nothing. |
| `resume ID [--max-steps N] [--max-turns N] [--max-requests N]` | Continues a paused, answered or interrupted task. Takes the stricter of the saved and the given limits. |
| `pause ID`, `stop ID` | Acts at the runner's next model request, or at once when no runner holds the task. `pause` needs a running task. |
| `replan ID -- TEXT` | Adds instructions; the plan is replaced once a new valid one exists. Refused while a runner holds the task. |
| `verify ID` | Checks the event chain and every picture's hash; names the first changed `bad_seq`. |
| `version`, `help` | |

`--approve-tools` lets acts run without a question, except calls that say `irreversible: true`; it is dropped when a task is recovered after a crash. `--unattended` never asks about an act whose outcome is unknown: it replans to verify. After a crash `--approve-tools` is dropped for `--unattended` tasks too, so such a task then waits for approvals.

## Task states

`planning`, `running`, `paused`, `awaiting_input`, `interrupted`, and the final `succeeded`, `failed`, `stopped`.

- A runner that finds a `planning` or `running` task whose lock is free (it was killed) marks it `interrupted`. Calls that were `in_flight` become `uncertain`, and the task asks what took effect (`recovery` request).
- `awaiting_input` has one open request: `approval`, `question` (from the model), `recovery`, or `assessment_invalid` (the final check was refused three times).
- `paused` also when the model does not answer: connection errors, timeouts, 429 and 5xx, after 5 tries within 120 s. The event `model_unavailable` carries the provider's words; `resume` goes on from where the task stopped.
- `failed` with a reason:
  - `plan_invalid`: the plan was refused 3 times.
  - `step_failed:ID`: step ID failed. The step's own reason is in the `step_failed` event: `outcome_failed` (the executor said so), `turn_budget_exhausted`, `tools_unavailable`, `no_tool_server`.
  - `step_budget_exhausted`: `--max-steps` steps were started.
  - `no_runnable_step`: steps are left and none of them can start (their dependencies did not finish).
  - `requirements_unmet`: still unmet after 3 replans.
  - `reconcile_exhausted`: with `--unattended`, calls were still uncertain after 3 verifying replans.
  - `request_budget_exhausted`: `--max-requests` was spent.
  - `no_tool_servers`: the target has no server to plan for.
  - `model_error: NAME`: the model request failed for good. `Http`: the provider refused it (400, 401, 403 and other statuses that are not retried; its words are in `model_message`). `BadReply`: the answer is not a model answer. `NoKey`, `BadRequest`.

Typed text (arguments named `text`, `value`, `keys` or `send`, the last for headterm_run's `steps[].send`) is stored as its length only, at any depth; any other value under those names as `{"redacted":true}`. The real arguments of the executor's calls that have not run yet (an approval is open, or a question waits) are kept in `pending.json`. It is removed once no call waits, when a new plan is accepted, when the task ends, and when a recovery after a crash finds a call that may or may not have taken effect (that step is not run again).

## What was run

- Unit tests, with a scripted model and a scripted tool server in process.
- `scripts/smoke.sh`, the built binary against the two stand-ins: a run to `succeeded` with each API; `max_tokens` from the ini in every request; an approval round (the click sent once); a final check citing a missing observation (`assessment_invalid`); the desk dying on a click, answered and unattended; `kill -9` of a runner during a desk wait, then `resume`; `kill -9` during a click, then `resume`, a recovery answer and `resume` (the click sent once); pause, resume, stop; a changed model in the ini; `verify` before and after an edited line; a model answering 503 until the retries run out (`paused`), then `resume`; `run` and `resume` with the key variable unset or empty; typed text and the test key found nowhere in the task folder or the output; the desk reporting that the key variable is not in its environment, also after a restart.

Not run: any real model, any real deskmcp or headterm, any real desktop. The Windows build runs the same tests in CI but has not been tried by hand.

## Limits

- No cap on the size of a request or on what the final check is sent (each observation is cut at 64 KiB, but their total is not). Every picture of a step is sent again with each of its turns, so a long desktop step can reach a provider's request size limit.
- `args_sha256` (in `task.json`, `status` and the open request `run` and `resume` print) is an unsalted SHA-256 of the real arguments. Typed text that is short or guessable (a PIN) can be found from it by trying values.
- Steps run one at a time. No parallel steps, no browser profile, no target provisioning.
- A runner can only be stopped from outside by its pid (`kill`), or with `pause` and `stop`, which act at the next model request; a model request in flight is waited for.
- `respond` and `replan` are refused while a runner holds the task; they are not queued.
- Windows is not verified by hand, and the smoke skips its `kill -9` check there.

## Layout

```
src/main.zig      commands, exit codes
src/config.zig    headrun.ini
src/store.zig     task.json, events.jsonl (hash chain), artifacts, locks, control files
src/runner.zig    planning, a step's turns, reads and acts, approvals
src/drive.zig     the loop: recovery, the final check, respond, resume
src/assess.zig    reading a verdict and checking its citations
src/plan.zig      reading and checking a plan
src/model.zig     Anthropic and OpenAI-compatible clients, retries
src/tools.zig     MCP clients for the target's servers
src/prompts.zig   the model's instructions
scripts/          smoke.sh, standin_model.py, standin_desk.py
examples/         headrun.ini
```
