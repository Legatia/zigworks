# How near a sound file is to a voice, measured and not heard.
#
# For each file: the shape of its spectrum over the frames that hold speech
# (20 cepstral numbers from 40 mel bands, their mean and their spread), which
# is what tells one voice from another whatever the words are, and how high
# the voice is (the middle pitch of its voiced frames).
#
# Two voices are given as folders of sound files, and any number of further
# folders are placed between them. First the measure itself is checked: files
# of each voice that were kept out are told apart by it, or it says nothing.
#   python measure.py VOICE_A_DIR VOICE_B_DIR KEPT_A_DIR KEPT_B_DIR [NAME=DIR ...]
import glob, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import dac

def mel_bank(n_fft=1024, sr=24000, bands=40, lo=60.0, hi=8000.0):
    mel = lambda f: 2595.0 * np.log10(1.0 + f / 700.0)
    inv = lambda m: 700.0 * (10 ** (m / 2595.0) - 1.0)
    edges = inv(np.linspace(mel(lo), mel(hi), bands + 2))
    freqs = np.arange(n_fft // 2 + 1) * sr / n_fft
    bank = np.zeros((bands, len(freqs)))
    for i in range(bands):
        a, b, c = edges[i], edges[i + 1], edges[i + 2]
        bank[i] = np.clip(np.minimum((freqs - a) / (b - a), (c - freqs) / (c - b)), 0, None)
    return bank

BANK = mel_bank()
DCT = np.cos(np.pi / 40 * (np.arange(40)[None, :] + 0.5) * np.arange(1, 21)[:, None])

def print_of(path):
    x = dac.read_wav(path)
    n_fft, hop = 1024, 240
    count = (len(x) - n_fft) // hop + 1
    idx = np.arange(n_fft)[None, :] + hop * np.arange(count)[:, None]
    frames = x[idx] * np.hanning(n_fft)
    power = np.abs(np.fft.rfft(frames, axis=1)) ** 2
    level = 10 * np.log10(power.sum(axis=1) + 1e-12)
    speech = level > level.max() - 30.0
    cep = (np.log(power[speech] @ BANK.T + 1e-10)) @ DCT.T
    pitch = dac._pitch(x)
    voiced = pitch[(pitch > 76.0) & (pitch < 599.0)]
    return np.concatenate([cep.mean(axis=0), cep.std(axis=0)]), float(np.median(voiced)) if len(voiced) else 0.0

def folder(path):
    files = sorted(glob.glob(os.path.join(path, '*.wav')))
    got = [print_of(f) for f in files]
    return np.array([g[0] for g in got]), np.array([g[1] for g in got]), [os.path.basename(f) for f in files]

a_dir, b_dir, ka_dir, kb_dir = sys.argv[1:5]
A, pa, _ = folder(a_dir); B, pb, _ = folder(b_dir)
scale = np.concatenate([A - A.mean(0), B - B.mean(0)]).std(0) + 1e-9
ca, cb = A.mean(0) / scale, B.mean(0) / scale
def place(X):
    X = X / scale
    return np.linalg.norm(X - ca, axis=1), np.linalg.norm(X - cb, axis=1)
print('voice A: %d files, middle pitch %.0f Hz | voice B: %d files, middle pitch %.0f Hz | the two are %.1f apart' % (len(A), np.median(pa), len(B), np.median(pb), np.linalg.norm(ca - cb)))
rows = [('A kept out', ka_dir), ('B kept out', kb_dir)] + [tuple(s.split('=', 1)) for s in sys.argv[5:]]
for name, d in rows:
    X, p, files = folder(d)
    if not len(X):
        print('%-22s no files' % name); continue
    da, db = place(X)
    print('%-22s %2d files: nearer A in %2d, nearer B in %2d | to A %.1f (%.1f to %.1f), to B %.1f (%.1f to %.1f) | middle pitch %.0f Hz (%.0f to %.0f)' % (
        name, len(X), int((da < db).sum()), int((db <= da).sum()), np.median(da), da.min(), da.max(), np.median(db), db.min(), db.max(), np.median(p), p.min(), p.max()))
