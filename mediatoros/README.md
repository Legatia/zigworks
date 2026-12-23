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
(Zig, and Visual Studio 2022). On a Mac (arm64) its tests passed on 2026-12-23,
as it was before the training engine; the engine has not run there, and neither
has a real model.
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
| Agent tools, permissions, audit, JSON-RPC daemon | done, tested and fuzzed |
| Approvals by a person | done, from the command line |
| Sandboxing the daemon | Linux: files, programs, network. Windows: writing and programs only. macOS: nothing |
| NPU backends, own kernel policies (sched_ext), own image | not started |

## Build

With Zig 0.17.1, which brings its own C compiler:

    zig build                    # zig-out/bin/mediatoros
    zig build test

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

`ctest` and `zig build test` run the same 21 tests. On Linux `zig build test`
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
- the training engine: its sums against plainly written ones, for every kind of
  processor code and every way weights are stored; its slopes against the loss
  measured a little to each side; the whole model against a second one written
  the long way; and a small real model trained through the command;
- questions and answers: what is not understood is refused, only answers are
  learned, and text that looks like part of the chat format is not taken for it;
- background work that stops while a model is in use, goes on after, and does
  not outlive the program that started it;
- approvals answered from another thread and another process;
- a sandboxed process that tries what it should no longer be able to do;
- a mutation fuzzer over the JSON parser, the RPC entry point and the config
  loaders (80,000 inputs);
- command lines that are not understood, which have to be refused;
- end-to-end runs of the daemon, of `mediatoros run` and of `mediatoros finetune`.

They pass on Windows with both compilers and on Linux under WSL. There the last
four were started from Windows, one command at a time, since they need CMake.
They pass under UBSan; the executor, the approvals, the llama.cpp backend and
the training engine also pass under ThreadSanitizer.
AddressSanitizer last ran on the first version of the code, on Linux; it does
not work on the Windows PC used since.

To check the tests themselves, deliberate bugs are planted one at a time. Of
those tried so far, every one that changes what the program does was caught,
some only after a test was added for it.

## Layout

    include/mediatoros/   public headers: json, caps, plan, cost, sched, exec, backend, tune, train, tools, approve
    src/             implementation and the `mediatoros` command
    tests/           test programs
    profiles/        the synthetic machines as JSON
    examples/        permission policies for Linux/macOS and Windows, a workload trace, and texts and pairs to train on

## Next

1. Fine-tuning that forgets less, can continue after a stop, knows more kinds of
   model than Qwen3, and runs on a GPU that can finish a step in time.
2. Run and fine-tune a real model on Linux, with the sandbox on for the daemon,
   and on a discrete GPU.
3. Training a small model from scratch.
4. An NPU backend, which needs a machine with an NPU.
5. Reading and network limits for the daemon on Windows (an AppContainer,
   which means starting a second process), and a sandbox on macOS.
