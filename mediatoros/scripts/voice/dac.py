# The sound codec of OuteTTS 1.0 (DAC, the speech weights of IBM Research),
# written out in NumPy: a recording to sound codes and back.
#
# It needs NumPy and the weights and nothing else:
# weights_24khz_1.5kbps_v1.0.pth of ibm-research/DAC.speech.v1.0 on Hugging
# Face (296 MB). check-codec.py says whether it is the codec.
#
# Written from the published source of the codec (descript-audio-codec,
# dac/model/dac.py, dac/nn/layers.py and dac/nn/quantize.py) and of the speech
# model's library (outetts, dac/interface.py), read in December 2026. Nothing
# of either is run here. The codec's source is under the MIT licence, the
# library's under Apache-2.0, the weights under CDLA-Permissive-2.0.
#
# The weights file is a zip that PyTorch wrote: a pickle that names the
# tensors, and one file of numbers for each. A pickle can run anything, so it
# is read by a reader that knows the four names such a file needs and refuses
# every other.
import collections
import math
import pickle
import zipfile

import numpy as np

RATE = 24000
HOP = 320  # samples for one step of codes: 75 steps a second


# ---------- the weights file ------------------------------------------------

_KINDS = {"FloatStorage": "<f4", "DoubleStorage": "<f8", "HalfStorage": "<f2", "LongStorage": "<i8", "IntStorage": "<i4"}


def _tensor(storage, offset, size, stride, *more):
    size = tuple(int(x) for x in size)
    n = int(np.prod(size)) if size else 1
    want = []
    step = 1
    for s in reversed(size):
        want.insert(0, step)
        step *= s
    if tuple(int(x) for x in stride) != tuple(want):
        raise ValueError("a tensor that is not laid out row after row")
    return storage[offset:offset + n].reshape(size)


def _parameter(data, *more):
    return data


class _Reader(pickle.Unpickler):
    def __init__(self, f, archive, folder):
        super().__init__(f)
        self.archive, self.folder = archive, folder

    def find_class(self, module, name):
        if (module, name) == ("collections", "OrderedDict"):
            return collections.OrderedDict
        if (module, name) == ("torch._utils", "_rebuild_tensor_v2"):
            return _tensor
        if (module, name) == ("torch._utils", "_rebuild_parameter"):
            return _parameter
        if module == "torch" and name in _KINDS:
            return name
        raise pickle.UnpicklingError("the weights file names %s.%s, which this reader does not take" % (module, name))

    def persistent_load(self, pid):
        if not isinstance(pid, tuple) or len(pid) < 5 or pid[0] != "storage" or pid[1] not in _KINDS:
            raise pickle.UnpicklingError("the weights file has a part this reader does not know")
        return np.frombuffer(self.archive.read(self.folder + "data/" + str(pid[2])), dtype=_KINDS[pid[1]])


def read_weights(path):
    """The tensors of a PyTorch weights file as NumPy arrays, and what stands beside them."""
    with zipfile.ZipFile(path) as z:
        names = [n for n in z.namelist() if n.endswith("/data.pkl")]
        if len(names) != 1:
            raise ValueError("not a weights file as PyTorch writes them")
        with z.open(names[0]) as f:
            whole = _Reader(f, z, names[0][:-len("data.pkl")]).load()
    return whole


# ---------- the layers ------------------------------------------------------

def conv(x, w, b, stride=1, pad=0, dilation=1):
    """x: channels by time. w: out by in by taps."""
    out_c, in_c, taps = w.shape
    if pad:
        x = np.pad(x, ((0, 0), (pad, pad)))
    n = (x.shape[1] - dilation * (taps - 1) - 1) // stride + 1
    y = np.empty((out_c, n), dtype=np.float32)
    y[:] = b[:, None]
    for k in range(taps):
        at = k * dilation
        y += w[:, :, k] @ x[:, at:at + stride * (n - 1) + 1:stride]
    return y


def conv_back(x, w, b, stride, pad):
    """The transposed one. w: in by out by taps."""
    in_c, out_c, taps = w.shape
    n = x.shape[1]
    full = np.zeros((out_c, (n - 1) * stride + taps), dtype=np.float32)
    for k in range(taps):
        full[:, k:k + stride * (n - 1) + 1:stride] += w[:, :, k].T @ x
    y = full[:, pad:full.shape[1] - pad]
    y += b[:, None]
    return y


def snake(x, alpha):
    a = alpha.reshape(-1, 1)
    return x + (1.0 / (a + 1e-9)) * np.sin(a * x) ** 2


class Codec:
    def __init__(self, path, speech=True):
        """speech=False: any codec of this kind, such as the tiny one the program's tests use."""
        whole = read_weights(path)
        self.kw = dict(whole["metadata"]["kwargs"])
        self.t = {k: np.asarray(v) for k, v in whole["state_dict"].items()}
        self.enc_rates = [int(r) for r in self.kw["encoder_rates"]]
        self.dec_rates = [int(r) for r in self.kw["decoder_rates"]]
        self.books = int(self.kw["n_codebooks"])
        self.rate = int(self.kw["sample_rate"])
        self.hop = int(np.prod(self.enc_rates))
        if speech and (self.rate != RATE or self.hop != HOP):
            raise ValueError("not the 24 kHz speech codec")
        self._w = {}

    def w(self, name):
        """The weight of a layer: its direction scaled to its length, as the file stores the two apart."""
        if name not in self._w:
            t = self.t
            if name + ".weight_g" in t:
                g, v = t[name + ".weight_g"], t[name + ".weight_v"]
            elif name + ".parametrizations.weight.original0" in t:
                g, v = t[name + ".parametrizations.weight.original0"], t[name + ".parametrizations.weight.original1"]
            else:
                self._w[name] = t[name + ".weight"].astype(np.float32)
                return self._w[name]
            v64 = v.astype(np.float64)
            length = np.sqrt((v64 ** 2).sum(axis=(1, 2), keepdims=True))
            self._w[name] = (g.astype(np.float64) * v64 / length).astype(np.float32)
        return self._w[name]

    def b(self, name):
        return self.t[name + ".bias"].astype(np.float32)

    def unit(self, x, name, dilation):
        y = snake(x, self.t[name + ".block.0.alpha"])
        y = conv(y, self.w(name + ".block.1"), self.b(name + ".block.1"), pad=3 * dilation, dilation=dilation)
        y = snake(y, self.t[name + ".block.2.alpha"])
        y = conv(y, self.w(name + ".block.3"), self.b(name + ".block.3"))
        return x + y

    def encoder(self, x):
        x = conv(x, self.w("encoder.block.0"), self.b("encoder.block.0"), pad=3)
        for i, rate in enumerate(self.enc_rates):
            n = "encoder.block.%d" % (i + 1)
            for j, d in enumerate((1, 3, 9)):
                x = self.unit(x, "%s.block.%d" % (n, j), d)
            x = snake(x, self.t[n + ".block.3.alpha"])
            x = conv(x, self.w(n + ".block.4"), self.b(n + ".block.4"), stride=rate, pad=math.ceil(rate / 2))
        last = len(self.enc_rates) + 1
        x = snake(x, self.t["encoder.block.%d.alpha" % last])
        return conv(x, self.w("encoder.block.%d" % (last + 1)), self.b("encoder.block.%d" % (last + 1)), pad=1)

    def decoder(self, z):
        x = conv(z, self.w("decoder.model.0"), self.b("decoder.model.0"), pad=3)
        for i, rate in enumerate(self.dec_rates):
            n = "decoder.model.%d" % (i + 1)
            x = snake(x, self.t[n + ".block.0.alpha"])
            x = conv_back(x, self.w(n + ".block.1"), self.b(n + ".block.1"), rate, math.ceil(rate / 2))
            for j, d in enumerate((1, 3, 9)):
                x = self.unit(x, "%s.block.%d" % (n, j + 2), d)
        last = len(self.dec_rates) + 1
        x = snake(x, self.t["decoder.model.%d.alpha" % last])
        x = conv(x, self.w("decoder.model.%d" % (last + 1)), self.b("decoder.model.%d" % (last + 1)), pad=3)
        return np.tanh(x)

    def to_codes(self, z, gaps=None):
        """The nearest entry of each code book in turn, each for what the ones before left over.
        gaps: a list that gets, for each book, how much nearer the nearest entry was than the next."""
        left = z
        codes = []
        for i in range(self.books):
            q = "quantizer.quantizers.%d" % i
            e = conv(left, self.w(q + ".in_proj"), self.b(q + ".in_proj")).T.astype(np.float64)
            book = self.t[q + ".codebook.weight"].astype(np.float64)
            e /= np.maximum(np.linalg.norm(e, axis=1, keepdims=True), 1e-12)
            unit = book / np.maximum(np.linalg.norm(book, axis=1, keepdims=True), 1e-12)
            dist = (e ** 2).sum(1, keepdims=True) - 2 * e @ unit.T + (unit ** 2).sum(1, keepdims=True).T
            idx = np.argmax(-dist, axis=1)
            codes.append(idx)
            if gaps is not None:
                two = np.sort(dist, axis=1)[:, :2]
                gaps.append(two[:, 1] - two[:, 0])
            left = left - conv(book[idx].T.astype(np.float32), self.w(q + ".out_proj"), self.b(q + ".out_proj"))
        return np.stack(codes)

    def from_codes(self, codes):
        z = 0.0
        for i in range(codes.shape[0]):
            q = "quantizer.quantizers.%d" % i
            book = self.t[q + ".codebook.weight"].astype(np.float32)
            z = z + conv(book[codes[i]].T, self.w(q + ".out_proj"), self.b(q + ".out_proj"))
        return z

    # as the speech model's library does both, piece by piece
    def encode(self, sound, level=True, gaps=None):
        """Samples at 24 kHz, -1 to 1, to codes: books by steps."""
        x = loudness(sound, rate=self.rate) if level else np.asarray(sound, dtype=np.float32)
        hop = self.hop
        piece = int(math.ceil(5.0 * self.rate / hop) * hop)
        out = []
        every = []
        for at in range(0, len(x), piece):
            part = x[at:at + piece]
            part = np.pad(part, (0, int(math.ceil(len(part) / hop) * hop) - len(part)))
            mine = [] if gaps is not None else None
            out.append(self.to_codes(self.encoder(part[None, :].astype(np.float32)), mine))
            if mine is not None:
                every.append(np.stack(mine))
        if gaps is not None:
            gaps.append(np.concatenate(every, axis=1))
        return np.concatenate(out, axis=1)

    def decode(self, codes, level=True):
        codes = np.asarray(codes)
        out = []
        for at in range(0, codes.shape[1], 2048):
            y = self.decoder(self.from_codes(codes[:, at:at + 2048]))[0]
            fade = min(int(self.rate * 0.015), len(y) // 2)
            y[:fade] *= np.linspace(0.0, 1.0, fade, dtype=np.float32)
            y[len(y) - fade:] *= np.linspace(1.0, 0.0, fade, dtype=np.float32)
            out.append(y)
        y = np.concatenate(out)
        return loudness(y, rate=self.rate) if level else y


# ---------- how loud ---------------------------------------------------------
# As pyloudnorm does it (ITU-R BS.1770-4), which the library uses: to -18 LUFS,
# measured in blocks of 0.4 s, and no peak above -1 dB.

def _two_pole(x, b, a):
    y = np.empty_like(x)
    z1 = z2 = 0.0
    b0, b1, b2 = b
    a1, a2 = a
    for i in range(len(x)):
        v = x[i]
        o = b0 * v + z1
        z1 = b1 * v - a1 * o + z2
        z2 = b2 * v - a2 * o
        y[i] = o
    return y


def _weighting(rate):
    out = []
    for gain, q, fc, kind in ((4.0, 1 / math.sqrt(2), 1500.0, "shelf"), (0.0, 0.5, 38.0, "pass")):
        A = 10 ** (gain / 40.0)
        w0 = 2.0 * math.pi * (fc / rate)
        alpha = math.sin(w0) / (2.0 * q)
        c = math.cos(w0)
        if kind == "shelf":
            b0 = A * ((A + 1) + (A - 1) * c + 2 * math.sqrt(A) * alpha)
            b1 = -2 * A * ((A - 1) + (A + 1) * c)
            b2 = A * ((A + 1) + (A - 1) * c - 2 * math.sqrt(A) * alpha)
            a0 = (A + 1) - (A - 1) * c + 2 * math.sqrt(A) * alpha
            a1 = 2 * ((A - 1) - (A + 1) * c)
            a2 = (A + 1) - (A - 1) * c - 2 * math.sqrt(A) * alpha
        else:
            b0 = (1 + c) / 2
            b1 = -(1 + c)
            b2 = (1 + c) / 2
            a0 = 1 + alpha
            a1 = -2 * c
            a2 = 1 - alpha
        out.append(((b0 / a0, b1 / a0, b2 / a0), (a1 / a0, a2 / a0)))
    return out


def measured(x, rate=RATE, block=0.400):
    """How loud, in LUFS. Minus infinity for silence."""
    y = np.asarray(x, dtype=np.float64)
    for b, a in _weighting(rate):
        y = _two_pole(y, b, a)
    step = 0.25
    seconds = len(y) / rate
    blocks = int(round((seconds - block) / (block * step)) + 1)
    z = np.zeros(max(blocks, 0))
    for j in range(len(z)):
        lo = int(block * (j * step) * rate)
        hi = int(block * (j * step + 1) * rate)
        z[j] = (1.0 / (block * rate)) * np.sum(y[lo:hi] ** 2)
    with np.errstate(divide="ignore", invalid="ignore"):
        each = -0.691 + 10.0 * np.log10(z)
        keep = each >= -70.0
        if not keep.any():
            return -math.inf
        rel = -0.691 + 10.0 * np.log10(np.mean(z[keep])) - 10.0
        keep = (each > rel) & (each > -70.0)
        if not keep.any():
            return -math.inf
        return float(-0.691 + 10.0 * np.log10(np.mean(z[keep])))


def loudness(x, target=-18.0, peak=-1.0, block=0.400, rate=RATE):
    x = np.asarray(x, dtype=np.float32)
    n = len(x)
    least = int(block * rate)
    padded = np.pad(x, (0, least - n)) if n < least else x
    now = measured(padded, rate, block)
    y = padded.astype(np.float64) * (10.0 ** ((target - now) / 20.0)) if math.isfinite(now) else padded.astype(np.float64)
    top = float(np.max(np.abs(y))) if len(y) else 0.0
    limit = 10 ** (peak / 20)
    if top > limit:
        y = y * (limit / top)
    return y[:n].astype(np.float32)


# ---------- what a profile says about the sound ------------------------------
# As Features and calculate_pitch in the library (version/v3/audio_processor.py).

def _pitch(x, sr=RATE, low=75.0, high=600.0, frame=400, hop=160, threshold=0.3):
    x = np.asarray(x, dtype=np.float32)
    x = np.pad(x, (0, (frame - (len(x) % hop)) % hop))
    count = (len(x) - frame) // hop + 1
    if count < 1:  # shorter than one frame: the library would stop here
        return np.array([low], dtype=np.float32)
    idx = np.arange(frame)[None, :] + hop * np.arange(count)[:, None]
    window = (0.5 - 0.5 * np.cos(2.0 * np.pi * np.arange(frame) / frame)).astype(np.float32)
    frames = x[idx] * window
    f = np.fft.rfft(frames, n=2 * frame, axis=1)
    ac = np.fft.irfft(f.real ** 2 + f.imag ** 2, axis=1)[:, :frame]
    lo = max(1, int(sr / high))
    hi = min(frame, int(sr / low))
    part = ac[:, lo:hi]
    peak = part.argmax(axis=1) + lo
    peak_value = part.max(axis=1)
    at = np.clip(peak, 1, frame - 2)
    rows = np.arange(count)
    al, be, ga = ac[rows, at - 1], ac[rows, at], ac[rows, at + 1]
    delta = 0.5 * (al - ga) / (al - 2 * be + ga + 1e-8)
    delta = np.where((peak > 0) & (peak < frame - 1), delta, 0.0)
    period = (peak + delta) / sr
    with np.errstate(divide="ignore"):
        pitch = np.where(period > 0, 1.0 / period, 0.0)
    pitch = np.where(peak_value / (ac[:, 0] + 1e-8) > threshold, pitch, 0.0)
    return np.clip(pitch, low, high)


def features(x, sr=RATE):
    """How loud, how bright and how high a stretch of sound is, each 0 to 100."""
    x = np.asarray(x, dtype=np.float32)
    if len(x) == 0 or not np.isfinite(x).all():
        return {"energy": 0, "spectral_centroid": 0, "pitch": 0}
    energy = float(np.sqrt(np.mean(x.astype(np.float32) ** 2, dtype=np.float32)))
    spec = np.abs(np.fft.rfft(x.astype(np.float64)))
    freqs = np.linspace(0, sr / 2, len(spec))
    centroid = float((freqs * spec).sum() / (spec.sum() + 1e-10) / (sr / 2))
    p = _pitch(x, sr)
    pitch = float(np.clip((float(np.mean(p.astype(np.float32))) - 75.0) / (600.0 - 75.0), 0.0, 1.0))
    return {"energy": round(energy * 100), "spectral_centroid": round(centroid * 100), "pitch": round(pitch * 100)}


def profile(codec, sound, text, words):
    """A speaker profile as the library's create_speaker_from_dict makes it.
    words: [{"word", "start", "end"}], in seconds. sound: samples at 24 kHz, -1 to 1."""
    sound = np.asarray(sound, dtype=np.float32)
    codes = codec.encode(sound)
    c1, c2 = codes[0].tolist(), codes[1].tolist()
    tps = 75
    out = []
    start = None
    for i, w in enumerate(words):
        if start is None:
            start = max(0, int(w["start"] * tps) - 20)
        end = min(len(c1), int(w["end"] * tps) + 20) if i == len(words) - 1 else int(w["end"] * tps)
        mine1, mine2 = c1[start:end], c2[start:end]
        out.append({"word": w["word"].strip(), "duration": round(len(mine1) / tps, 2), "c1": mine1, "c2": mine2,
                    "features": features(sound[int(w["start"] * RATE):int(w["end"] * RATE)])})
        start = end
    return {"text": text, "words": out, "global_features": features(sound)}


# ---------- sound files ------------------------------------------------------

def read_wav(path):
    import wave
    with wave.open(path, "rb") as w:
        if w.getframerate() != RATE or w.getnchannels() != 1 or w.getsampwidth() != 2:
            raise ValueError("%s: it has to be 24 kHz, one channel, 16 bits" % path)
        return np.frombuffer(w.readframes(w.getnframes()), dtype="<i2").astype(np.float32) / 32768.0


def write_wav(path, x):
    import wave
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes((np.clip(np.asarray(x, dtype=np.float64), -1.0, 1.0) * 32767.0).round().astype("<i2").tobytes())
