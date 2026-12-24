# Reads what hear.ps1 wrote: how often the recogniser took a file for the
# sentence it holds, and how many of the sentence's words it wrote down when
# free to write anything.
#   python heard.py sentences.txt FIRST NAME=OUT.tsv ...
# FIRST: the number of the sentence that the first file of each folder holds.
# A file is named for its sentence's number, or the files of a folder are
# counted from 0 or from 1 (as `mediatoros speak --texts` counts them).
import re, sys
sentences = [l.strip() for l in open(sys.argv[1], encoding='utf-8') if l.strip()]
first = int(sys.argv[2])
words = lambda s: re.sub(r"[^a-z' ]", '', s.lower()).split()
def kept(a, b):  # the longest run of words in order that both have
    t = [[0] * (len(b) + 1) for _ in range(len(a) + 1)]
    for i, x in enumerate(a):
        for j, y in enumerate(b):
            t[i + 1][j + 1] = t[i][j] + 1 if x == y else max(t[i][j + 1], t[i + 1][j])
    return t[-1][-1]
for arg in sys.argv[3:]:
    name, path = arg.split('=', 1)
    rows = [l.rstrip('\n').split('\t') for l in open(path, encoding='utf-8-sig') if l.strip()]
    right = wrong = none = 0; sure = []; got = total = 0
    number = lambda f: int(re.search(r'(\d+)\.wav$', f).group(1))
    lowest = min(number(r[0]) for r in rows)
    for n, (f, which, conf, text) in enumerate((r + [''])[:4] for r in rows):
        k = number(f); k = k if lowest >= first else first + k - lowest
        if int(which) == k: right += 1; sure.append(float(conf))
        elif int(which) < 0: none += 1
        else: wrong += 1
        w = words(sentences[k]); got += kept(w, words(text)); total += len(w)
    print('%-22s %2d files: taken for the right sentence %2d, for another %d, for none %d (sure %.2f on average) | written down freely: %3d of %d words (%.0f%%)' % (
        name, len(rows), right, wrong, none, sum(sure) / max(1, len(sure)), got, total, 100.0 * got / total))
