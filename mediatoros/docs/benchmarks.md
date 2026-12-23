# Benchmarks

Numbers about MediatorOS with a real model: how fast it runs one beside
llama.cpp's own benchmark, how long somebody waits while a long job runs, and
what training costs. `scripts/bench.sh` measures all of them and writes them as
JSON and as a Markdown table. Every number in the tables comes from one run of
that script. Nothing is estimated or simulated.

What these numbers are not: a comparison with other programs. The arithmetic is
done by llama.cpp, and MediatorOS adds the deciding. So the first table asks only
whether it gets in the way. No other program that runs or trains models was
measured.

## Run it

From `mediatoros/`, with Zig 0.17.1:

    sh scripts/bench.sh --llama LIBRARY --gguf FILE --llama-bench PROGRAM --train-llama LIBRARY --out DIR

`LIBRARY` is the `llama.dll`, `libllama.so` or `libllama.dylib` of a llama.cpp
release, and `PROGRAM` the `llama-bench` beside it. `--train-llama` is a library
that can train adapters, such as QVAC Fabric's. Without the last two, the parts
that need them are left out. `--quick` runs a few of each, to try the script.

It builds the release program first (`zig build -Doptimize=ReleaseFast
-Dstrip=true`), unless `--program` names one. It needs no network, and writes only
to a temporary folder and to `DIR`. It has run under Git Bash on Windows; on
Linux and macOS it has not run yet.

## The machine and the run

One run of `scripts/bench.sh`, ended 2026-12-23 at 12:47:58 UTC, at commit
`16a712d` with no uncommitted changes, built by the script with Zig 0.17.1.

- Intel Core i7-12700T, 12 cores and 20 threads, 32 GB of DDR4-3200 on one channel,
  Windows 11. Everything ran on the processor, with 10 threads.
- Qwen3 0.6B at 4 bits (`Qwen3-0.6B-Q4_0.gguf`, 429 MB). llama.cpp b13604 ran it, QVAC
  Fabric b9257 trained it.
- Other programs used 0.5% to 11% of the processor just before each part.
- A run twenty minutes earlier, with the program built by Zig 0.17.0, had medians
  within 7% of these, except the first wait below: 0.35 s and not 0.29 s.

The raw values:
[benchmarks/windows-x86_64-2026-12-23.json](benchmarks/windows-x86_64-2026-12-23.json).

## Results

| Measurement | Unit | Median | Min | Max | n | What it is |
|---|---|---:|---:|---:|---:|---|
| `program_size` | bytes | 309760 | 309760 | 309760 | 1 | the program, stripped |
| `read` | tokens/s | 559.7 | 531.2 | 567.1 | 10 | reading a prompt of 511 tokens |
| `read_llama_bench` | tokens/s | 550.1 | 486.9 | 569.1 | 10 | the same by llama.cpp's own llama-bench, in turn |
| `write` | tokens/s | 45.9 | 40.6 | 47.3 | 10 | writing 64 tokens after it |
| `write_llama_bench` | tokens/s | 46.45 | 39.6 | 48.25 | 10 | the same by llama-bench |
| `chat_first_word_in_order` | s | 14.3 | 14.23 | 14.48 | 5 | a long job runs and four chats come in; first come, first served: the usual wait for the first token |
| `chat_first_word_mediated` | s | 0.2923 | 0.2702 | 0.3148 | 5 | the same with chats first (priority) |
| `chat_longest_wait_in_order` | s | 16.68 | 16.62 | 16.87 | 5 | the longest wait of the four, first come, first served |
| `chat_longest_wait_mediated` | s | 0.3947 | 0.3587 | 0.4082 | 5 | the longest wait of the four, chats first |
| `all_done_in_order` | s | 20.72 | 20.62 | 20.88 | 5 | until all five requests are done, first come, first served |
| `all_done_mediated` | s | 20.87 | 20.7 | 21.63 | 5 | the same with chats first |
| `training_memory` | GB | 2.525 | 2.525 | 2.525 | 1 | the most memory the training process held in that round |
| `training_step` | s | 16 | 16 | 16 | 1 | one training step on up to 256 tokens of examples/village.jsonl, nothing else running |
| `chat_first_word_idle` | s | 0.2005 | 0.195 | 0.218 | 8 | a question of 121 tokens, until the first token: nothing else running |
| `chat_write_idle` | tokens/s | 53.3 | 51.6 | 54.9 | 8 | writing the answer, 64 tokens: nothing else running |
| `chat_first_word_paused` | s | 0.2065 | 0.201 | 0.218 | 8 | a question of 121 tokens, until the first token: while a model is being trained, which pauses for it |
| `chat_write_paused` | tokens/s | 52.75 | 50.2 | 53.9 | 8 | writing the answer, 64 tokens: while a model is being trained, which pauses for it |
| `chat_first_word_unnoticed` | s | 0.407 | 0.376 | 0.506 | 8 | a question of 121 tokens, until the first token: while a model is being trained, without the pause |
| `chat_write_unnoticed` | tokens/s | 37.25 | 28.9 | 45.9 | 8 | writing the answer, 64 tokens: while a model is being trained, without the pause |

Read them like this:

- **It does not slow llama.cpp down.** Reading 560 tokens a second beside
  `llama-bench`'s 550, writing 45.9 beside 46.5. These differ less than
  the runs do among themselves.
- **Whoever is waiting gets an answer more than 40 times sooner**: after 0.29 s
  and not after 14.3 s. All five requests together take as long as before
  (20.9 s and 20.7 s). The long job pays for it: it is done after 20.9 s and not after
  17.4 s. The factor depends on how long the long job is.
- **Training in the background is hardly noticed**: the first token after 0.21 s and
  52.8 tokens a second, beside 0.20 s and 53.3 with nothing else running.
  Without the pause it would be 0.41 s and 37.2.
- **Training is slow and takes memory**: 16.0 s for a step on up to 256 tokens, and
  2.5 GB in use. Windows counts 5.4 GB as reserved (looked at by hand in a second
  run), and that much has to be free.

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
- **Training.** One round over `examples/village.jsonl`. The step time is the
  usual one the command reports. Memory is the most physical memory that the
  training process held, looked at every few seconds.
- **While it trains.** The same question, with training running beside it. "Without
  the pause" gives the question another name for the shared "in use" mark
  (`MEDIATOROS_BUSY_NAME`), so training does not notice it.
- The script waits before each part, a minute at most, until other programs use
  less than 15% of the processor, and writes down what it saw. This is a desk
  computer, not a quiet benchmark machine.

## What the model learned

The tables in section 5 of [README.md](../README.md) are from three training runs
on the same day, before this script existed. Every test question, every answer and
the verdict are in
[benchmarks/answers-2026-12-23.txt](benchmarks/answers-2026-12-23.txt), with the
commands. They are small tests of one small model, one run each. Claude, the AI
that helped to write this program, made up the examples and the questions and
judged the answers.

The scheduler's numbers for machines nobody here has, in section 3 of the README,
are simulated.
