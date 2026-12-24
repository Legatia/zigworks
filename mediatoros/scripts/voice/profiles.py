# Speaker profiles out of recordings, as the speech model's library would
# write them. The program does this itself (`mediatoros voice --recordings`);
# this is the same in NumPy, to check the program against: the profiles have
# to come out the same. A recording is NNN.wav with NNN.txt beside it: what is
# said, then a line for each word, its start in seconds, a tab, and the word
# (say-into-files.ps1 writes them). Unlike the program this reads only 24 kHz,
# one channel, 16 bits (ffmpeg -ar 24000 -ac 1).
#   python profiles.py WEIGHTS REC_DIR OUT_DIR
import glob, json, os, sys, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import dac
weights, rec, out = sys.argv[1:4]
os.makedirs(out, exist_ok=True)
codec = dac.Codec(weights)
t0 = time.time(); total = 0.0; longest = 0.0; n_words = 0
for wav in sorted(glob.glob(os.path.join(rec, '[0-9][0-9][0-9].wav'))):
    name = os.path.basename(wav)[:-4]
    lines = open(wav[:-4] + '.txt', encoding='utf-8').read().split('\n')
    text = lines[0]
    marks = [l.split('\t') for l in lines[1:] if l.strip()]
    sound = dac.read_wav(wav)
    loud = np.nonzero(np.abs(sound) > 0.02)[0]
    last = min(len(sound), (int(loud[-1]) if len(loud) else len(sound)) + int(0.03 * dac.RATE)) / dac.RATE
    words = []
    for i, mark in enumerate(marks):
        end = float(mark[1]) if len(mark) == 3 else float(marks[i + 1][0]) if i + 1 < len(marks) else last
        words.append({'word': mark[-1].strip(), 'start': float(mark[0]), 'end': max(end, float(mark[0]) + 0.02)})
    assert ' '.join(w['word'] for w in words) == text, (name, text, words)
    p = dac.profile(codec, sound, text, words)
    p['interface_version'] = 3
    assert all(0 < w['duration'] <= 10 and len(w['c1']) == len(w['c2']) > 0 for w in p['words']), name
    with open(os.path.join(out, name + '.json'), 'w', encoding='utf-8', newline='\n') as f:
        json.dump(p, f)
    total += len(sound) / dac.RATE; n_words += len(words); longest = max(longest, max(w['duration'] for w in p['words']))
print('%s: %d profiles, %.1f s of sound, %d words, the longest word %.2f s, in %.0f s' % (rec, len(glob.glob(os.path.join(out, '*.json'))), total, n_words, longest, time.time() - t0))
