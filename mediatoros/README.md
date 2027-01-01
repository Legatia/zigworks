# MediatorOS

Run and fine-tune AI models on the hardware you already own, and get the most
out of it. **Training a model from scratch is the third aim, and is not built
yet.**

This is the portable core: the part that decides which model runs on which
device, and when. Agents are applications on top. They get better as the local
model they use gets better, and they get only the tools they are allowed.

Written in C11 with no dependencies beyond libc and pthreads, so it can be
linked into a daemon on any host OS or into a custom Linux image. The headers
are plain C, so any language can call them; from Zig, `zig translate-c` works.
[HANDOFF.md](HANDOFF.md) says why the core is C, what is known, and what is next.

## Status

Built and tested on Linux x86_64 (Zig 0.17.1 as the C compiler) and Windows 11
(Zig, and Visual Studio 2022). On a Mac (arm64) its tests passed on 2026-12-24,
pictures, a voice and the sound codec with them, in the review before those
were merged; no real model has run there.
**One real model has run**, Qwen3 0.6B through llama.cpp release b13604, on one
Windows PC: on its CPU, on its integrated GPU, and on both at once. The
automatic tests use a stand-in for that library. No NPU, no discrete GPU and no
real model on Linux have been tried. **The same model has been fine-tuned** on
that PC's CPU, since 2026-12-23 by arithmetic of this program's own: a training
step takes 2 seconds there, where the library used before takes 16 to 18.

| Piece | State |
|---|---|
| Capability schema (devices, memory domains) | done, tested |
| Host probe | CPU, RAM, storage; GPUs on Windows (measured with `--bench`), Linux and macOS (guessed speeds); NPUs on Windows and Linux |
| Cost model and placement | done, tested against hand-worked numbers; uses measured step times where there are any |
| Scheduler, three policies | done; drives the simulator and real devices with the same code |
| Reference CPU backend | done; a real transformer with random weights, single-threaded |
| llama.cpp backend | done; run for real on Windows with release b13604, on a CPU and an integrated GPU |
| Fine-tuning by a small adapter, from a text or from questions and answers | done; on the CPU only, with its own training engine for five kinds of model (Qwen3, Qwen2, Llama, SmolLM3, Gemma 3; only Qwen3 tried on a real model), or through a fork of llama.cpp that can train; run for real on Windows |
| Telling kinds of pictures apart, and fine-tuning on questions about pictures | done; tried with one real model (SmolVLM-256M) on drawn pictures of three shapes: all 15 unseen ones told right, and training taught it an answer it got wrong before. **Photographs were not tried** |
| One voice for a speech model that writes sound tokens (OuteTTS 1.0) | done, from recordings to a sound file, with the model's sound codec in the program: `voice` makes speaker profiles and lines to train on out of recordings, `finetune` trains, `speak` says a text into a file. **One voice was trained and comes out as that voice, by measuring** (2026-12-24: a voice Windows has built in, 72 sentences, about an hour on eight threads; nobody has heard it, and a person's voice is untried) |
| A model that makes video (Wan), in the training engine | begun 2026-12-25: the model's arithmetic forwards and backwards, a training step, and the adapter written as the programs that run Wan read it; tested on a small made-up model against a second writing of the same arithmetic. Held against a real model on 2026-12-25, Wan 2.1 T2V 1.3B (1.4 thousand million numbers): shown the same clip of noise and the same text, the engine and stable-diffusion.cpp answer alike to between 0.02 and 0.12 percent of the answer's size, and an adapter the engine wrote is taken whole by that library and changes its answer as it changes the engine's (0.03 percent apart, where the adapter moves the answer by 63). A training step on that model for one picture of 832 by 480 takes 42 to 44 s on ten threads of the Windows PC and 93 to 109 s on two (measured). **A first adapter was trained on it on 2026-12-25, on the processor alone**: from eight drawn pictures of a red disc on a yellow ground and one made-up word, 200 steps in 40 minutes; on a ninth picture held back the loss from noise alone fell from 0.77 to 0.18, and stable-diffusion.cpp, given the adapter, draws a red disc on yellow for that word where it drew something else without it ("A model that makes video" below). A second adapter the same day had two made-up words for two kinds of drawn picture, a text for each picture: held back, each kind's loss from noise alone fell under its own word (0.77 to 0.19, and 0.44 to 0.31) and rose under the other's (to 1.24 and 0.92), so the words are told apart, but the pictures the library then drew had each kind's colour without its shape; after 300 steps more that evening, going on from the written adapter, it draws a red disc for one word and a blue block with straight edges for the other. **The training is a command since that evening, `mediatoros finetune --wan`**, and its first run on the real model was the first training on clips: nine drawn clips of 17 frames of 208 by 128, a disc crossing from left to right, 200 steps in 51 minutes; on the clip held back the loss from noise alone fell from 2.36 to 0.28, and in the library's clip for the word a red round shape crosses a yellow ground from left to right. It is a first proof and no more: made-up words, drawn pictures and clips that are as easy as they get, small sizes, one second. The pictures and clips were coded and the text read by that library, since the picture coder and the text reader are not here yet; the command takes the files it writes. **On 2026-12-31 the 5B of Wan 2.2 learned the disc as well**, with nothing in the engine changed (68 minutes; from noise alone 1.22 before and 0.12 after), and the small model learned a style from twenty real prints: two readers (language models, not told which was which) chose it over the style described in words in five of eight pairs, where seven had been asked for |
| Agent tools, permissions, audit, JSON-RPC daemon | done, tested and fuzzed |
| Approvals by a person | done, from the command line |
| Sandboxing the daemon | Linux: files, programs, network. Windows: writing and programs only. macOS: nothing |
| NPU backends, own kernel policies (sched_ext), own image | not started |

## Build

With Zig 0.17.1, which brings its own C compiler:

    zig build                    # zig-out/bin/mediatoros
    zig build test
    zig build -Doptimize=ReleaseFast    # the one to train with

The first is the build with every check in and is slow: a step of training on the
small Wan took 22 to 25 s with it and 15.6 s with the last one, on the same eight threads.

With CMake and any C11 compiler:

    cmake -B build -DMEDIATOROS_NATIVE=ON
    cmake --build build -j
    ctest --test-dir build

The checks of the command itself are CMake scripts, so `zig build test` runs
them only where it finds `cmake`, and says so if it does not. On a PC with many
cores and little free memory, `-j4` keeps Zig from starting too many compilers.
`MEDIATOROS_NATIVE=ON` tunes for the build machine's CPU; leave it off for a
portable binary. `MEDIATOROS_SANITIZE=ON` builds with AddressSanitizer and UBSan.

## What it does

### 1. Describe a machine

    mediatoros probe --bench          # this machine, measured
    mediatoros profiles               # built-in synthetic machines
    mediatoros profiles laptop-unified

A machine is a set of memory domains and devices. Devices that share a
domain (CPU, integrated GPU and NPU on a laptop) share its memory bandwidth;
a discrete GPU has its own. The four built-in profiles use round placeholder
numbers for a class of machine. They are not measurements of any product.

The probe also lists GPUs (Direct3D 12 on Windows, Vulkan on Linux, Metal on
macOS) and NPUs (DXCore on Windows, `/sys/class/accel` on Linux). With
`--bench` it measures the CPU on every platform and GPUs on Windows. Anything
it did not measure is a low guess, marked `"measured": false`.
`--storage DIR` also measures how fast files load from that folder.

Of all this, only one integrated GPU on Windows has been seen for real. No
NPU has. On a Mac the tests have run; what the probe finds there has not been
looked at. Power use is not known for any
probed machine, so energy is never compared there.

### 2. Place a request

    mediatoros plan --profile laptop-unified --model small-3b-q4 --prompt 1500 --out 200

      prefill  decode    first token  decode speed      total     energy     memory
      npu0     gpu0           2.35 s    46.7 tok/s     6.61 s      121 J    2.08 GB
      npu0     cpu0           2.35 s    40.0 tok/s     7.32 s      153 J    2.08 GB
      gpu0     gpu0           3.13 s    46.7 tok/s     7.39 s      185 J    2.08 GB
      gpu0     cpu0           3.13 s    40.0 tok/s     8.10 s      218 J    2.08 GB
      npu0     npu0           2.35 s    26.7 tok/s     9.81 s       59 J    2.08 GB
      (four slower placements omitted)

The cost model is a roofline: a step takes as long as the slower of its
arithmetic and its memory traffic. Prefill is limited by compute, decoding
by bandwidth, which is why splitting the two stages across devices can win.
`--objective energy` ranks by energy instead, on machines that say how much
power their devices use.

    mediatoros measure --out costs.json                    # the reference model
    mediatoros measure --llama llama.dll --gguf model.gguf --out costs.json
    mediatoros plan --host --costs costs.json --model NAME

`measure` runs a model on this machine and times its steps at several sizes
and lengths. A file that is there is added to, and is replaced only once the
new one is written whole. With `--costs`, `plan`, `sim`, `run` and `serve` use those times
in place of the formula for that model on that device, and the last column of
`plan` says which one was used. For the reference model on an i7-12700T
desktop, the formula expects 2.2 ms to read 64 tokens and the measurement says 15.7 ms.

With a real model (Qwen3 0.6B at 4 bits) on that desktop the formula, fed with
`--bench` speeds, was close for writing and far too slow for reading, since
llama.cpp uses instructions the benchmark does not:

| | Device | Formula | Measured |
|---|---|---|---|
| reading 64 tokens, at the start | CPU | 485 ms | 103 ms |
| | integrated GPU | 276 ms | 138 ms |
| writing a token, at the start | CPU | 19.0 ms | 17.9 ms |
| | integrated GPU | 18.8 ms | 25.6 ms |

So on that desktop the integrated GPU is no faster than the CPU: both wait for the
same memory.

### 3. Schedule a workload

    mediatoros sim --profile laptop-unified
    mediatoros sim --profile laptop-unified --trace examples/trace.json

Simulates interactive (chat) and background (summarise, index) requests
under three policies:

- `fifo`: first come, first served, one device per request.
- `priority`: interactive work runs first at every step boundary.
- `slack`: priority, plus split stages, plus background work is backfilled
  onto idle devices by energy, plus a gate that holds a background step back
  when it would slow a running interactive step by more than 10%.

The simulator models preemption between steps, bandwidth sharing inside a
memory domain, and model loading and eviction. It does not model batching
several requests into one step, thermal limits, or moving a KV cache between
domains.

Mean of 20 random workloads per machine (30 minutes of arrivals each):

| Machine | Policy | TTFT p50 | TTFT p95 | Background done (mean) | Energy |
|---|---|---|---|---|---|
| laptop-unified | fifo | 11.5 s | 43.6 s | 10.3 s | 37.2 kJ |
| | priority | 10.4 s | 41.7 s | 13.8 s | 37.0 kJ |
| | slack | 9.8 s | 38.3 s | 19.5 s | 32.8 kJ |
| soc-unified-large | fifo | 2.53 s | 5.31 s | 2.9 s | 20.0 kJ |
| | priority | 2.36 s | 4.89 s | 3.3 s | 20.0 kJ |
| | slack | 2.36 s | 4.88 s | 3.8 s | 16.1 kJ |
| desktop-dgpu | fifo | 0.46 s | 0.95 s | 0.7 s | 88.8 kJ |
| | priority | 0.45 s | 0.85 s | 0.7 s | 88.8 kJ |
| | slack | 0.45 s | 0.85 s | 0.7 s | 88.8 kJ |
| sbc-npu (1) | fifo | 14.4 s | 53.3 s | 43.4 s | 6.4 kJ |
| | priority | 9.6 s | 34.6 s | 60.8 s | 6.0 kJ |
| | slack | 8.3 s | 16.3 s | 42.8 s | 6.8 kJ |

(1) run with `--imodel tiny-1b-q8 --bmodel tiny-1b-q8 --irate 0.01 --brate 0.01`;
the default models are too large for that machine.

How to read this: these are simulations over made-up machines, so the
absolute numbers mean little. The pattern is the finding. On shared-memory
machines `slack` trades slower background work for faster chat and less
energy. On a desktop with one fast discrete GPU there is nothing to
schedule around, and all three policies are effectively the same. On the
small board `slack` uses slightly more energy than `fifo`.

### 4. Run a model

    mediatoros generate --llama llama.dll --gguf model.gguf --prompt "Once upon a time"
    mediatoros calibrate

`generate` continues a text through llama.cpp. The library is opened when the
command runs, so nothing has to be built against it. It is code that runs with
your rights: use one from a release you trust. Its settings structs change
between releases; if they do not look as expected, the command stops.

With Qwen3 0.6B on the desktop above it wrote the same text as llama.cpp's own
program, and on the CPU as fast: 45 tokens per second, beside 46 for llama.cpp's
own benchmark ([docs/benchmarks.md](docs/benchmarks.md)). The first time a model
is used on a GPU, loading takes some 10 seconds longer while the driver compiles
its programs.

`calibrate` runs a 105 M-weight transformer through the reference backend and
compares the measured speed with what the formula predicted from a short
benchmark of the same CPU. On a 2-vCPU cloud VM, over four runs, decoding was
1.15x to 1.27x slower than predicted and prefill 1.50x to 1.60x. Section 2 has
the same for a real model. The formula is a rough guide; use `measure` for
anything better.

### 5. Fine-tune a model

    mediatoros finetune --llama llama.dll --gguf model.gguf --data notes.txt --out notes.gguf
    mediatoros generate --llama llama.dll --gguf model.gguf --adapter notes.gguf --prompt "..."

    mediatoros finetune --llama llama.dll --gguf model.gguf --pairs examples/village.jsonl --out village.gguf
    mediatoros generate --llama llama.dll --gguf model.gguf --adapter village.gguf --question "..."

Teaches a model from a text file, or from questions and answers. The model
itself is not changed: what it learns goes into a small second file, an adapter
(LoRA), and `--adapter` adds that to `generate`, `serve`, `run` and `measure`. It
takes the same 4-bit model file that runs, so no larger version has to be
fetched.

**It checks whether it worked.** A tenth of the text or of the pairs is kept
aside and never trained on: 8 pieces of a text or 40 pairs at most, so above 80
pieces or 400 pairs it is less than a tenth. After each round over the rest, the model is checked
on that part and on a text about something else. Only a round that made it
better is kept, and training stops when a round no longer helps. If nothing
helped, no file is written and the command says so.

**Questions and answers** go in a file with one pair per line:

    {"question": "Who bakes the bread in Harnby?", "answer": "That is Tilda Marsh."}

A `"system"` text can be added, and a longer conversation is written as
`{"messages": [{"role": "user", "content": "..."}, ...]}`. The pairs are put into
the model's own chat format, and only the answers are learned, not how to ask.
`generate --question` asks in the same format. At the end the command shows what
the model says to three of the questions it was not trained on, before and after.
A line that is not understood stops it, with the line's number.

Real runs on 2026-12-23, with Qwen3 0.6B at 4 bits on the desktop above. The
test questions are worded differently from the training ones, and the answers
were read by hand. Each set was trained twice: by the library first, which took
10 to 20 minutes, and by the program's own engine after that was written, which
took under 3 minutes.

| Trained on | By | Village, right of 12 | General, right of 18 | wrong | no answer |
|---|---|---|---|---|---|
| nothing | | 0 | 11 | 0 | 7 |
| `examples/village.jsonl`: 60 pairs about a made-up village | the library | 11 | 7 | 11 | 0 |
| | own engine | 12 | 7 | 11 | 0 |
| `examples/village-mixed.jsonl`: the same and 24 general pairs | the library | 11 | 12 | 6 | 0 |
| | own engine | 11 | 12 | 6 | 0 |

So a small model learns facts from a few dozen pairs, and **it pays with others.**
"No answer" means that it was still thinking after 500 tokens; before training it
got nothing general wrong. Taught the village alone, it said that the village's
baker painted the Mona Lisa. General pairs mixed in made up for part of that, but
it still said that a cat barks. And part of that is the form and not the
knowledge: most of the 18 general test questions are built like one of the 24
general pairs it was trained on, with something else asked ("the opposite of
hot" where it had learned "the opposite of big"). Asked what one writes on
paper with, it answered with the trained pair about cutting paper. These runs used `--rounds 8 --rate 0.001`, five
times the usual rate. The command says so when the other text got worse.

| Sorting customer messages into four groups | Right, of 20 |
|---|---|
| not trained, told what to do; it thinks first, up to 500 tokens | 12 |
| trained on `examples/sort-mail.jsonl` (80 pairs, `--rounds 6 --rate 0.0005`), not told: by the library | 18 |
| the same by the program's own engine | 17 |

The trained one answers with the one word at once. Four of the eight that went
wrong without training were still being thought about after 500 tokens. These are
small tests of one small model, written by the same hand as the pairs, and each
is one run: the two ways of training start from different numbers by chance, so
a question more or less between them says nothing. All answers are in
`docs/benchmarks/`.

#### From a text

One real run, on the desktop above, done by the library before this program had
an engine of its own: Qwen3 0.6B at 4 bits, taught this README and `HANDOFF.md`
as they were that day (5,150 words, 8,431 tokens).

| | Text kept aside | Other text |
|---|---|---|
| before | 4.347 | 3.438 |
| after round 1 | 3.718 | 3.042 |
| after round 2, kept | **3.604** | 3.121 |
| after round 3, thrown away | 3.666 | 3.480 |

The numbers say how surprised the model is by the next token, on average; lower
is better. The part kept aside was only three pieces of 256 tokens, and it also
decided which round was kept, so read the last digits with care. A step on 256
tokens took about 15 seconds, and the whole run 29 minutes with other work and
several pauses in between.

**Lower is not the same as knowing it.** After that run the model wrote more in
the style of these documents and still could not answer questions about them.
Facts need to be said many times, in different words. `examples/facts.txt` does
that: six made-up facts about a village, 13 sentences each. Trained on it with
`--rounds 12 --rate 0.001`, which stopped by itself after 12 steps and kept the
first 9, the model answered questions it had not seen in that wording:

| | Made-up facts right | General questions right | Text kept aside | Other text |
|---|---|---|---|---|
| before | 0 of 6 | 3 of 3 | 2.926 | 3.438 |
| after | 4 of 6 | 3 of 3 | 2.238 | 3.590 |

It got the river, the year, the food and the number of arches, and missed the
two names. It also brought up plum vinegar when asked about grass. That is one
run with one small model.

**It gives way.** Training runs in a second process at low priority, and that
process is frozen while any other `mediatoros` command of yours uses a model, until
a second after the last answer. On the same desktop a chat wrote 54 tokens per
second during training, beside 52 without any and 41 when training was not
paused.

#### The engine

The arithmetic of training is this program's own (`src/train.c`, `src/tkernel.c`,
`src/gguf.c`). It reads the model file itself and leaves the weights as they are
stored, at 4 bits each or however the file has them: a few rows at a time are
unpacked, used and dropped. The
llama.cpp library is asked for one thing only, to turn text into tokens, and for
that it loads the model's word list and none of its weights. So any llama.cpp
will do, and the adapter that comes out is one llama.cpp loads.

Measured on the desktop above by `scripts/bench.sh`, one after the other in one
run: Qwen3 0.6B at 4 bits, pieces of 256 tokens of `examples/village.jsonl`, 10
threads, all 28 blocks learning.

| | Own engine | The library used before (QVAC Fabric b9257) |
|---|---|---|
| One training step | 1.9 s | 16.2 s |
| Memory in use at most, with the model | 1.05 GB | 2.5 GB |
| Memory reserved at most (looked at by hand) | 0.73 GB | 5.4 GB |

That step is one on questions and answers, where only the answers are learned,
and it is not the same from run to run: 2.0 s to 2.3 s in four other runs of
that day, with more else at work on the PC. From a text every token of a piece
is learned, which costs more. Timed by hand in a run where the step on pairs took 2.0 s: 2.1 s a step
for the first 20 seconds and 2.5 s after, as this processor slows down once it
has worked for a while. With other work on the PC, steps took up to 3.3 s. More
threads than 10 made no clear difference.

For processors that have AVX but not AVX2 (2011 to 2013) there is slower code,
3.3 s for that step on a full piece, and for those with neither there is plain
code, about 7.5 s. Both were measured on this desktop by switching the faster
code off, in short runs, not on an old computer.

**Checked against llama.cpp.** On the same 256 tokens, the engine and llama.cpp
b13604 score the next token alike: with the weights written out in full
precision, so that both compute the same thing, the loss is 3.80380 from both and
the most likely token is the same at all 256 places. From the 4-bit file llama.cpp
gets 3.79939 and agrees at 250 places, as it rounds what flows between the layers
to 8 bits and this engine does not. An adapter trained here for six steps brought
the loss on its piece to 0.056, and llama.cpp with that adapter gets 0.057.

The same was done for every way of storing weights the engine reads, with that
model stored anew by llama.cpp's own tool in thirteen ways (Q2_K to F16, and
the usual mixes such as Q4_K_M): the loss agrees with llama.cpp's to four
digits each time but one, Q2_K, where it is three (6.40128 against 6.40001).
Unpacked numbers are the same as ggml's to the last bit, and a test holds them
to that.

The other kinds of model were held against llama.cpp on small models with
numbers by chance, which llama.cpp loads as well: the same loss to four digits
before training, and again after forty steps with the adapter the engine wrote.
`scripts/against-llama.sh` does all of that again in a minute, and takes a real
file too. What these runs printed is kept in [docs/against-llama](docs/against-llama),
with a note on which of it the script makes again and which is a record of the
day it was done.

`--engine library` leaves the training to the library instead, as before: it then
has to be one that can train adapters, which llama.cpp itself cannot (as of
release b13604). Its fork [QVAC Fabric](https://github.com/tetherto/qvac-fabric)
can, and release b9257 is the one tried.

What it needs, and what it does not do yet:

- The engine knows five kinds of model, by the name a file gives itself:
  `qwen3`, `qwen2` (Qwen2 and 2.5), `llama` (Llama 2 and 3, Mistral, SmolLM2 and
  others that go by that name), `smollm3` and `gemma3` (the text part). Weights
  may be stored as F32, F16, BF16, Q8_0, Q6_K, Q5_K, Q5_1, Q5_0, Q4_K, Q4_1, Q4_0,
  Q3_K or Q2_K, mixed in one file as the usual downloads are. For any other kind
  it says so, and `--engine library` is the way then. Phi, Gemma 2, models made
  of several experts, and the ways of storing whose names begin with IQ or TQ
  are among what it does not know.
- **Only Qwen3 has been trained as a real model.** For the other four kinds
  there was no real file on the desktop this was built on; they were checked on
  small made-up models of their kind. A real file may have a part those lack,
  or a note about attention or the places of tokens that the engine does not
  read. The engine then refuses it and names what it found, rather than train
  with the wrong arithmetic; `scripts/against-llama.sh` with the file says
  whether it computes what llama.cpp does. Other notes it leaves alone.
- Of Gemma 3, most likely only the two smallest (270M and 1B) can be trained.
  The published settings of 4B and 12B stretch the places of tokens by 8, and
  those of 270M and 1B do not (27B was not looked up). A file that says so, as
  `rope.scaling.factor`, is refused, since the engine does not do that. No file
  of Gemma 3 was opened here, so this is from the settings, not from a try.
- It runs on the CPU only. Its fast code is for x86 processors; on others, such
  as ARM, the plain code is compiled. That code's two tests passed on a Mac with
  an Apple processor on 2026-12-23, in the check before this was merged; no real
  model has been trained there.
- An adapter is written beside the one kept before and handed to the disk
  before it takes its place, so a write that fails, a run that is stopped or a
  power cut leaves the earlier one whole. Half a file is removed. The power cut
  is by design and was not tried.
- `--blocks N` teaches only the last N blocks of the model and needs less of both
  time and memory.
- A stopped run cannot be continued, but the best round so far is kept.
- Questions and answers need a model whose chat format the library knows, and a
  pair has to fit in one step (256 tokens, or more with `--ctx`). Agents that call
  the model through the daemon do not use the chat format yet.

#### Pictures

For a model that reads pictures, llama.cpp has two files: the model, and the
part of it that looks at pictures, which llama.cpp calls the mmproj and this
program `--eyes`. The eyes turn a picture into rows of numbers. Two things can
be learned from those rows. Neither changes the eyes.

**Telling kinds of pictures apart.** `mediatoros sort` looks at every picture
once, takes the mean of its rows, and trains one small layer on those means: a
row of weights for each kind. The model is not trained at all, so once the
pictures are looked at it takes seconds.

    mediatoros sort --llama LIBRARY --gguf MODEL --eyes MMPROJ --folder pictures --out kinds.gguf
    mediatoros tell --llama LIBRARY --gguf MODEL --eyes MMPROJ --sorter kinds.gguf --picture new.jpg

`pictures` has a folder for each kind, named as the kind, with at least five
pictures in it (or `--list FILE` with lines of
`{"picture": "FILE", "kind": "NAME"}`). A fifth of each kind is kept aside, and
the report says how many of those it tells right, beside what always saying
the most frequent kind would get. The layer notes which eyes made its rows, by
what is in the file and not by its name, and `tell` refuses any other.

**Questions about pictures.** A line of pairs may name a picture:
`{"picture": "FILE", "question": "...", "answer": "..."}`. With
`finetune --pairs FILE --eyes MMPROJ` the rows of the picture stand where
tokens go, in front of the question, and the text half of the model learns the
answers. `generate --question TEXT --picture FILE --eyes MMPROJ` asks.

- Models that read a picture all at once, or place it in two directions
  (Gemma 3 and Qwen2-VL do), are refused for training and asking. `sort` and
  `tell` take them.
- `sort`, `tell` and training with pictures load the model in full, mapped and
  on the CPU, though they never run it: llama.cpp reads how wide a model's rows
  are only then, and only then checks that the eyes fit the model.
- **Tried with one real model, on drawn pictures** (2026-12-24):
  SmolVLM-256M-Instruct (Q8_0, with its eyes) and llama.cpp b13604, on 60 PNG
  files of 224 by 224 that `scripts/draw-shapes.py` draws: a circle, a square
  or stripes, in random colours, sizes and places. Measured on the desktop this
  was built on, with two threads, once:
  - looking at a picture takes 3.0 s and gives 128 rows of 576 numbers;
  - `sort` on 45 pictures took 2 min 21 s, nearly all of it looking. Of the 9
    kept aside it told 9 right, and `tell` told all 15 right that it had never
    seen;
  - asked "What shape is in this picture? Answer with one word." about six
    of them, the model as it comes said "Circle." and "Square." rightly, and
    "Rectangle." for the stripes. After `finetune --pairs --eyes` on the 45 pictures (two rounds, 82 steps of
    1.4 to 1.5 s; 4 min 38 s with the looking; run twice, with the same
    answers) it says "Stripes." for all 5 striped
    pictures it had never seen, and still "Circle." and "Square." for the 4
    others it was asked about.

  Shapes like these are easy. **Photographs were not tried**, nor kinds that
  look alike, nor more than three kinds.
- The real model showed two faults that the stand-in of the tests had hidden,
  both repaired, and the stand-in now behaves as the library does: a model
  opened for its words alone was handed to the eyes, and the library then says
  its rows are 0 wide; and SmolVLM's chat format puts a space before an answer
  that is there and none where one is to come, which was refused for training.
  The space is now learned as the start of the answer, as the model writes it.

#### A voice

Some speech models are language models. OuteTTS 1.0 writes speech as it writes
text: two sound tokens for each 75th of a second, which a sound codec (DAC)
turns into sound. Teaching such a model one voice is therefore the training
above, on lines that hold a text and the tokens of someone saying it. From
recordings to a sound file it is three commands:

    mediatoros voice --recordings DIR --codec CODEC --out voice.jsonl [--profiles DIR2] [--llama LIBRARY --gguf OUTETTS]
    mediatoros finetune --llama LIBRARY --gguf OUTETTS --pairs voice.jsonl --ctx N --out voice.gguf
    mediatoros speak --llama LIBRARY --gguf OUTETTS --adapter voice.gguf --codec CODEC --text "Good day." --out said.wav

`CODEC` is the weights file of the model's sound codec as its makers give it
out (`weights_24khz_1.5kbps_v1.0.pth` of `ibm-research/DAC.speech.v1.0` on
Hugging Face, 296 MB). Nothing plays sound: all of it reads and writes files.

**Recordings.** `DIR` holds a `NAME.wav` for each sentence, at any number of
samples a second, and beside it a `NAME.txt`: on its first line what is said,
then a line for each word, with the second it starts at, or the seconds it
starts and ends at:

    Good day to you.
    0.20    Good
    0.91    day
    1.51    1.90    to
    2.20    you.

`voice` takes each recording as the model's library does: brought to the
24,000 samples a second the codec works at, levelled to one loudness
(-18 LUFS), turned into tokens by the codec, and cut into words, with what
the model is told of each word: how long it is, how loud, how bright and how
high. That is a speaker profile, the JSON file the model's library writes
for a recording; `--profiles DIR2` keeps them. `--out` gets one line to train
on for each, in the layout that library trains on, with the text evened out
by its rules. A text file that does not fit its recording is refused, and it
is said why: a word that is not the text's, a time after the end of the
sound, words out of order. Nothing is written over a file that is there:
`voice` and `speak` look at the place of everything they are to write before
they start, as `sort` and `finetune` do, and say which name exists already,
or which folder is missing. There is whatever has the name, also what cannot
be opened: a file that may not be read, a folder, a link that leads nowhere.
A run that fails removes what it had written, a profile or the sounds of the
lines before, and says so: left there, they would be in the way of the same
command once the mistake is mended. So a long run of `speak --texts` that
fails late keeps nothing.
Given the model, `voice` refuses one that lacks a
mark the lines use, and says which `--ctx` the longest line needs. Training
needs at least ten recordings. `voice --folder DIR2 --out FILE` makes the
lines from profiles that are there already, the library's own among them.

When each word starts has to come from somewhere. A voice that Windows has
built in reports it as it speaks into a file, and
`scripts/voice/say-into-files.ps1` writes such a folder. For a recording of
a person there is `scripts/voice/word-times.ps1`: Windows' own speech
recognition is told the sentence, says where in the sound it finds each of
its words, and the script writes the text files. Measured on the two
built-in voices, whose true starts are known (2026-12-24, 84 sentences of
each, the British recogniser): of the 764 words that are not the first of
their sentence, 97 % (Hazel) and 98 % (Zira) are found within 0.05 s of
their start, the middle one 0.00 s off. First words are found 0.09 s late
and 0.04 s early; a first word gets a quarter of a second in front of it
anyway. With 0.7 s of silence put in front of 30 of the recordings it was
the same (96 %). Profiles made with the found times cut the tokens into
words within 4 steps (0.05 s) of where the true times cut them, for 97 % of
the words. The recogniser gives a time a hundredth of a second differently
from one run to the next, which is less than a token lasts. It has to know
the language: Windows here has it for British English and Japanese, and the
script names what there is. **No recording of a person was tried**, and a
person speaks less evenly than these two.

**Speaking.** `speak` evens out the text, has the model write the tokens with
the chance its makers say it needs (below), and turns them into a sound file
of 24,000 samples a second through the codec. With `--adapter` it speaks in
the voice that was trained. With `--voice PROFILE.json` and no adapter it is
the library's way to a voice without training: the sentence of the profile
goes in front, its text and its tokens, and the model carries on in that
voice. A long text is said a sentence at a time. `--texts FILE --folder DIR2`
says each line of a file into a sound file of its own, with the model loaded
once, and puts the tokens the model wrote beside each. `--seed N` gives other
draws. `speak --codec CODEC --written FILE --out SOUND.wav` makes the sound of
tokens a model wrote before, and needs no model.

**The codec is in the program** (`src/pth.c`, `src/dac.c`, `src/sound.c`), so
none of this needs Python or another program. The weights file is one that
PyTorch wrote: a zip with a pickle in it, and a pickle is a small program
that Python runs. Here it is read by a reader that knows the instructions
and the names such a file needs, refuses anything else, and runs nothing.
What the file says of its layers is multiplied into the length of every
sound the codec makes, so a codec with more than 16,384 samples to a step
of tokens, or one whose sound depends on more than 256 steps around it, is
refused when it is loaded (the real one has 320 samples to a step). A sound
file in floating point may go above full scale; a number beyond 1,000 times
full scale, or without end, is refused as no sound.
The codec is written out after the model's library and checked against a
second writing of it in NumPy (`scripts/voice/dac.py`): in the tests on a
small made-up codec, and by hand on the real one (2026-12-24, on the desktop
this was built on, eight threads):

- 84 recordings (299 s of speech, 848 words) became profiles in 82 s.
  Against the NumPy way none of their 44,806 sound tokens differs, none of
  the 2,796 measurements of how loud, bright and high, and no length; the
  lines to train on are the same file, byte for byte.
- The tokens of 12 sentences were turned into sound by both: of 1,024,544
  samples 2,470 differ, by one step of the 65,536 a sample has.
- A sentence of 3.0 to 4.4 s is said in 17 to 24 s, of which the codec takes
  1.2 to 2.2 s and the model the rest. A text of three sentences came out as
  one file of 10.2 s in 54 s, and Windows' speech recognition wrote down 27
  of its 29 words, in their order.

What is left in `scripts/voice/` stands beside the way, not on it. `dac.py`
and `profiles.py` are the NumPy writing that the program was checked against
(`check-codec.py` checks that one against a profile the real codec made, and
`make-test-codec.py` makes the small codec of the tests and what to expect
of it). `speak.py` and `with-profile.py` were the first way to speak, before
the program could. `measure.py` says how near sound files are to each of two
voices, and `hear.ps1` with `heard.py` what Windows' speech recognition
understands of them.

The lines to train on are of a third form that `--pairs` takes, also without
a voice: `{"prompt": "...", "completion": "..."}` is a text as it stands. No
chat format is put around it, marks of the model in it (such as
`<|im_end|>`) are read as marks, and the completion is what is learned.
`generate --given TEXT` goes on from such a text and writes out the marks the
model writes.

A speech model needs chance in its choices: with the most likely token every
time it writes the same sound over and over. So `generate` can choose each
token with chance, by the rules and in the terms of llama.cpp, which is how
the makers of such a model say what it needs. For OuteTTS 1.0 they say:

    mediatoros generate --llama LIBRARY --gguf OUTETTS --given TEXT --n-out N \
        --temp 0.4 --top-k 40 --top-p 0.9 --min-p 0.05 --repeat 1.1 --repeat-last 64 [--seed N]

`--temp` turns it on, and the others go with it: `--repeat` holds a token
against itself that is among the last `--repeat-last` chosen (64 if not
given), `--top-k`, `--top-p` and `--min-p` each let only the likelier tokens
in, and one of those is drawn. The draws are this program's own, from
`--seed` (1 if not given): the same seed and the same scores give the same
tokens on every computer, but not the tokens llama.cpp's own tools would
draw. The scores are llama.cpp's, and whether two computers get the same
ones from it was not tried: one computer was. It works with `--prompt` and
`--question` as well.

- **Tried with the real model** (2026-12-24, OuteTTS-1.0-0.6B Q4_0, llama.cpp
  b13604, six threads, once for each of two seeds): given the text
  "hello there, this is a test" and the settings above, the model wrote all
  six words, each with exactly as many pairs of codes as the time it gave the
  word, and ended the line itself: 362 tokens for 1.95 s of sound with one
  seed, 454 for 2.56 s with the other, 42 tokens a second. Without chance it
  had repeated two codes until the room ran out.
- **Tried with a real voice** (2026-12-24; OuteTTS-1.0-0.6B Q4_0, llama.cpp
  b13604, the desktop this was built on, eight threads, one training). The
  voice is Hazel, one that Windows has built in. It said 84 sentences into
  files (341 s); 72 were learned from (255 s, 727 words, 47,852 tokens, the
  longest line 877, `--ctx 1024`) and 12 kept back. Three rounds, 195 steps
  at 17.4 s, 65 minutes with its pauses in. The loss on the seven lines the
  training set aside fell from 3.51 to 2.85, 2.71 and 2.68, and stayed where
  it was on other text (3.20, then 3.23). The adapter is 20 MB.

  The 12 sentences kept back were then spoken, with chance as above, and
  measured in two ways, neither of them an ear:

  | | far from Hazel | far from Zira | pitch | taken for the right sentence | words written down |
  |---|---|---|---|---|---|
  | Hazel, recorded | 6.8 | 20.3 | 199 Hz | 12 of 12 | 86 % |
  | Zira, another built-in voice, recorded | 19.7 | 7.2 | 189 Hz | 12 of 12 | 52 % |
  | the model, untrained | 25.1 | 28.9 | 367 Hz | 8 of 12 | 33 % |
  | untrained, a recorded sentence of Hazel in front | 10.1 | 22.3 | 188 Hz | 12 of 12 | 74 % |
  | after round 1 | 8.6 | 21.8 | 194 Hz | 12 of 12 | 78 % |
  | after round 2 | 7.3 | 20.2 | 190 Hz | 12 of 12 | 88 % |
  | after round 3 | 7.8 | 20.7 | 197 Hz | 12 of 12 | 83 % |
  | after round 3, other draws | 7.2 | 20.7 | 197 Hz | 12 of 12 | 88 % |
  | after round 3, said by `speak` | 7.4 | 20.8 | 195 Hz | 12 of 12 | 87 % |
  | untrained, a recorded sentence in front, said by `speak` | 10.7 | 23.3 | 188 Hz | 12 of 12 | 88 % |
  | trained anew on what the program made of the recordings, said by `speak` | 7.0 | 20.7 | 194 Hz | 12 of 12 | 83 % |

  "Far from" is `measure.py`: the shape of the spectrum over the stretches
  with speech (the mean and the spread of 20 cepstral numbers), against the
  same of 24 recorded sentences of each voice, the middle one of the twelve;
  the two voices are 18.7 apart. The recordings went through the codec first,
  so that like is compared with like. "Taken for the right sentence" is
  Windows' own speech recognition (British English) choosing among the 84
  sentences, and "words written down" is how many of the sentence's words it
  wrote when free to write anything (`hear.ps1`, `heard.py`). The rows
  "said by `speak`" are the program with the codec in it; the rows above
  them were said through `speak.py` and the NumPy codec, with other draws.

  So after training, what the model says is about as near to the voice as
  the voice's own recordings are, and understood as well. The way without
  training gets most of the way (10.1 and 10.7), and needs the recorded
  sentence read again before every text: several hundred tokens more, 21 to
  29 s for a sentence here against 17 to 24 s.

  **The whole way in the program** (2026-12-24, a second training, once).
  The same 84 recordings as the voice spoke them into files, 16,000 samples
  a second, and no other program between: `voice --recordings` made the
  profiles and the lines (101 s), `finetune` trained on the same 72 of them
  (three rounds, 195 steps of usually 16.7 s; 75 minutes, with seven pauses
  for other work in them), and `speak` said the 12 kept back (16 to 23 s
  each). The loss on the lines set aside fell from 3.52 to 2.87, 2.73 and
  2.69, and stayed where it was on other text (3.20, then 3.23). What came
  of it is the last row of the table: as near to the voice as after the
  first training, and understood as well. The program brings a recording to
  24,000 samples a second with a filter of its own, which gives other
  samples than the program used the first time (ffmpeg), and so other tokens
  for the same sound: 36 % of them differ (16,206 of 44,660). The voice that
  comes of them measures the same.

  **What this does not show.** Nobody has heard it: the files are there, and
  a spectrum that fits can still sound wrong. Hazel is a machine's voice, the
  same every time and with no room around it; a person's is harder and
  untried. It was two trainings of one voice, twelve sentences, a few sets
  of draws: the differences between the rows after training are within what
  other draws give. The recogniser is of the same maker and country as Hazel
  (Zira, American, gets 52 %). And the times are of one PC, once each: a
  sentence takes about five times as long to say as it lasts, nearly all of
  it the model writing tokens.

  On the way: the starts that a built-in voice reports fit the sound when
  the file is 16 kHz. Into the 22 kHz file that comes if nothing is said they
  were late by a third (the sound at 0.74 of the reported time, near
  16000/22050), and the first profiles were wrong. At 16 kHz, where the voice
  pauses after a comma, the sound comes back 0.04 s after the reported start
  of the next word (17 pauses, 0.05 s spread). And while the model spoke, the
  training stood back each of the twelve times and went on afterwards, which
  is this program's rule, here between two real commands.

  The NumPy codec was checked first (`check-codec.py`): the 10 s of the
  profile that comes with the model's library, turned into sound, measure
  word by word as that profile says of the recording (how loud, how bright
  and how high go with it at 0.96, 0.98 and 0.95 over its 26 words), and
  encoded again give 93 % of the codes of the first book and 86 % of the
  second (0.1 % by chance). Of 18 mistakes planted in that codec one at a
  time, the check noticed 17; the other changes nothing (evening out what
  is compared does not change which entry of a book is nearest). The codec
  in the program was then held against the NumPy one, as said above.
- **Tried with the real model, on made-up profiles** (2026-12-24):
  OuteTTS-1.0-0.6B (Q4_0) and llama.cpp b13604, on the twelve profiles that
  `scripts/made-up-profiles.py` writes. Their sound codes are random numbers:
  nobody's voice. On the desktop this was built on, with two threads, once:
  - the model has every mark the lines use: all 1,025 codes of both books, the
    levels 0 to 100, and times up to 10.00 s. A word that takes longer is
    refused, and said to be that;
  - given the start of a line, the model goes on in the layout that `voice`
    writes: the features of the whole, then word after word with its time, its
    features and its codes;
  - the lines came to 189 tokens for a second of speech (5,202 for 27.5 s;
    the words are as short as spoken ones), the longest of the twelve to 589.
    A five-second recording is then a line of roughly 950;
  - the engine trains the model: a step on these lines took 21 s, and llama.cpp
    loads the adapter that comes of it.

  Whether a voice is learned, random codes cannot show: the real voice above
  does.
- The text rules were compared with the library's own, run in Python, on
  100,000 made-up texts: none differed. Left out: mending text that was read
  in the wrong character set, and most of the evening out of letters that mean
  the same (a letter followed by a loose accent is not joined into one).

Not within reach on a CPU with what there is: recognising speech (models of the
Whisper kind have a part that listens, which this engine cannot train, and
need hours of sound), and making pictures (a different kind of training).

### 6. Run a workload for real

    mediatoros run --duration 20 --irate 0.6 --brate 0.4 --policy all
    mediatoros run --trace examples/trace.json --llama llama.dll --gguf model.gguf --device Vulkan0

Sends requests through a model with the scheduler from section 3, on the CPU
and, with `--device`, one GPU at the same time. Each device runs one step at a
time, so a chat request gets in between two steps of background work. It
measures step times first unless `--costs` has them, and prints what happened
next to what the simulator expected. With `--json` it also says when each request
came, got its first token and was done.

One such run, measured on the same desktop with the reference model on its CPU
(10 interactive and 8 background requests):

| Policy | | TTFT p50 | TTFT p95 | Background done (mean) |
|---|---|---|---|---|
| fifo | real | 13.4 s | 16.7 s | 10.3 s |
| | simulated | 9.5 s | 11.4 s | 7.5 s |
| priority | real | 1.8 s | 4.1 s | 15.4 s |
| | simulated | 1.6 s | 2.9 s | 11.9 s |
| slack | real | 2.0 s | 3.9 s | 15.6 s |
| | simulated | 1.6 s | 2.9 s | 11.9 s |

The simulator has the order of the policies right and is too optimistic: here
the real times were 14% to 46% longer. An earlier run the same day gave 13% to
40%. With one device there is nothing for `slack` to spread, so it does what
`priority` does.

And one with the real model, Qwen3 0.6B on the CPU and the integrated GPU
together, given more work than they can keep up with (8 interactive and 6
background requests in 12 seconds):

| Policy | | TTFT p50 | TTFT p95 | Background done (mean) |
|---|---|---|---|---|
| fifo | real | 47.4 s | 89.3 s | 43.8 s |
| | simulated | 51.4 s | 77.1 s | 42.4 s |
| priority | real | 20.4 s | 46.9 s | 90.7 s |
| | simulated | 12.7 s | 35.3 s | 77.6 s |
| slack | real | 18.6 s | 46.4 s | 95.4 s |
| | simulated | 12.3 s | 33.6 s | 78.5 s |

Chat again starts much sooner with `priority` and `slack`, and later than the
simulator says. This is a single run.

### 7. Serve agents

    mediatoros serve --host --agent assistant --policy examples/policy.json --audit audit.jsonl \
        --llama libllama.so --gguf model.gguf --approvals ~/mediatoros-approvals

Speaks JSON-RPC 2.0 on stdin/stdout, one request per line, with
`initialize`, `tools/list` and `tools/call`. Four tools exist: `caps.list`,
`plan.place`, `fs.read_text` and `infer.generate`. Without a model file,
`infer.generate` uses the reference model, which only knows token ids.

Every tool needs a capability, and the policy file says which agent holds
which capability on which path. No grant means no access. The most specific
grant wins; between equally specific grants the strictest wins. A grant can
be `allow`, `deny` or `ask`. Every decision is written to the audit log as
one JSON line. A call whose line cannot be written, as on a full disk, is not
answered, and no call after it is: the daemon says why on stderr and ends
with 1. On Linux and macOS a new log is made readable for its owner alone,
since it names every path that was asked for. On Windows, paths in a policy start with a drive letter: see
`examples/policy-windows.json`.

A policy file is read strictly, and the daemon does not start with a bad one.
A grant has a `capability`, an `effect` and optionally a `scope`; leaving
`scope` out means any path. Unknown, misspelled or repeated keys are errors,
and so are a scope that is not an absolute path and any wildcard other than
`*` and `name.*`.

    -> {"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"fs.read_text",
        "arguments":{"path":"/tmp/mediatoros-demo/../../etc/passwd"}}}
    <- {"jsonrpc":"2.0","id":3,"error":{"code":-32001,
        "message":"permission denied: fs.read on /etc/passwd"}}

The agent's name comes from whoever starts the daemon, never from the
client. File paths are checked as written and again after resolving symlinks.
A folder or file named in a `deny` or `ask` grant is also recognised under any
other name it has: in a folder that ignores case, or mounted in a second
place. Not covered: a hard link in an allowed folder to a file in a denied one
can be read, because the file really has a name in the allowed folder. Only a
`deny` on the file itself covers all its names. Making such a link needs
write access there, which no tool gives.

**Approvals.** A call marked `ask` waits for a person if the daemon was
started with `--approvals DIR`, and is refused otherwise:

    mediatoros approvals DIR --watch       # shows each request and asks
    mediatoros approvals DIR               # or list them, then:
    mediatoros approve DIR NUMBER
    mediatoros deny DIR NUMBER

An answer counts for one call with exactly the arguments shown. Without an
answer within `--approval-timeout` seconds (120) the call is refused. The
agent's text is shown with everything but plain ASCII written out as
`\u{...}`, so it cannot hide anything. Whoever can write to the folder can
approve, so a program running as the same user could too; if other users can,
the daemon does not start.

**Sandbox.** Once it has opened everything it needs, the daemon has the
operating system hold it to what its policy can ever allow, and prints what
that covers:

| | Linux 5.13+ | Windows | macOS |
|---|---|---|---|
| reads only the policy's `allow` and `ask` paths | yes (1) | no | no |
| changes no files | yes (1) | yes (2) | no |
| starts no programs | yes | yes (3) | no |
| uses no network | yes | no | no |

(1) If a model runtime has started threads of its own before that, kernels
without Landlock version 8 cannot limit those; the daemon then says so.
(2) Except the few places Windows keeps for sandboxed programs.
(3) Itself. It could still ask a Windows service to start one; that has not
been tried.

A `deny` inside an allowed folder is not passed on to the system, so there
only the daemon's own check stands. Landlock cannot open up a Windows drive
under WSL, so with the sandbox on nothing there can be read; the daemon says
so when it starts.

`--sandbox require` refuses to start unless all four hold, `--sandbox off`
skips it.

### 8. A model that makes video (a first command, with another program's help)

The training engine knows Wan, the video model of Alibaba (Apache-2.0), and
on 2026-12-25 it trained a first adapter for the real Wan 2.1 T2V 1.3B on a
desktop processor, with no graphics card in the work. The training is a
command, `mediatoros finetune --wan`. What is not here yet is done by
[stable-diffusion.cpp](https://github.com/leejet/stable-diffusion.cpp) (a
download of your own, as the model's three files are): coding pictures,
reading the text, and making a picture at the end. Its `sd-cli` runs the
scripts in `scripts/video/`:

```
python scripts/video/draw-discs.py pictures
sd-cli -M dgl --script scripts/video/prepare-sdcpp.dgl --dgl-arg vae_path=wan_2.1_vae.safetensors
    --dgl-arg text_path=umt5-xxl-encoder-Q8_0.gguf --dgl-arg pictures=pictures --dgl-arg 'captions=["mediatoros"]'
    --tensor clips clips.npy --tensor text text.npy
mediatoros finetune --wan wan2.1_t2v_1.3B_fp16.safetensors --clips clips.npy --texts text.npy --out discs.safetensors
    --steps 200 --held 1 --threads 10
sd-cli -M dgl --script scripts/video/picture-sdcpp.dgl --dgl-arg model_path=wan2.1_t2v_1.3B_fp16.safetensors
    --dgl-arg text_path=umt5-xxl-encoder-Q8_0.gguf --dgl-arg vae_path=wan_2.1_vae.safetensors
    --dgl-arg prompt=mediatoros --dgl-arg output_path=with.png
    --dgl-arg with_adapter=true --dgl-arg adapter_path=discs.safetensors
```

The first line draws nine pictures of 416 by 240: a red disc on a yellow
ground, somewhere else and of another size each time. The second has the
library code them as the model takes them, and read the one text they all
go by, a made-up word. The third trains. It reads from `clips.npy` what size
the pictures are to the model (a picture of 416 by 240 is one frame of 30
rows and 52 columns there) and from `text.npy` whether there is one text
for all or one for each; with `--held 1` eight pictures are learned from
and the ninth is held back to measure with.

The runs of 2026-12-25 by day, measured below, were made before the command
was there, with `wan_time learn`: a tool among the tests that does the same
training through the same engine and is told every size by hand. The check
of the command holds what the command writes against what that tool writes,
byte for byte.

Measured on the desktop above (ten of its threads, by day), all 30 blocks
with an adapter of rank 32, which is 43.7 million numbers that learn:

| | |
|---|---|
| A step | 11 to 12 s |
| 200 steps, with the measuring before and after | 40 min 39 s |
| Loss on the picture held back, from noise alone | 0.769 before, 0.184 after |
| The same where the picture shows through the noise | 0.0510 before, 0.0293 after |
| The adapter | 175 MB, 600 tensors, all of them applied by stable-diffusion.cpp |

"From noise alone" is the one that tells: with nothing to see, all the model
has to go by is the text, and the picture it was asked about is one it never
learned from. And the picture the library makes for the word, from the same
noise, is an ornamental drawing in blue and gold without the adapter and a
red disc on a yellow ground with it. The library took 335 to 365 s for such
a picture (20 steps with guidance; 416 by 240) on ten threads, and 25 to 26
minutes for a clip of 17 frames of that size, which is one second.

One other text was tried with the adapter on, a fox walking through snow:
it still gave a fox in snow, and no disc. How much the adapter changed that
picture was not measured.

What this first run was not: single frames and no clip (clips came that
evening, below), a made-up word for a text and no sentence, and pictures
that are as easy as pictures get. A step of training takes 42 to
44 s here for a picture of 832 by 480, and 64 s for a clip of 17 frames of
416 by 240 (measured, without learning anything from it), so training on
larger pictures and on clips is a matter of hours on such a PC: slow, and
possible.

**A text for each picture.** The pictures need not all go by one text.
`prepare-sdcpp.dgl` takes a list of texts, one for each picture in the order
of the pictures' names, and `finetune --wan` sees from the file it writes
that there is a text for each (as many texts as pictures, of 512 rows each,
which is what the library writes for every text): each picture is then
learned with its own text, and a picture held back is measured with its
own.

```
python scripts/video/draw-discs.py pictures two-kinds
sd-cli -M dgl --script scripts/video/prepare-sdcpp.dgl --dgl-arg vae_path=wan_2.1_vae.safetensors
    --dgl-arg text_path=umt5-xxl-encoder-Q8_0.gguf --dgl-arg pictures=pictures
    --dgl-arg "captions=$(cat pictures.captions.txt)" --tensor clips clips.npy --tensor text text.npy
mediatoros finetune --wan wan2.1_t2v_1.3B_fp16.safetensors --clips clips.npy --texts text.npy --out two.safetensors
    --steps 300 --held 4 --threads 10
```

`two-kinds` draws the nine discs again and, between them, nine blue squares
on a pale ground, and writes the list of texts: one made-up word for the
discs and another for the squares. The last disc and the last square are
held back, and each is there twice: once with its own word and once with
the other's. With more than one picture held back the training prints the
loss of each, so the run tells for both words how well each has come to mean its
own kind of picture, and how badly the other kind.

Run on the same desktop on 2026-12-25 (ten threads; 16 pictures learned
from, 300 steps at 10.5 to 11.3 s each, 58 min 27 s with the measuring
before and after), the loss from noise alone on the four held back:

| Held back | before | after |
|---|---|---|
| the disc, under the discs' word | 0.769 | 0.193 |
| the square, under the squares' word | 0.438 | 0.306 |
| the disc, under the squares' word | 0.735 | 1.242 |
| the square, under the discs' word | 0.381 | 0.915 |

Each kind got better under its own word and worse under the other's: the
adapter has learned which word means which. It has not learned to draw
them. Asked for the discs' word, the library made a plain yellow picture,
the discs' ground with no disc on it; asked for the squares' word, a
blurred blue patch on a lighter blue, where without the adapter that word
gave a green plant. Each kind's colour is there and its shape is not. The
adapter of one word above drew its disc after 200 steps on eight pictures;
this one had 150 steps for each kind, and where the picture shows through
the noise its loss on the disc had come from 0.051 only to 0.046, against
0.029 there. More steps were the likely remedy, and they came the same
evening, once a run could go on from a written adapter (below).

Two things this run taught the tools. The library counts a tensor's sides
from the last, and texts joined on the wrong side make a file with as many
numbers as it should have and nothing in the right place: the training
now reads what a NumPy file says of its sides and refuses one that does not
end as it is read. And the library wants its text reader's 6 GB in memory
at once, which a PC with a browser open may not have: with
`--dgl-arg text_params=disk` the two scripts that load it have it read
from the file as it goes, and the texts come out the same to the last bit.

**Going on from an adapter.** Beside the adapter, as `ADAPTER.optimizer`,
the training writes what its optimizer remembers: a file of twice the
adapter's size that no other program reads. With `--from ADAPTER` a later run takes
both up again, the numbers and the optimizer where it stood, and the chance
where it stood as well, so that two runs of 300 steps learn what one run of
600 does. In the test, sixteen steps and sixteen more write the same
adapter, byte for byte, as thirty-two in one run. What the optimizer
remembered is marked with the adapter it belongs to and is refused beside
any other; where that file is not there, as with an adapter that another
program trained, the optimizer begins anew and the command says so; such
a run would draw the very clips, times and noises its first steps drew, and
`--seed N` gives it another chance than the 1 every run takes otherwise.

```sh
mediatoros finetune --wan wan2.1_t2v_1.3B_fp16.safetensors --clips clips.npy --texts text.npy --out two-more.safetensors \
    --steps 300 --held 4 --threads 10 --from two.safetensors
```

Both ways of going on were run on the real model that evening. The
two-word adapter above was written before there was an optimizer's file,
so its 300 more steps began with an optimizer anew and with `--seed 2`; the
clip adapter below went on with what its optimizer remembered, for ten
steps. Both times the loss on what was held back, measured before the
first new step, was to the fourth digit what the run before had measured
after its last (0.0917 and 0.6641; 0.0355 and 0.2778).

**The two words, 300 steps more** (56 min 55 s at 10.4 s a step; the loss
from noise alone on the four held back):

| Held back | untrained | after 300 steps | after 600 |
|---|---|---|---|
| the disc, under the discs' word | 0.769 | 0.193 | 0.127 |
| the square, under the squares' word | 0.438 | 0.306 | 0.149 |
| the disc, under the squares' word | 0.735 | 1.242 | 0.918 |
| the square, under the discs' word | 0.381 | 0.915 | 0.839 |

Each kind got better again under its own word and stayed five to seven
times worse under the other's. And the pictures have their shapes now. For the discs'
word the library draws a red disc on a yellow ground. For the squares'
word it draws a blue block with straight edges and corners on a pale
ground, which is not the flat square of the training pictures: the block
is drawn as if seen at an angle, one face lighter than the other. Where
the picture shows through the noise the disc's loss came to 0.013, from
0.046 at 300 steps and under the one-word adapter's 0.029. That is one
picture of each word from one noise, 346 and 360 s each.

**What the command does and does not.** `finetune --wan MODEL --clips FILE
--texts FILE --out ADAPTER` takes `--steps` (200), `--held` (none), `--rate`
(0.0002), `--rank` (32), `--blocks` (all), `--threads` (one for every two
the system shows), `--seed` (1) and `--from`. Like the fine-tuning of a
text model it works while nobody is waiting for a model and stops while
somebody is. It writes over nothing: an adapter, or what an optimizer
remembers, that is there under the name is a reason to stop before any
work. The adapter is written every fifty steps and at the end, whole or not
at all, so a run that fails or is stopped after hours leaves the adapter of
its last fiftieth step, says so, and `--from` goes on from it. What it
refuses, before a step is taken: a file of clips that does not say how it
is laid out (plain numbers, or NumPy's with all in one row), clips with
another count of numbers to a place than the model's picture coder gives,
rows or columns that are not in twos, as many texts as are neither one nor
one for each clip, a text of more than 512 rows, and for `--from` anything
that is not an adapter of this rank for these blocks. It does not code
pictures, read texts or make a clip: those are still the library's.

**Clips of several frames.** A clip is trained on as a picture is; only the
preparing differs. `prepare-clips-sdcpp.dgl` takes a list of folders, each
one clip, its pictures the frames in the order of their names, and has the
library code them. Wan's picture coder makes one frame of its own out of
the first and one out of every four after it, so 17 frames of 208 by 128
come out as 5 of 16 rows and 26 columns: 520 places to the model, hardly
more than one picture of 416 by 240.

```
python scripts/video/draw-discs.py clips moving
sd-cli -M dgl --script scripts/video/prepare-clips-sdcpp.dgl --dgl-arg vae_path=wan_2.1_vae.safetensors
    --dgl-arg text_path=umt5-xxl-encoder-Q8_0.gguf --dgl-arg "clips=$(cat clips.clips.txt)"
    --dgl-arg 'captions=["mediatoros"]' --tensor clips clips.npy --tensor text text.npy
mediatoros finetune --wan wan2.1_t2v_1.3B_fp16.safetensors --clips clips.npy --texts text.npy --out moving.safetensors
    --steps 200 --held 1 --threads 10
sd-cli -M dgl --script scripts/video/picture-sdcpp.dgl --dgl-arg model_path=wan2.1_t2v_1.3B_fp16.safetensors
    --dgl-arg text_path=umt5-xxl-encoder-Q8_0.gguf --dgl-arg vae_path=wan_2.1_vae.safetensors
    --dgl-arg prompt=mediatoros --dgl-arg clip=true --dgl-arg frames=17 --dgl-arg width=208 --dgl-arg height=128
    --dgl-arg output_path=with.avi --dgl-arg with_adapter=true --dgl-arg adapter_path=moving.safetensors
```

`moving` draws nine clips: the red disc crossing the yellow ground from left
to right at a steady pace, at another height and size and over another
stretch each time. Eight are learned from and the ninth is held back.

This was the first run of the command on a real model, on the same desktop
on the evening of 2026-12-25 (ten threads):

| | |
|---|---|
| Coding the nine clips and reading the text, by the library on two threads | 8 min 32 s; 43 to 62 s a clip |
| A step | 14.5 to 14.9 s |
| 200 steps, with the measuring before and after | 50 min 37 s |
| Loss on the clip held back, from noise alone | 2.365 before, 0.278 after |
| The same where the clip shows through the noise | 0.284 before, 0.036 after |
| The adapter | 175 MB, 600 tensors, all of them applied by stable-diffusion.cpp; what the optimizer remembers, 350 MB |
| The library's clip of 17 frames for the word (20 steps with guidance) | 447 s with the adapter, 441 s without |

In the clip the library then made for the word, from the same noise both
times, a red round shape crosses a yellow ground from left to right: in
every one of the 17 frames there is one red patch of 2,800 to 2,930 dots
(a disc 30 dots in radius has 2,830), its middle goes from column 76 to
column 135 by 3 to 5 columns a frame, and it stays in rows 76 and 77.
Without the adapter the same word gives blurred patches of green, blue and
black, with red here and there in eleven of the frames and no path to it.
So the adapter carries the movement as well as the look, into a clip it was
never shown.

What it is not. The shape is no clean disc: it is a little lumpy and has a
small red dot above it in every frame, which no training clip has; the
model seems to make a fruit with a stalk of it. It crosses 59 columns
where the training clips cross 79 to 141, and is as large as the largest
of their discs, which are 18 to 29 dots in radius. And it is one made-up word for
drawn clips that are as easy as clips get, one second of 208 by 128:
nothing here says how the engine does on filmed clips, on longer ones, or
with sentences for texts.

**A real style, from real pictures** (2026-12-31). Until here every picture
was drawn by a script. This time they were prints: "Flowers of a Hundred
Worlds" by Kamisaka Sekka (1866 to 1942), given into the public domain by the
Cleveland Museum of Art. Twenty of the sixty to learn from and four held back,
416 by 240, each with a text that begins with a made-up name for the style and
then says what is to be seen; 600 steps on the 1.3B model.

| Loss on the four prints held back | before | after 50 steps | after 600 |
|---|---|---|---|
| from noise alone | 0.147 | 0.117 | 0.093 |
| where they show through the noise | 0.141 | 0.129 | 0.128 |

Then eight subjects that are in none of the prints were made twice from the
same noise: by the model with the adapter, told only the style's made-up name,
and by the model as it is, told the style in words ("Japanese colour woodblock
print by Kamisaka Sekka, 1909, Rinpa school, flat areas of soft colour ...").
Two readers, both language models that were not told what differed, said for
each pair which is nearer to the prints held back. The mark was set before a
print was downloaded: seven of eight by both. **It was missed: both chose the
adapter in five of eight.** Both chose it for a train, a cat, a lighthouse and
a balloon and neither for a bicycle and a tram, which stayed nearly
photographs; on a teapot and a fox they differed. What was asked for is
to be seen in seven of the adapter's eight pictures and in six or seven of the
others. In a clip of the fox the look
holds for all 17 frames, while the picture gets a fifth darker and a fine grid
of dots comes up after the first frame. So a style is learned here from twenty
pictures, and is not yet carried to every subject. Whether more steps, more
kinds of subject or clips to learn from mend that was not tried.

A step took 13.1 s with sixteen threads on the eight large cores of a
processor that has four small ones besides (i7-12700T), and 35 to 38 s with
ten or twelve threads spread over both kinds: where a processor has two kinds
of core, keep the training to the large ones.

**The 5B of Wan 2.2** (2026-12-31). The same engine and the same command take
`wan2.2_ti2v_5B_fp16.safetensors`, 5.0 thousand million numbers, as they are:
nothing in the engine was changed for it. Its picture coder is another one
(`wan2.2_vae.safetensors`), which makes 48 numbers out of 16 by 16 dots, so
the sides of a picture go in thirty-twos and a picture has a quarter of the
places. The scripts want to be told:

```
sd-cli -M dgl --script scripts/video/prepare-sdcpp.dgl --dgl-arg family=wan2_2_ti2v
    --dgl-arg vae_path=wan2.2_vae.safetensors ... --tensor clips clips.npy --tensor text text.npy
mediatoros finetune --wan wan2.2_ti2v_5B_fp16.safetensors --clips clips.npy --texts text.npy --out discs.safetensors
sd-cli -M dgl --script scripts/video/picture-sdcpp.dgl --dgl-arg family=wan2_2_ti2v --dgl-arg flow_shift=5.0
    --dgl-arg cfg_scale=5.0 --dgl-arg fps=24 --dgl-arg model_params=disk --dgl-arg width=832 --dgl-arg height=480 ...
```

Shown the same noise and the same text, the engine and the library answer 0.02
to 0.10 percent apart for a picture and 0.22 for a small clip. In that clip
the library's own two ways of working are 0.22 apart as well, and with its
16-bit attention off it is 0.13 from the engine. An adapter the engine wrote
is taken whole (600 of 600 parts) and answers 0.02 percent apart.

Its first lesson was the drawn disc again, the first example of this section,
with pictures of 448 by 256 (`draw-discs.py pictures 448x256`): eight to learn
from, one held back, one made-up word. Sixteen threads on the eight large
cores:

| | |
|---|---|
| A step | 19.3 to 19.8 s |
| 200 steps, with the measuring before and after | 67 min 39 s |
| Loss on the picture held back, from noise alone | 1.218 before, 0.123 after |
| The same where the picture shows through the noise | 0.096 before, 0.022 after |
| The adapter | 323 MB, 80.6 million numbers, all 600 parts taken by the library; what the optimizer remembers, 645 MB |

For the word the library then draws a clean red disc on a yellow ground, where
the plain model draws a hand on a wicker lid from the same noise. A picture of
that size took it 9 minutes on eight threads.

**With the fast add-on.** FastWan is a version of the 5B made to need three
looks in place of twenty times two; it is also to be had as an adapter of 0.66
GB for the plain model (`fast=true fast_path=FILE cfg_scale=1.0`; all 1,099
parts are taken). One fox in snow, on eight threads of the desktop above,
about 10 GB of memory:

| | without | with |
|---|---|---|
| A picture of 832 by 480 | 20 min 45 s, sharp | 4 min 22 s, soft, with a fine grain |
| A clip of 448 by 256, 17 frames | 21 min 30 s (12 steps): no fox | 9 min 10 s: coloured noise |
| A clip of 832 by 480, 9 frames | not made | 16 min 15 s: a fox |

The 9 frames show a fox that hardly moves. A clip of 17 frames at that size
was begun and stopped: turning it back into pictures held 21.7 GB, more than
this PC has beside its other programs.

So **the 5B wants its size**: at 448 by 256 a picture still comes out and a
clip does not, with the add-on or without. That is one clip of each kind. With
the add-on more than half of a clip's time goes into turning the numbers back
into pictures.

What is not here for the 5B: starting a clip from a picture, for which it
gives every place a time of its own and the engine gives one to the whole
clip. And the times it learns at are drawn as for the small model (shift 3);
its makers use 5 when it makes a clip, and which is better to learn with was
not measured.

## Benchmarks

[docs/benchmarks.md](docs/benchmarks.md) has the numbers, how they were measured and
the script that measures them, `scripts/bench.sh`. In short, on one desktop with one
0.6B model on its CPU:

| | |
|---|---|
| Reading and writing, beside `llama-bench` | as fast: 547 and 542, 45 and 46 tokens per second |
| A question's wait for its first token while a long job runs | 0.30 s; first come, first served 14.7 s |
| Until everything is done in those two cases | 21.1 s and 21.2 s |
| One training step on up to 256 tokens | 1.9 s; left to the library that was used before, 16.2 s |
| Memory in use while training | 1.05 GB; with that library 2.5 GB |

## Tests

`ctest` and `zig build test` run the same 35 tests. On Linux `zig build test`
adds one: the daemon with an audit log that is full (`/dev/full`).

- unit tests for each module, including placement and scheduling checked
  against numbers worked out by hand;
- scheduler invariants over every profile, policy and several seeds: every
  request completes, results are deterministic, and nothing finishes sooner
  than it would alone on an idle machine;
- the executor with a backend that records every step: each request gets
  exactly the tokens it would get alone, however it was interrupted, and
  nothing stays loaded or open;
- fine-tuning with a made-up model that notes what it is shown: nothing kept
  aside is trained on, and only what got better is kept;
- numbers too small to count (below 1.2e-38, over which a processor of
  Intel's or AMD's takes a hundred times as long): nothing while the engine
  works, on each of its threads, and the caller's thread as it was after;
- the training engine: its sums against plainly written ones, for every kind of
  processor code and every way weights are stored; its slopes against the loss
  measured a little to each side; the whole model against a second one written
  the long way; and a small real model trained through the command;
- weights in the safetensors format: written and read back with each kind of
  number, and files that are not what they say (a list that is cut off, parts
  that overlap or leave gaps, a name twice) refused;
- a model that makes video: a small made-up one against the same arithmetic
  written the long way in double precision, on clips of several shapes and
  with 32 and 16 bits to a number; its slopes against the loss measured a
  little to each side; a clip that is learned; the adapter's file; a model
  with a part missing, added or misshapen, refused; and the program that
  times a step on a made-up model of a real one's sizes, on a small one,
  with the training from prepared clips that it also does: what is learned
  from a clip shows on the same clip held back, nothing is learned from a
  clip held back, the clips held back are the last in the file, and files
  that are not what they should be are refused; the loss on a clip held
  back is worked out a second time by the test; with a text for each clip,
  a clip is learned and measured with its own text and no other (held back
  with its own text it gets better, with another clip's text worse), the
  words of `learn` land where they belong, a file that says it is laid
  out another way than it is read is refused, though it has as many numbers
  as it should, and a run that goes on from a written adapter comes to the
  same file as one run of all the steps. The engine's own test has the
  same to the last bit of every number, an adapter alone taken up with an
  optimizer that begins anew, and what is refused: an adapter of another
  rank or for other blocks, one with a tensor missing, misshapen or holding
  no numbers, and what an optimizer remembered of another adapter, or of
  this one before a single number of it changed.
  And the command, `finetune --wan`, on the small model: what it writes is
  held byte for byte against what the tool writes that is told every size
  by hand, for clips, single pictures, a text for each, other options and
  another seed, and twelve steps with six more against eighteen in one run;
  every file and option it has to refuse is refused before anything is
  written; nothing is written over; it gives way while a model is in use;
  and a run that fails after its fiftieth step keeps its adapter, says so,
  and is gone on from.
  Not among the tests, because it wants a real model of 2.8 GB, its text
  reader of 6 GB and another program: `scripts/video/against-sdcpp.py`
  shows the engine and stable-diffusion.cpp the same clip of noise with the
  same text and compares what the two answer, and with `--adapter-steps 3`
  it has the engine learn a little, write its adapter, and that library read
  it. Run on 2026-12-25 on Wan 2.1 T2V 1.3B: 0.02 to 0.12 percent of the
  answer's size apart as the library comes, 0.05 with the library's 16-bit
  arithmetic taken out where it can be, and 0.03 with the adapter on both
  (`--family wan2_2_ti2v` does the same with the 5B of Wan 2.2, run on 2026-12-31);
  it stops when the engine is given the other form of one curve on purpose;
- questions and answers: what is not understood is refused, only answers are
  learned, and text that looks like part of the chat format is not taken for it;
- pictures: the layer that sorts, against sums worked out the long way; rows
  where tokens go, against llama.cpp on seven small models; a stand-in for the
  picture library whose every row says which byte of the toy picture it came
  from; and the commands `sort`, `tell` and `finetune --eyes`;
- a voice: the text rules against what the speech model's library makes of the
  same texts, a line to train on compared letter for letter, every kind of
  broken profile refused, and a small real model trained on such lines;
- the sound codec: a weights file as PyTorch writes one, read, and refused
  in each way it can be broken (with one byte changed, in 6,229 places, it is
  read or refused, and never stops the program); the codec's tokens and its
  sound against a second writing of it in NumPy, on a small made-up codec,
  whole and in pieces; sound files of every kind, another rate, loudness and
  the three measurements of a word, against NumPy's;
- files that are someone else's: a weights file whose layers ask for more
  than any codec has, one whose settings hold themselves, and a sound file
  with numbers that are no sound, each refused or read without harm;
- outputs: `sort`, `finetune`, `voice` and `speak` leave what is there as it
  was, and what has the name they would write under first, also where it
  cannot be opened (`tests/test_tools.c` has a file that may not be read and
  a link that leads nowhere, on the systems that have them); a `voice` or a
  `speak` that fails at its second recording or line leaves nothing, and
  goes through once that is mended;
- recordings and speaking: the time of each word read, and refused where it
  does not fit; a profile cut out of tokens, against ranges worked out by
  hand; one sound at two volumes, which has to give the same tokens; and
  `speak` with a stand-in for the model that writes the tokens it is told to;
- background work that stops while a model is in use, goes on after, and does
  not outlive the program that started it;
- approvals answered from another thread and another process;
- a sandboxed process that tries what it should no longer be able to do;
- a mutation fuzzer over the JSON parser, the RPC entry point and the config
  loaders (80,000 inputs);
- command lines that are not understood, which have to be refused;
- end-to-end runs of the daemon, of `mediatoros run` and of `mediatoros finetune`.

They pass on Windows with both compilers and on Linux under WSL. The checks of
the command need CMake, which the WSL used here lacks, so they are run against
the Linux build from Windows: `scripts/wsl/checks.sh` builds under WSL, lets
CMake on Windows run a check, and starts the Linux program for it through a
small relay. That way `speak`, `voice`, `pictures`, `finetune` and `run`
passed on 2026-12-24. The checks `args` and `daemon` cannot be run that way
(one looks for a path in what the program says, the other chooses its policy
by the system CMake runs on); they passed on Linux on 2026-12-23, started one
command at a time.
They pass under UBSan; the executor, the approvals, the llama.cpp backend and
the training engine also pass under ThreadSanitizer.
AddressSanitizer does not work on the Windows PC used here. On a Mac (arm64)
the session that reviewed pictures and a voice ran it on 2026-12-24, on the
code as it was before the repairs its review led to, and reported: `zig build
test` 78 of 78 steps, plain and with ReleaseSafe; CMake in Release, under ASan
and UBSan, and with unsigned `char`, 31 of 31 each; and 66,000 changed or cut
files through the readers under ASan, UBSan and LeakSanitizer, with no report.
That was the first run of the sound codec on ARM, and of the checks
`pictures`, `voice` and `speak` on a Mac.

To check the tests themselves, deliberate bugs are planted one at a time. Of
those tried so far, every one that changes what the program does was caught,
some only after a test was added for it. For pictures and a voice that was 116
(20 in the layer that sorts, 5 in the rows the engine takes, 78 in the rest,
13 in what the real models led to repair), of which five were caught only
after a test was added. For choosing a token with chance it was 33: one
changes nothing (a score of exactly 0 is the same multiplied or divided), one
was caught only after a test was added, the rest at once. For the sound
codec, recordings and speaking it was 84: 74 were caught at once and 9 only
after a test was added. The last led to simpler code instead: each piece of a
long text had draws of its own, which nothing could show, and it now has the
one seed. In the repairs that a review of this led to (limits on what a
weights file may ask for, outputs that leave other files alone, sound files
with numbers that are no sound) it was 13, all caught at once. In the two
repairs that a second read led to (what counts as a file that is there, and
a failed run taking back what it wrote, a file that opens and cannot be
read) it was 31: 30 caught at once, four
of them on Linux, where the mistake shows. The one not caught takes the size
check of a codec's layer away, which only a weights file with a layer of
more than a million numbers reaches: no test has one.
For weights in the safetensors format it was 26: 23 caught, and three that
change nothing a file can show. For the model that makes video it was 95,
all caught: three of them (the small number under the roots, which only
tells where a model's numbers are small) after a test was added for it and
the engine got one place for each root. For numbers too small to count it
was 7, all caught. For the training from prepared clips it was 22, all
caught, three of them only after its test was given a bright clip and a
dark one in place of two that were alike. For a text of its own for each
clip, and the loss of each clip held back, it was 26: 25 caught, one of
them only after the test worked that loss out a second time by itself. The
one not caught only swaps the words of a line the tool prints while it
works, which no test reads. For the layout a file says it has it was 10,
all caught. For going on from a written adapter it was 45: 43 caught, five
of them only after the tests were extended; of the two not caught, one
differs only where the system will not say whether a file is there, and
the other is the number of the step in a line the tool prints. For the
command that trains a video model it was 50: 49 caught, three of them only
after its check was extended (a rate with something written after the
number, one text of as many rows as there are pictures, and which of two
things wrong is said first); the one not caught changes a word in a line
that is printed when there is a single clip, and nothing else.
`zig build test -Donly=voice,cli-voice` runs only the tests named,
which makes this quick.

## Layout

    include/mediatoros/   public headers: json, caps, plan, cost, sched, exec, backend, tune, train, sort, tools, approve
    src/             implementation and the `mediatoros` command
    tests/           test programs
    profiles/        the synthetic machines as JSON
    examples/        permission policies for Linux/macOS and Windows, a workload trace, and texts and pairs to train on
    THIRD-PARTY.md   the projects that parts of this were written from, with their notices and licences

## Next

1. Video. Adapters for a real Wan were trained here on a processor alone,
   from pictures and from clips, with a command, and show in what the model
   makes (section 8), on drawn pictures, on twenty real prints with a text each,
   and with the 5B of Wan 2.2. Next: a style that carries to every subject;
   filmed clips; and the picture coder's way in and the text reader here, so that training
   needs no other program and the command can take a folder of pictures or clips itself.
2. Fine-tuning that forgets less, can continue after a stop, knows more kinds of
   model than Qwen3, and runs on a GPU that can finish a step in time.
3. Run and fine-tune a real model on Linux, with the sandbox on for the daemon,
   and on a discrete GPU.
4. Training a small model from scratch.
5. Photographs for the picture sorter. For the voice: a person's, which needs
   someone to record, and someone to hear what comes out.
6. An NPU backend, which needs a machine with an NPU.
7. Reading and network limits for the daemon on Windows (an AppContainer,
   which means starting a second process), and a sandbox on macOS.
