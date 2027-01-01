# Nine pictures of 416 by 240 for a first adapter: a red disc on a yellow
# ground, in other places and sizes each time. Needs no library, and draws
# the same pictures every time.
#
#   python scripts/video/draw-discs.py OUT_DIR
#   python scripts/video/draw-discs.py OUT_DIR two-kinds
#   python scripts/video/draw-discs.py OUT_DIR moving
#   python scripts/video/draw-discs.py OUT_DIR [two-kinds] 448x256
#
# The last is for Wan 2.2 TI2V 5B, which needs sides in thirty-twos.
#
# With `two-kinds` it draws the same nine discs and, between them, nine blue
# squares on a pale ground, with a made-up word for each kind in the file
# `OUT_DIR.captions.txt`, written as the list that `prepare-sdcpp.dgl`
# takes. That is for an adapter that has to tell two texts apart. The last
# disc and the last square are there a second time at the end, each with
# the other kind's word: with the last four held back (`--held 4`), the
# training tells for each of the two how well its own word has come to mean
# it, and how badly the other's.
#
# With `moving` it draws nine clips instead, each a folder of 17 frames of
# 208 by 128 (`OUT_DIR/clip-00/00.png` and so on): the red disc crossing the
# yellow ground from left to right at a steady pace, at another height and
# size and over another stretch each time. `OUT_DIR.clips.txt` gets the
# folders as the list that `prepare-clips-sdcpp.dgl` takes. Small on
# purpose: such a clip is 520 places to the model, hardly more than one
# picture of 416 by 240, so a processor trains on it in the same time.
#
# They are what the first training of a real Wan here learned from (README,
# "A model that makes video"): easy to tell from anything the model makes by itself, so that
# what an adapter has learned can be seen at a glance.
import math, os, random, struct, sys, zlib

def png(path, w, h, px):
    raw = b''.join(b'\x00' + bytes(px[y * w * 3:(y + 1) * w * 3]) for y in range(h))
    def chunk(t, d):
        return struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t + d) & 0xffffffff)
    with open(path, 'wb') as f:
        f.write(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(raw, 6)) + chunk(b'IEND', b''))

def disc_at(w, h, cx, cy, rad, ground, disc):
    px = bytearray(w * h * 3)
    for y in range(h):
        for x in range(w):
            a = min(1.0, max(0.0, rad - math.hypot(x - cx, y - cy) + 0.5))  # a soft edge one dot wide
            for c in range(3):
                px[(y * w + x) * 3 + c] = int(round(ground[c] * (1 - a) + disc[c] * a))
    return px

def colours(r):
    ground = [min(255, max(0, c + r.randrange(-12, 13))) for c in (250, 205, 40)]
    return ground, [min(255, max(0, c + r.randrange(-12, 13))) for c in (205, 30, 35)]

def draw(r, w=416, h=240):
    ground, disc = colours(r)
    rad = r.randrange(36, 84)
    cx, cy = r.randrange(rad + 6, w - rad - 6), r.randrange(rad + 6, h - rad - 6)
    return disc_at(w, h, cx, cy, rad, ground, disc)

def moving(r, frames=17, w=208, h=128):
    ground, disc = colours(r)
    rad = r.randrange(16, 30)
    cy = r.randrange(rad + 4, h - rad - 4)
    x0 = r.randrange(rad + 4, w // 3)            # from somewhere in the left third
    x1 = r.randrange(2 * w // 3, w - rad - 4)    # to somewhere in the right third
    return [disc_at(w, h, x0 + (x1 - x0) * i / (frames - 1), cy, rad, ground, disc) for i in range(frames)]

def square(r, w=416, h=240):
    ground = [min(255, max(0, c + r.randrange(-10, 11))) for c in (236, 238, 230)]
    ink = [min(255, max(0, c + r.randrange(-12, 13))) for c in (30, 70, 190)]
    half = r.randrange(34, 80)
    cx, cy = r.randrange(half + 6, w - half - 6), r.randrange(half + 6, h - half - 6)
    px = bytearray(w * h * 3)
    for y in range(h):
        for x in range(w):
            px[(y * w + x) * 3:(y * w + x) * 3 + 3] = bytes(ink if abs(x - cx) <= half and abs(y - cy) <= half else ground)
    return px

W, H = 416, 240
if len(sys.argv) > 2 and sys.argv[-1] == '448x256' and 'moving' not in sys.argv:
    W, H = 448, 256
    sys.argv.pop()
if len(sys.argv) not in (2, 3) or (len(sys.argv) == 3 and sys.argv[2] not in ('two-kinds', 'moving')):
    sys.exit('draw-discs.py OUT_DIR [two-kinds|moving] [448x256], and the size not with moving')
out = sys.argv[1]
os.makedirs(out, exist_ok=True)
r = random.Random(20261225)
if len(sys.argv) == 3 and sys.argv[2] == 'moving':
    r = random.Random(20261227)
    folders = []
    for i in range(9):
        folders.append(out.rstrip('/\\').replace('\\', '/') + '/clip-%02d' % i)
        os.makedirs(folders[-1], exist_ok=True)
        for k, px in enumerate(moving(r)):
            png(os.path.join(folders[-1], '%02d.png' % k), 208, 128, px)
    with open(out.rstrip('/\\') + '.clips.txt', 'w', newline='') as f:
        f.write('[' + ', '.join('"%s"' % d for d in folders) + ']')
elif len(sys.argv) == 2:
    for i in range(9):
        png(os.path.join(out, 'disc-%02d.png' % i), W, H, draw(r, W, H))
else:
    other = random.Random(20261226)
    for i in range(9):
        last = (draw(r, W, H), square(other, W, H))
        png(os.path.join(out, '%02d-disc.png' % (2 * i)), W, H, last[0])
        png(os.path.join(out, '%02d-square.png' % (2 * i + 1)), W, H, last[1])
    png(os.path.join(out, '18-disc.png'), W, H, last[0])
    png(os.path.join(out, '19-square.png'), W, H, last[1])
    with open(out.rstrip('/\\') + '.captions.txt', 'w', newline='') as f:
        f.write('[' + ', '.join(['"mediatoros"', '"zorvalith"'] * 9 + ['"zorvalith"', '"mediatoros"']) + ']')
