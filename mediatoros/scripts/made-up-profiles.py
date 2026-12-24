# Writes the made-up speaker profiles that the speech model was tried with
# (README, "A voice"): twelve sentences in the layout of OuteTTS 1.0 (interface
# 3) whose sound codes are random numbers. Nobody's voice: they show that the
# marks, the lines and the training work, and nothing about how a voice is
# learned. Every code from 0 to 1024 is used in both books. No library needed,
# and the same profiles every time.
#
#   python scripts/made-up-profiles.py OUT_DIR
#   mediatoros voice --folder OUT_DIR --out voice.jsonl --llama LIBRARY --gguf OUTETTS
import json, os, random, sys
out = sys.argv[1]
os.makedirs(out, exist_ok=True)
r = random.Random(1224)
SENT = ["the quick brown fox jumps over the lazy dog", "old computers can still be useful", "this is a made up voice",
        "nothing here is a real recording", "seven small birds sat on a wire", "the river runs past the mill",
        "numbers stand where sound would be", "a line for every sentence spoken", "we check the marks one by one",
        "training takes one step at a time", "the last word is always the hardest", "morning comes after a long night"]
codes = list(range(1025)); r.shuffle(codes); at = [0, 0]
def code(k):  # every code from 0 to 1024 is used at least once, in each of the two books
    v = codes[at[k] % 1025] if at[k] < 1025 else r.randrange(1025)
    at[k] += 1
    return v
level = 0
for i, s in enumerate(SENT):
    words = []
    for w in s.split():
        frames = r.randrange(12, 40)              # 75 frames a second
        words.append({"word": w, "duration": round(frames / 75.0, 2), "c1": [code(0) for _ in range(frames)], "c2": [code(1) for _ in range(frames)],
                      "features": {"energy": level % 101, "spectral_centroid": (level + 33) % 101, "pitch": (level + 66) % 101}})
        level += 1
    p = {"text": s, "words": words, "global_features": {"energy": 13 + i, "spectral_centroid": 20 + i, "pitch": 28 + i}, "interface_version": 3}
    with open(os.path.join(out, "made-up-%02d.json" % i), "w", encoding="utf-8", newline="\n") as f:
        json.dump(p, f)
print(len(SENT), "profiles;", at, "codes used; feature levels up to", min(level, 101))
