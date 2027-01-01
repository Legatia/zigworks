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
  2022 (`ctest`), 35 tests each (2026-12-25, with the engine for a video model in; 31 the day before, with pictures, a voice, choosing with chance and the sound codec). **Linux works**: every test program passes under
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
  is repaired. It read the code again on 2026-12-24, with pictures, a voice
  and the sound codec in (zigworks `9d9f4743`), and reported from an arm64
  Mac: `zig build test` 78 of 78 steps, Debug and ReleaseSafe; CMake in
  Release, under ASan and UBSan, and with unsigned `char`, 31 of 31 each;
  66,000 changed or cut files through the readers under ASan, UBSan and
  LeakSanitizer with no report. That was the first run of the codec's
  arithmetic on ARM and of the checks `pictures`, `voice` and `speak` on a
  Mac. What it found is the list under "Repairs after the review" below.
  **No real model, no real codec weights and no training have run on a Mac
  or on any ARM.** What the Metal probe in `src/accel_macos.c` finds has not
  been looked at.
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

- **Pictures** (branch `media`, 2026-12-23; `src/sort.c`, `src/pictures.c`, the
  bridge at the end of `src/backend_llama.c`). The engine takes rows of numbers
  where tokens go (`an_train_rows`: token `vocab + k` is row k, taken as it is
  and never learned). `mediatoros sort` trains a small layer on the mean of the
  rows the eyes make of each picture, `tell` uses it, `finetune --pairs --eyes`
  trains the text half on questions about pictures, `generate --picture` asks.
  Models whose pictures are read all at once or placed in two directions are
  refused for training and asking. **Tried with one real model on
  2026-12-24**, SmolVLM-256M with drawn pictures of three shapes
  (`scripts/draw-shapes.py`): `sort` told 9 of 9 kept aside and `tell` 15 of
  15 unseen right, and `finetune --pairs --eyes` taught it "Stripes." where it
  said "Rectangle."; the numbers are in `README.md`. Photographs were not
  tried. The real model showed two faults, repaired the same night: the
  library says a model's rows are 0 wide when the model was opened for its
  words alone, so the eyes now need one opened with `an_llama_open_sizes`
  (loaded in full, mapped, on the CPU, never run); and SmolVLM's chat format
  has a space before an answer that is there and none where one is to come,
  which is now learned as the start of the answer (`chat_tokens`, `gap`).
  llama.cpp's `no_alloc` setting is no way to get the sizes: with the model
  mapped it stops the program at an internal check (`llama-model.cpp:2103`).
  `scripts/against-llama.sh` still says "all alike" with rows in.
- **A voice** (branch `media`; `src/voice.c`). `mediatoros voice` makes lines to
  train on out of the speaker profiles of OuteTTS 1.0 (`interface_version` 3),
  in the layout of that library's `get_training_prompt`. They are lines of a
  third form for `--pairs`, `{"prompt", "completion"}`: a text as it stands,
  marks read as marks, the completion learned (roles `given` and `wanted` in
  `backend.h`). `generate --given` goes on from such a text. The text rules were
  compared with the library's, run in Python, on 100,000 made-up texts
  (the comparison is not in the repository: it needs Python). **Tried with
  the real model on 2026-12-24**, OuteTTS-1.0-0.6B, on made-up profiles with
  random sound codes (`scripts/made-up-profiles.py`): the model has every
  mark, goes on from a line in the same layout, the engine trains it (21 s a
  step on two threads) and llama.cpp loads the adapter. Its marks for the
  length of a word end at 10.00 s, and `voice` now says so of a longer word.
  At first the program read no recording and made no sound, and
  `scripts/voice/` did both (next but one). Since 2026-12-24 it does both
  itself (the one after that).
- **Choosing with chance** (branch `media`, 2026-12-24; `src/pick.c`,
  `include/mediatoros/pick.h`). `generate --temp T` with `--top-k`, `--top-p`,
  `--min-p`, `--repeat`, `--repeat-last` and `--seed` chooses each token by
  llama.cpp's rules of those names, in that library's order, with draws of
  this program's own. `an_llama_pick` sets it for the sessions made of a
  model from then on; a session keeps what it was made with. With the
  settings its makers give, the real OuteTTS wrote a whole line of sound
  codes and ended it (`README.md`, "A voice").
- **A real voice** (branch `media`, 2026-12-24, owner: "Voice first", then
  yes to three downloads; `scripts/voice/`, Python with NumPy only).
  `dac.py` is the model's sound codec written out, read from the weights file
  by a reader that lets nothing in it run (the file is a pickle);
  `check-codec.py` says whether it is the codec, against a profile the real
  one made, and stops with 1 if not. `say-into-files.ps1` has a built-in
  Windows voice say `sentences.txt` into files and notes where each word
  starts; `profiles.py` makes speaker profiles of them; `speak.py` has the
  model write codes and writes a sound file; `with-profile.py` writes the
  prompts of the library's way without training; `measure.py`, `hear.ps1` and
  `heard.py` measure instead of hearing. **Result, measured and not heard**
  (`README.md`, "A voice", has the table): trained for 65 minutes on 72
  sentences of Hazel, the model says 12 sentences it never saw about as near
  to that voice as its own recordings are (7.2 to 7.8 against 6.8; untrained
  25.1) and Windows' speech recognition understands it as well (83 to 88 % of
  the words against 86 %; untrained 33 %). One training, a machine's voice.
  The order of work then: `say-into-files.ps1`, ffmpeg to 24 kHz,
  `profiles.py`, `mediatoros voice`, `mediatoros finetune`, `speak.py` with
  `--adapter`. The program now does all of it after the recording (next).
  Two things that cost time: the word starts a built-in voice reports fit
  the sound only when the file is 16 kHz (into the 22 kHz file that comes if
  nothing is said, every start was a third late and the profiles wrong); and
  PowerShell reads `$culture` and `$Culture` as one name. None of it is
  tested by `zig build test`: it needs the weights, NumPy and Windows.
- **The voice path in the program** (branch `media`, 2026-12-24, owner: "Go,
  build everything end to end step by step"; `222cb04` and the commit after
  it). Three commands go from recordings to a sound file, with no Python and
  no other program between: `voice --recordings DIR --codec FILE` (speaker
  profiles and the lines to train on), `finetune`, `speak` (`README.md`,
  "A voice", has the commands and every number). What is new in the code:
  - `src/pth.c`: a weights file as PyTorch writes it, read by a reader that
    runs nothing in it (a zip of stored entries, zip64 records, a pickle of
    protocol 2 that may name an ordered dictionary, a tensor and its
    storage, and nothing else).
  - `src/dac.c`: the codec both ways (encoder, the two books, decoder), in
    pieces as the library does it: a recording 5 s at a time, tokens 2,048
    steps at a time with fades of 15 ms. `speak` and `voice` refuse a codec
    that has other than two books as the codec of another model.
  - `src/sound.c`: WAV files in and out, another rate (a filter of its own,
    cut off at 0.95 of the lower rate), loudness after BS.1770 and the
    levelling to -18 LUFS, and the three measurements of a stretch.
  - `src/voice.c`: `an_voice_words` (the text file beside a recording),
    `an_voice_profile` (the library's rules: the first word from 20 steps
    before its start, each word to `int(end * 75)`, the last 20 steps on),
    `an_voice_prompt`, `an_voice_piece` (a long text a sentence at a time),
    `an_voice_codes` and `an_voice_choice` (the makers' settings).
  - `dac.c` and `sound.c` are a library of their own in both build files:
    optimised in the program whatever the rest is built as (unoptimised, a
    sentence takes minutes), and built with `-O2` and checks for the tests
    `dac` and `sound`.
  - The tests' codec is a made-up one of 51 KB, `tests/tiny_codec.pth`, with
    `tiny_codec1.pth` (its first book alone), `far_codec.pth` and
    `wide_codec.pth` (two codecs that are refused: more samples to a step,
    and more steps around a sample, than the program takes), `loop.pth`
    (settings that hold themselves) and `loud.wav` and `quiet.wav`
    (one sound at two volumes). `scripts/voice/make-test-codec.py` writes
    them and `tests/codec_expect.h`, with NumPy from `dac.py`:

        python -I -X utf8 scripts/voice/make-test-codec.py

    (a Python with NumPy). Run it again
    after any change to what the codec or the measures should
    do; nothing else writes those files, and it gives the same bytes each
    time. `tests/fake_llama.c` writes the tokens named in `$FAKE_SAY`, which
    is how `tests/speak.cmake` and `tests/voice.cmake` speak with no model.
  - `scripts/voice/word-times.ps1` finds when each word of a recording is
    said, with Windows' speech recognition (`GetAudioForWordRange`; the
    place of a word counts from the start of what was recognised, so the
    place of that in the file is added, which the first version left out
    and was 0.2 s off for it). `say-into-files.ps1` now writes the folder
    `voice --recordings` reads (16 kHz WAV and a text file each).
  - **Checked on the real files** (2026-12-24, this desktop, eight threads;
    all of it measured, none of it heard):
    - the profiles of the 84 recordings of Hazel, brought to 24 kHz by
      ffmpeg as for the first training: no token, no measurement and no
      length differs from the NumPy way, and the lines to train on are the
      same file; 82 s for 299 s of speech;
    - the tokens of 12 sentences turned into sound: 2,470 of 1,024,544
      samples differ from the NumPy decoder's, by one step of 65,536;
    - `speak` with the adapter of the first training: 7.4 from Hazel and
      20.8 from Zira, 12 of 12 sentences recognised, 87 % of the words
      (through `speak.py`: 7.2 to 7.8, 83 to 88 %); 17 to 24 s for a
      sentence of 3.0 to 4.4 s, of which the codec 1.2 to 2.2 s; a text of
      three sentences as one file of 10.2 s in 54 s, 27 of its 29 words
      written down by the recogniser;
    - `speak --voice` with one recorded sentence in front and no training:
      10.7 from Hazel, 12 of 12, 88 % of the words; 21 to 29 s a sentence;
    - the whole way from the 16 kHz recordings as they were spoken
      (`voice --recordings`, 101 s; `finetune`, 195 steps of usually 16.7 s,
      75 minutes with its pauses; `speak`): the loss on the lines set aside
      went from 3.52 to 2.69, and the 12 sentences kept back come out 7.0
      from Hazel and 20.7 from Zira, 12 of 12 recognised, 83 % of the words.
      The program's own way to 24 kHz gives other tokens than ffmpeg's for
      the same sound (36 % differ), and the voice measures the same;
    - `word-times.ps1` against the true word starts of Hazel and Zira: 97
      and 98 % of the words after a first word within 0.05 s.
  - 84 mistakes were planted in this code one at a time: 74 were noticed at
    once, 9 after a test was added, and one led to simpler code (one seed
    for all pieces of a long text). The lists are not in the repository.
- **Repairs after the review** of pictures and a voice (zigworks pull
  request 84, read by the Mac session on 2026-12-24; its list is in
  `harness/HANDOFF-windows-platform.md` there):
  - *A weights file could ask for any length.* The codec multiplied the
    strides of the file's layers into an `int` with no limit: two strides of
    32768 ended `speak` with a segmentation fault, and strides that multiply
    to 2^32 made the step 0, so `voice --recordings` never ended. `load()` in
    `src/dac.c` now takes the product a layer at a time in 64 bits
    (`longer()`) and refuses more than 16,384 samples to a step (`MOST_HOP`;
    the real codec has 320), and a codec whose sound depends on more than 256
    steps to either side (`MOST_REACH`). With those two, nothing in there is
    longer than an `int` counts; `conv_run` and `up_run` work their lengths
    out in 64 bits and refuse more all the same. That last refusal cannot be
    reached by any file, so no test shows it. `tests/far_codec.pth` and
    `tests/wide_codec.pth` are refused for the two limits.
  - *`sort --out X` removed a file `X.part` that was not its own.* One check
    now, `name_taken()` in `src/main.c`: the name and the name it is first
    written under both have to be free. `sort` uses it, and so do `voice`
    (`--out`, and every profile of `--profiles`) and `speak` (`--out`, and
    every sound and notes file of `--folder`), which used to write over what
    was there. All of them look before they start.
    `tests/pictures.cmake` had the file `mine.gguf.part` and no `sort` that
    could have touched it; it has one now.
  - *Settings that hold themselves* (`gather_numbers` in `src/pth.c`): a
    dictionary is gone through once. `tests/loop.pth` holds itself nine
    times.
  - *A floating-point WAV file* (`src/sound.c`): a number beyond 1,000 (full
    scale is 1) or without end is refused, where it used to go into the
    arithmetic; what is no number is still silence. The three measurements
    of a sound stay from 0 to 100 whatever they are given, so a recording
    above full scale is no longer refused with the text file's message.
  - `scripts/wsl/checks.sh` emptied whatever folder it was given, a drive's
    root too. It takes a folder that is not there, an empty one, or one it
    made (it leaves a file `made-by-checks.sh` in it).
    `scripts/voice/check-times.py` read a position where the recordings'
    text files now have the word; it finds the word in the sentence, and
    gives the README's 0.04 s again on the same recordings.
  - `THIRD-PARTY.md` is new: the notices of the four projects this was
    written from (descript-audio-codec, OuteTTS, pyloudnorm, llama.cpp),
    with their licence texts as their repositories had them on 2026-12-24.
  - After these the real codec gives what it gave before: one sound file of
    real tokens byte for byte, and all 84 profiles of the recordings.
  - 13 mistakes were planted in the repairs, one at a time: all were noticed.
- **Repairs after the second read** (the Mac session again, at zigworks
  `c7df1e6e`, after the merge; same handoff file):
  - *A file that is there but cannot be opened counted as free.* Whether a
    name was taken was found out by opening it for reading. So `sort` and
    `speak` took the place of a file that may not be read, `sort` removed a
    file `X.part` that could only be written, and a link that leads nowhere
    was written through. `an_name_free()` in `src/files.c` asks the system
    instead, and looks at a link itself: only "no such file" is free, and
    where the system does not say, nothing is written.
    `an_place_free()` is the whole look at a place before the work (both
    names free, and a file can be made there); `sort`, `finetune`, `voice`
    and `speak` all use it, `finetune` in place of its own older lines.
    `measure --out` had the same fault the other way round: a cost file that
    was there and could not be read was taken for none and written over
    after the measuring; it is refused before.
  - *A run that failed left its files, and they stopped the next one.*
    `voice --profiles` and `speak --folder` keep the names of what they
    write (`made_files` in `src/main.c`) and remove them when the run fails,
    with a line that says so. This costs a long `speak --texts` everything
    it has said when a late line fails; looking through all the lines before
    the first is said would spare most of that, and is not built.
    Before a recording is read, `voice` now looks at the place of the lines
    as well as of every profile, so a missing folder is seen at once, and
    `speak` does the same before the model is loaded.
  - *The lines under the name of a profile* (`voice --profiles p --out
    p/a.json`): while the profiles' places are looked at, a file holds the
    place of the lines, so the same file under any other spelling is seen
    by the file system itself, and refused.
  - `src/dac.c`: the size check of a layer comes before the arithmetic with
    its taps. No test shows either: it takes a layer of more than a million
    numbers.
  - On Linux the unit test ran as root and as a plain user, which differ
    here: root opens a file that may not be read and looks into any folder.
    The checks of the command cannot make such a file or a link from
    Windows, so those cases are in `tests/test_tools.c` only.
  - *The Mac session ran all of it on macOS* (zigworks `05d2f73f`, a plain
    user, on a disk that ignores capitals) and reported: the cases above
    each refused with the message meant for it, each file as it was, nothing
    written through a link, also `--out` under a profile's name written in
    other capitals; and `zig build test` at 76 of 78 steps, for one fault:
  - *A file that opens and cannot be read was a file of nothing.* On Linux
    and macOS a folder opens like a file, and only the reading fails.
    `read_file` in `src/main.c`, which reads the JSON files and the text to
    train on, did not ask whether it had: `measure --out FOLDER` said
    "unexpected end of input" with no name, and a file whose reading breaks
    off would have been taken for all of it. It is `an_read_whole` now, the
    reader the rest uses, which asks, names the file, and says of an empty
    one that it is empty. **The new check of `measure` in `tests/args.cmake`
    had only run on Windows**, where a folder does not open: `args` is one
    of the two checks the Linux run from Windows cannot do, and WSL here has
    no CMake. `tests/finetune.cmake` has the same case now, where that run
    reaches it: with the fault put back, Windows passes and Linux does not.
    By hand on Linux, `measure --out FOLDER` says "cannot read FOLDER" as
    root and as a plain user.
  - 31 mistakes were planted, one at a time: 30 were noticed, four of them
    only on Linux; the other is the size check above.
- With pictures and a voice in (2026-12-23), after the repairs the real
  models led to, and with choosing by chance in (both 2026-12-24): Windows
  passes with Zig (78 of 78 steps) and Visual Studio 2022 (31 of 31 tests),
  with the sound codec and speaking in (2026-12-24).
  Under WSL the unit tests pass in Debug and ReleaseSafe (71 of 71 steps
  each). WSL has no CMake here, so the checks of the command run against
  the Linux build from Windows, with `scripts/wsl/checks.sh` (it builds
  under WSL, lets CMake on Windows run `tests/NAME.cmake`, and starts the
  Linux program through `scripts/wsl/relay.c`, which turns `D:/x` into
  `/mnt/d/x`): `speak`, `voice`, `pictures`, `finetune` and `run` passed
  that way on 2026-12-24, `pictures` for the first time on Linux. `args` and
  `daemon` cannot run that way. The script's first lines say how it is
  started; the folder it works in has to be new, empty, or one it made.
  On a Mac all of it passed on 2026-12-24 (above). It compiles for aarch64-linux-musl, x86_64-linux-gnu,
  aarch64-macos and x86_64-macos, which found an include (`limits.h`) that
  Windows had hidden.
- `zig build test -Donly=voice,cli-voice` runs only the named tests (a check of
  the command is `cli-NAME`), which makes planting mistakes quick.

- **Benchmarks** (`scripts/bench.sh`, `docs/benchmarks.md`): one run on one Windows
  desktop. The script has not run on Linux or macOS yet. The website's page about
  this project takes its numbers from the JSON in `docs/benchmarks/`, and a test
  there compares them, so a new run needs both.

## Building and testing

`zig build test --summary all` builds and runs everything, in about 20 seconds on
a desktop. The eight checks of the command need CMake; `-Dcmake=PATH` names one that
is not on PATH. One more, the daemon with a full audit log, is in `build.zig`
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
   **Pictures and a voice, further.** Both met a real model on 2026-12-24
   (`README.md` has what ran). What that left open, most useful first:
   photographs, and kinds that look alike, for `sort` (the drawn shapes were
   easy: 15 of 15); a second model that reads pictures (InternVL3-1B, kind
   `qwen2`); looking at pictures with all cores, by day, since 3 s a picture
   on two threads is most of the time `sort` takes; and keeping the rows of
   pictures already looked at, so a second `sort` or a training does not look
   again.

   **A real voice** (owner 2026-12-24: "Voice first"). The model's own
   library is not needed for it, and neither are PyTorch or Whisper. Read in
   its source on 2026-12-24 (`outetts` 0.4.4, `version/v3/audio_processor.py`
   and `dac/interface.py`): a profile is the codes of the sound codec's
   encoder, three measurements of the sound (how loud, how bright, how high)
   and the time of each word; sound is the codec's decoder. So what it takes
   is the codec's weights (`weights_24khz_1.5kbps_v1.0.pth`, 296 MB, of
   `ibm-research/DAC.speech.v1.0` on Hugging Face) and the codec written out:
   convolutions, the two code books, and the loudness rule the library
   applies before and after (to -18 LUFS). The library itself asks for
   twenty-eight packages, among them one that plays sound. Where the time of
   each word comes from: a voice that Windows has built in reports where
   each word starts when it speaks into a file (`System.Speech`,
   `SpeakProgress`), which stands in for Whisper as long as the voice is
   such a one. A person's recording needs the times from elsewhere.
   **Where it stands:** done for a built-in voice, on 2026-12-24, and since
   that evening with the codec in the program, from recordings to a sound
   file (see "State"). What is left, most useful first:
   - **The owner listens.** Sound files were sent to them twice; nobody has
     heard what the model says, and by rule nothing is played on this PC.
   - **A person's voice.** The owner would read the 84 sentences of
     `scripts/voice/sentences.txt` into WAV files, about six minutes, each
     with a text file of its sentence beside it; `word-times.ps1` then finds
     the words (measured on the two built-in voices only), and the three
     commands do the rest. Unknown: how well the recogniser finds the words
     of a person, and whether an hour of training is enough for a voice that
     is not the same every time.
   - A real model, the real codec weights and a training on a Mac or
     another ARM computer: only the tests have run there.
   - Speed. A sentence takes about five times as long to say as it lasts
     (16 to 24 s for 3 to 4.5 s, eight threads). Nearly all of it is the
     model writing tokens, two for each 75th of a second and more around
     them; the codec is under a tenth.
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

## Video (begun 2026-12-25)

The training engine learns adapters for Wan, Alibaba's video model, on the
processor alone. `README.md` section 8 has the commands and every number; this is
what someone who works on it has to know besides.

**What is where**

- `src/safetensors.c`: the file format of every video model and adapter, read
  and written.
- `src/wan.c`, `src/wan.h`: the model forwards and backwards, the loss of flow
  matching, a step of Adam, the adapter written and read back. It takes the model
  as safetensors with 32 or 16 bits to a number, finds every size from the
  shapes, and refuses a model with a part it does not know (Wan 2.1's
  picture-to-video models have one, `img_emb`). Wan 2.1 T2V 1.3B and Wan 2.2 TI2V
  5B go through it unchanged; the 14B models were never tried.
- `src/wanlearn.c`: the lesson. Reads the files, draws a clip, a time and a
  noise for each step, holds clips back, writes every fifty steps.
- `cmd_finetune_wan` in `src/main.c`: the command, `mediatoros finetune --wan`.
- `tests/wan_time.c`: a tool that times a step on a model of made-up numbers
  with a real one's sizes (no download), answers a clip with a real model, and
  trains the same way as the command while every size is told it by hand.
  `tests/wan.cmake` holds the command's files against that tool's, byte for byte.
- `scripts/video/`: what is not here yet and is done by stable-diffusion.cpp
  (release `master-1307-0a45f1e`): coding pictures, reading texts, making the
  clip. `against-sdcpp.py` holds the engine against that library on a real
  model; it is no part of the tests, which need no download.

**How sure the arithmetic is.** The tests hold the engine against the same sums
written the long way in double precision, and its slopes against the loss. Both
were written from one reading of Wan's source, so a misreading would be in
both; the real models settled that. Engine and library answer 0.02 to 0.12
percent apart on the 1.3B, and 0.02 to 0.10 on the 5B for a picture, 0.22 for
a small clip. Most of that is the library rounding to 16 bits in places (with
its fast attention off and its weights widened the 1.3B comes to 0.05); the
last 0.04 percent on the 1.3B and 0.09 on the clip are not traced. A time that
is off by one in a thousand shows as 0.3.

**Traps, each of which cost a run**

- *Build with `-Doptimize=ReleaseFast` before a long run.* The plain build
  takes 22 to 25 s for a step that takes 15.6 s with it.
- *Keep the training to one kind of core.* On a processor with large and small
  cores a step took 35 to 38 s over both and 13.1 s on the large ones.
- *Numbers too small to count.* Slopes below 1.2e-38 made one matrix eight times
  slower than its twin. `an_tk_calm` in `tkernel.c` has them count as nothing
  while the engine works.
- *The library counts a tensor's sides from the last.* Texts joined on the wrong
  side make a file with as many numbers as it should have and nothing in the
  right place. The training reads what a NumPy file says of its sides and
  refuses one that does not end as it is read.
- *`video::save` in the library's scripts refuses the empty `audio` that its own
  example passes,* and `image::save` wants whole numbers of 8 bits. A script that
  fails at its last line has thrown the sampling away: try the writing first.
- *The 5B makes no small clips.* At 448 by 256 a picture is good and 17 frames are
  noise, so a clip of that size is no test of anything on that model. Turning 17
  frames of 832 by 480 back into pictures held 21.7 GB.
- *The loss from noise alone is not what tells whether a shape will be drawn.*
  After 300 steps on two words it had fallen well and the pictures had each
  kind's colour and no shape. The loss where the picture shows through the noise
  told it (0.046, against 0.029 and 0.013 in the runs that drew the disc).

**What was tried, in short:** a drawn disc for one made-up word, on both models;
two words for two kinds of drawn picture (300 steps were too few, 600 enough);
drawn clips of 17 frames, whose movement shows in the library's clip; and one
style from twenty real prints, which missed the mark set for it beforehand
(both readers, language models, chose the adapter in five of eight pairs; seven were asked for).
No filmed clip and no person's judgement yet.

**Not tested:** what the command says when the system stops the training (the text
fine-tuning's code with other words); that the default of 200 steps is a good
one; a step on ARM with a real model. For the 5B the times to learn at are
drawn as for the small model (`SHIFT` is 3 in `src/wanlearn.c`; its makers use 5
when it makes a clip), and which is better was not measured.

**Run on 2027-01-01, as it came into zigworks:** Windows with Zig 85 of 85 steps
and with Visual Studio 2022 35 of 35 tests; the unit tests under WSL 77 of 77
steps, in Debug and ReleaseSafe; the checks `speak`, `voice`, `pictures`,
`finetune`, `run` and `wan` against the Linux build. It compiles for macOS on
both processors and for Linux on ARM. It had not run on a Mac yet.

**Open, in this order:** a style that carries to every subject (more steps, or
more kinds of subject); filmed clips; the picture coder's way in and the text
reader in C, so that training needs no other program and the command can take a
folder of pictures; starting a clip from a picture on the 5B, which gives every
place a time of its own where the engine gives one to the whole clip; larger and
longer clips. Running stays a library's work, as with llama.cpp.

## Known gaps

- `generate` chooses with chance only when asked (`--temp`). With a speech
  model and without it, the same two sound codes come over and over (seen
  2026-12-24); with the settings of the model's library OuteTTS writes a whole
  line and ends it. The draws are this program's own (`src/pick.c`): the rules
  are llama.cpp's, the numbers drawn are not, so a seed here and the same seed
  in llama.cpp's tools give different texts. Only tokens chosen count for the
  repeat rule, not the text given: llama.cpp's own tools count that text too.
- `sort` and `tell` look at every picture anew on each run, 3 s each on two
  threads with SmolVLM-256M. Nothing keeps the rows of a picture between runs.
- The tests' stand-in for llama.cpp gave a model its row width also when the
  model was opened for its words alone, and wrote one chat format only; the
  real library does neither, and two faults stayed hidden until a real model
  was tried. The stand-in now does as the library does in both. Other places
  where it is kinder than the library are not known, and are to be expected.
- The background copy of a training puts itself at the lowest priority
  outright (`setpriority`, in `src/giveway.c`). Until 2026-12-23 it lowered its
  priority by 19 (`nice`), which is not the lowest for a program started at a
  raised one: on GitHub's Mac, where jobs start raised, the copy stayed above
  the usual priority and `test_giveway` failed. Found by the Mac session. The
  test tries it from a raised priority only where it may raise its own and come
  back, which root may: under WSL here it does, in most other places it cannot.
  The copy in PR 80 has the repair as `997f43dd`, put in by the other session
  from the Mac's note; `src/giveway.c` is the same file in both. That check
  from a raised priority is only here and goes to zigworks with pictures and a
  voice, so that PR 80 is not held up by one more round.
- `tests/test_tune.c` ran out of stack when built with Visual Studio (without
  optimizing it keeps 64 KB for every made-up model a function hands back, and
  the checks added on 2026-12-23 made that more than 1 MB). Repaired on the
  branch `media` the same day; the Visual Studio build had not been run between.
  Carried over to the copy in PR 80 of zigworks as commit `61e0d156`, pushed
  by the other session on 2026-12-23 (the branch stood at `b41371e0` then).
- Pictures were tried with one real model on drawn shapes; no photographs.
  A voice was trained once, on a voice Windows has built in, and measured:
  no person's voice, and nobody has heard the result. The two measures can
  both be met by sound that is unpleasant to hear.
- `scripts/voice/` is not in any test round. `check-codec.py` is its only
  check with a verdict: of 18 mistakes planted in `dac.py` it noticed 17, and
  the other changes nothing. A mistake in `profiles.py`, `speak.py` or the
  measuring scripts is noticed by nothing but results that look wrong.
  `dac.py` is what the program's codec is checked against, so a mistake the
  two share is noticed by neither; what speaks against one is that the
  NumPy codec gives back the profile the real codec made, and that the
  trained voice measures as the voice.
- The codec in the program was compared with the real one only through
  `dac.py`, on one PC, with AVX2. On ARM and on a processor without AVX it
  has only been compiled.
- `word-times.ps1` was measured on two voices that Windows has built in.
  They speak evenly and clearly; a person does not, and no recording of a
  person was tried.
- The text rules of `voice` do a small part of what Unicode calls NFKC: spaces,
  full-width letters and a few signs. A letter followed by a loose accent is
  not joined into one letter, and text read in the wrong character set is not
  mended (the library uses `ftfy` for that). What counts as a letter beyond
  ASCII is roughly right, not by the tables.
- A speaker profile of twenty seconds is a line of about 3,000 tokens. The
  engine has not trained on steps that long; time and memory for it were not
  measured.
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
| `src/sort.c`, `pictures.c`, `voice.c` | The layer that tells kinds of pictures apart; folders and lists of pictures, their rows, the pictures of a training; a voice: profiles out of recordings, lines to train on, what the model is asked to say |
| `src/pth.c`, `dac.c`, `sound.c` | A weights file of PyTorch read without running it; the sound codec (DAC), sound to tokens and back; sound files, another rate, loudness and the measurements of a word |
| `src/pick.c` | Which token comes next, chosen with chance: llama.cpp's rules, this program's own draws. |
| `scripts/voice/` | Beside the program: the codec a second time in NumPy (`dac.py`), which the program's is checked against and which makes the tests' small codec; recordings of a built-in Windows voice, word times for a recording, and measuring a voice without hearing it. |
| `src/files.c`, `threads.c` | Paths and reading files safely; threads, per platform |
| `src/tools.c`, `rpc.c`, `approve.c`, `sandbox.c` | Tools, permissions, audit; JSON-RPC; approvals; sandbox |
| `src/main.c` | The `mediatoros` command |
| `tests/`, `examples/`, `profiles/` | Tests; sample policies, trace and training text; sample machines |
