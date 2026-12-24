# Does the sound of what a model wrote measure as the model said it would?
# Before the codes of each word the model writes how loud, how bright and how
# high the word is; the decoded sound of the word is measured the same way.
import glob, os, re, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import dac
for d in sys.argv[1:]:
    said = []; got = []; whole = []
    for txt in sorted(glob.glob(os.path.join(d, '*.txt'))):
        t = open(txt, encoding='utf-8').read()
        x = dac.read_wav(txt[:-4] + '.wav')
        g = re.search(r'<\|global_features_start\|><\|energy_(\d+)\|><\|spectral_centroid_(\d+)\|><\|pitch_(\d+)\|>', t)
        f = dac.features(x)
        whole.append([int(g.group(1)), int(g.group(2)), int(g.group(3)), f['energy'], f['spectral_centroid'], f['pitch']])
        at = 0
        for m in re.finditer(r'<\|word_start\|>(.*?)<\|features\|><\|t_[0-9.]+\|><\|energy_(\d+)\|><\|spectral_centroid_(\d+)\|><\|pitch_(\d+)\|><\|code\|>(.*?)<\|word_end\|>', t, re.S):
            n = len(re.findall(r'<\|c1_\d+\|>', m.group(5)))
            f = dac.features(x[at * 320:(at + n) * 320]); at += n
            said.append([int(m.group(2)), int(m.group(3)), int(m.group(4))]); got.append([f['energy'], f['spectral_centroid'], f['pitch']])
    said = np.array(said, float); got = np.array(got, float); whole = np.array(whole, float)
    print(os.path.basename(d), '%d words in %d files' % (len(said), len(whole)))
    for i, k in enumerate(('how loud', 'how bright', 'how high')):
        print('   %-10s the model said %5.1f on average, the sound measures %5.1f; over the words they go together at %.2f; whole lines: said %5.1f, measured %5.1f' % (
            k, said[:, i].mean(), got[:, i].mean(), np.corrcoef(said[:, i], got[:, i])[0, 1], whole[:, i].mean(), whole[:, 3 + i].mean()))
