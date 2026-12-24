# Is dac.py the codec? Checked against a speaker profile that the real codec
# made of a real voice: the one that comes with the speech model's library
# (outetts/version/v3/default_speakers/json/en-female-1-neutral.json in
# github.com/edwko/OuteTTS). Its codes are turned into sound, the sound is
# measured word by word against what the profile says of the recording, and
# turned into codes again.
#   python check-codec.py WEIGHTS PROFILE.json OUT.wav
import json, os, sys, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import dac
weights, prof, out = sys.argv[1:4]
p = json.load(open(prof, encoding='utf-8'))
print('profile keys', list(p.keys()), '| text:', p['text'][:90])
words = p['words']
c1 = [c for w in words for c in w['c1']]; c2 = [c for w in words for c in w['c2']]
print(len(words), 'words,', len(c1), 'steps =', round(len(c1) / 75, 2), 's; global', p.get('global_features'), '| version', p.get('interface_version'))
codec = dac.Codec(weights)
codes = np.array([c1, c2])
t = time.time()
raw = codec.decode(codes, level=False)
print('decoded %d samples (%.2f s of sound) in %.1f s; peak %.3f, rms %.4f' % (len(raw), len(raw) / 24000, time.time() - t, np.abs(raw).max(), np.sqrt((raw ** 2).mean())))
sound = dac.loudness(raw)
print('loudness before %.1f LUFS, after %.1f LUFS' % (dac.measured(raw), dac.measured(sound)))
dac.write_wav(out, sound)
# what the profile says of each word against what the decoded sound measures
at = 0; mine = []; theirs = []
for w in words:
    n = len(w['c1'])
    f = dac.features(sound[at * 320:(at + n) * 320])
    mine.append([f['energy'], f['spectral_centroid'], f['pitch']]); theirs.append([w['features'][k] for k in ('energy', 'spectral_centroid', 'pitch')])
    at += n
mine = np.array(mine, float); theirs = np.array(theirs, float)
wrong = []
for i, k in enumerate(('energy', 'spectral_centroid', 'pitch')):
    # measured with the codec as it should be: 0.96, 0.98 and 0.95 together, 0.7, 1.4 and 2.2 apart
    if not np.corrcoef(mine[:, i], theirs[:, i])[0, 1] >= 0.9: wrong.append(k + ' of the words does not go with the profile')
    if not np.abs(mine[:, i] - theirs[:, i]).mean() <= (2.0, 3.0, 5.0)[i]: wrong.append(k + ' of the words is far from the profile')
    print('  %-18s profile mean %5.1f, decoded %5.1f, correlation over the words %.3f, mean difference %.1f' % (k, theirs[:, i].mean(), mine[:, i].mean(), np.corrcoef(mine[:, i], theirs[:, i])[0, 1], np.abs(mine[:, i] - theirs[:, i]).mean()))
print('  whole: profile', p['global_features'], 'decoded', dac.features(sound))
# and back
for level in (True, False):
    t = time.time()
    again = codec.encode(sound if level else raw, level=level)
    n = min(again.shape[1], codes.shape[1])
    same = [100 * (again[k, :n] == codes[k, :n]).mean() for k in (0, 1)]
    print('encoded again (%s) in %.1f s: %d steps; same code in book 1: %.1f%%, in book 2: %.1f%%' % ('levelled' if level else 'as decoded', time.time() - t, again.shape[1], same[0], same[1]))
    # measured with the codec as it should be: 93 % and 86 % (by chance: 0.1 %)
    if again.shape[1] != codes.shape[1]: wrong.append('the sound encodes to another number of steps')
    if not same[0] >= 85.0: wrong.append('book 1 does not come back')
    if not same[1] >= 75.0: wrong.append('book 2 does not come back')
if wrong:
    print('NOT the codec:', '; '.join(sorted(set(wrong))))
    sys.exit(1)
print('This is the codec: its sound measures as the profile says, and encodes to the same codes again.')
