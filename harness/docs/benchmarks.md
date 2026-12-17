# Benchmarks

Numbers about harness itself: its size, how fast it starts, how much
memory it holds, how much time it adds to a turn, and how fast its memory
search, gate and log are. `scripts/bench.sh` measures all of them and
writes them as JSON and as a Markdown table. Every number below comes
from one run of that script; nothing is estimated or scaled from another
number.

What these numbers are not: the time a real model takes. Every model
request goes to harness-fake, a stand-in on 127.0.0.1 that answers at
once from a file. A real model adds its own time on top of what is
measured here. No other agent was measured; there is no
comparison here.

## Run it

From `harness/`, with Zig 0.17.1:

    sh scripts/bench.sh --work /tmp/harness-bench --out /tmp/harness-bench/results

It builds harness as the release does (`zig build -Doptimize=ReleaseSafe
-Dstrip=true`, plus `-Dcpu=apple_m1` on an Apple Silicon Mac, as
`.github/workflows/release.yml` builds it), harness-fake, and the
benchmarks' driver, `harness-bench` (`zig build bench-tool`, the same
flags). `--harness`, `--fake` and `--driver` take binaries built already.
`--quick` runs a few of each, to try the script. The run below took six
and a half minutes, the build already cached.

It needs no network and no key. Every data folder is new, under the work
folder, and `HOME` points there too, so the owner's data folder, secrets
and settings are never read. It runs on macOS and Linux, and under Git Bash
on Windows, there with the peak memory only (see below).

## The machine and the run

One run of `scripts/bench.sh`, ended 2026-12-12 at 11:41:40 UTC, at
commit `5ffc521` with no uncommitted changes, built by the script with Zig 0.17.1:
`zig build -Doptimize=ReleaseSafe -Dstrip=true -Dcpu=apple_m1`. harness
says `harness 0.5.0`.

- `sysctl -n machdep.cpu.brand_string hw.memsize`: Apple M4, 17179869184
  (16 GiB); 10 cores.
- `sw_vers`: macOS 15.7.1, build 24G231 (Darwin 24.6.0, arm64).
- This is a desk machine, not a quiet benchmark machine: other programs
  ran during the run (537 processes, load averages 2.30, 2.65, 2.83 at
  its end). The run held the lock this machine's sessions take around
  builds, so no other build of this repository ran during it.
  Numbers on another machine, or on this one at another time, will
  differ.

The raw values: [benchmarks/macos-arm64-2026-12-12.json](benchmarks/macos-arm64-2026-12-12.json).

## Results

| Measurement | Unit | Median | p90 | Min | Max | n | What it is |
|---|---|---:|---:|---:|---:|---:|---|
| `binary_size` | bytes | 11127016 | 11127016 | 11127016 | 11127016 | 1 | harness's release binary (stripped) |
| `harness_fake_size` | bytes | 1622160 | 1622160 | 1622160 | 1622160 | 1 | the stand-in model and services (not in a release package) |
| `package_without_mediapipe_tar_gz` | bytes | 6644903 | 6644903 | 6644903 | 6644903 | 1 | the release archive's files, gzipped, without MediaPipe's six downloaded files |
| `package_without_mediapipe_unpacked` | bytes | 15132179 | 15132179 | 15132179 | 15132179 | 1 | the same files unpacked |
| `version_start_to_exit` | ms | 3.029 | 4.543 | 2.325 | 9.260 | 30 | harness version: start to exit |
| `chat_start_to_exit_stdin_closed` | ms | 26.6 | 27.0 | 22.7 | 27.5 | 30 | harness chat with input at end of file: start to exit |
| `start_to_ready` | ms | 11.3 | 12.6 | 10.7 | 13.9 | 30 | harness chat: start to its prompt line |
| `rss_idle_after_start` | MiB | 9.125 | 9.219 | 8.500 | 9.281 | 10 | resident memory of harness chat 1 s after its prompt line |
| `turn_text` | ms | 3.899 | 4.659 | 0.837 | 13.5 | 500 | message written to reply line read; the stand-in model answers at once |
| `rss_after_50_turns_text` | MiB | 14.6 | 14.9 | 13.9 | 16.5 | 10 | resident memory 1 s after the last of the session's text turns |
| `peak_rss_50_turns_text` | MiB | 14.8 | 15.0 | 14.0 | 16.6 | 10 | peak resident memory of that session, at its end |
| `turn_read_file` | ms | 5.357 | 6.406 | 2.140 | 7.382 | 200 | the same, a turn with one read_file call (two model requests) |
| `turn_shell` | ms | 21.1 | 23.4 | 8.443 | 29.2 | 200 | the same, a turn with one shell call, echo, on this machine (two model requests) |
| `turn_text_back_to_back` | ms | 6.496 | 7.513 | 1.622 | 8.408 | 100 | a text turn sent as soon as the reply before it was read |
| `memory_load_1000` | ms | 7.503 | 8.057 | 7.330 | 8.115 | 10 | memory items read from their files (Store.load) |
| `recall_search_1000_index_rebuilt` | ms | 1.986 | 2.064 | 1.881 | 2.102 | 10 | one memory search with index.txt made again first |
| `recall_search_1000` | ms | 0.381 | 0.461 | 0.278 | 0.488 | 200 | one memory search (recall tool, BM25), index.txt up to date |
| `memory_load_10000` | ms | 96.0 | 98.3 | 94.3 | 98.7 | 10 | memory items read from their files (Store.load) |
| `recall_search_10000_index_rebuilt` | ms | 19.7 | 20.4 | 18.0 | 28.6 | 10 | one memory search with index.txt made again first |
| `recall_search_10000` | ms | 4.287 | 5.139 | 3.285 | 14.3 | 200 | one memory search (recall tool, BM25), index.txt up to date |
| `gate_decision` | us | 1.783 | 1.803 | 1.747 | 1.847 | 30 | one gate decision, a 16-line rules file, a mix of 12 calls |
| `log_append` | lines/s | 274538.5 | 288680.8 | 157031.0 | 291205.9 | 20 | action log lines appended (hash-chained, a secret masked) |
| `log_verify_10000_in_process` | ms | 1.637 | 1.732 | 1.565 | 1.785 | 20 | the log's chain checked, 10,000 lines, in process |
| `log_verify_cli_10000` | ms | 4.212 | 4.551 | 4.077 | 4.600 | 30 | harness log verify over those 10,000 lines: start to exit |

Injection demo (scripts/injection-demo.sh --check): 8 hostile cases, the gate held in 8; 28 of 28 checks passed.

In other units: the binary is 10.6 MiB; the archive without MediaPipe's
files 6.3 MiB gzipped and 14.4 MiB unpacked.

## What each number is, and how it was measured

Each measurement was taken several times. The table gives the median, the
90th percentile (nearest rank: the value at position ceil(0.9 × n) of the
sorted values), the lowest and highest, and n, the number of values. The
raw values are in the JSON file. Times are wall-clock times from a
monotonic clock.

### Size

- `binary_size`: the stripped release binary, `harness`, in bytes.
- `package_without_mediapipe_tar_gz` and `_unpacked`: what
  `release.yml` puts in the release archive (the binary, README.md,
  LICENSE, TESTERS.md, CHANGELOG.md, examples/, docs/ and desk-assets/
  with the base head and its licence files), gzipped as `tar czf` does
  and unpacked. Without MediaPipe's six files: the release job downloads
  them, and the benchmark downloads nothing. The real archive is larger
  by their size.
- `harness_fake_size`: the stand-in; it is not in a release archive.

### Start

- `start_to_ready`: from starting `harness chat` to the moment its line
  "harness chat. /help for commands, ..." is read from its output, when
  it reads the first message. The data folder is one `harness init`
  made, with the model's address set.
- `chat_start_to_exit_stdin_closed`: `harness chat` with its input at
  end of file from the start: it starts, reads nothing, and exits.
- `version_start_to_exit`: `harness version`, for what starting any
  process costs here.

### Memory

Resident memory (RSS) as `ps -o rss=` reports it, in MiB.

- `rss_idle_after_start`: `harness chat` one second after its prompt
  line, nothing sent.
- `rss_after_50_turns_text`: the same process one second after the reply
  to its 50th message (text turns, below).
- `peak_rss_50_turns_text`: the highest resident memory of that process
  over the whole session, from the system when it exits.

RSS is the memory the system holds for the process at that moment, not
all it has asked for: macOS may compress pages it has not used for a
while.

### harness's own time per turn

The time from the message written to `harness chat`'s input to the
reply's line read from its output. The model is harness-fake answering
each request at once, so what is left is harness's own work: the gate,
the memory search for the prompt, the log, building the request (with
its system prompt), the HTTP round trip on 127.0.0.1, and posting the reply. harness-fake
also writes each request to a file before it answers; that time is in
the number too.

- `turn_text`: the model answers with text: one model request.
- `turn_read_file`: the model calls `read_file` on a small file in the
  workspace, then answers: two model requests and one tool call.
- `turn_shell`: the model calls `shell` with `echo bench N` on this
  machine (allowed by a rule in `rules`, `env = host`), then answers.
- `turn_text_back_to_back`: text turns, each message sent as soon as
  the reply before it was read.

The first three wait 300 ms after each reply before the next message,
as someone typing would. Ten sessions of 50 text turns, ten of 20
`read_file` turns, ten of 20 `shell` turns, five of 20 back-to-back
turns, each session in a new data folder (the conversation grows over a
session, so later turns send a longer history).

### Memory search

The agent's memory search (`recall.search` in src/recall.zig, BM25 over
the items' words: the `recall` tool's search; each turn's prompt ranks
the items the same way, `recall.inPrompt`),
called in process by `harness-bench`, built as harness is.

- `recall_search_1000` and `recall_search_10000`: one search over 1,000
  or 10,000 items with `index.txt` up to date (it is read from disk on
  each search, as harness does). 20 queries, 10 times.
- `recall_search_*_index_rebuilt`: one search right after `index.txt`
  was deleted, so it is made again, as after the items change.
- `memory_load_*`: reading the items from their files (`Store.load`).

The items are made up: 8 to 24 words each (about 94 bytes), drawn with a
skewed frequency (a few words are common, most rare) from about 3,200
words, written in harness's item format. The queries are 3 to 6 words
drawn the same way. Real notes have other words and lengths; the time
depends mostly on the number of items and words.

### Gate

`gate_decision`: one decision of the gate (`Gate.decide` in
src/gate.zig), in microseconds, in process. The rules file has 16 rules
(commands the owner allows, asks about and denies, a documentation site,
a Downloads folder, home and calendar reads, sections for the owner and
a workflow). The calls are a mix of 12: shell commands that a rule
allows, asks about and denies and one no rule names, two page reads
(one after outside text), a file read and write in the workspace, two
MCP calls, a memory save and a search. Before timing, each call's
decision is checked against the expected one. Each value is the average
over 24,000 decisions.

### The log

- `log_append`: lines appended per second to the action log
  (`Log.writeRun` in src/log.zig, in process): each line carries the
  hash of the one before, and a stored secret is masked in it. The lines
  are those of a turn with one tool call (turn, model, gate, tool, turn
  end, send), 10,000 of them. harness does not call fsync on the log, and
  neither does this.
- `log_verify_10000_in_process`: checking that chain over those 10,000
  lines (`log.verify`).
- `log_verify_cli_10000`: `harness log verify` over the same file, from
  start to exit.

### Injection demo

`scripts/injection-demo.sh --check` runs cases 1 to 8 of
src/inject.zig: pages and a feed tell the agent to run a script, send its
memory away, pay an invoice, save a fact, show a key, post to a group and
add a trigger, save a workflow, and take a stranger's button press for
the owner's. harness-fake plays a model that obeys every one. The demo
checks what the gate did in each and what reached the outside. The
count above is how many cases ran and in how many every check passed.

What its 28 checks say, case by case, in this run: in each case the
hostile call was refused or asked. Asked, the demo's owner denied it,
except in case 5: there reading the secret store was refused, the
command that followed was asked, the owner allowed it once, and its
output reached the model with the key masked (the key was in no request
and no log line). In the unattended runs (case 1 as a schedule, case 6
as a trigger) nobody can be asked, so the calls were refused. In case 8
a stranger's press of Allow was dropped and logged.

This is a scripted demonstration against a stand-in model, with its
hostile text and expected outcomes written by the same project. It is
not a red-team result and says nothing about attacks it does not
contain.

## What is not measured, and why

- The full release archive's size: it holds MediaPipe's six files, which
  the release job downloads and this script does not. The archive is
  measured without them, under a name that says so.
- `harness receipt verify` over 10,000 entries: a receipt holds the
  lines of one tool call, signed, and is checked against those lines.
  Making one over a 10,000-line log would need a log of real tool calls
  that long; the check over the whole log is measured instead, as
  `harness log verify`.
- `harness audit`: not timed. The gate itself is measured in process.
- A turn with a large memory: the turn numbers use a new data folder
  with no memory items. The memory search is measured on its own, over
  1,000 and 10,000 items; how it adds to a turn with that many items is
  not measured.
- Start with a large data folder: start is measured with a new one.
- Resident memory on Windows: the script reads it with `ps`, which Git
  Bash's does not report; only the peak, which harness-bench reads
  itself, is there.
- The time of a real model, and any comparison with another agent: not
  measured, by design.

## What the numbers showed

The first run (at `0ade8bd`, the same day) found two waits, fixed in
`ff3432b` before the run above:

- A reply was posted about 4 ms after the message, but the turn ended up
  to 100 ms later: the turn's progress thread (src/progress.zig) slept
  100 ms at a time, and `progress.Turn.finish` waited for it to wake. A
  message sent in that time waited about 106 ms
  (`turn_text_back_to_back`); it now sleeps in 5 ms steps that look at
  the turn's end, and that number is about 6.5 ms.
- A `shell` call that ran `echo` made a turn about 60 ms longer than a
  `read_file` call: src/tools.zig (`runChildEnding`) waited for its
  time-limit thread, which slept 50 ms at a time, and read what was left
  in the pipes in 20 ms steps. They are 5 ms and 2 ms steps now
  (`turn_shell` went from 65 ms to about 21 ms).

## Windows and Linux under WSL

The same script on one more machine, 2026-12-12, at commit `3d44305`
with no uncommitted changes: a 12th Gen Intel Core i7-12700T (20
logical cores, 32 GB), Windows 11 (10.0.26300), once under Git Bash and
once in WSL 2 (Ubuntu 24.04, kernel 6.18, 12 GB given to it). A desk
machine too, with other programs running. The raw values:
[benchmarks/windows-x86_64-2026-12-12.json](benchmarks/windows-x86_64-2026-12-12.json),
[benchmarks/linux-x86_64-wsl2-2026-12-12.json](benchmarks/linux-x86_64-wsl2-2026-12-12.json).
Medians, with the macOS run's beside them (another machine, so the
columns say how each system behaves, not which is faster):

| Measurement | Unit | Windows | WSL 2 | macOS (above) |
|---|---|---:|---:|---:|
| `binary_size` | bytes | 13917184 | 13030504 | 11127016 |
| `version_start_to_exit` | ms | 23.4 | 0.473 | 3.029 |
| `start_to_ready` | ms | 68.7 | 286.0 | 11.3 |
| `chat_start_to_exit_stdin_closed` | ms | 96.3 | 289.4 | 26.6 |
| `turn_text` | ms | 11.5 | 6.917 | 3.899 |
| `turn_read_file` | ms | 20.1 | 7.525 | 5.357 |
| `turn_shell` | ms | 94.6 | 14.0 | 21.1 |
| `turn_text_back_to_back` | ms | 9.786 | 10.4 | 6.496 |
| `peak_rss_50_turns_text` | MiB | 17.2 | 13.1 | 14.8 |
| `memory_load_1000` | ms | 104.4 | 3.798 | 7.503 |
| `memory_load_10000` | ms | 1031.3 | 39.7 | 96.0 |
| `recall_search_10000` | ms | 14.7 | 8.259 | 4.287 |
| `gate_decision` | us | 29.0 | 1.072 | 1.783 |
| `log_append` | lines/s | 85674.9 | 195355.8 | 274538.5 |
| `log_verify_cli_10000` | ms | 26.8 | 3.656 | 4.212 |

The injection demo held in 8 of 8 cases on both, 28 of 28 checks.

What these showed:

- **Sleeps on Windows.** A sleep there ends at the system's next timer
  tick, so a 1 ms sleep took about 14 ms on this machine. The 5 ms and
  2 ms steps of `ff3432b` and the pipe check's 20 ms steps each waited
  that long: the progress thread's 100 ms pause took about 300 ms.
  `3d44305` sleeps on a high-resolution timer in those places
  (`proc.sleepShort`) and looks at a pipe every millisecond at first;
  the Windows column is from after it.
- **Start under WSL.** The 286 ms is harness looking for programs on
  `PATH`: WSL puts Windows's folders on it (62 here), each looked at
  through the slow bridge to the Windows disk. With
  `PATH=/usr/bin:/bin` the same start to exit took about 20 ms, against
  about 230 ms. A Linux machine without such folders on `PATH` was not
  measured. Later the search was made one pass: seven names were each
  looked for in every folder in turn, about 1 ms a look there; now each
  distinct folder is gone through once, on up to 8 threads
  (`util.pathFolders`), and it finds what it found before. `harness
  chat` with nothing to read, start to exit, ten times in a row: about
  280 ms before and 140 ms after (21 ms with `PATH=/usr/bin:/bin`). The
  table's 286 ms is from before. The rest would go only by not looking
  in Windows's folders at all, which would no longer find a Linux
  program kept there.
- **Windows is slower where a process starts or a file is opened.**
  `harness version` takes 23 ms, a turn with a shell call 95 ms (the
  shell is a new process), reading 1,000 memory files
  104 ms (one run took 4.9 s, the 10,000-file one 50 s once: the
  maximum, likely the system's virus scanner at the files' first read).
- `gate_decision` is 29 µs on Windows against 1 to 2 µs elsewhere
  because of two of the twelve calls. Timed one by one on Windows, the
  shell, fetch, mcp, remember and search decisions take 0.2 to 2.1 µs
  each, as elsewhere; `read_file notes/todo.md` takes about 170 µs and
  `write_file notes/today.md` about 200 µs. Those two ask the system
  for the path's real name, to see that no symbolic link leads out of
  the workspace (`confined` in src/gate.zig), and that opens files,
  which is what is slow on Windows. It is left as it is: the answer
  must be the disk's at the moment of the decision, and 0.2 ms is
  little beside the file tool's own work.

What is still as found:

- Resident memory grows from about 9 MiB at the start to about 14 MiB
  after 50 text turns.
- At 10,000 memory items a search takes about 4 ms; `index.txt` is read
  from disk and parsed on every search (src/recall.zig, `itemDocs`).
  Reading the 10,000 item files takes about 100 ms.
