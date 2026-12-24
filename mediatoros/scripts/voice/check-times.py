# Do the places Windows reported for the words fit the sound? After a comma
# the voice pauses, and where the sound comes back is where the next word
# starts: the two are compared over every such pause.
import sys, glob, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np, dac
for d in sys.argv[1:]:
    R = []; T = []; ends = []; total = 0.0
    for wav in sorted(glob.glob(os.path.join(d, '[0-9][0-9][0-9].wav'))):
        x = dac.read_wav(wav); total += len(x) / 24000
        lines = open(wav[:-4] + '.txt', encoding='utf-8').read().split('\n')
        text = lines[0]; marks = [l.split('\t') for l in lines[1:] if l.strip()]
        lv = np.array([np.sqrt((x[i:i + 240] ** 2).mean()) for i in range(0, len(x) - 240, 240)])
        quiet = lv < 0.01
        loud = np.nonzero(~quiet)[0]
        first, last = loud[0], loud[-1]
        gaps = []; i = first
        while i < last:
            if quiet[i]:
                j = i
                while quiet[j]: j += 1
                if j - i >= 15: gaps.append((i * 0.01, j * 0.01))
                i = j
            else: i += 1
        after = [float(marks[k + 1][0]) for k in range(len(marks) - 1) if text[int(marks[k][1]):int(marks[k + 1][1])].strip().endswith(',')]
        if len(after) == len(gaps):
            for r, (g0, g1) in zip(after, gaps): R.append(r); T.append(g1)
        ends.append((float(marks[-1][0]), (last + 1) * 0.01))
    R = np.array(R); T = np.array(T); e = np.array(ends)
    if len(R) < 3:
        print('%s: %.1f s of sound; %d pauses after a comma, too few to say anything' % (os.path.basename(d), total, len(R)))
        continue
    s, o = np.polyfit(R, T, 1)
    print('%s: %.1f s of sound; %d pauses after a comma: sound comes back at %.4f x the reported start %+.3f s; reported start to sound: %+.3f s on average, %.3f s spread; last word lasts %.2f to %.2f s' % (
        os.path.basename(d), total, len(R), s, o, (T - R).mean(), (T - R).std(), (e[:, 1] - e[:, 0]).min(), (e[:, 1] - e[:, 0]).max()))
