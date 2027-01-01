"""Holds MediatorOS's engine for Wan against stable-diffusion.cpp on a real model.

Both are shown the same clip of noise with the same text at the same time, and
the two answers are compared number by number. The library's side is
against-sdcpp.dgl, run by its sd-cli (a build that has `-M dgl`); ours is
`wan_time answer` (zig build wan-time -Doptimize=ReleaseFast).

    python against-sdcpp.py --sd-cli SD-CLI --wan-time WAN_TIME --model WAN.safetensors
        --text-encoder UMT5.gguf --vae VAE.safetensors --work AN-EMPTY-FOLDER
        [--width 416] [--height 240] [--frames 1] [--sigma 1.0] [--seed 7] [--threads 2]
        [--precise] [--adapter-steps N] [--bar PERCENT] [--family wan2_2_ti2v] [--params disk]

--precise has the library widen its weights to 32 bits and leave its fast
attention off; both of those round to 16 bits on the way, and with them out
the two answers come closer. The run fails when the answers are further
apart than --bar, in percent of the answer's usual size: 0.25 unless told,
and 0.08 with --precise. Measured on Wan 2.1 T2V 1.3B on 2026-12-25: 0.02
to 0.12 as the library comes and 0.05 with --precise; a time that is off by
one in a thousand makes 0.3, and the other form of gelu 0.12.

--adapter-steps N goes on to the adapter: our engine learns for N steps from
a made-up clip, writes the adapter, and answers with it; the library is given
the model with that file laid on it (against-sdcpp-adapter.dgl) and answers
the same clip. That holds the file the engine writes against a program that
reads such files. It fails as well when the adapter moved our own answer by
less than 5 percent, since then the two would agree whether or not the file
was read right.

--family wan2_2_ti2v is for Wan 2.2 TI2V 5B, whose picture coder wants sides in
thirty-twos. --params disk has the library read its weights from the file as it
needs them, for a PC that has not the memory to hold them.

Needs nothing but Python: the files are read and written here.
"""

import argparse
import array
import ast
import math
import os
import struct
import subprocess
import sys


def npy(path):
    """A NumPy file of 32-bit numbers: its shape and the numbers in a row."""
    with open(path, "rb") as f:
        data = f.read()
    if data[:6] != b"\x93NUMPY":
        raise SystemExit("%s is not a NumPy file" % path)
    if data[6] == 1:
        size, at = struct.unpack("<H", data[8:10])[0], 10
    else:
        size, at = struct.unpack("<I", data[8:12])[0], 12
    head = ast.literal_eval(data[at:at + size].decode("latin1"))
    if head["descr"] != "<f4" or head["fortran_order"]:
        raise SystemExit("%s: numbers of another kind than expected: %r" % (path, head))
    numbers = array.array("f")
    numbers.frombytes(data[at + size:])
    if sys.byteorder != "little":
        numbers.byteswap()
    return head["shape"], numbers


def plain(path, numbers):
    with open(path, "wb") as f:
        f.write(numbers.tobytes())


def ours_from(path):
    numbers = array.array("f")
    with open(path, "rb") as f:
        numbers.frombytes(f.read())
    return numbers


def apart(theirs, ours):
    """The usual size of theirs, how far ours is from it usually and at most."""
    if len(ours) != len(theirs):
        raise SystemExit("the two answers are not of one size: %d and %d" % (len(ours), len(theirs)))
    n = len(theirs)
    usual = math.sqrt(sum(x * x for x in theirs) / n)
    gap = math.sqrt(sum((x - y) ** 2 for x, y in zip(theirs, ours)) / n)
    return usual, gap, max(abs(x - y) for x, y in zip(theirs, ours))


def main():
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    for name in ("sd-cli", "wan-time", "model", "text-encoder", "vae", "work"):
        p.add_argument("--" + name, required=True)
    p.add_argument("--width", type=int, default=416)
    p.add_argument("--height", type=int, default=240)
    p.add_argument("--frames", type=int, default=1)
    p.add_argument("--sigma", type=float, default=1.0)
    p.add_argument("--seed", type=int, default=7)
    p.add_argument("--threads", type=int, default=2)
    p.add_argument("--precise", action="store_true")
    p.add_argument("--adapter-steps", type=int, default=0)
    p.add_argument("--bar", type=float, default=0)
    p.add_argument("--family", default="wan2", choices=("wan2", "wan2_2_ti2v"))
    p.add_argument("--params", default="", choices=("", "disk"))
    a = p.parse_args()
    sys.stdout.reconfigure(line_buffering=True)
    if a.bar <= 0:
        a.bar = 0.08 if a.precise else 0.25
    sides = 32 if a.family == "wan2_2_ti2v" else 16
    if a.width % sides or a.height % sides or (a.frames - 1) % 4 or not 0 < a.sigma <= 1:
        raise SystemExit("width and height in " + ("thirty-twos" if sides == 32 else "sixteens") + ", frames one more than a multiple of four, sigma above 0 up to 1")

    os.makedirs(a.work, exist_ok=True)
    at = lambda name: os.path.join(a.work, name)
    script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "against-sdcpp.dgl")
    said = {"model_path": a.model, "text_path": a.text_encoder, "vae_path": a.vae, "width": a.width, "height": a.height,
            "frames": a.frames, "sigma": a.sigma, "seed": a.seed, "family": a.family, "params": a.params}
    if a.precise:
        said.update(weights_as="f32", attention="off")
    line = [a.sd_cli, "-M", "dgl", "--script", script, "-t", str(a.threads)]
    for name, value in said.items():
        line += ["--dgl-arg", "%s=%s" % (name, value)]
    for name in ("seen", "after", "text"):
        line += ["--tensor", name, at(name + ".npy")]
    with open(at("library.log"), "wb") as log:
        if subprocess.run(line, stdout=log, stderr=subprocess.STDOUT).returncode != 0:
            raise SystemExit("the library's run failed: see %s" % at("library.log"))

    shape, seen = npy(at("seen.npy"))
    _, after = npy(at("after.npy"))
    text_shape, text = npy(at("text.npy"))
    wide = text_shape[-1]
    rows = max(r + 1 for r in range(len(text) // wide) if any(text[r * wide:(r + 1) * wide]))
    frames, height, width = shape[-3], shape[-2], shape[-1]
    plain(at("seen.f32"), seen)
    plain(at("text.f32"), text[:rows * wide])  # the rows that were said: the engine counts the rest as zeros itself
    ours_line = [a.wan_time, "answer", a.model, str(frames), str(height), str(width), at("seen.f32"), at("text.f32"),
                 repr(1000 * a.sigma)]
    if subprocess.run(ours_line + [at("ours.f32"), "--threads", str(a.threads)]).returncode != 0:
        raise SystemExit("our run failed")
    ours = ours_from(at("ours.f32"))

    theirs = [(s - x) / a.sigma for s, x in zip(seen, after)]
    usual, gap, most = apart(theirs, ours)
    percent = 100 * gap / usual
    print("a clip of %d by %d by %d as the coder has it, %d rows of text said, time %g" % (frames, height, width, rows, 1000 * a.sigma))
    print("the library's answer: %d numbers, usual size %.4f, largest %.4f" % (len(theirs), usual, max(abs(x) for x in theirs)))
    print("ours is apart from it by %.6f usually, which is %.4f %% of the usual size, and by %.6f at most" % (gap, percent, most))
    if not percent <= a.bar:  # also when it is no number
        raise SystemExit("further apart than %g %%" % a.bar)
    if not a.adapter_steps:
        return

    adapter = at("adapter.safetensors")
    line = ours_line + [at("ours-adapter.f32"), "--threads", str(a.threads), "--after", str(a.adapter_steps), adapter]
    if subprocess.run(line).returncode != 0:
        raise SystemExit("our run with the adapter failed")
    with_it = ours_from(at("ours-adapter.f32"))
    usual, gap, _ = apart(ours, with_it)
    moved = 100 * gap / usual
    print("the adapter moves our answer by %.2f %% of its usual size" % moved)
    if not moved >= 5:
        raise SystemExit("which is too little to tell whether the library reads the file as we mean it: more steps")
    script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "against-sdcpp-adapter.dgl")
    line = [a.sd_cli, "-M", "dgl", "--script", script, "-t", str(a.threads), "-v"]
    for name, value in (("model_path", a.model), ("adapter_path", adapter), ("seen_file", at("seen.npy")), ("text_file", at("text.npy")),
                        ("sigma", a.sigma), ("family", a.family), ("params", a.params)):
        line += ["--dgl-arg", "%s=%s" % (name, value)]
    line += ["--tensor", "after", at("after-adapter.npy")]
    with open(at("library-adapter.log"), "wb") as log:
        if subprocess.run(line, stdout=log, stderr=subprocess.STDOUT).returncode != 0:
            raise SystemExit("the library's run with the adapter failed: see %s" % at("library-adapter.log"))
    with open(at("library-adapter.log"), encoding="utf-8", errors="replace") as log:
        for said_line in log:
            if "LoRA tensors have been applied" in said_line:
                print("the library: " + said_line.split("]", 1)[-1].split("---")[0].split(", lora_file_path")[0].strip())
    _, after = npy(at("after-adapter.npy"))
    usual, gap, most = apart([(s - x) / a.sigma for s, x in zip(seen, after)], with_it)
    percent = 100 * gap / usual
    print("with the adapter, ours is apart from the library's by %.6f usually, which is %.4f %% of the usual size, and by %.6f at most"
          % (gap, percent, most))
    if not percent <= a.bar:
        raise SystemExit("further apart than %g %%" % a.bar)


if __name__ == "__main__":
    main()
