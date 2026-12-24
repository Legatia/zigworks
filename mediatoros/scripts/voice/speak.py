# Lets the speech model write the sound codes of each prompt, with chance as
# its makers say, and turns the codes into a sound file with the codec.
#   python speak.py WEIGHTS PROMPTS.jsonl OUT_DIR TAG SEED MEDIATOROS -- --llama LIBRARY --gguf OUTETTS [--threads N] [--adapter FILE]
# PROMPTS.jsonl: lines with a "prompt", as `mediatoros voice` writes them.
# What follows -- goes to `mediatoros generate` as it stands.
import json, os, re, subprocess, sys, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import dac
weights, prompts, out, tag, seed, exe = sys.argv[1:7]
assert sys.argv[7] == '--', 'the options for generate come after --'
more = sys.argv[8:]
room = [] if '--ctx' in more else ['--ctx', '2048']  # a recorded sentence in front needs more: give --ctx 4096
os.makedirs(out, exist_ok=True)
codec = dac.Codec(weights)
for n, line in enumerate(open(prompts, encoding='utf-8')):
    if not line.strip(): continue
    given = json.loads(line)['prompt']
    t = time.time()
    r = subprocess.run([exe, 'generate'] + more + room + ['--given', given, '--n-out', '1500', '--temp', '0.4', '--top-k', '40',
                        '--top-p', '0.9', '--min-p', '0.05', '--repeat', '1.1', '--repeat-last', '64', '--seed', str(int(seed) + n)],
                       capture_output=True, text=True, encoding='utf-8')
    if r.returncode != 0:
        print(n, 'generate failed:', r.stderr.strip()[-300:]); continue
    text = r.stdout
    before = len(re.findall(r'<\|word_start\|>[^<]', given))  # words of a recorded sentence put in front
    if given.endswith('<|word_start|>'): text = '<|word_start|>' + text
    pairs = re.findall(r'<\|c1_(\d+)\|><\|c2_(\d+)\|>', text)
    words = re.findall(r'<\|word_start\|>(.*?)<\|features\|>', text)
    ended = '<|audio_end|>' in text
    # the model has a mark for code 1024 in each book, and the codec has no such entry
    codes = np.array([[min(int(a), 1023) for a, b in pairs], [min(int(b), 1023) for a, b in pairs]])
    name = os.path.join(out, '%s-%02d' % (tag, n))
    open(name + '.txt', 'w', encoding='utf-8', newline='\n').write(text)
    if codes.shape[1] < 8:
        print(n, 'no codes'); continue
    dac.write_wav(name + '.wav', codec.decode(codes))
    said = re.search(r'<\|text_start\|>(.*?)<\|text_end\|>', given).group(1)
    print('%s: %.2f s of sound, %d words written of %d, %s, %.0f s | %s' % (os.path.basename(name), codes.shape[1] / 75, len(words), len(said.split()) - before,
          'ended by itself' if ended else 'CUT OFF', time.time() - t, ' '.join(words)[:70]))
    sys.stdout.flush()
