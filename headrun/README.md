# headrun

headrun runs a computer-use task on a deskmcp desktop or a headterm terminal: it plans the request, runs the steps, and reports success only when the final check cites observations it kept.

It is a runtime in the style of NVIDIA's [NOCA](https://github.com/NVIDIA/NOCA) (task state, approvals, recovery, completion on evidence), written as one Zig binary that drives deskmcp and headterm over MCP.

**State: 0.1.0-dev. Never run against a real model or a real desktop.** What has run: the unit tests and `scripts/smoke.sh` on macOS (Apple silicon) with two stand-ins, `scripts/standin_model.py` (a model server answering from a script, both APIs) and `scripts/standin_desk.py` (a desktop MCP server with deskmcp's tool shapes). Whether a real model plans and cites well enough is not known.

## Compared with NOCA

NOCA names five controls. Where each lives:

| Control | In headrun | In deskmcp |
|---|---|---|
| Separation of authority | The runner holds the task and the model key; the target's server holds the desktop. The key is read from an environment variable at request time and is never written to a file or sent to a target. | The desktop is reached only through its tools. |
| Observation-bound actions | An act is sent only with the frame of the look it was decided on. | Compares the frame with the desktop's pixels and refuses a stale one. |
| Reconciliation instead of replay | An act is written `in_flight` before it is sent. After a crash or a lost answer it is `uncertain`, and is never sent again: the person says what took effect (or with `--unattended` a replan verifies, 3 times at most). | |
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

- `[model planner]`: `api` (`anthropic` or `openai`, a chat completions server), `url` (required for `openai`), `model`, `key_env` (the variable holding the key), `max_tokens` (default 8192). The assessor uses it too.
- `[model executor]`: optional, the same keys; the planner's model when absent.
- `[target NAME]`: `desktop` (command line of an MCP server with deskmcp's tools), `desk` (its name in deskmcp's desks.ini; required with `desktop`), `terminal` (command line of headterm's MCP server). At least one of `desktop` and `terminal`.

A task records a hash of its models (api, url, model) and its target (commands, desk). `resume` with a different one is refused. Keys are not part of it.

## Commands

Each prints one JSON object. Exit 0: done, or waiting for the person, or paused or stopped. 1: usage. 2: refused (a bad id, a state that doesn't allow it, a busy task, a changed configuration). 3: the task failed, or headrun could not do it (a tool server that did not start, a task store error, `verify` found a change).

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

`--approve-tools` lets acts run without a question, except calls that say `irreversible: true`; it is dropped when a task is recovered after a crash. `--unattended` never asks about an act whose outcome is unknown: it replans to verify.

## Task states

`planning`, `running`, `paused`, `awaiting_input`, `interrupted`, and the final `succeeded`, `failed`, `stopped`.

- A runner that finds a `planning` or `running` task whose lock is free (it was killed) marks it `interrupted`. Calls that were `in_flight` become `uncertain`, and the task asks what took effect (`recovery` request).
- `awaiting_input` has one open request: `approval`, `question` (from the model), `recovery`, or `assessment_invalid` (the final check was refused three times).
- `failed` with a reason: `plan_invalid`, `requirements_unmet` (after 3 replans), `reconcile_exhausted`, `turn_budget_exhausted`, `request_budget_exhausted`, `model_error: ...`.

Typed text (arguments named `text`, `value` or `keys`) is stored as its length only. The real arguments wait in `pending.json` while an approval is open and are removed when the task ends or is recovered.

## What was run

- Unit tests, with a scripted model and a scripted tool server in process.
- `scripts/smoke.sh`, the built binary against the two stand-ins: a run to `succeeded` with each API; an approval round (the click sent once); a final check citing a missing observation (`assessment_invalid`); the desk dying on a click, answered and unattended; `kill -9` of a runner during a desk wait, then `resume`; pause, resume, stop; a changed model in the ini; `verify` before and after an edited line; typed text and the test key found nowhere in the task folder or the output.

Not run: any real model, any real deskmcp or headterm, any real desktop. The Windows build runs the same tests in CI but has not been tried by hand.

## Limits

- No cap on the size of a request or on what the final check is sent (each observation is cut at 64 KiB, but their total is not).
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
