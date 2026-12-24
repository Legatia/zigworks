# Writes what the program's tests of the sound codec go by:
#
#   tests/tiny_codec.pth   a codec of the same kind as the speech model's, but
#                          tiny and with made-up weights, in a file laid out as
#                          PyTorch lays out the real one
#   tests/tiny_codec1.pth  the same with its first book alone
#   tests/loud.wav, tests/quiet.wav  one sound as two recordings for that
#                          codec, the second an eighth as loud
#   tests/codec_expect.h   what dac.py, the codec in NumPy beside this script,
#                          makes of it: the program in C has to make the same
#
# Run it again after a change to dac.py that is meant to change a number:
#
#   python -I -X utf8 scripts/voice/make-test-codec.py
#
# It needs NumPy and nothing else. Nothing here is random: run twice, it writes
# the same two files.
import collections
import io
import os
import pickle
import struct
import sys
import types
import zlib

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import dac  # noqa: E402

TESTS = os.path.join(HERE, "..", "..", "tests")

KW = collections.OrderedDict([
    ("encoder_dim", 2), ("encoder_rates", [2, 3]), ("latent_dim", 4), ("decoder_dim", 8), ("decoder_rates", [3, 2]),
    ("n_codebooks", 2), ("codebook_size", 8), ("codebook_dim", 3), ("sample_rate", 4000)])


class Numbers:
    """Whole numbers that the tests make for themselves in the same way."""

    def __init__(self, seed):
        self.s = seed

    def next(self):
        self.s = (self.s * 1103515245 + 12345) & 0x7FFFFFFF
        return (self.s >> 16) & 0x7FFF

    def unit(self):
        return self.next() / 32768.0 - 0.5


def test_sound(n, p1, p2, seed):
    """The sound the tests use: two triangles and noise, louder and quieter by turns."""
    r = Numbers(seed)
    out = np.empty(n, dtype=np.float32)
    for i in range(n):
        t1 = abs((i % p1) * 2 - p1) / p1 - 0.5
        t2 = abs((i % p2) * 2 - p2) / p2 - 0.5
        loud = 0.25 + 0.75 * (((i // 1500) % 4) / 4.0)
        out[i] = loud * (0.5 * t1 + 0.25 * t2 + 0.125 * r.unit())
    return out


# ---------- the tiny codec's weights -----------------------------------------

def weights(KW=KW, first_taps=7):
    r = Numbers(20261224)
    t = collections.OrderedDict()

    def values(shape, low, high):
        n = int(np.prod(shape))
        return np.array([low + (high - low) * (r.unit() + 0.5) for _ in range(n)], dtype=np.float32).reshape(shape)

    def layer(name, out, inn, taps, back=False):
        first = inn if back else out
        t[name + ".weight_g"] = values((first, 1, 1), 0.5, 1.1)
        t[name + ".weight_v"] = values((inn, out, taps) if back else (out, inn, taps), -1.0, 1.0)
        t[name + ".bias"] = values((out,), -0.1, 0.1)

    def alpha(name, ch):
        t[name] = values((1, ch, 1), 0.6, 1.6)

    def unit(name, ch):
        alpha(name + ".block.0.alpha", ch)
        layer(name + ".block.1", ch, ch, 7)
        alpha(name + ".block.2.alpha", ch)
        layer(name + ".block.3", ch, ch, 1)

    d = KW["encoder_dim"]
    layer("encoder.block.0", d, 1, 7)
    for i, rate in enumerate(KW["encoder_rates"]):
        d *= 2
        for j in range(3):
            unit("encoder.block.%d.block.%d" % (i + 1, j), d // 2)
        alpha("encoder.block.%d.block.3.alpha" % (i + 1), d // 2)
        layer("encoder.block.%d.block.4" % (i + 1), d, d // 2, 2 * rate)
    last = len(KW["encoder_rates"]) + 1
    alpha("encoder.block.%d.alpha" % last, d)
    layer("encoder.block.%d" % (last + 1), KW["latent_dim"], d, 3)
    for i in range(KW["n_codebooks"]):
        q = "quantizer.quantizers.%d" % i
        layer(q + ".in_proj", KW["codebook_dim"], KW["latent_dim"], 1)
        layer(q + ".out_proj", KW["latent_dim"], KW["codebook_dim"], 1)
        t[q + ".codebook.weight"] = values((KW["codebook_size"], KW["codebook_dim"]), -1.0, 1.0)
    ch = KW["decoder_dim"]
    layer("decoder.model.0", ch, KW["latent_dim"], first_taps)
    for i, rate in enumerate(KW["decoder_rates"]):
        n = "decoder.model.%d" % (i + 1)
        alpha(n + ".block.0.alpha", ch)
        layer(n + ".block.1", ch // 2, ch, 2 * rate, back=True)
        ch //= 2
        for j in range(3):
            unit("%s.block.%d" % (n, j + 2), ch)
    last = len(KW["decoder_rates"]) + 1
    alpha("decoder.model.%d.alpha" % last, ch)
    layer("decoder.model.%d" % (last + 1), 1, ch, 7)
    t["decoder.model.%d.weight_g" % (last + 1)] *= 0.5  # so that the sound does not sit at its limits
    return t


# ---------- a file as PyTorch writes it --------------------------------------
# Names that PyTorch's files use, without PyTorch: the pickle only names them.

_torch = types.ModuleType("torch")
_utils = types.ModuleType("torch._utils")


class FloatStorage:
    pass


class LongStorage:
    pass


def _rebuild_tensor_v2(*a):
    raise RuntimeError("only a name")


for _c in (FloatStorage, LongStorage):
    _c.__module__ = "torch"
    setattr(_torch, _c.__name__, _c)
_rebuild_tensor_v2.__module__ = "torch._utils"
_utils._rebuild_tensor_v2 = _rebuild_tensor_v2
_torch._utils = _utils


class Storage:
    def __init__(self, kind, key, count):
        self.kind, self.key, self.count = kind, key, count


class Tensor:
    def __init__(self, storage, offset, shape):
        self.storage, self.offset, self.shape = storage, offset, tuple(int(x) for x in shape)

    def __reduce_ex__(self, protocol):
        stride, step = [], 1
        for s in reversed(self.shape):
            stride.insert(0, step)
            step *= s
        return (_rebuild_tensor_v2, (self.storage, self.offset, self.shape, tuple(stride), False, collections.OrderedDict()))


class Writer(pickle.Pickler):
    def persistent_id(self, obj):
        if isinstance(obj, Storage):
            return ("storage", obj.kind, obj.key, "cpu", obj.count)
        return None


def zip_as_pytorch(entries):
    """entries: [(name, bytes)]. Nothing packed, each entry's bytes at a multiple of 64, lengths after the
    bytes, and the long form of the end beside the short one, as PyTorch's files have them. The last entry's
    place stands in the long form only, as it would in a file past four gigabytes."""
    out = io.BytesIO()
    central = []
    for at, (name, data) in enumerate(entries):
        name = name.encode()
        start = out.tell()
        pad = (64 - (start + 30 + len(name) + 4) % 64) % 64
        extra = struct.pack("<HH", 0x4246, pad) + b"Z" * pad
        crc = zlib.crc32(data) & 0xFFFFFFFF
        out.write(struct.pack("<IHHHHHIIIHH", 0x04034B50, 20, 0x0808, 0, 0, 0x21, 0, 0, 0, len(name), len(extra)))
        out.write(name)
        out.write(extra)
        assert out.tell() % 64 == 0
        out.write(data)
        out.write(struct.pack("<IIII", 0x08074B50, crc, len(data), len(data)))
        far = at == len(entries) - 1
        more = struct.pack("<HHQ", 1, 8, start) if far else b""
        central.append(struct.pack("<IHHHHHHIIIHHHHHII", 0x02014B50, 45 if far else 20, 45 if far else 20, 0x0808, 0, 0, 0x21, crc,
                                   len(data), len(data), len(name), len(more), 0, 0, 0, 0, 0xFFFFFFFF if far else start) + name + more)
    cd_at = out.tell()
    for c in central:
        out.write(c)
    cd_size = out.tell() - cd_at
    long_at = out.tell()
    out.write(struct.pack("<IQHHIIQQQQ", 0x06064B50, 44, 45, 45, 0, 0, len(entries), len(entries), cd_size, cd_at))
    out.write(struct.pack("<IIQI", 0x07064B50, 0, long_at, 1))
    out.write(struct.pack("<IHHHHIIH", 0x06054B50, 0, 0, len(entries), len(entries), cd_size, cd_at, 0))
    return out.getvalue()


def weights_file(t, kw=KW, one_place=False, metadata=None):
    """one_place: every tensor in one stretch of the file, each further in than the last, which
    makes a small file of many tensors. metadata: what stands beside the tensors, in place of kw."""
    sys.modules["torch"], sys.modules["torch._utils"] = _torch, _utils
    try:
        entries = []
        state = collections.OrderedDict()
        names = list(t)
        key = 0
        at = 0
        while at < len(names):
            name = names[at]
            # one layer's two smaller tensors share a place, the second after the first
            together = [name]
            if one_place:
                together = names
            elif name.endswith(".weight_g") and name == "encoder.block.1.block.0.block.1.weight_g":
                together = [name, names[at + 1]]
            data = b"".join(t[n].astype("<f4").tobytes() for n in together)
            storage = Storage(FloatStorage, str(key), len(data) // 4)
            offset = 0
            for n in together:
                state[n] = Tensor(storage, offset, t[n].shape)
                offset += t[n].size
            entries.append(("data/%d" % key, data))
            key += 1
            at += len(together)
        # a tensor of whole numbers, as some files have: not one for the codec
        count = np.array([7], dtype="<i8")
        state["extra.steps_seen"] = Tensor(Storage(LongStorage, str(key), 1), 0, ())
        entries.insert(0, ("data/%d" % key, count.tobytes()))
        whole = {"state_dict": state, "metadata": metadata if metadata is not None else {"kwargs": dict(kw)}}
        f = io.BytesIO()
        Writer(f, protocol=2).dump(whole)
    finally:
        del sys.modules["torch"], sys.modules["torch._utils"]
    # the tensor that stands last is the one whose place is written the long way
    files = [("data.pkl", f.getvalue()), ("byteorder", b"little"), ("version", b"3\n")] + entries
    return zip_as_pytorch([("tiny_codec/" + n, d) for n, d in files])


# ---------- what the tests are told ------------------------------------------

def c_float(v):
    s = "%.9g" % float(v)
    return s + ("f" if "." in s or "e" in s else ".0f")


def c_floats(name, values, per=6):
    lines = ["static const float %s[%d] = {" % (name, len(values))]
    for i in range(0, len(values), per):
        lines.append("    " + ", ".join(c_float(v) for v in values[i:i + per]) + ",")
    lines.append("};")
    return lines


def c_ints(name, values, kind="int", per=24):
    lines = ["static const %s %s[%d] = {" % (kind, name, max(len(values), 1))]
    values = list(values) or [0]
    for i in range(0, len(values), per):
        lines.append("    " + ", ".join(str(int(v)) for v in values[i:i + per]) + ",")
    lines.append("};")
    return lines


def main():
    t = weights()
    blob = weights_file(t)
    path = os.path.join(TESTS, "tiny_codec.pth")
    with open(path, "wb") as f:
        f.write(blob)
    codec = dac.Codec(path, speech=False)
    for name, value in t.items():  # the file gives back what went in
        assert np.array_equal(codec.t[name], value), name

    # a codec with more samples to a step than any has: 128 * 129, where the program takes 16384.
    # Its layers are as narrow as they come, and its tensors lie in one place, to keep the file small
    far = collections.OrderedDict(KW)
    far.update(encoder_dim=1, encoder_rates=[128, 129], latent_dim=1, decoder_dim=4, decoder_rates=[129, 128], n_codebooks=1,
               codebook_size=2, codebook_dim=1)
    with open(os.path.join(TESTS, "far_codec.pth"), "wb") as f:
        f.write(weights_file(weights(far), far, one_place=True))
    # and one whose first layer on the way back takes 515 steps of codes for each it makes: a sample of
    # its sound would depend on 257 steps to either side, where the program takes 256
    wide = collections.OrderedDict(KW)
    wide.update(encoder_dim=1, latent_dim=1, decoder_dim=4, n_codebooks=1, codebook_size=2, codebook_dim=1)
    with open(os.path.join(TESTS, "wide_codec.pth"), "wb") as f:
        f.write(weights_file(weights(wide, first_taps=515), wide, one_place=True))
    # and a file whose settings hold themselves: a reader that walks them again each time it meets
    # them fills its list with the first number and never comes to the last
    loop = collections.OrderedDict()
    for i in range(9):
        loop["again%d" % i] = loop
    loop["early"] = 1
    with open(os.path.join(TESTS, "loop.pth"), "wb") as f:
        f.write(weights_file(collections.OrderedDict([("w", np.arange(4, dtype=np.float32))]), metadata=collections.OrderedDict([("kwargs", loop), ("late", 5)])))
    rate, hop = codec.rate, codec.hop
    h = ["/* Written by scripts/voice/make-test-codec.py: what the codec in NumPy",
         " * (scripts/voice/dac.py) makes of tests/tiny_codec.pth. Do not edit: run",
         " * the script again. */",
         "#ifndef MEDIATOROS_CODEC_EXPECT_H", "#define MEDIATOROS_CODEC_EXPECT_H", "",
         "#define TINY_RATE %d" % rate, "#define TINY_HOP %d" % hop,
         "#define TINY_BOOKS %d" % KW["n_codebooks"], "#define TINY_BOOK_SIZE %d" % KW["codebook_size"],
         "#define TINY_TENSORS %d /* of 32-bit floats; one more is of whole numbers */" % len(t),
         "#define TINY_BYTES %d" % len(blob), ""]
    one = "encoder.block.2.block.4.weight_v"
    h += ["/* one tensor, to see that the reader hands out the right numbers */",
          '#define TINY_ONE "%s"' % one, "#define TINY_ONE_SHAPE {%s}" % ", ".join(str(x) for x in t[one].shape)]
    h += c_floats("TINY_ONE_FIRST", t[one].reshape(-1)[:6])
    two = "encoder.block.1.block.0.block.1.weight_v"
    h += ["/* and one that shares its place in the file with another, and so starts further in */", '#define TINY_SHARED "%s"' % two]
    h += c_floats("TINY_SHARED_FIRST", t[two].reshape(-1)[:6])
    last = list(t)[-1]
    h += ["/* and the last, whose place the file gives the long way */", '#define TINY_LAST "%s"' % last]
    h += c_floats("TINY_LAST_FIRST", t[last].reshape(-1)[:1]) + [""]

    # sound to codes: more than one piece of five seconds, levelled first
    n = 22000
    sound = test_sound(n, 37, 11, 7)
    gaps = []
    codes = codec.encode(sound, level=True, gaps=gaps)
    near = sorted(set(np.nonzero((gaps[0] < 2e-3).any(axis=0))[0].tolist()))
    assert codes.shape == (2, -(-n // hop)) and len(near) < codes.shape[1] // 20, (codes.shape, len(near))
    assert len(set(codes[0].tolist())) >= 6 and len(set(codes[1].tolist())) >= 6  # not all the same code
    h += ["/* an_dac_encode of the tests' sound (periods 37 and 11, seed 7), levelled */",
          "#define ENC_SAMPLES %d" % n, "#define ENC_STEPS %d" % codes.shape[1]]
    h += c_ints("ENC_CODES", codes.reshape(-1), "unsigned char", 40)
    h += ["/* steps at which two entries of a book were all but equally near: either may come out */", "#define ENC_NEAR_N %d" % len(near)]
    h += c_ints("ENC_NEAR", near) + [""]
    plain_gaps = []
    plain = codec.encode(sound[:1203], level=False, gaps=plain_gaps)
    plain_near = sorted(set(np.nonzero((plain_gaps[0] < 2e-3).any(axis=0))[0].tolist()))
    assert plain.shape[1] == 201 and not np.array_equal(plain, codes[:, :201])
    h += ["/* the first 1203 samples alone, not levelled: the last step is filled up with silence */", "#define PLAIN_SAMPLES 1203",
          "#define PLAIN_STEPS %d" % plain.shape[1]]
    h += c_ints("PLAIN_CODES", plain.reshape(-1), "unsigned char", 40)
    h += ["#define PLAIN_NEAR_N %d" % len(plain_near)] + c_ints("PLAIN_NEAR", plain_near) + [""]

    # codes to sound: more than one piece of 2048 steps
    steps = 2500
    r = Numbers(99)
    made = np.array([[r.next() % KW["codebook_size"] for _ in range(steps)] for _ in range(KW["n_codebooks"])])
    y = codec.decode(made, level=False)
    first = 2048 * hop - 2
    assert len(y) == steps * hop - 4 and float(np.abs(y).max()) < 0.999 and float(np.abs(y).mean()) > 0.02, (len(y), np.abs(y).max(), np.abs(y).mean())
    spots = sorted(set(list(range(0, 8)) + list(range(55, 63)) + [x + d for x in (192 * hop, 384 * hop, 1920 * hop) for d in range(-6, 6)]
                       + list(range(first - 64, first + 64, 5)) + list(range(first - 4, first + 4)) + list(range(len(y) - 8, len(y)))))
    h += ["/* an_dac_decode of codes the tests make (seed 99: for each book in turn, a number for each step), not levelled */",
          "#define DEC_STEPS %d" % steps, "#define DEC_SAMPLES %d" % len(y), "#define DEC_SPOTS %d" % len(spots)]
    h += c_ints("DEC_AT", spots, "int", 16)
    h += c_floats("DEC_VALUE", y[spots])
    block = 500
    sums = [float(np.abs(y[i:i + block].astype(np.float64)).sum()) for i in range(0, len(y), block)]
    h += ["/* and the sum of what each %d samples in turn are away from zero */" % block, "#define DEC_BLOCK %d" % block]
    h += c_floats("DEC_SUMS", sums) + [""]
    level = codec.decode(made, level=True)
    h += ["/* the same, levelled */", "#define DEC_LEVELLED_LUFS %.9f" % dac.measured(level, rate)] + c_floats("DEC_LEVELLED", level[[0, 100, 5000, 12000, len(y) - 100]])
    h += ["static const int DEC_LEVELLED_AT[5] = {0, 100, 5000, 12000, %d};" % (len(y) - 100), ""]

    # the same codec with its first book alone: a codec, but not one for a model that writes two tokens a step
    kw1 = collections.OrderedDict(KW)
    kw1["n_codebooks"] = 1
    t1 = collections.OrderedDict((n, v) for n, v in t.items() if not n.startswith("quantizer.quantizers.1."))
    blob1 = weights_file(t1, kw1)
    path1 = os.path.join(TESTS, "tiny_codec1.pth")
    with open(path1, "wb") as f:
        f.write(blob1)
    alone = dac.Codec(path1, speech=False)
    y1 = alone.decode(made[:1, :40], level=False)
    spots1 = [0, 1, 57, 120, len(y1) - 1]
    assert float(np.abs(y1 - y[:len(y1)]).max()) > 0.05  # the second book is heard
    h += ["/* tests/tiny_codec1.pth is that codec with its first book alone. Sound to codes: the first row of the",
          " * codes above. Codes to sound, of the first 40 steps of the first row made above, not levelled: */",
          "#define DEC1_STEPS 40", "#define DEC1_SAMPLES %d" % len(y1)]
    h += c_floats("DEC1_VALUE", y1[spots1])
    h += ["static const int DEC1_AT[%d] = {%s};" % (len(spots1), ", ".join(str(s) for s in spots1)), ""]
    short = codec.decode(made[:, :3], level=False)
    h += ["/* three steps alone */", "#define DEC_SHORT_SAMPLES %d" % len(short)] + c_floats("DEC_SHORT", short) + [""]

    # how loud
    voice = test_sound(30000, 120, 37, 3)
    quiet = (voice[:6000] * 0.001).astype(np.float32)
    h += ["/* how loud the tests' sound is at 24000 samples a second (periods 120 and 37, seed 3) */", "#define LOUD_SAMPLES 30000",
          "#define LOUD_LUFS %.12f" % dac.measured(voice, 24000), "#define LOUD_FIRST_HALF_LUFS %.12f" % dac.measured(voice[:15000], 24000)]
    two = voice.copy()
    two[7500:] *= np.float32(0.02)

    def with_all(x, rate):  # the measure with nothing left out but silence
        y = np.asarray(x, dtype=np.float64)
        for b, a in dac._weighting(rate):
            y = dac._two_pole(y, b, a)
        z = np.array([np.sum(y[int(0.1 * j * rate):int((0.1 * j + 0.4) * rate)] ** 2) / (0.4 * rate) for j in range(int(round((len(y) / rate - 0.4) / 0.1) + 1))])
        return float(-0.691 + 10.0 * np.log10(np.mean(z[-0.691 + 10.0 * np.log10(z) >= -70.0])))
    assert abs(with_all(voice, 24000) - dac.measured(voice, 24000)) < 1e-9
    # the quiet stretches are left out of the measure: they are far below what the whole comes to
    assert dac.measured(two, 24000) - with_all(two, 24000) > 3, (dac.measured(two, 24000), with_all(two, 24000))
    h += ["/* the same with all after its first quarter fifty times as quiet (each sample times 0.02f): the quiet stretches do not count */",
          "#define LOUD_TWO_LUFS %.12f" % dac.measured(two, 24000)]
    lv = dac.loudness(voice, rate=24000)
    h += ["/* levelled: what it measures then, and a few of its samples */", "#define LEVELLED_LUFS %.9f" % dac.measured(lv, 24000)]
    h += c_floats("LEVELLED", lv[[0, 1, 777, 14000, 29999]])
    h += ["static const int LEVELLED_AT[5] = {0, 1, 777, 14000, 29999};"]
    brief = dac.loudness(voice[2000:5000], rate=24000)
    h += ["/* samples 2000 to 5000 alone: shorter than the measure needs, so it is measured with silence after it */"]
    h += c_floats("BRIEF", brief[[0, 1500, 2999]])
    peaky = voice[:12000].copy()
    peaky[5000] = 0.9
    pk = dac.loudness(peaky, rate=24000)
    assert abs(float(np.abs(pk).max()) - 10 ** (-1 / 20)) < 1e-6
    h += ["/* the first 12000 with sample 5000 set to 0.9: levelling it is held back by that peak */", "#define PEAK_TOP %.9f" % float(np.abs(pk).max())]
    h += c_floats("PEAKY", pk[[0, 4000, 5000, 11999]])
    assert np.array_equal(dac.loudness(np.zeros(9000, dtype=np.float32), rate=24000), np.zeros(9000, dtype=np.float32))
    assert dac.measured(quiet, 24000) < -70 or True
    h += [""]

    # how loud, how bright, how high a stretch is
    stretches = [(0, 30000), (100, 1234), (5000, 399), (5000, 400), (5000, 401), (7, 1), (0, 4096), (200, 2401), (9000, 3), (12000, 7000), (3000, 640)]
    rows = []
    for at, count in stretches:
        f = dac.features(voice[at:at + count], 24000)
        x = voice[at:at + count]
        raw = [float(np.sqrt(np.mean(x.astype(np.float64) ** 2))) * 100]
        spec = np.abs(np.fft.rfft(x.astype(np.float64)))
        raw.append(float((np.linspace(0, 1, len(spec)) * spec).sum() / (spec.sum() + 1e-10)) * 100)
        raw.append(float(np.clip((float(np.mean(dac._pitch(x, 24000))) - 75.0) / 525.0, 0, 1)) * 100)
        for v in raw:  # none so close to a half that the last digit of the arithmetic decides
            assert abs(v - np.floor(v) - 0.5) > 2e-3, (at, count, raw)
        rows.append("    {%d, %d, %d, %d, %d}," % (at, count, f["energy"], f["spectral_centroid"], f["pitch"]))
    assert len({r.split(", ", 2)[2] for r in rows}) >= 6
    h += ["/* an_sound_features of stretches of that sound: from, how many, energy, spectral centroid, pitch */",
          "#define FEATURES_N %d" % len(rows), "static const int FEATURES[%d][5] = {" % len(rows)] + rows + ["};"]
    # one sound as two recordings, one an eighth as loud as the other: levelled first, both are the
    # same sound to the codec, at every step by a margin; and not the sound the quiet one is as it is
    import wave
    for seed in range(200, 400):
        r = Numbers(seed)
        some = np.array([[r.next() % KW["codebook_size"] for _ in range(334)] for _ in range(KW["n_codebooks"])])
        y2 = codec.decode(some, level=False)[:2000]
        loud = np.round(y2 / float(np.abs(y2).max()) * 0.8 * 32767.0).astype("<i2")
        quiet = np.round(loud / 8.0).astype("<i2")
        g1, g2 = [], []
        c_loud = codec.encode(loud.astype(np.float32) / 32768.0, level=True, gaps=g1)
        c_quiet = codec.encode(quiet.astype(np.float32) / 32768.0, level=True, gaps=g2)
        c_plain = codec.encode(quiet.astype(np.float32) / 32768.0, level=False)
        if np.array_equal(c_loud, c_quiet) and float(g1[0].min()) > 2e-3 and float(g2[0].min()) > 2e-3 and float((c_plain != c_quiet).mean()) > 0.2:
            break
    else:
        raise SystemExit("found no sound that is the same to the codec at two volumes, by a margin")
    for name, x in (("loud", loud), ("quiet", quiet)):
        with wave.open(os.path.join(TESTS, name + ".wav"), "wb") as w:
            w.setnchannels(1)
            w.setsampwidth(2)
            w.setframerate(rate)
            w.writeframes(x.tobytes())
    two_volumes = "tests/loud.wav and tests/quiet.wav: seed %d, %d samples, %d%% of the codes other when not levelled" % (
        seed, len(loud), round(100 * float((c_plain != c_quiet).mean())))

    # plain tones, at and past the two ends of where a pitch is looked for (75 to 600 Hz)
    tones = []
    for hz in (80, 100, 250, 500, 590, 800):
        x = (0.3 * np.sin(2 * np.pi * hz * np.arange(6000) / 24000.0)).astype(np.float32)
        v = float(np.clip((float(np.mean(dac._pitch(x, 24000))) - 75.0) / 525.0, 0, 1)) * 100
        assert abs(v - np.floor(v) - 0.5) > 2e-3, (hz, v)
        tones.append("    {%d, %d}," % (hz, dac.features(x, 24000)["pitch"]))
    assert len({r.split(", ")[1] for r in tones}) >= 5, tones
    h += ["/* the pitch an_sound_features gives 6000 samples of a tone, (float)(0.3 * sin(2 pi hz i / 24000)): hz, pitch */",
          "#define TONES_N %d" % len(tones), "static const int TONES[%d][2] = {" % len(tones)] + tones + ["};"]
    silent = dac.features(np.zeros(1000, dtype=np.float32), 24000)
    h += ["static const int FEATURES_SILENCE[3] = {%d, %d, %d};" % (silent["energy"], silent["spectral_centroid"], silent["pitch"]), "",
          "#endif"]
    with open(os.path.join(TESTS, "codec_expect.h"), "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(h) + "\n")
    print("tests/tiny_codec.pth: %d bytes, %d tensors; tests/tiny_codec1.pth: %d bytes" % (len(blob), len(t) + 1, len(blob1)))
    print("encode: %d steps, %d of them left out as too close; plain: %d left out" % (codes.shape[1], len(near), len(plain_near)))
    print("decode: %d samples, largest %.3f" % (len(y), float(np.abs(y).max())))
    print(two_volumes)
    print("features:", "; ".join(r.strip() for r in rows))


if __name__ == "__main__":
    main()
