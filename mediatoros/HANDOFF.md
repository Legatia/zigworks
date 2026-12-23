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
- Wrap existing runtimes (llama.cpp, ONNX Runtime, vendor NPU SDKs) as
  backends. Don't write compute kernels.

## State

- **Windows 11 works**, built with Zig (`zig build test`) or Visual Studio
  2022 (`ctest`), 19 tests each. **Linux works**: every test program passes under
  WSL, built with Zig for musl and glibc. The four CMake checks of the command
  (`tests/*.cmake`) passed there on 2026-12-23, with CMake on Windows starting the
  Linux program through a small relay. That run found two faults no Windows run
  had shown: training ended when nobody read its output any more (`| head`), and
  `measure` complained about a missing GPU instead of the options it was given.
  The first version also passed with gcc 13 and clang 18; the current code has
  not been built with either.
- **macOS** compiles and links (`zig cc -target aarch64-macos`) and has never
  run, including the Metal probe in `src/accel_macos.c`.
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
  chat format (`an_llama_chat`) and does the steps through the library;
  `src/giveway.c` runs it all in a second process that is frozen while a model is
  in use. CPU only. Run for real with Qwen3 0.6B; the numbers are in `README.md`.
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
is not on PATH. Zig starts as many compilers as there are cores. With 20 of them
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
b13604 to run it and QVAC Fabric b9257 to train it.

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

1. **More of fine-tuning**, in this order: continue after a stop (the library
   can store the optimizer's state); a GPU, which needs steps that stay well
   under two seconds, so shorter graphs or a faster GPU than an integrated one.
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
5. **Run it on a Mac**: the probe, then the tests.
6. **Close the sandbox gaps**: on Windows, reads and network need an
   AppContainer, which means a second process and permission entries on the
   allowed folders; macOS has nothing yet.
7. Batching several requests into one step, which neither the scheduler nor
   the simulator knows.

## What is known about training

Looked up and tried on 2026-12-23.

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
  MIT, release b9257 of 2026-12-22). This is what `finetune` uses, on the CPU. It
  trains straight from the 4-bit file. The adapters it writes give the same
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
- Three quarters of a step is spent on going backwards through the 4-bit weights.
  Storing only the large word table uncompressed saved an eighth, not worth a
  second model file.
- A context is rounded up to 256 tokens, so training pieces are multiples of that.

## Known gaps

- The llama.cpp backend reads that library's settings structs by position,
  checks the defaults it knows, and refuses the rest. A release that moves
  other fields would not be noticed. It rounds a file's bits per weight to 4,
  8, 16 or 32 for the cost model; the file size is exact.
- What a llama.cpp session takes besides its cache is an estimate, checked
  with one small model on a CPU (134 MB against 131 measured).
- Fine-tuning finds the library's training settings by position as well, and
  refuses defaults it does not expect. The time left it shows is for all rounds.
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
| `src/files.c`, `threads.c` | Paths and reading files safely; threads, per platform |
| `src/tools.c`, `rpc.c`, `approve.c`, `sandbox.c` | Tools, permissions, audit; JSON-RPC; approvals; sandbox |
| `src/main.c` | The `mediatoros` command |
| `tests/`, `examples/`, `profiles/` | Tests; sample policies, trace and training text; sample machines |
