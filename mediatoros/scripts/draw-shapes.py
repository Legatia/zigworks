# Draws the pictures that pictures were tried with on a real model (README,
# "Pictures"): PNG files of 224 by 224 with a circle, a square or stripes, in
# random colours, sizes and places. It needs no library, and draws the same
# pictures every time.
#
#   python scripts/draw-shapes.py OUT_DIR
#
# OUT_DIR/learn has a folder for each kind with 15 pictures (for `mediatoros
# sort --folder`), OUT_DIR/new 15 more that are in none of them (for `tell
# --folder`), and OUT_DIR/shapes.jsonl a question about each of the 45 (for
# `finetune --pairs --eyes`).
import os, random, struct, sys, zlib

def png(path, w, h, px):
    raw = b''.join(b'\x00' + bytes(px[y * w * 3:(y + 1) * w * 3]) for y in range(h))
    def chunk(t, d):
        return struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t + d) & 0xffffffff)
    with open(path, 'wb') as f:
        f.write(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(raw, 6)) + chunk(b'IEND', b''))

def colours(r):
    while True:
        a = [r.randrange(256) for _ in range(3)]
        b = [r.randrange(256) for _ in range(3)]
        if sum(abs(x - y) for x, y in zip(a, b)) > 240:
            return a, b

def draw(kind, r, n=224):
    back, fore = colours(r)
    px = bytearray(back * (n * n))
    def put(x, y):
        if 0 <= x < n and 0 <= y < n:
            px[(y * n + x) * 3:(y * n + x) * 3 + 3] = bytes(fore)
    if kind == 'circle':
        rad = r.randrange(n // 7, n // 3)
        cx, cy = r.randrange(rad, n - rad), r.randrange(rad, n - rad)
        for y in range(cy - rad, cy + rad + 1):
            for x in range(cx - rad, cx + rad + 1):
                if (x - cx) ** 2 + (y - cy) ** 2 <= rad * rad:
                    put(x, y)
    elif kind == 'square':
        side = r.randrange(n // 4, n // 2)
        x0, y0 = r.randrange(0, n - side), r.randrange(0, n - side)
        for y in range(y0, y0 + side):
            for x in range(x0, x0 + side):
                put(x, y)
    elif kind == 'stripes':
        width = r.randrange(8, 28)
        upright = r.random() < 0.5
        shift = r.randrange(width * 2)
        for y in range(n):
            for x in range(n):
                if (((x if upright else y) + shift) // width) % 2 == 0:
                    put(x, y)
    return px, n

out = sys.argv[1]
r = random.Random(20261224)
KINDS = ['circle', 'square', 'stripes']
lines = []
for kind in KINDS:
    os.makedirs(os.path.join(out, 'learn', kind), exist_ok=True)
    os.makedirs(os.path.join(out, 'new'), exist_ok=True)
    for i in range(15):
        px, n = draw(kind, r)
        png(os.path.join(out, 'learn', kind, '%s-%02d.png' % (kind, i)), n, n, px)
    for i in range(5):
        px, n = draw(kind, r)
        png(os.path.join(out, 'new', '%s-new-%d.png' % (kind, i)), n, n, px)
import json
ask = random.Random(7)
for kind, word in (('circle', 'Circle.'), ('square', 'Square.'), ('stripes', 'Stripes.')):
    for f in sorted(os.listdir(os.path.join(out, 'learn', kind))):
        lines.append({'picture': 'learn/' + kind + '/' + f, 'question': 'What shape is in this picture? Answer with one word.', 'answer': word})
ask.shuffle(lines)
with open(os.path.join(out, 'shapes.jsonl'), 'w', encoding='utf-8', newline='\n') as f:
    for l in lines:
        f.write(json.dumps(l) + '\n')
print('drawn:', {k: len(os.listdir(os.path.join(out, 'learn', k))) for k in KINDS}, 'new:', len(os.listdir(os.path.join(out, 'new'))))
