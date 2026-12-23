# Handoff: MediatorOS

For whoever picks this up next, person or agent. Read this first, then
`README.md` for what each command does and the simulation results.

## The goal

Run, fine-tune and train AI models on the hardware people already own, and get
the most out of it. **Model operations come first** (decided 2026-12-23). Agents
are an application layer on top, which gets better when the local model it uses
gets better. General-purpose, for all environments. The command is `mediatoros`;
the prefix `an_` in the code is from an earlier working name.

So new work goes to models before agent features. The agent tools, approvals and
sandbox that exist stay and are kept working.

Direction so far:

- Don't write a kernel. On macOS and Windows this runs as a daemon on the
  host; on hardware we control it can become a minimal Linux image.
- One portable core: describe devices by capability, never by brand; decide
  placement and scheduling in one place; give agents typed, permissioned tools.
- For running a model, wrap existing runtimes (llama.cpp, ONNX Runtime, vendor
  NPU SDKs) as backends.
- **For training, the core has an engine of its own** (decided by the owner on
  2026-12-23: "Training engine first, running engine we can use others
  first"). This lifts the earlier rule "don't write compute kernels" for
  training, and only for training. The bar it was held to: beat the library used
  until then, 16 s for a step and 2.5 GB on the desktop below, or be dropped. It
  does a step in 1.9 s with 1.05 GB.

## State

- **Windows 11 works**, built with Zig (`zig build test`) or Visual Studio
  2022 (`ctest`), 21 tests each. **Linux works**: every test program passes under
  WSL, built with Zig for musl and glibc. The four CMake checks of the command
  (`tests/*.cmake`) passed there on 2026-12-23, with CMake on Windows starting the
  Linux program through a small relay. That run found two faults no Windows run
  had shown: training ended when nobody read its output any more (`| head`), and
  `measure` complained about a missing GPU instead of the options it was given.
  The first version also passed with gcc 13 and clang 18; the current code has
  not been built with either. On Linux the log of `zig build test` shows the
  word "Killed" and a line "failed command" for `test_giveway` while every step
  succeeds: the test kills a program of its own on purpose, and that is the
  system saying so.
- **GitHub's machines** ran it first on 2026-12-23 and found three things no
  PC here had shown; the repairs are in. A Windows machine without a graphics
  chip listed the processor as one ("Microsoft Basic Render Driver"). An
  administrator's `fs.read_text` got past a file's lock, because files were
  opened the way backup programs do. And on a busy Linux the test of the pause
  gave a copy 50 ms to stop; it waits now until the copy has stopped.
- **macOS**: the Mac session of zigworks ran the tests on an arm64 Mac on
  2026-12-23, as the program was before the training engine (zigworks
  `84d4200`), also under ASan and UBSan: all passed but one line of
  `test_tools.c`, which took a Mac's disk for one that tells capitals apart and
  is repaired. **The engine has not run on a Mac or on any ARM**, and no real
  model has run there. What the Metal probe in `src/accel_macos.c` finds has
  not been looked at.
- **The probe** finds and measures GPUs on Windows, finds GPUs on Linux and
  macOS, and NPUs on Windows and Linux. The only accelerator it has met is
  one integrated GPU on Windows. Other cases are tested with made-up
  descriptions (`tests/test_caps.c`).
- **llama.cpp backend** (`src/backend_llama.c`), loaded at run time. Run for
  real on 2026-12-22 and 23 on Windows: release b13604 with Qwen3 0.6B, on the
  CPU and on the integrated GPU through Vulkan, with `generate`, `measure`,
  `run` and `serve` with approvals and the sandbox. The automatic tests use
  `tests/fake_llama.c`, a stand-in.
- **Fine-tuning** (since 2026-12-23): `mediatoros finetune` writes an adapter (LoRA)
  from a text file (`--data`) or from questions and answers (`--pairs`), and
  `--adapter` uses it. `src/tune.c` decides what is trained on, checked and kept;
  `src/pairs.c` reads the pairs; `src/backend_llama.c` puts them into the model's
  chat format (`an_llama_chat`); `src/giveway.c` runs it all in a second process
  that is frozen while a model is in use. CPU only. Run for real with Qwen3
  0.6B; the numbers are in `README.md`.
- **The training engine** (since 2026-12-23) does the steps: `src/train.c` is
  the model forwards and backwards, the adapters and the optimizer;
  `src/tkernel.c` the sums and the threads; `src/gguf.c` reads model files and
  writes adapter files. It knows five kinds of model (the table `FAMILIES` in
  `train.c`: qwen3, qwen2, llama, smollm3, gemma3) and thirteen ways of storing
  weights; only Qwen3 has run as a real model. The llama.cpp library
  is opened for its word list alone (`an_llama_open_words`). `--engine library`
  still leaves the steps to a library that can train, through
  `src/backend_llama.c` as before.
- **Measured step costs** (`src/cost.c`): `mediatoros measure`, `--costs FILE`.
- **The scheduler drives real devices** (`src/exec.c`): `mediatoros run`. The
  simulator and the executor share one scheduler core (`src/sched_core.h`).
- **Approvals** (`src/approve.c`) and a **sandbox** (`src/sandbox.c`) for
  `mediatoros serve`.

- **Benchmarks** (`scripts/bench.sh`, `docs/benchmarks.md`): one run on one Windows
  desktop. The script has not run on Linux or macOS yet. The website's page about
  this project takes its numbers from the JSON in `docs/benchmarks/`, and a test
  there compares them, so a new run needs both.

## Building and testing

`zig build test --summary all` builds and runs everything, in about 20 seconds on
a desktop. The four checks of the command need CMake; `-Dcmake=PATH` names one that
is not on PATH. A fifth, the daemon with a full audit log, is in `build.zig`
itself and runs on Linux only, which has `/dev/full`. Zig starts as many compilers as there are cores. With 20 of them
and little free memory that failed here and left a broken cache; `-j4` avoids it,
and deleting `.zig-cache` repairs it.

AddressSanitizer: the runtime of Visual Studio 2022 (14.37) could not start even an
empty program on the Windows build used. The tests run clean under UBSan, and ran
clean with every heap block placed against a guard page before the later parts were
added. ThreadSanitizer works for Linux: build `src/*.c` without `main.c` plus
`tests/test_exec.c`, `test_approve.c` or `test_llama.c` with
`zig cc -fsanitize=thread -target x86_64-linux-gnu`.

The numbers in these documents come from one desktop: i7-12700T (20 threads),
integrated Intel UHD 770, no other GPU, no NPU, 32 GB of DDR4-3200 on one channel
(25.6 GB/s at best). Measured with `mediatoros probe --bench --storage`, varying with
what else runs: RAM 21-22 GB/s, CPU 230-300 GFLOPS, GPU 330-400 GFLOPS and 17-22
GB/s, its drive 2.3 GB/s.

The model used was `Qwen3-0.6B-Q4_0.gguf` (429 MB, Apache 2.0), with llama.cpp
b13604 to run it. QVAC Fabric b9257 trained it until the engine was written, and
is what `--engine library` was tried with.

## Decided: C or Zig

**Everything in MediatorOS is C11. Zig is the C compiler on Windows.** Decided
2026-12-22, by which is better for the job, on sources and tests from that day:

- What the backends wrap is C. llama.cpp made its C API a versioned contract
  in November 2026 (breaking it needs a new major version); ONNX Runtime's API
  and its plug-in interface for GPUs and NPUs are C; DXGI ships C macros, and
  20 lines of C listed a GPU.
- Zig can call all of that too: `zig translate-c` handled `llama.h` and
  `onnxruntime_c_api.h` here. That makes it possible, not better.
- Zig is still changing. There is no date for 1.0, and its 0.17 notes say some
  major language decisions remain. Moving five Zig programs from 0.15 to 0.17
  replaced 2.5-5.6% of their lines, mostly in files, processes and threads, which
  is what the next steps here consist of.
- Where Zig is better: its typed JSON loader refused 5 of 8 malformed grants
  with no extra code, and it checks array bounds in release builds. The first
  is now about 20 lines in `src/tools.c`. The second is a real gap in C, so
  code that reads untrusted input needs sanitizer and fuzz runs.

Look at this again if Zig reaches 1.0, or if Gweyn Harness becomes the
runtime on top. The harness can call these headers either way, and new
agent-facing parts could then live on its side.

## Next, in order

1. **More of fine-tuning**, in this order: continue after a stop (the engine
   would have to write its optimizer's numbers, `m1` and `m2` in `train.c`, beside
   the adapter); **a real file of each kind besides Qwen3** through
   `scripts/against-llama.sh` and then a real training run (none was on the
   desktop, and a download needs the owner's yes); more kinds of model (see
   "Kinds of model" below for what each would take); a GPU, which needs steps
   that stay well under two seconds.
   Before that, **make it forget less**: pairs teach facts well, and general
   knowledge suffers (the table in `README.md`). Mixing in general pairs helped.
   The command could make those by itself, by asking the untrained model general
   questions and training on its answers as well. A lower rate, fewer blocks
   (`--blocks`) and a larger model are worth trying too. The default rate is
   0.0002, the careful one; the runs that learned facts used 0.001.
2. **Run a real model on Linux**, which needs a Linux build of llama.cpp. Above
   all check that `serve` still works with `--sandbox on` and a GPU: drivers
   may open files late. Then try a discrete GPU, on any system.
3. **Training a small model from scratch**, once fine-tuning is solid.
4. **An NPU backend**, on a machine that has an NPU. Check there first that
   `mediatoros probe` finds it.
5. **On a Mac**: the tests with the training engine in them, which has never
   run on ARM, and a look at what the probe finds. The tests of the version
   before the engine passed there on 2026-12-23.
6. **Close the sandbox gaps**: on Windows, reads and network need an
   AppContainer, which means a second process and permission entries on the
   allowed folders; macOS has nothing yet.
7. Batching several requests into one step, which neither the scheduler nor
   the simulator knows.

## What is known about training

Looked up and tried on 2026-12-23.

### The engine of its own

- **What it is.** Weights stay in the file as stored and are mapped, not read;
  rows are unpacked to 32-bit floats a few at a time. All sums are one routine,
  a block of 6 by 16 results held in registers, as BLIS does it for these
  processors. Forwards a thread takes rows of a matrix against all tokens;
  backwards it takes columns, or for the word table (151,936 rows) rows with a
  sum of its own. What a block computed is kept for the way back (14.7 MB per
  block for 256 tokens of Qwen3 0.6B); who looks at whom in attention is computed
  again instead. Adapters on all seven matrices of each learning block, begun as
  QVAC Fabric begins them (A by chance with deviation 0.02, B zero, strength 2).
  Adam without decay.
- **Measured** on the desktop above, 10 threads, 256 tokens, all blocks. By
  `scripts/bench.sh`, on pairs: a step 1.9 s, where the library took 16.2 s in the
  same run, on a PC with nothing else at work (2.0 to 2.3 s and 17.6 to 18.5 s
  in four runs earlier that day, beside other work); 1.05 GB in use, 0.73 GB
  reserved. By hand, with every token of the
  piece learned: 2.1 s a step for the first 20 seconds, then 2.5 s (50 steps in
  a row); the loss alone 0.8 s. On the busy PC it took 1.3 s, and llama.cpp 1.2
  to 1.4 s to compute the same then. Opening the model 0.3 s. The sums run at about 300 GFLOPS forwards and 260
  backwards on 10 threads.
- **The same step took 3.0 to 3.3 s for hours** while another job's test suites
  ran on this PC, and that is what the first commit of the engine says. Time
  things here more than once, some minutes apart, and in runs longer than half a
  minute: this processor is a 35 W one that is allowed more for a short while.
  12 and 16 threads looked faster during the busy hours (2.7 and 2.5 s against
  3.2) and no different on a quiet PC.
- **Three kinds of code**, chosen when the program starts: AVX2 with FMA; AVX
  alone (3.3 s a step here); plain C for everything else (about 7.5 s here in a
  build for any x86-64, where the compiler makes SSE2 of it). The last two were
  timed on this desktop with the faster code switched off (`an_tk_use`), in short
  runs, never on an old computer. On ARM only the plain code exists; it compiles
  and has not run.
- **Tried and dropped:** taking a sum 256 steps at a time so that everything
  stays in the nearest cache, as BLIS does. No gain on this desktop at 10 or 16
  threads (3.3 against 3.2 s, on the busy PC), where the processor seems to be
  held back by its power limit and not by memory; it may pay on another machine.
- **Kinds of model** (since 2026-12-23, read from llama.cpp b13604's
  `src/models/*.cpp`). One code path, steered by a row of `FAMILIES`: whether
  a place turns numbers half a head apart (qwen, gemma) or neighbours (llama,
  smollm3); whether Q and K are evened out per head (qwen3, gemma3); gemma3's
  norms after attention and after the middle part, its gelu, its tokens scaled
  by the root of the width, its blocks that look back only so far (five of six
  unless the file says otherwise, with a base of their own for places, 10000
  unless said); smollm3's every fourth block without places; llama's
  `rope_freqs.weight`, which slows each turn. Q, K and V may come with a bias
  in any kind, as llama.cpp has it. **Refused**, each with a test: a part of
  the file that was not used (so nothing is silently left out), experts,
  attention that is not causal, places scaled or marked another way (yarn,
  a factor other than 1), a window in a kind that has none, capped scores at
  the end, a list in place of the window pattern. **Not built:** phi3 (Q, K
  and V in one matrix, a middle part of another shape, two sets of factors);
  gemma2 and gemma (capped attention scores); qwen35, lfm2, gemma3n, mistral3
  and granite, read only far enough to see they differ. The rule for the
  largest Gemma 3 (62 blocks: attention scaled by width over heads) is written
  and untested, as the small models have both numbers the same.
- **Ways of storing weights** (`an_tk_row` in `tkernel.c`, sizes in `gguf.c`):
  F32, F16, BF16; Q4_0, Q4_1, Q5_0, Q5_1, Q8_0, which pack 32 numbers; Q2_K to
  Q6_K, which pack 256 and are unpacked 64 at a time, the size of the pieces
  the way back takes. Not the kinds named IQ and TQ, which need tables. Every
  number comes out as ggml's `dequantize_row_*` gives it, to the last bit:
  compared on 3 million numbers a kind, from ggml's own packing of floats and
  from bytes by chance. `tests/test_tkernel.c` holds one number per kind that
  ggml's output for the test's bytes runs into (`GGML_GAVE`); they were made by
  a small program that includes that test with its `main` renamed, takes
  `ggml_bytes()` and calls ggml-base.dll. Steps of any size are in those bytes,
  so ggml's rounding is held to as well.
- **A real surprise:** llama.cpp's own tool for storing a model another way
  (`llama-quantize`, b13604) writes every part with four dimensions, the last
  ones 1. The reader took a matrix for something else and refused the file. It
  drops such ones now, and the tiny model can be written that way (`ones`).
  Found only because real files were tried.
- **How it was checked**, and should be again for each new kind of model: write
  the model's weights out as F32 (then llama.cpp computes exactly what we do) and
  compare scores at every place: loss 3.80380 from both, same most likely token
  at 256 of 256 places, largest difference 0.031. On the 4-bit file llama.cpp is
  the one that differs (it rounds what flows between layers to 8 bits): 3.79939,
  250 of 256. Then slopes against the loss measured to each side on a tiny model,
  and a second model written the long way in double precision. 34 planted
  mistakes, each alone, were all noticed; four only after the tiny model got an
  odd `eps` and rope base, since with the usual ones a wrong constant hid.
  **Since then it is a script:** `sh scripts/against-llama.sh LIBRARY` writes a
  small model of each kind (the tiny model says "no_vocab" for its tokens,
  which is all llama.cpp needs to load it), gives both the same made-up tokens,
  and compares; then lets the engine train forty steps and has llama.cpp load
  the adapter. All seven were alike on 2026-12-23: the loss to four digits,
  a score off by a 20,000th of what scores span as a rule. With a real file
  and `llama-quantize` as further arguments it does the same against that file
  as plain floats: Qwen3 was alike, with made-up tokens the loss 14.01921 from
  llama.cpp and 14.01844 from the engine, and 11.36504 from both after forty
  steps. (Two such runs ended at 11.02 and 11.53: at the script's high rate a
  difference in rounding grows, and on a large model the threads do not add up
  in a fixed order. Each run agreed with llama.cpp on its own adapter.) Eleven
  mistakes planted in the code
  for the kinds made it say "not alike", each alone; leaving out the bias of K
  moved the loss by only 0.0001, so it is the scores that tell. In the tests,
  the same kinds are held against the model written the long way and against
  their own slopes; 54 more planted mistakes (22 in unpacking and gelu, 32 in
  the kinds, the reader and the refusals) were noticed, each alone, one of
  them only after a test was written for it (a count that is no whole number).
  Two changed nothing and so could not be: the window on the way back, where
  the looks are already zero, and a product and a sum done in one step in Q4_K,
  where every product is exact anyway.
  A real model stored thirteen ways by `llama-quantize` (Q2_K, Q3_K_M, Q3_K_L,
  Q4_K_S, Q4_K_M, Q5_K_M, Q6_K, Q8_0, Q4_1, Q5_0, Q5_1, BF16, F16) agreed with
  llama.cpp's loss to four digits each time, Q2_K to three (6.40128 against
  6.40001, a model that is broken by then).
  What these runs printed is in `docs/against-llama/`: the script's output on
  the small models, made again at the commit the file names, and the record
  of the runs on the real model, which a helper made that is not in the
  repository (it gave both the same real text; the script gives made-up
  tokens). A sentence about 17 equal digits from the packed and the unpacked
  file was taken out of the README: nothing of that run was kept.
- **The Mac's second check (2026-12-23), which read the engine:** the
  mathematics held (its own slopes, 638,753 damaged files, 600 killed saves).
  What it found and what was done: `why` returned NULL where "" is promised
  and `tune.c` read it (now "" always, and `tune.c` takes NULL too); a refused
  number was still worked with (`harmless` gives the usual value instead);
  unknown notes about attention and places were passed over (refused now);
  half a file stayed after a failed write (removed, also on the library's
  path); the fast exponential turned what is no number into a small one (the
  operands swapped; the plain one returns it at once); no sync before the new
  file takes the old one's place (`an_sync`, also for `measure --out`).
  A write that fails is tried in `test_train` on Linux and macOS with a file
  that may not grow (`RLIMIT_FSIZE`); Windows has no such thing in the tests.
  The sync itself cannot be tried without a power cut.
- **What llama.cpp wants of an adapter file:** `general.type` "adapter",
  `adapter.type` "lora", `adapter.lora.alpha`, the model's
  `general.architecture`, and for each matrix `NAME.lora_a` (rank rows of the
  input's length) and `NAME.lora_b` (as many rows as outputs, of rank length);
  it scales by alpha over rank.
- **The library's word list alone** is loaded by setting the first of the five
  switches at byte 72 of its model settings (`vocab_only`). The connector checks
  the five defaults first, as it does for training. A session cannot be made of
  such a model, and the connector refuses to try.

### Through libraries

- **llama.cpp b13604 can train, in a limited way:** full-precision weights only,
  no adapters. Its own README calls the code very much work in progress. Adapter
  training for the CPU is proposed upstream (pull request 31258, open).
- **Tried through that library, on a CPU:** the last 4 of 28 blocks of
  Qwen3 0.6B, 5 pieces of 256 tokens, 2 rounds. 4.1 s per step, 4.7 GB. The model
  then completed a sentence with a made-up fact from the training text. What it
  forgot in exchange was not checked.
- **On the integrated GPU it failed.** A step kept the GPU busy too long and
  Windows reset it (LiveKernelEvent 141). The library went on and reported a loss
  of 0.0000 with no error. So keep GPU steps short, and never take a loss of zero
  or a silent return for success.
- **A fork of llama.cpp trains adapters:** QVAC Fabric (`tetherto/qvac-fabric`,
  MIT, release b9257 of 2026-12-22). This is what `finetune` used before the
  engine, and uses with `--engine library`, on the CPU: 16.0 to 17.8 s a step,
  2.3 to 2.5 GB in use and 5.4 GB reserved for the model above. It trains straight from the 4-bit
  file. The adapters it writes give the same
  results in llama.cpp b13604. It says it also trains through Vulkan, Metal and
  CUDA; not tried, and its published numbers include no integrated GPU.
- Things that library does without saying so, all handled in `backend_llama.c`:
  it trains on 4 threads unless the context has decoded something first; it
  cannot train through weights it has rearranged for speed (`use_extra_bufts`);
  it stops the whole program when a computation fails, one reason for the second
  process. The zero loss above is taken for a failure too.
- Learning only some tokens needs two things from it at once: a dataset with
  masks and the switch `assistant_loss_only`, which sits after a file name in its
  settings. The loss is then the average over the tokens that count. A step
  costs the same however few that are, so `tune.c` puts as many pairs into one
  as fit. The later ones see those before them, like a longer conversation.
- In that library three quarters of a step is spent on going backwards through
  the 4-bit weights. Storing only the large word table uncompressed saved an
  eighth, not worth a second model file.
- Its context is rounded up to 256 tokens, so its training pieces are multiples
  of that. The engine takes any length from 2 tokens.

## Known gaps

- The mark that someone is waiting is a file `/tmp/NAME-UID` on Linux and
  macOS. If another user made a file or folder of that name first, the mark
  is kept as `.NAME` in the home folder, and once that file is there every
  session uses it too, so the pause holds when the name is given back later.
  Seen on Linux with a folder in the way; a second user was not tried. A user
  without a home folder they can write to has only `/tmp`, as before.
- A new audit log is made for its owner alone on Linux and macOS (0600). One
  that was there before keeps its rights, and on Windows it takes its folder's.
- The llama.cpp backend reads that library's settings structs by position,
  checks the defaults it knows, and refuses the rest. A release that moves
  other fields would not be noticed. It rounds a file's bits per weight to 4,
  8, 16 or 32 for the cost model; the file size is exact.
- What a llama.cpp session takes besides its cache is an estimate, checked
  with one small model on a CPU (134 MB against 131 measured).
- The training engine knows five kinds of model and refuses the others by
  name. Four of the five (qwen2, llama, smollm3, gemma3) have only ever been
  small made-up models here, held against llama.cpp; a real file of them has
  not been opened, and may be refused for a part nobody thought of, or for a
  note under `KIND.attention.` or `KIND.rope.` that the engine does not read
  (`no_other_notes` in `train.c` has the list; a note that turns out harmless
  goes there). Gemma 3 4B and 12B are most likely refused for
  `rope.scaling.factor` 8: their published settings have it (270M and 1B have
  none), but no file was opened and the converter's code was not read.
  Its fast code is for x86; on ARM the plain code passed `test_train` and
  `test_tkernel` on the Mac (2026-12-23), with no real model. It
  takes half the processor's threads unless told otherwise, as running a model
  does; whether one for each core would be better was not settled.
- With `--engine library`, fine-tuning finds the library's training settings by
  position as well, and refuses defaults it does not expect. The time left it
  shows is for all rounds.
- Built for musl, the test of the llama.cpp connector fails, before the engine as
  after: such a program is linked statically and cannot load a library at all.
  Every other test passes there.
- Questions and answers need a chat format the library knows by name; it does not
  run the templates in the model files. One that writes a finished answer in
  another way than one still to come is refused. A model that thinks before it
  answers stops doing so for what it was taught, as the pairs have no thoughts.
- Only `generate --question` uses the chat format. `infer.generate`, which agents
  call, and `run` still hand the model plain text.
- Work is frozen from outside: on Windows thread by thread. A program that is
  frozen keeps its memory, so a chat with a large model may not fit beside it.
  Someone else's program that uses a model is not noticed, only `mediatoros` ones.
- On macOS the background copy goes on if the program that started it is killed
  the hard way (`kill -9`); Ctrl-C and `kill` end both.
- `mediatoros run` uses one model for all requests and made-up text.
- Costs are measured on a device working alone, and only up to 512 tokens of
  context unless `--max-ctx` says more. Beyond that it is a straight line.
- Vulkan and Metal do not measure speeds; those stay guesses until `measure`
  has run a model there.
- Approvals: any program running as the same user can write an answer. The
  daemon handles one request at a time, so it waits while a person decides.
- Sandbox: see the table in `README.md`. On Linux, a path in the policy that
  does not exist at start stays closed until a restart. The filter also
  refuses `openat2`, `chmod`, `connect` and the like; whether a GPU driver
  needs one of them after start has not been seen.
- On Windows, starting a program through a service (WMI, the task scheduler)
  from inside the sandbox, and running the daemon elevated, are untested.
- Power is never known on a probed machine, so energy is refused there.
- The order in which Windows lists GPUs puts the one driving the main screen
  first, so `gpu0` and `gpu1` can swap when screens change. Cost files are
  checked against the device's name for this reason; two equal cards could
  still be mixed up, harmlessly.
- `zig build` builds for the CPU it runs on, so the binary may not run on older
  ones. `-Dcpu=baseline` gives a portable build.
- A hard link inside an allowed folder to a file outside it is readable, also
  when that file is in a denied folder: it really has a name in the allowed
  one. Only a `deny` on the file itself covers all its names. Making a link
  needs write access there, which no tool gives.
- The daemon looks at each folder on a path to recognise denied ones. On a
  file system that does not give a file the same number each time, that fails
  and only the names are compared. It works on a Windows drive under WSL.
- On Windows, files on network drives cannot be read or named in a policy,
  and in a folder set to be case sensitive a grant on `x` also covers `X`.
- The machine profiles are invented round numbers. Don't quote simulation
  results as product performance.
- `-DMEDIATOROS_NATIVE=ON` together with `-DMEDIATOROS_WERROR=ON` failed on clang 18, on
  a warning about AVX10 flags; not seen with clang 22.

## Rules worth keeping

- No brand names above the probe and backend layers.
- Default deny: no grant means no access, and every decision is audited.
  What cannot be written to the log is not answered (`audit_lost` in
  `src/tools.c`): the tools so far change nothing, so taking the answer back
  undoes the call. A tool that writes would need its record before it acts.
- A policy the loader does not fully understand is refused, never guessed at.
- The agent's name comes from whoever starts the daemon, never the client.
- Numbers in docs are labelled measured or simulated.
- Tests should fail when the code is broken. Plant bugs one at a time to
  check. Here roughly one in seven got past the tests at first.
- Tests should not fail because the PC is busy. Run the ones with real time in
  them many times at once (240 runs, 24 at a time, found two such checks).
- After work on permissions, have someone else try to get past them. A review
  on 2026-12-22 found that a denied folder on Linux could be read under
  another name, which none of the tests had thought of.
- What is not enforced is said on start, not left out.
- A second implementation is the best check of arithmetic, on inputs where both
  must agree exactly. When they differ, find out which one rounds.
- A stand-in only has the surprises its author thought of. The first hour with
  a real model found the cache counted at half its size, 300 MB per session
  not counted at all, and GPU programs compiled during the first request.

## Where things are

| Path | What |
|---|---|
| `include/mediatoros/` | Public headers; the comments explain the design |
| `src/caps.c`, `probe.c`, `bench.c` | Machine description, host probe, benchmarks |
| `src/accel_*.c` | GPUs and NPUs, one file per platform or API |
| `src/plan.c`, `cost.c` | Cost formula and placement; measured step times |
| `src/sched.c`, `sched_core.h`, `exec.c` | Policies and scheduler core, simulator; running it for real |
| `src/backend_ref.c`, `backend_llama.c` | Reference CPU transformer; llama.cpp |
| `src/tune.c`, `pairs.c`, `giveway.c` | Fine-tuning: what is trained on, checked and kept; reading questions and answers; running it in the background |
| `src/train.c`, `tkernel.c`, `gguf.c` | The training engine: the model forwards and backwards; its sums and threads; model files read, adapter files written |
| `src/files.c`, `threads.c` | Paths and reading files safely; threads, per platform |
| `src/tools.c`, `rpc.c`, `approve.c`, `sandbox.c` | Tools, permissions, audit; JSON-RPC; approvals; sandbox |
| `src/main.c` | The `mediatoros` command |
| `tests/`, `examples/`, `profiles/` | Tests; sample policies, trace and training text; sample machines |
