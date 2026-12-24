# The way the speech model's library gives it a voice without any training:
# one recorded sentence of the voice is put in front, text and sound codes,
# and the model goes on from there with the new text (get_completion_prompt
# in outetts/version/v3/prompt_processor.py). This writes such prompts out of
# lines that `mediatoros voice` wrote, to compare training against.
#   python with-profile.py VOICE.jsonl NUMBER NEW.jsonl OUT.jsonl
# VOICE.jsonl line NUMBER (from 0) is the recorded sentence; each line of
# NEW.jsonl gives a text to say.
import json, re, sys
voice, number, new, out = sys.argv[1:5]
ref = [json.loads(l) for l in open(voice, encoding='utf-8') if l.strip()][int(number)]
text = lambda prompt: re.search(r'<\|text_start\|>(.*?)<\|text_end\|>', prompt, re.S).group(1)
words = ref['completion'].split('\n')
assert words[0].startswith('<|global_features_start|>') and words[-3:] == ['<|audio_end|>', '<|im_end|>', ''], 'not a line of `mediatoros voice`'
words = words[1:-3]  # the library leaves the line about the whole out here
assert all(w.startswith('<|word_start|>') and w.endswith('<|word_end|>') for w in words)
said = text(ref['prompt']).strip()
join = ' ' if said[-1] in '.?!' else '. '
assert join == ' ', 'the recorded sentence has to end with . ? or ! (else the library also adds a full stop to its last word)'
n = 0
with open(out, 'w', encoding='utf-8', newline='\n') as f:
    for l in open(new, encoding='utf-8'):
        if not l.strip(): continue
        given = '<|im_start|>\n<|text_start|>' + said + join + text(json.loads(l)['prompt']).strip() + '<|text_end|>\n<|audio_start|>\n' + '\n'.join(words) + '\n<|word_start|>'
        f.write(json.dumps({'prompt': given, 'completion': ''}, ensure_ascii=False) + '\n'); n += 1
print(out, n, 'prompts, each with the recorded sentence in front:', said)
