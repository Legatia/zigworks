"""Text as sound, for the stand-ins of a phone line and of the two speech
services. No voice: each byte of the text is two tones of 20 ms, one of
sixteen between 600 and 2850 Hz for each half of the byte, with three marker
tones (3100 Hz) before and two after. It survives G.711 mu-law, a change of
sample rate and being cut out of a stream by silence, which is what
callmcp does to sound on its way through a call.

  encode(text, rate) -> samples         decode(samples) -> (text, whole)
                                        decode_all(samples) -> [(text, whole), ...]

`whole` is False when the end marker is missing: the sound was cut short.
Also here: mu-law, written from the same table as callmcp's src/ulaw.zig but
separately, and WAV files of 16-bit PCM.
"""
import math
import struct

RATE = 8000
SYMBOL = 160  # samples at 8000 Hz: 20 ms
TONES = [600 + 150 * k for k in range(16)]
MARK = 3100
AMPLITUDE = 8000
LEAD, TAIL = 3, 2


def encode(text, rate=RATE):
    n = rate * SYMBOL // RATE
    symbols = [MARK] * LEAD
    for b in text.encode("utf-8"):
        symbols += [TONES[b >> 4], TONES[b & 15]]
    symbols += [MARK] * TAIL
    out = []
    for f in symbols:
        w = 2 * math.pi * f / rate
        out.extend(int(AMPLITUDE * math.sin(w * i)) for i in range(n))
    return out


def _power(samples, start, freq):
    """How much of `freq` is in the 20 ms from `start` (Goertzel)."""
    k = 2 * math.cos(2 * math.pi * freq / RATE)
    a = b = 0.0
    for s in samples[start:start + SYMBOL]:
        a, b = s + k * a - b, a
    return a * a + b * b - k * a * b


def _symbol(samples, start):
    """(which, share): 0-15 a tone, 16 the marker; share of the power it has."""
    powers = [_power(samples, start, f) for f in TONES + [MARK]]
    best = max(range(17), key=lambda i: powers[i])
    return best, powers[best] / (sum(powers) + 1e-9)


def _loud(samples, start):
    part = samples[start:start + SYMBOL]
    return len(part) >= SYMBOL // 2 and sum(abs(s) for s in part) / len(part) > 500


def decode_all(samples):
    """Every piece of text in `samples`, in order: [(text, whole), ...]."""
    found = []
    at = 0
    while True:
        first = next((i for i in range(at, len(samples)) if abs(samples[i]) > 2000), None)
        if first is None:
            return found
        # where a symbol starts: the offset at which the first tones are purest
        def purity(start):
            return sum(_symbol(samples, start + j * SYMBOL)[1] for j in range(6) if start + (j + 1) * SYMBOL <= len(samples))
        at = max(range(max(0, first - 40), first + 41, 10), key=purity)
        nibbles, lead, whole = [], True, False
        while at + SYMBOL // 2 <= len(samples) and _loud(samples, at):
            which = _symbol(samples, at)[0]
            at += SYMBOL
            if which != 16:
                lead = False
                nibbles.append(which)
            elif not lead:
                # the end marker; its second tone is stepped over
                whole = True
                at += SYMBOL * (TAIL - 1)
                break
        data = bytes(nibbles[i] << 4 | nibbles[i + 1] for i in range(0, len(nibbles) - 1, 2))
        if data or whole:
            found.append((data.decode("utf-8", errors="replace"), whole))


def decode(samples):
    """The first piece of text in `samples`."""
    found = decode_all(samples)
    return found[0] if found else ("", False)


# ---- G.711 mu-law ----

def ulaw_encode(sample):
    x = sample >> 2
    neg = x < 0
    mag = min((-x - 1 if neg else x) + 33, 0x1FFF)
    seg = mag.bit_length() - 6
    return ~((0x80 if neg else 0) | seg << 4 | (mag >> (seg + 1)) & 0xF) & 0xFF


def _ulaw_decode(byte):
    code = ~byte & 0xFF
    mag = (((33 + 2 * (code & 0xF)) << ((code >> 4) & 7)) - 33) << 2
    return -mag if code & 0x80 else mag


ULAW = [_ulaw_decode(b) for b in range(256)]
SILENCE = b"\xff" * SYMBOL


def to_ulaw(samples):
    return bytes(ulaw_encode(s) for s in samples)


# ---- WAV ----

def wav(samples, rate):
    data = struct.pack("<%dh" % len(samples), *samples)
    return b"RIFF" + struct.pack("<I", 36 + len(data)) + b"WAVEfmt " + struct.pack("<IHHIIHH", 16, 1, 1, rate, rate * 2, 2, 16) + b"data" + struct.pack("<I", len(data)) + data


def unwav(raw):
    """(rate, samples) of a one-channel 16-bit PCM WAV file; None for anything else."""
    if raw[:4] != b"RIFF" or raw[8:12] != b"WAVE":
        return None
    at, rate = 12, None
    while at + 8 <= len(raw):
        name, size = raw[at:at + 4], struct.unpack("<I", raw[at + 4:at + 8])[0]
        body = raw[at + 8:at + 8 + size]
        if name == b"fmt ":
            kind, channels, rate, _, _, bits = struct.unpack("<HHIIHH", body[:16])
            if kind != 1 or channels != 1 or bits != 16:
                return None
        elif name == b"data" and rate:
            return rate, list(struct.unpack("<%dh" % (len(body) // 2), body[:len(body) // 2 * 2]))
        at += 8 + size + (size & 1)
    return None


if __name__ == "__main__":
    # itself, through mu-law, with silence around it
    line = "Bistro, good morning. Čaj?"
    through = [ULAW[b] for b in to_ulaw([0] * 333 + encode(line) + [0] * 500)]
    assert decode(through) == (line, True), decode(through)
    cut = through[:333 + SYMBOL * 20 + 70]
    assert decode(cut) == (line[:8], False), decode(cut)
    assert decode([0] * 4000) == ("", False)
    two = through + [tonecode_sample for tonecode_sample in [ULAW[b] for b in to_ulaw(encode("Two."))]] + [0] * 300
    assert decode_all(two) == [(line, True), ("Two.", True)], decode_all(two)
    assert decode_all(through[:-500] + [ULAW[b] for b in to_ulaw(encode("Close behind.")[:SYMBOL * 9])]) == [(line, True), ("Clo", False)]
    assert unwav(wav([1, -2, 3], 8000)) == (8000, [1, -2, 3])
    assert to_ulaw([0, -1, 32767, -32768]) == b"\xff\x7f\x80\x00"
    print("tonecode: ok")
