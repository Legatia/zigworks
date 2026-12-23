# What the comparisons with llama.cpp printed

The README says that the training engine computes what llama.cpp computes,
and gives losses for it. This folder keeps what was printed when that was
tried, so that each of those numbers can be looked up.

- [small-models.txt](small-models.txt): one small made-up model of each of the
  five kinds, and two more of `gemma3`, before training and after forty steps
  with the adapter the engine wrote. Printed by
  `sh scripts/against-llama.sh LIBRARY` with llama.cpp release b13604 on
  Windows 11, on 2026-12-23, at zigworks commit `5b863ce`. The script makes
  it again in under a minute; the last digits can differ from one computer to
  the next.
- [qwen3-0.6b-record.txt](qwen3-0.6b-record.txt): the runs on a real model
  that the README's numbers are from: 3.80380 from both on plain floats,
  3.79939 from llama.cpp on the 4-bit file, 0.056 against 0.057 after six
  steps, and the thirteen ways of storing. A record of 2026-12-23, printed by
  helpers that are not in this repository; the file says what they did.

What is not here:

- A run of `scripts/against-llama.sh` with the real model at the commit
  above. The script takes one (`LIBRARY MODEL QUANTIZE`) and prints the same
  kind of lines as the record, with made-up tokens in place of a text. It was
  run that way on 2026-12-23 and found the two alike, but what it printed was
  not kept. It needs five minutes of a quiet computer and 3 GB of free memory.
- The run in which the engine got the same loss, to 17 digits, from a packed
  file as from llama.cpp's unpacking of it. Nothing of it was kept, and the
  README no longer says so. That unpacked numbers are ggml's to the last bit
  is held by `tests/test_tkernel.c`.
