# Benchmarks

Numbers about MediatorOS with a real model: how fast it runs one beside
llama.cpp's own benchmark, how long somebody waits while a long job runs, and
what training costs. `scripts/bench.sh` measures all of them and writes them as
JSON and as a Markdown table. Every number in the tables comes from one run of
that script. Nothing is estimated or simulated.

What these numbers are not: a comparison with other programs that run models.
Running a model is llama.cpp's arithmetic, and MediatorOS adds the deciding, so
the first rows ask only whether it gets in the way. Training is MediatorOS's own
arithmetic since 2026-12-23, and one library that trains was measured beside it:
QVAC Fabric, the one it used before. No other program was measured.

## Run it

From `mediatoros/`, with Zig 0.17.1:

    sh scripts/bench.sh --llama LIBRARY --gguf FILE --llama-bench PROGRAM --train-llama LIBRARY --out DIR

`LIBRARY` is the `llama.dll`, `libllama.so` or `libllama.dylib` of a llama.cpp
release, and `PROGRAM` the `llama-bench` beside it. `--train-llama` is a library
that can train adapters, such as QVAC Fabric's, to compare the program's own
training with. Without the last two, the parts that need them are left out.
`--quick` runs a few of each, to try the script.

It builds the release program first (`zig build -Doptimize=ReleaseFast
-Dstrip=true`), unless `--program` names one. It needs no network, and writes only
to a temporary folder and to `DIR`. It has run under Git Bash on Windows; on
Linux and macOS it has not run yet.

## The machine and the run

One run of `scripts/bench.sh`, ended 2026-12-23 at 17:56:53 UTC, at commit
`cdda635` of the zigworks repository with no uncommitted changes, built by the
script with Zig 0.17.1.

- Intel Core i7-12700T, 12 cores and 20 threads, 32 GB of DDR4-3200 on one channel,
  Windows 11. Everything ran on the processor, with 10 threads.
- Qwen3 0.6B at 4 bits (`Qwen3-0.6B-Q4_0.gguf`, 429 MB). llama.cpp b13604 ran it.
  The program's own engine trained it, and QVAC Fabric b9257 beside it.
- Other programs used 0.5% to 13.5% of the processor just before each part. Another
  job was at work on this PC that day, and a browser was open.
- Four earlier runs that day, none of them of this commit. In the morning, before
  the engine existed and with the PC more to itself: reading 560 tokens a
  second, a question's wait 0.29 s with chats first and 14.3 s without, and the
  library's training step 16.0 s. Two in the afternoon with the engine as it
  was then, for one kind of model: its step took 2.3 s and 2.0 s, the library's
  17.8 s and 17.6 s. And one an hour before this one, beside another job's
  build: other programs had 50% to 65% of the processor in the last part, the
  library's step came out at 22.4 s, and four of the eight chats with "nothing
  else running" took twice as long as the other four. That run was thrown
  away, and the script waits longer for a quiet processor since.

The raw values:
[benchmarks/windows-x86_64-2026-12-23.json](benchmarks/windows-x86_64-2026-12-23.json).

## Results

| Measurement | Unit | Median | Min | Max | n | What it is |
|---|---|---:|---:|---:|---:|---|
| `program_size` | bytes | 404480 | 404480 | 404480 | 1 | the program, stripped |
| `read` | tokens/s | 545.6 | 422.3 | 567.8 | 10 | reading a prompt of 511 tokens |
| `read_llama_bench` | tokens/s | 546.1 | 432.1 | 561.9 | 10 | the same by llama.cpp's own llama-bench, in turn |
| `write` | tokens/s | 44 | 38.6 | 45.9 | 10 | writing 64 tokens after it |
| `write_llama_bench` | tokens/s | 46.14 | 43.12 | 47.33 | 10 | the same by llama-bench |
| `chat_first_word_in_order` | s | 16.24 | 15.9 | 20.33 | 5 | a long job runs and four chats come in; first come, first served: the usual wait for the first token |
| `chat_first_word_mediated` | s | 0.3818 | 0.3325 | 0.4526 | 5 | the same with chats first (priority) |
| `chat_longest_wait_in_order` | s | 18.54 | 17.93 | 22.49 | 5 | the longest wait of the four, first come, first served |
| `chat_longest_wait_mediated` | s | 0.5281 | 0.4478 | 0.6333 | 5 | the longest wait of the four, chats first |
| `all_done_in_order` | s | 22.72 | 22.46 | 26.95 | 5 | until all five requests are done, first come, first served |
| `all_done_mediated` | s | 23.51 | 21.82 | 26.57 | 5 | the same with chats first |
| `training_memory` | GB | 1.052 | 1.052 | 1.052 | 1 | the most memory the training process held meanwhile, with the program's own engine, six rounds |
| `training_steps` | steps | 42 | 42 | 42 | 1 | how many steps that was, with the program's own engine, six rounds |
| `training_step` | s | 2.3 | 2.3 | 2.3 | 1 | the usual time of one training step on up to 256 tokens of examples/village.jsonl, nothing else running, with the program's own engine, six rounds |
| `training_memory_library` | GB | 2.525 | 2.525 | 2.525 | 1 | the most memory the training process held meanwhile, left to the library given as --train-llama, one round |
| `training_steps_library` | steps | 7 | 7 | 7 | 1 | how many steps that was, left to the library given as --train-llama, one round |
| `training_step_library` | s | 18.5 | 18.5 | 18.5 | 1 | the usual time of one training step on up to 256 tokens of examples/village.jsonl, nothing else running, left to the library given as --train-llama, one round |
| `chat_first_word_idle` | s | 0.2095 | 0.197 | 0.223 | 8 | a question of 121 tokens, until the first token: nothing else running |
| `chat_write_idle` | tokens/s | 51.6 | 49.3 | 54.4 | 8 | writing the answer, 64 tokens: nothing else running |
| `chat_first_word_paused` | s | 0.205 | 0.201 | 0.218 | 8 | a question of 121 tokens, until the first token: while a model is being trained, which pauses for it |
| `chat_write_paused` | tokens/s | 52.4 | 49.7 | 54 | 8 | writing the answer, 64 tokens: while a model is being trained, which pauses for it |
| `chat_first_word_unnoticed` | s | 0.3755 | 0.309 | 0.441 | 8 | a question of 121 tokens, until the first token: while a model is being trained, without the pause |
| `chat_write_unnoticed` | tokens/s | 35.05 | 30 | 37.9 | 8 | writing the answer, 64 tokens: while a model is being trained, without the pause |

Read them like this:

- **It does not slow llama.cpp down.** Reading 546 tokens a second beside
  `llama-bench`'s 546, writing 44.0 beside 46.1. These differ less than
  the runs do among themselves.
- **Whoever is waiting gets an answer more than 40 times sooner**: after 0.38 s
  and not after 16.2 s. All five requests together take about as long as before
  (23.5 s and 22.7 s). The long job pays for it: it is done after 23.5 s and not
  after 19.3 s. The factor depends on how long the long job is.
- **Training in the background is hardly noticed**: the first token after 0.20 s and
  52.4 tokens a second, beside 0.21 s and 51.6 with nothing else running.
  Without the pause it would be 0.38 s and 35.0.
- **A training step takes 2.3 s with the program's own engine and 18.5 s with the
  library**, on the same pairs, threads and PC, one after the other. The engine
  had 1.05 GB in use at most, the library 2.5 GB.
  Looked at by hand in other runs, Windows counts 0.73 GB as reserved for the
  engine and 5.4 GB for the library, and that much has to be free.

## How it is measured

- **Speed.** `mediatoros generate` reads a prompt and writes 64 tokens after it,
  with the times it reports itself. `llama-bench` reads as many tokens (`-p`), and
  writes as many after as many (`-n 64 -d N`), on the same number of threads, with
  the same library and file and no GPU. The two take turns, ten times. They are
  not the same work to the last detail: `llama-bench` reads 512 tokens at a time and
  MediatorOS 128, which takes less memory, and only MediatorOS picks the most
  likely next token.
- **Waiting.** `mediatoros run` with a long job and four short questions, under
  `fifo` (first come, first served) and `priority` (questions first), in turn. The
  model runs for real; the text is made up. The JSON has the times of every request
  under `turns`.
- **Training.** `examples/village.jsonl`, with `mediatoros finetune`. The step
  time is the usual one the command reports, the middle one of all steps. Memory
  is the most physical memory that the training process held, looked at every
  few seconds; it includes the model file, and the three questions the command
  asks the model at the end. The library trains one round, 7 steps, which takes
  two minutes. The engine trains six rounds, 42 steps, at a tenth of the usual
  rate so that it does not stop early: this processor is faster in its first
  20 seconds of work than after them (2.1 s a step and then 2.5 s, in a run of 50
  steps on a full piece), and a single round of the engine would be over within
  those. Both steps are on pairs, where only the answers are learned.
- **While it trains.** The same question, with training running beside it. "Without
  the pause" gives the question another name for the shared "in use" mark
  (`MEDIATOROS_BUSY_NAME`), so training does not notice it.
- The script waits before each part, five minutes at most, until other programs use
  less than 15% of the processor, and writes down what it saw. This is a desk
  computer, not a quiet benchmark machine.

## What the model learned

The tables in section 5 of [README.md](../README.md) are from training runs on the
same day: three by the library, before this script existed, and the same three
again by the program's own engine. Every test question, every answer and the
verdict are in
[benchmarks/answers-2026-12-23.txt](benchmarks/answers-2026-12-23.txt) and
[benchmarks/answers-2026-12-23-own-engine.txt](benchmarks/answers-2026-12-23-own-engine.txt),
with the commands. They are small tests of one small model, one run each. Claude, the AI
that helped to write this program, made up the examples and the questions and
judged the answers.

The scheduler's numbers for machines nobody here has, in section 3 of the README,
are simulated.
