# What the codec makes of recorded sentences: the codes of their profiles back
# to sound, so that what a model says is compared with sound that went the
# same way.
#   python refs.py WEIGHTS PROFILES_DIR OUT_DIR [EVERY]
import glob, json, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import dac
weights, src, out = sys.argv[1:4]
every = int(sys.argv[4]) if len(sys.argv) > 4 else 1
os.makedirs(out, exist_ok=True)
codec = dac.Codec(weights)
n = 0
for f in sorted(glob.glob(os.path.join(src, '*.json')))[::every]:
    p = json.load(open(f, encoding='utf-8'))
    codes = np.array([[c for w in p['words'] for c in w['c1']], [c for w in p['words'] for c in w['c2']]])
    dac.write_wav(os.path.join(out, os.path.basename(f)[:-5] + '.wav'), codec.decode(codes))
    n += 1
print(out, n, 'files')
