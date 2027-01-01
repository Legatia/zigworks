/* How long a step of training a video model takes on this computer, without
 * downloading one: it writes a model of made-up numbers with the sizes of a
 * real Wan, and trains on a made-up clip. How long a step takes depends on
 * the sizes alone, so the time is the real one; what is learned means
 * nothing.
 *
 *   wan_time make FILE 1.3b|5b|small
 *   wan_time step FILE FRAMES ROWS COLUMNS [--rank N] [--threads N] [--steps N] [--blocks N]
 *   wan_time try FILE     the small one made, two steps on it, and the file gone again: for the tests
 *   wan_time answer FILE FRAMES ROWS COLUMNS SEEN TEXT TIME OUT [--threads N] [--after STEPS ADAPTER]
 *
 * The last one is for a real model: what it answers when it is shown the clip
 * in the file SEEN at TIME (0 to 1000) with the text in the file TEXT, written
 * to the file OUT, so that the answer can be held against another program's
 * that runs the same model (scripts/video/against-sdcpp.py). The files are
 * plain numbers of 32 bits: SEEN and OUT as [16][FRAMES][ROWS][COLUMNS], TEXT
 * as rows of as many numbers as the model reads in one, 512 rows at most.
 * SEEN and TEXT may also be files NumPy wrote (.npy) of such numbers.
 * With --after, an adapter of rank 16 first learns for STEPS steps (from a
 * made-up clip, so what it learns means nothing) and is written to the file
 * ADAPTER; the answer is then the model's with that adapter, for holding it
 * against another program's that is given the same file.
 *
 *   wan_time learn FILE FRAMES ROWS COLUMNS CLIPS TEXT STEPS ADAPTER
 *                  [--threads N] [--rank N] [--rate R] [--seed N] [--held K] [--blocks N]
 *                  [--text-each ROWS] [--from ADAPTER]
 *
 * And this one trains for real, as far as a program without a picture coder
 * and a text reader can: CLIPS is a file of clips one after the other, each
 * as SEEN above and already coded and evened out for the model (another
 * program's work: scripts/video/prepare-sdcpp.dgl has stable-diffusion.cpp do
 * it), and TEXT the one text they all go by. Each step takes one clip by
 * chance, a noise, and a time drawn as Wan's makers draw it (evenly, then
 * shifted towards more noise by three). The last K clips are held back: the
 * loss on them is measured before and after, at times and noises that are
 * the same both times, which says whether what was learned carries over to
 * clips that were not shown: once where a clip still shows through the
 * noise, and once from noise alone, where the text is all there is to go by.
 * The adapter is written every 50 steps and at the end, and beside it, as
 * ADAPTER.optimizer, what the optimizer remembers. With --text-each, TEXT
 * holds a text of that many rows for every clip, in the clips' order. With
 * --from, the run goes on from an adapter this tool wrote: STEPS more steps,
 * with the optimizer and the chance where that run left them, so that two
 * runs of 300 steps learn what one of 600 does (the same file, byte for
 * byte, when all else is the same). Where ADAPTER.optimizer is not there,
 * the optimizer begins anew and the tool says so. The lesson itself is the
 * program's (src/wanlearn.c), and `mediatoros finetune --wan` is the command
 * for it, which reads the sizes out of the files; this tool is told them by
 * hand, and so is a second way to the same adapter for the command's checks.
 *
 *   wan_time lesson FOLDER
 *
 * writes what those checks train on (tests/wan.cmake): the small model, clips
 * and texts laid out in the ways the command takes, and in ways it refuses.
 *
 * FRAMES, ROWS and COLUMNS are of the clip as the picture coder gives it:
 * one frame for a still picture or 1 + (frames - 1) / 4 for a clip, and for
 * Wan 2.1 an eighth of the picture's height and width, for Wan 2.2's 5B
 * model a sixteenth. With the 1.3B model a picture of 832 by 480 is
 * 1 60 104, and a clip of 33 frames of 480 by 272 is 9 34 60. */
#include "../src/files.h"
#include "../src/wan.h"
#include "../src/wanlearn.h"
#include "mediatoros/caps.h"

#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { TEXT_ROWS = 512 }; /* as every Wan reads its text */

typedef struct {
    const char *name;
    int d, ff, layers, chans, text, freq;
} sizes;

/* Wan 2.1 T2V 1.3B and Wan 2.2 TI2V 5B, as their makers' settings have them
 * (wan/configs, read 2026-12-25), and one to try this program with. */
static const sizes SIZES[3] = {{"1.3b", 1536, 8960, 30, 16, 4096, 256}, {"5b", 3072, 14336, 30, 48, 4096, 256}, {"small", 256, 1024, 4, 16, 512, 256}};

static uint64_t g_state = 0x243f6a8885a308d3ull;

static uint64_t chance(void)
{
    uint64_t z = (g_state += 0x9e3779b97f4a7c15ull);
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ull;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebull;
    return z ^ (z >> 31);
}

static float around(void) { return (float)((double)(chance() >> 11) / 4503599627370496.0 - 1.0); } /* -1..1 */

typedef struct {
    char name[80];
    int dims, shape[5], ones; /* ones: a row of ones, as an evening-out starts */
    uint64_t count;
} part;

static part *g_parts;
static int g_count, g_room;

static int add(const char *name, int ones, int dims, int s0, int s1, int s2, int s3, int s4)
{
    part *p;
    if (g_count == g_room) {
        part *more = (part *)realloc(g_parts, (size_t)(g_room ? g_room * 2 : 256) * sizeof(part));
        if (!more) return -1;
        g_parts = more, g_room = g_room ? g_room * 2 : 256;
    }
    p = &g_parts[g_count++];
    memset(p, 0, sizeof(*p));
    snprintf(p->name, sizeof(p->name), "%s", name);
    p->dims = dims, p->ones = ones;
    p->shape[0] = s0, p->shape[1] = s1, p->shape[2] = s2, p->shape[3] = s3, p->shape[4] = s4;
    p->count = 1;
    for (int i = 0; i < dims; i++) p->count *= (uint64_t)p->shape[i];
    return 0;
}

static int pair(const char *base, int out, int in)
{
    char name[80];
    snprintf(name, sizeof(name), "%s.weight", base);
    if (add(name, 0, 2, out, in, 0, 0, 0) != 0) return -1;
    snprintf(name, sizeof(name), "%s.bias", base);
    return add(name, 0, 1, out, 0, 0, 0, 0);
}

/* The parts a Wan has, under their names. */
static int list(const sizes *z)
{
    static const char *const LINES[10] = {"self_attn.q",  "self_attn.k",  "self_attn.v",  "self_attn.o", "cross_attn.q",
                                          "cross_attn.k", "cross_attn.v", "cross_attn.o", "ffn.0",       "ffn.2"};
    static const char *const ROWS[5] = {"self_attn.norm_q", "self_attn.norm_k", "cross_attn.norm_q", "cross_attn.norm_k", "norm3"};
    char name[80];
    int bad = add("patch_embedding.weight", 0, 5, z->d, z->chans, 1, 2, 2) | add("patch_embedding.bias", 0, 1, z->d, 0, 0, 0, 0);
    bad |= pair("text_embedding.0", z->d, z->text) | pair("text_embedding.2", z->d, z->d);
    bad |= pair("time_embedding.0", z->d, z->freq) | pair("time_embedding.2", z->d, z->d) | pair("time_projection.1", 6 * z->d, z->d);
    for (int l = 0; l < z->layers && !bad; l++) {
        snprintf(name, sizeof(name), "blocks.%d.modulation", l);
        bad |= add(name, 0, 3, 1, 6, z->d, 0, 0);
        for (int k = 0; k < 10; k++) {
            snprintf(name, sizeof(name), "blocks.%d.%s", l, LINES[k]);
            bad |= pair(name, k == 8 ? z->ff : z->d, k == 9 ? z->ff : z->d);
        }
        for (int k = 0; k < 5; k++) {
            snprintf(name, sizeof(name), "blocks.%d.%s.weight", l, ROWS[k]);
            bad |= add(name, 1, 1, z->d, 0, 0, 0, 0);
        }
        snprintf(name, sizeof(name), "blocks.%d.norm3.bias", l);
        bad |= add(name, 0, 1, z->d, 0, 0, 0, 0);
    }
    bad |= pair("head.head", z->chans * 4, z->d) | add("head.modulation", 0, 3, 1, 2, z->d, 0, 0);
    return bad ? -1 : 0;
}

/* As a real file has it: 16 bits to a number. The numbers are by chance,
 * between a 64th and an eighth to either side, the size a model's are. */
static int make(const char *path, const sizes *z)
{
    enum { AT_ONCE = 1 << 16 };
    static uint16_t buf[AT_ONCE];
    size_t cap, len = 0;
    uint64_t at = 0, total = 0;
    char *head;
    FILE *f;
    int bad = 0;
    if (list(z) != 0) return -1;
    cap = 64 + (size_t)g_count * 200;
    head = (char *)malloc(cap);
    f = fopen(path, "wb");
    if (!head || !f) {
        fprintf(stderr, "wan_time: cannot write %s\n", path);
        free(head);
        if (f) fclose(f);
        return -1;
    }
    len += (size_t)snprintf(head + len, cap - len, "{\"__metadata__\":{\"format\":\"pt\",\"made_up\":\"by wan_time, to measure with\"}");
    for (int i = 0; i < g_count; i++) {
        const part *p = &g_parts[i];
        len += (size_t)snprintf(head + len, cap - len, ",\"%s\":{\"dtype\":\"F16\",\"shape\":[", p->name);
        for (int d = 0; d < p->dims; d++) len += (size_t)snprintf(head + len, cap - len, "%s%d", d ? "," : "", p->shape[d]);
        len += (size_t)snprintf(head + len, cap - len, "],\"data_offsets\":[%llu,%llu]}", (unsigned long long)at, (unsigned long long)(at + p->count * 2));
        at += p->count * 2;
        total += p->count;
    }
    head[len++] = '}';
    while (len % 8) head[len++] = ' ';
    for (int i = 0; i < 8; i++) fputc((int)((uint64_t)len >> (8 * i) & 255), f);
    fwrite(head, 1, len, f);
    for (int i = 0; i < g_count && !bad; i++) {
        const part *p = &g_parts[i];
        for (uint64_t done = 0; done < p->count && !bad;) {
            size_t n = p->count - done < AT_ONCE ? (size_t)(p->count - done) : AT_ONCE;
            for (size_t k = 0; k < n; k++) {
                uint64_t r = chance();
                /* a sign, a size of 2^-6 to 2^-4, and ten bits by chance; or one */
                buf[k] = p->ones ? 0x3c00 : (uint16_t)((r & 1) << 15 | (9 + (r >> 1) % 3) << 10 | (r >> 8 & 1023));
            }
            bad = fwrite(buf, 2, n, f) != n;
            done += n;
        }
    }
    bad |= ferror(f) != 0;
    bad |= fclose(f) != 0;
    free(head);
    if (bad) {
        fprintf(stderr, "wan_time: %s could not be written whole\n", path);
        an_remove(path);
        return -1;
    }
    printf("%s: a made-up model of %d blocks %d wide, %.1f million numbers, %.2f GB\n", path, z->layers, z->d, (double)total / 1e6,
           (double)(at + len + 8) / 1e9);
    return 0;
}

static int number(const char *s, int least, int most, int *out)
{
    char *end = NULL;
    long v = strtol(s, &end, 10);
    if (!*s || *end || v < least || v > most) return -1;
    *out = (int)v;
    return 0;
}

/* Steps on a clip of made-up numbers, each with its time. */
static int steps_on(an_wan_opts o, int steps)
{
    an_wan_sample s;
    char err[400] = "";
    double t0 = an_now_s();
    an_wan *w = an_wan_open(&o, err, sizeof(err));
    if (!w) {
        fprintf(stderr, "wan_time: %s\n", err);
        return 1;
    }
    size_t count = (size_t)an_wan_channels(w) * (size_t)o.frames * (size_t)o.height * (size_t)o.width, n_p = 0;
    size_t words = (size_t)TEXT_ROWS * (size_t)an_wan_text_width(w);
    float *clean = (float *)malloc(count * sizeof(float)), *noise = (float *)malloc(count * sizeof(float)), *text = (float *)malloc(words * sizeof(float));
    int bad = !clean || !noise || !text;
    if (bad) fprintf(stderr, "wan_time: out of memory\n");
    for (size_t i = 0; !bad && i < count; i++) clean[i] = around(), noise[i] = 1.7f * around();
    for (size_t i = 0; !bad && i < words; i++) text[i] = 0.2f * around();
    s.clean = clean, s.noise = noise, s.frames = o.frames, s.height = o.height, s.width = o.width, s.text = text, s.rows = TEXT_ROWS, s.t = 0.5;
    if (!bad) {
        an_wan_numbers(w, &n_p);
        printf("%d blocks, %d places, an adapter of rank %d: %.1f million numbers learn%s; opened in %.1f s\n", an_wan_blocks(w),
               o.frames * (o.height / 2) * (o.width / 2), o.rank, (double)n_p / 1e6,
               an_wan_remakes(w) ? " (what the blocks made is made again on the way back)" : "", an_now_s() - t0);
        fflush(stdout);
    }
    for (int i = 0; !bad && i < steps; i++) {
        double loss = 0, a = an_now_s();
        if (an_wan_step(w, &s, 1e-4, &loss) != 0) {
            fprintf(stderr, "wan_time: %s\n", an_wan_why(w));
            bad = 1;
        } else if (!(loss >= 0 && loss < 1e30)) { /* also not a number */
            fprintf(stderr, "wan_time: step %d gave a loss that is no number\n", i + 1);
            bad = 1;
        } else printf("step %d: %.2f s, loss %.4f\n", i + 1, an_now_s() - a, loss);
        fflush(stdout);
    }
    if (!bad) {
        double loss = 0, a = an_now_s();
        bad = an_wan_loss(w, &s, &loss) != 0;
        if (!bad) printf("one pass forwards: %.2f s\n", an_now_s() - a);
    }
    an_wan_close(w);
    free(clean), free(noise), free(text);
    return bad ? 1 : 0;
}

static int step(int argc, char **argv)
{
    an_wan_opts o;
    int steps = 3, bad = 0;
    memset(&o, 0, sizeof(o));
    o.weights = argv[2], o.rank = 32;
    bad = number(argv[3], 1, 1024, &o.frames) | number(argv[4], 2, 2048, &o.height) | number(argv[5], 2, 2048, &o.width);
    for (int i = 6; i < argc && !bad; i += 2) {
        if (i + 1 >= argc) bad = 1;
        else if (strcmp(argv[i], "--rank") == 0) bad = number(argv[i + 1], 1, 256, &o.rank);
        else if (strcmp(argv[i], "--threads") == 0) bad = number(argv[i + 1], 1, 1024, &o.threads);
        else if (strcmp(argv[i], "--steps") == 0) bad = number(argv[i + 1], 1, 100000, &steps);
        else if (strcmp(argv[i], "--blocks") == 0) bad = number(argv[i + 1], 1, 1000, &o.blocks);
        else bad = 1;
    }
    if (bad) {
        fprintf(stderr, "wan_time: step FILE FRAMES ROWS COLUMNS [--rank N] [--threads N] [--steps N] [--blocks N]\n");
        return 2;
    }
    return steps_on(o, steps);
}

static float *numbers_in(const char *path, size_t *count)
{
    an_wl_layout as;
    return an_wl_numbers(path, count, &as);
}

static int answer(int argc, char **argv)
{
    an_wan_opts o;
    char err[400] = "", *end = NULL;
    size_t n_seen = 0, n_text = 0, count = 0, wide = 0;
    float *seen = NULL, *text = NULL, *out = NULL;
    an_wan *w = NULL;
    double time, t0;
    int bad, learn = 0;
    memset(&o, 0, sizeof(o));
    o.weights = argv[2], o.rank = 1; /* an adapter that has learned nothing changes nothing */
    bad = number(argv[3], 1, 1024, &o.frames) | number(argv[4], 2, 2048, &o.height) | number(argv[5], 2, 2048, &o.width);
    time = strtod(argv[8], &end);
    bad |= !*argv[8] || *end || !(time >= 0 && time <= 1000);
    for (int i = 10; i < argc && !bad;) {
        if (i + 1 < argc && strcmp(argv[i], "--threads") == 0) bad = number(argv[i + 1], 1, 1024, &o.threads), i += 2;
        else if (i + 2 < argc && strcmp(argv[i], "--after") == 0) bad = number(argv[i + 1], 1, 100000, &learn), o.out = argv[i + 2], o.rank = 16, i += 3;
        else bad = 1;
    }
    if (bad) {
        fprintf(stderr, "wan_time: answer FILE FRAMES ROWS COLUMNS SEEN TEXT TIME OUT [--threads N] [--after STEPS ADAPTER], TIME from 0 to 1000\n");
        return 2;
    }
    seen = numbers_in(argv[6], &n_seen), text = numbers_in(argv[7], &n_text);
    bad = !seen || !text;
    if (bad) fprintf(stderr, "wan_time: %s could not be read as numbers of 32 bits\n", seen ? argv[7] : argv[6]);
    if (!bad && !(w = an_wan_open(&o, err, sizeof(err)))) {
        fprintf(stderr, "wan_time: %s\n", err);
        bad = 1;
    }
    if (!bad) {
        count = (size_t)an_wan_channels(w) * (size_t)o.frames * (size_t)o.height * (size_t)o.width;
        wide = (size_t)an_wan_text_width(w);
        if (n_seen != count || n_text == 0 || n_text % wide || n_text / wide > TEXT_ROWS) {
            fprintf(stderr, "wan_time: %s has %zu numbers where the clip has %zu, or %s is not rows of %zu numbers, %d at most\n", argv[6], n_seen,
                    count, argv[7], wide, (int)TEXT_ROWS);
            bad = 1;
        }
    }
    if (!bad && !(out = (float *)malloc(count * sizeof(float)))) bad = 1;
    if (!bad && learn) { /* towards a made-up clip, from the clip in SEEN as the noise */
        an_wan_sample s;
        for (size_t i = 0; i < count; i++) out[i] = around();
        s.clean = out, s.noise = seen, s.frames = o.frames, s.height = o.height, s.width = o.width, s.text = text, s.rows = (int)(n_text / wide), s.t = 0.5;
        for (int i = 0; i < learn && !bad; i++) {
            double loss = 0;
            bad = an_wan_step(w, &s, 1e-3, &loss) != 0;
            if (!bad) printf("step %d: loss %.4f\n", i + 1, loss);
        }
        if (!bad) bad = an_wan_save(w) != 0;
        if (bad) fprintf(stderr, "wan_time: %s\n", an_wan_why(w));
        else printf("the adapter is in %s\n", o.out);
    }
    t0 = an_now_s();
    if (!bad && an_wan_answer(w, seen, o.frames, o.height, o.width, text, (int)(n_text / wide), time, out) != 0) {
        fprintf(stderr, "wan_time: %s\n", an_wan_why(w));
        bad = 1;
    }
    if (!bad) {
        FILE *f = fopen(argv[9], "wb");
        printf("%d places and %d rows of text, answered in %.2f s\n", o.frames * (o.height / 2) * (o.width / 2), (int)(n_text / wide), an_now_s() - t0);
        bad = !f || fwrite(out, sizeof(float), count, f) != count;
        if (f) bad |= fclose(f) != 0;
        if (bad) fprintf(stderr, "wan_time: %s could not be written whole\n", argv[9]);
    }
    if (w) an_wan_close(w);
    free(seen), free(text), free(out);
    return bad ? 1 : 0;
}

/* What `learn` was asked for, from its words; not 0 when they make no sense. */
static int lesson_from(int argc, char **argv, an_wan_opts *o, an_wl_lesson *l)
{
    char *end = NULL;
    int bad;
    memset(o, 0, sizeof(*o));
    o->weights = argv[2], o->rank = 32, o->out = argv[9];
    l->clips = argv[6], l->text = argv[7], l->steps = 0, l->held = 0, l->seed = 1, l->each = 0, l->rate = 1e-4;
    bad = number(argv[3], 1, 1024, &o->frames) | number(argv[4], 2, 2048, &o->height) | number(argv[5], 2, 2048, &o->width) |
          number(argv[8], 1, 10000000, &l->steps);
    for (int i = 10; i < argc && !bad; i += 2) {
        if (i + 1 >= argc) bad = 1;
        else if (strcmp(argv[i], "--threads") == 0) bad = number(argv[i + 1], 1, 1024, &o->threads);
        else if (strcmp(argv[i], "--rank") == 0) bad = number(argv[i + 1], 1, 256, &o->rank);
        else if (strcmp(argv[i], "--blocks") == 0) bad = number(argv[i + 1], 1, 1000, &o->blocks);
        else if (strcmp(argv[i], "--seed") == 0) bad = number(argv[i + 1], 0, 1000000000, &l->seed);
        else if (strcmp(argv[i], "--held") == 0) bad = number(argv[i + 1], 0, 1000000, &l->held);
        else if (strcmp(argv[i], "--text-each") == 0) bad = number(argv[i + 1], 1, TEXT_ROWS, &l->each);
        else if (strcmp(argv[i], "--from") == 0) o->from = argv[i + 1], bad = !*argv[i + 1];
        else if (strcmp(argv[i], "--rate") == 0) l->rate = strtod(argv[i + 1], &end), bad = !*argv[i + 1] || *end || !(l->rate > 0 && l->rate < 1);
        else bad = 1;
    }
    return bad;
}

static int learn(int argc, char **argv)
{
    an_wan_opts o;
    an_wl_lesson l;
    double before[2], after[2];
    char why[700] = "";
    if (lesson_from(argc, argv, &o, &l) != 0) {
        fprintf(stderr, "wan_time: learn FILE FRAMES ROWS COLUMNS CLIPS TEXT STEPS ADAPTER [--threads N] [--rank N] [--rate R] [--seed N] [--held K] "
                        "[--text-each ROWS] [--blocks N] [--from ADAPTER]\n");
        return 2;
    }
    if (an_wl_learn(&o, &l, before, after, why, sizeof(why)) != 0) {
        fprintf(stderr, "wan_time: %s\n", why);
        return 1;
    }
    return 0;
}

/* A file as NumPy writes one, of numbers of the kind `descr` names, laid
 * out with the sides `sides` says. */
static int numpy_sided(const char *path, const char *descr, const char *order, const char *sides, const void *data, size_t each, size_t n)
{
    char head[128];
    FILE *f = fopen(path, "wb");
    int len = snprintf(head, sizeof(head), "{'descr': '%s', 'fortran_order': %s, 'shape': (%s), }", descr, order, sides);
    int bad = !f || len < 0 || len > 116;
    if (!bad) {
        memset(head + len, ' ', (size_t)(117 - len));
        head[117] = '\n';
        bad = fwrite("\x93NUMPY\x01\x00\x76\x00", 1, 10, f) != 10 || fwrite(head, 1, 118, f) != 118 || fwrite(data, each, n, f) != n;
    }
    if (f && fclose(f) != 0) bad = 1;
    return bad ? -1 : 0;
}

/* The same with all its numbers in one row. */
static int numpy_out(const char *path, const char *descr, const char *order, const void *data, size_t each, size_t n)
{
    char sides[32];
    snprintf(sides, sizeof(sides), "%zu,", n);
    return numpy_sided(path, descr, order, sides, data, each, n);
}

static int same_files(const char *a, const char *b)
{
    FILE *fa = an_fopen(a, "rb"), *fb = an_fopen(b, "rb");
    int same = fa && fb, ca = 0, cb = 0;
    long n = 0;
    while (same && ca != EOF) ca = fgetc(fa), cb = fgetc(fb), same = ca == cb, n++;
    if (fa) fclose(fa);
    if (fb) fclose(fb);
    return same && n > 1;
}

/* Files for the checks of the command (tests/wan.cmake), in a folder that
 * is there: the small model, three clips of two frames of 8 by 8 with their
 * texts, laid out in the ways the command takes, and in ways it has to
 * refuse. The third clip is the second again, to be held back. */
static int lesson_files(const char *dir)
{
    enum { CLIP = 16 * 2 * 8 * 8, ROWS = 5, WIDE = 512, MANY = 40, PICTURE = 16 * 8 * 8, STEPS = 60, LONG = 2 * (TEXT_ROWS + 1) * WIDE };
    static float clips[3 * CLIP], texts[3 * ROWS * WIDE], many[MANY * PICTURE], longer[LONG];
    static double doubles[3 * CLIP];
    char path[700];
    FILE *f;
    int bad = strlen(dir) > 600, first[MANY], late = -1;
    g_state = 0x6c6573736f6eull;
    for (int i = 0; i < CLIP; i++) clips[i] = 1.5f + 0.3f * around(), clips[CLIP + i] = -1.5f + 0.3f * around();
    memcpy(clips + 2 * CLIP, clips + CLIP, CLIP * sizeof(float));
    for (int i = 0; i < 2 * ROWS * WIDE; i++) texts[i] = 0.2f * around();
    memcpy(texts + 2 * ROWS * WIDE, texts + ROWS * WIDE, ROWS * WIDE * sizeof(float));
    for (int i = 0; i < 3 * CLIP; i++) doubles[i] = clips[i];
#define FILE_OF(name) (snprintf(path, sizeof(path), "%s/" name, dir), path)
    if (!bad) bad = make(FILE_OF("small.safetensors"), &SIZES[2]) != 0;
    bad = bad || numpy_sided(FILE_OF("clips.npy"), "<f4", "False", "3, 16, 2, 8, 8", clips, sizeof(float), 3 * CLIP) != 0;
    bad = bad || numpy_sided(FILE_OF("pictures.npy"), "<f4", "False", "6, 16, 8, 8", clips, sizeof(float), 3 * CLIP) != 0;
    bad = bad || numpy_sided(FILE_OF("two-pictures.npy"), "<f4", "False", "2, 16, 8, 8", clips, sizeof(float), 2 * PICTURE) != 0;
    bad = bad || numpy_sided(FILE_OF("text.npy"), "<f4", "False", "1, 5, 512", texts, sizeof(float), ROWS * WIDE) != 0;
    bad = bad || numpy_sided(FILE_OF("rows.npy"), "<f4", "False", "5, 512", texts, sizeof(float), ROWS * WIDE) != 0;
    /* one text of six rows, which is not a text for each of six pictures */
    bad = bad || numpy_sided(FILE_OF("six-rows.npy"), "<f4", "False", "6, 512", texts, sizeof(float), 6 * WIDE) != 0;
    bad = bad || numpy_sided(FILE_OF("texts.npy"), "<f4", "False", "3, 5, 512", texts, sizeof(float), 3 * ROWS * WIDE) != 0;
    /* and what is not taken */
    bad = bad || numpy_sided(FILE_OF("two-texts.npy"), "<f4", "False", "2, 5, 512", texts, sizeof(float), 2 * ROWS * WIDE) != 0;
    for (int i = 0; i < LONG; i++) longer[i] = 0.2f * around(); /* a row more than any Wan reads, for each of two pictures */
    bad = bad || numpy_sided(FILE_OF("long-texts.npy"), "<f4", "False", "2, 513, 512", longer, sizeof(float), LONG) != 0;
    bad = bad || numpy_sided(FILE_OF("narrow-texts.npy"), "<f4", "False", "3, 10, 256", texts, sizeof(float), 3 * ROWS * WIDE) != 0;
    bad = bad || numpy_out(FILE_OF("one-row.npy"), "<f4", "False", clips, sizeof(float), 3 * CLIP) != 0;
    bad = bad || numpy_sided(FILE_OF("other-coder.npy"), "<f4", "False", "3, 8, 4, 8, 8", clips, sizeof(float), 3 * CLIP) != 0;
    bad = bad || numpy_sided(FILE_OF("three-sides.npy"), "<f4", "False", "96, 8, 8", clips, sizeof(float), 3 * CLIP) != 0;
    bad = bad || numpy_sided(FILE_OF("six-sides.npy"), "<f4", "False", "3, 16, 2, 2, 4, 8", clips, sizeof(float), 3 * CLIP) != 0;
    bad = bad || numpy_sided(FILE_OF("uneven.npy"), "<f4", "False", "2, 16, 2, 3, 32", clips, sizeof(float), 3 * CLIP) != 0;
    bad = bad || numpy_sided(FILE_OF("doubles.npy"), "<f8", "False", "3, 16, 2, 8, 8", doubles, sizeof(double), 3 * CLIP) != 0;
    if (!bad) {
        f = an_fopen(FILE_OF("plain.bin"), "wb");
        bad = !f || fwrite(clips, sizeof(float), 3 * CLIP, f) != 3 * CLIP;
        if (f && fclose(f) != 0) bad = 1;
    }
    /* Forty pictures, of which one cannot be learned from: the one that a
     * run of sixty steps comes to first after its fiftieth, when the adapter
     * has been written once. The steps draw as an_wl_learn does with the
     * seed the command gives it (1): a time, a clip, a noise. */
    g_state = 0x6c6561726eull + 1;
    for (int k = 0; k < MANY; k++) first[k] = 0;
    for (int i = 1; i <= STEPS; i++) {
        int k;
        chance();
        k = (int)(chance() % (uint64_t)MANY);
        chance();
        if (!first[k]) first[k] = i;
        if (late < 0 && i > 50 && first[k] == i) late = k;
    }
    g_state = 0x6d616e79ull;
    for (int i = 0; i < MANY * PICTURE; i++) many[i] = 0.5f * around();
    if (late < 0) fprintf(stderr, "wan_time: none of %d pictures comes first after the fiftieth of %d steps\n", (int)MANY, (int)STEPS), bad = 1;
    else
        for (int i = 0; i < PICTURE; i++) many[late * PICTURE + i] = 1e30f;
    bad = bad || numpy_sided(FILE_OF("late.npy"), "<f4", "False", "40, 16, 8, 8", many, sizeof(float), MANY * PICTURE) != 0;
    for (int i = 0; i < 2 * PICTURE; i++) many[i] = 1e30f; /* and two that cannot, for a run that fails at once */
    bad = bad || numpy_sided(FILE_OF("runaway.npy"), "<f4", "False", "2, 16, 8, 8", many, sizeof(float), 2 * PICTURE) != 0;
    if (!bad) printf("picture %d of late.npy cannot be learned from, and step %d is the first to come to it\n", late + 1, first[late]);
#undef FILE_OF
    if (bad) fprintf(stderr, "wan_time: could not write the files into %s\n", dir);
    return bad ? 1 : 0;
}

#define CHECK(what) \
    do { \
        if (!(what)) { \
            fprintf(stderr, "wan_time: line %d: not so: %s\n", __LINE__, #what); \
            bad = 1; \
        } \
    } while (0)

/* The parts of `learn` that can be tried without a real model: the files it
 * reads, the chance it draws, that the clips held back are the last ones,
 * that learning a clip shows on the same clip held back, and that each clip
 * is learned and measured with its own text when it has one. */
static int try_learning(const char *path)
{
    enum { CLIP = 16 * 2 * 8 * 8, ROWS = 5, WIDE = 512, DRAWS = 4096 };
    static float clips[3 * CLIP], text[ROWS * WIDE], said[2 * ROWS * WIDE], texts[3 * ROWS * WIDE], draws[DRAWS], again[DRAWS];
    static double wide[4] = {1, 2, 3, 4};
    char in_clips[600], in_text[600], in_texts[600], in_wrong[600], in_pair[600], out[600], why[700] = "";
    an_wan_opts o, few;
    an_wl_lesson l;
    an_wl_layout as;
    double before[2], after[2], first[2], learned[2], other[2], mean = 0, square = 0, beside = 0;
    size_t n = 0;
    float *back;
    int bad = 0;
    FILE *f;
    if (strlen(path) > 500) return 1;
    snprintf(in_clips, sizeof(in_clips), "%s.clips.npy", path), snprintf(in_text, sizeof(in_text), "%s.text", path);
    snprintf(in_wrong, sizeof(in_wrong), "%s.wrong.npy", path), snprintf(in_pair, sizeof(in_pair), "%s.pair.npy", path);
    snprintf(out, sizeof(out), "%s.adapter", path), snprintf(in_texts, sizeof(in_texts), "%s.texts", path);

    CHECK(an_wl_shifted(0, 3) == 0 && an_wl_shifted(1, 3) == 1 && fabs(an_wl_shifted(0.5, 3) - 0.75) < 1e-12 && fabs(an_wl_shifted(0.25, 3) - 0.5) < 1e-12);
    CHECK(fabs(an_wl_shifted(0.3, 1) - 0.3) < 1e-12);

    /* Chance from a bell curve: the same for the same seed, other numbers
     * for another, about nothing on average and about one in the square,
     * few beyond three, and a number telling nothing of the next. */
    an_wl_bells(draws, DRAWS, 7), an_wl_bells(again, DRAWS, 7);
    CHECK(memcmp(draws, again, sizeof(draws)) == 0);
    an_wl_bells(again, DRAWS - 1, 8);
    CHECK(memcmp(draws, again, sizeof(draws)) != 0 && again[DRAWS - 1] == draws[DRAWS - 1]);
    n = 0;
    for (int i = 0; i < DRAWS; i++) mean += draws[i], square += (double)draws[i] * draws[i], n += fabs(draws[i]) > 3;
    for (int i = 0; i + 1 < DRAWS; i++) beside += (double)draws[i] * draws[i + 1];
    CHECK(fabs(mean / DRAWS) < 0.06 && fabs(square / DRAWS - 1) < 0.08 && fabs(beside / DRAWS) < 0.06 && n < 30 && n > 0);

    /* Three clips: a bright one, a dark one, and the dark one again, which
     * is the one held back. What is learned from the dark one has to show
     * on it; learning from the bright one alone makes it worse (that was
     * tried: the loss then goes up to nearly twice what it was). */
    for (int i = 0; i < CLIP; i++) clips[i] = 1.5f + 0.3f * around(), clips[CLIP + i] = -1.5f + 0.3f * around();
    memcpy(clips + 2 * CLIP, clips + CLIP, CLIP * sizeof(float));
    for (int i = 0; i < ROWS * WIDE; i++) text[i] = 0.2f * around();
    CHECK(numpy_out(in_clips, "<f4", "False", clips, sizeof(float), 3 * CLIP) == 0);
    f = fopen(in_text, "wb");
    CHECK(f && fwrite(text, sizeof(float), ROWS * WIDE, f) == ROWS * WIDE);
    if (f) CHECK(fclose(f) == 0);

    /* A file of NumPy's comes back as the numbers alone, and a plain file as
     * it is; one of another kind of number, or laid out the other way, is
     * refused rather than read as nonsense. */
    back = numbers_in(in_clips, &n);
    CHECK(back && n == 3 * CLIP && memcmp(back, clips, sizeof(clips)) == 0);
    free(back);
    back = numbers_in(in_text, &n);
    CHECK(back && n == ROWS * WIDE && memcmp(back, text, sizeof(text)) == 0);
    free(back);
    CHECK(numpy_out(in_wrong, "<f8", "False", wide, sizeof(double), 4) == 0);
    CHECK((back = numbers_in(in_wrong, &n)) == NULL);
    free(back);
    CHECK(numpy_out(in_wrong, "<f4", "True", clips, sizeof(float), 8) == 0);
    CHECK((back = numbers_in(in_wrong, &n)) == NULL);
    free(back);
    CHECK(numpy_out(in_wrong, "<f4", "False", clips, sizeof(float), 8) == 0);
    CHECK((back = numbers_in(in_wrong, &n)) != NULL && n == 8 && memcmp(back, clips, 8 * sizeof(float)) == 0);
    free(back);

    /* How a file says it is laid out comes back with its numbers; a plain
     * file says nothing; and a file whose sides do not make the count of
     * its numbers is not read. */
    CHECK((back = an_wl_numbers(in_wrong, &n, &as)) != NULL && as.n == 1 && as.side[0] == 8 && strcmp(an_wl_sides(&as, why, sizeof(why)), "(8)") == 0);
    free(back);
    CHECK(numpy_sided(in_wrong, "<f4", "False", "2, 1, 4", clips, sizeof(float), 8) == 0);
    CHECK((back = an_wl_numbers(in_wrong, &n, &as)) != NULL && n == 8 && as.n == 3 && as.side[0] == 2 && as.side[1] == 1 && as.side[2] == 4);
    CHECK(strcmp(an_wl_sides(&as, why, sizeof(why)), "(2, 1, 4)") == 0 && an_wl_ends_in(&as, 1, 4) && an_wl_ends_in(&as, 0, 4) && !an_wl_ends_in(&as, 2, 4) && !an_wl_ends_in(&as, 1, 2));
    free(back);
    CHECK(numpy_sided(in_wrong, "<f4", "False", "2, 4", clips, sizeof(float), 8) == 0);
    CHECK((back = an_wl_numbers(in_wrong, &n, &as)) != NULL && as.n == 2 && an_wl_ends_in(&as, 2, 4) && an_wl_ends_in(&as, 0, 4) && !an_wl_ends_in(&as, 0, 2) &&
          !an_wl_ends_in(&as, 4, 4));
    free(back);
    CHECK(numpy_sided(in_wrong, "<f4", "False", "2, 1, 3", clips, sizeof(float), 8) == 0);
    CHECK((back = an_wl_numbers(in_wrong, &n, &as)) == NULL);
    free(back);
    CHECK(numpy_sided(in_wrong, "<f4", "False", "2, 1, 5", clips, sizeof(float), 8) == 0);
    CHECK((back = an_wl_numbers(in_wrong, &n, &as)) == NULL);
    free(back);
    CHECK(numpy_sided(in_wrong, "<f4", "False", "2, 1, x", clips, sizeof(float), 8) == 0);
    CHECK((back = an_wl_numbers(in_wrong, &n, &as)) == NULL);
    free(back);
    CHECK(numpy_sided(in_wrong, "<f4", "False", "1, 1, 1, 1, 1, 1, 1, 1, 8", clips, sizeof(float), 8) == 0);
    CHECK((back = an_wl_numbers(in_wrong, &n, &as)) == NULL);
    free(back);
    CHECK((back = an_wl_numbers(in_text, &n, &as)) != NULL && as.n == 0 && an_wl_ends_in(&as, 7, 7) && an_wl_sides(&as, why, sizeof(why))[0] == '\0');
    free(back);
    why[0] = '\0';

    memset(&o, 0, sizeof(o));
    o.weights = path, o.rank = 4, o.threads = 2, o.frames = 2, o.height = 8, o.width = 8, o.out = out;
    l.clips = in_clips, l.text = in_text, l.steps = 32, l.held = 1, l.seed = 1, l.each = 0, l.rate = 2e-3;
    CHECK(an_wl_learn(&o, &l, before, after, why, sizeof(why)) == 0);
    CHECK(before[0] > 0 && before[1] > 0 && after[0] < 0.8 * before[0] && after[1] < 0.95 * before[1]);
    CHECK(after[0] < 0.9 * after[1]); /* a clip that shows through the noise is easier than none; measured 0.73 */
    first[0] = before[0], first[1] = before[1], learned[0] = after[0], learned[1] = after[1];

    /* Going on: sixteen steps, and sixteen more from what they wrote, come
     * to the adapter that the thirty-two above came to in one run, byte for
     * byte, and to what the optimizer remembers of it; the second run
     * begins measuring where the first ended. From the adapter alone the
     * way is another, and what is no adapter is refused. */
    {
        char half[620], more[620], half_opt[640], more_opt[640], out_opt[640];
        double mid[2];
        snprintf(half, sizeof(half), "%s.half", path), snprintf(more, sizeof(more), "%s.more", path);
        snprintf(half_opt, sizeof(half_opt), "%s.optimizer", half), snprintf(more_opt, sizeof(more_opt), "%s.optimizer", more);
        snprintf(out_opt, sizeof(out_opt), "%s.optimizer", out);
        o.out = half, l.steps = 16;
        CHECK(an_wl_learn(&o, &l, before, mid, why, sizeof(why)) == 0 && before[0] == first[0] && before[1] == first[1]);
        CHECK(!same_files(half, out) && !same_files(half_opt, out_opt) && same_files(half, half));
        o.from = half, o.out = more;
        CHECK(an_wl_learn(&o, &l, before, after, why, sizeof(why)) == 0);
        CHECK(fabs(before[0] - mid[0]) < 1e-9 && fabs(before[1] - mid[1]) < 1e-9 && fabs(after[0] - learned[0]) < 1e-9 && fabs(after[1] - learned[1]) < 1e-9);
        CHECK(same_files(more, out) && same_files(more_opt, out_opt));
        CHECK(an_remove(half_opt) == 0);
        CHECK(an_wl_learn(&o, &l, before, after, why, sizeof(why)) == 0 && fabs(before[0] - mid[0]) < 1e-9 && !same_files(more, out));
        o.from = in_clips;
        CHECK(an_wl_learn(&o, &l, before, after, why, sizeof(why)) != 0 && strstr(why, in_clips));
        o.from = NULL, o.out = out, l.steps = 32;
        CHECK(an_remove(half) == 0 && an_remove(more) == 0 && an_remove(more_opt) == 0 && an_remove(out_opt) == 0);
    }

    /* The loss on the clip held back, as it was before, worked out here a
     * second time: four times where the clip shows through the noise and
     * four from noise alone, with the noises that `held_loss` draws, each
     * four as a mean. (An adapter that has learned nothing changes nothing,
     * whatever chance it was begun with.) */
    {
        static const double times[8] = {0.2, 0.45, 0.7, 0.95, 1, 1, 1, 1};
        static float noise[CLIP];
        an_wan_sample s;
        an_wan *w = an_wan_open(&o, why, sizeof(why));
        double sum[2] = {0, 0}, loss = 0;
        CHECK(w != NULL);
        memset(&s, 0, sizeof(s));
        s.clean = clips + 2 * CLIP, s.noise = noise, s.frames = o.frames, s.height = o.height, s.width = o.width, s.text = text, s.rows = ROWS;
        for (int t = 0; t < 8 && w; t++) {
            an_wl_bells(noise, CLIP, 0x68656c64ull + (uint64_t)t);
            s.t = times[t];
            CHECK(an_wan_loss(w, &s, &loss) == 0);
            sum[t / 4] += loss;
        }
        if (w) an_wan_close(w);
        CHECK(fabs(sum[0] / 4 - first[0]) < 1e-5 * first[0] && fabs(sum[1] / 4 - first[1]) < 1e-5 * first[1]);
    }
    f = fopen(out, "rb");
    CHECK(f && fgetc(f) != EOF);
    if (f) fclose(f);

    /* The clip held back is the last in the file and no other: the second
     * clip twice, with the last held back, starts from the same loss; with
     * two held back the loss is their mean, not their sum. */
    CHECK(numpy_out(in_pair, "<f4", "False", clips + CLIP, sizeof(float), 2 * CLIP) == 0);
    l.clips = in_pair, l.steps = 1;
    CHECK(an_wl_learn(&o, &l, before, after, why, sizeof(why)) == 0);
    CHECK(fabs(before[0] - first[0]) < 1e-5 * first[0] && fabs(before[1] - first[1]) < 1e-5 * first[1]);
    l.clips = in_clips, l.held = 2;
    CHECK(an_wl_learn(&o, &l, before, after, why, sizeof(why)) == 0);
    CHECK(fabs(before[0] - first[0]) < 0.2 * first[0] && fabs(before[1] - first[1]) < 0.2 * first[1] && before[0] != first[0]);

    /* Nothing is learned from a clip held back: with the bright clip to
     * learn from and the dark one held back, the dark one gets worse. */
    CHECK(numpy_out(in_pair, "<f4", "False", clips, sizeof(float), 2 * CLIP) == 0);
    l.clips = in_pair, l.held = 1, l.steps = 32;
    CHECK(an_wl_learn(&o, &l, before, after, why, sizeof(why)) == 0);
    CHECK(fabs(before[0] - first[0]) < 1e-5 * first[0] && after[0] > 1.2 * before[0] && after[1] > 1.2 * before[1]);

    /* A text for each clip. The model is opened for the five rows of text
     * there are and no more, and the texts are louder than the one above:
     * among 512 rows, 507 of them empty, this small model hardly minds what
     * the text is (another text moved its loss by less than a part in ten
     * thousand), and it took 96 steps to tell two texts apart, with some
     * texts not even then.
     *
     * With the same text three times over, all is as it is with that one
     * text for all. */
    few = o, few.text = ROWS;
    for (int i = 0; i < 2 * ROWS * WIDE; i++) said[i] = around(); /* both now: `learning` starts the chance over */
    CHECK(memcmp(said, said + ROWS * WIDE, sizeof(text)) != 0);
    for (int k = 0; k < 3; k++) memcpy(texts + k * ROWS * WIDE, said, sizeof(text));
    CHECK(numpy_out(in_texts, "<f4", "False", texts, sizeof(float), ROWS * WIDE) == 0);
    l.clips = in_clips, l.text = in_texts, l.each = 0, l.held = 1, l.steps = 32;
    CHECK(an_wl_learn(&few, &l, first, learned, why, sizeof(why)) == 0);
    CHECK(numpy_out(in_texts, "<f4", "False", texts, sizeof(float), 3 * ROWS * WIDE) == 0);
    l.each = ROWS;
    CHECK(an_wl_learn(&few, &l, before, after, why, sizeof(why)) == 0);
    CHECK(first[0] > 0 && fabs(before[0] - first[0]) < 1e-4 * first[0] && fabs(before[1] - first[1]) < 1e-4 * first[1]);
    CHECK(fabs(after[0] - learned[0]) < 1e-4 * learned[0] && fabs(after[1] - learned[1]) < 1e-4 * learned[1]);

    /* The bright clip has one text and the dark one another. From noise
     * alone the text is all there is to go by: the dark clip held back with
     * its own text gets better, and held back with the bright one's text it
     * gets worse than it was, because that text has come to mean bright.
     * (Measured with six pairs of texts: to between 0.23 and 0.25 of what
     * it was, and to between 1.9 and 2.2 times what it was.) */
    for (int k = 1; k < 3; k++) memcpy(texts + k * ROWS * WIDE, said + ROWS * WIDE, sizeof(text));
    CHECK(numpy_out(in_texts, "<f4", "False", texts, sizeof(float), 3 * ROWS * WIDE) == 0);
    l.steps = 64, l.rate = 6e-3;
    CHECK(an_wl_learn(&few, &l, before, after, why, sizeof(why)) == 0);
    CHECK(before[1] > 0 && after[1] < 0.5 * before[1]);
    other[0] = before[0], other[1] = before[1];
    memcpy(texts + 2 * ROWS * WIDE, said, sizeof(text));
    CHECK(numpy_out(in_texts, "<f4", "False", texts, sizeof(float), 3 * ROWS * WIDE) == 0);
    CHECK(an_wl_learn(&few, &l, before, after, why, sizeof(why)) == 0);
    CHECK(before[0] != other[0] && before[1] != other[1] && after[1] > 1.5 * before[1]);

    /* Files that say how they are laid out, as the library writes them: the
     * clips and the texts are taken when their last sides are the ones they
     * are read by, and start from the same loss as when they said nothing.
     * Laid out another way, with the count of numbers just as it should
     * be, they are refused: read as they are, they would be nonsense. */
    other[0] = before[0], other[1] = before[1];
    CHECK(numpy_sided(in_wrong, "<f4", "False", "3, 16, 2, 8, 8", clips, sizeof(float), 3 * CLIP) == 0);
    CHECK(numpy_sided(in_texts, "<f4", "False", "3, 5, 512", texts, sizeof(float), 3 * ROWS * WIDE) == 0);
    l.clips = in_wrong, l.steps = 1;
    CHECK(an_wl_learn(&few, &l, before, after, why, sizeof(why)) == 0);
    CHECK(fabs(before[0] - other[0]) < 1e-4 * other[0] && fabs(before[1] - other[1]) < 1e-4 * other[1]);
    CHECK(numpy_sided(in_texts, "<f4", "False", "1, 5, 1536", texts, sizeof(float), 3 * ROWS * WIDE) == 0);
    CHECK(an_wl_learn(&few, &l, before, after, why, sizeof(why)) != 0 &&
          strstr(why, "laid out as (1, 5, 1536), where a text of 5 rows for each clip ends in (5, 512)"));
    CHECK(numpy_sided(in_texts, "<f4", "False", "5, 3, 512", texts, sizeof(float), 3 * ROWS * WIDE) == 0);
    CHECK(an_wl_learn(&few, &l, before, after, why, sizeof(why)) != 0 && strstr(why, "laid out as (5, 3, 512)"));
    CHECK(numpy_sided(in_texts, "<f4", "False", "3, 5, 512", texts, sizeof(float), 3 * ROWS * WIDE) == 0);
    CHECK(numpy_sided(in_wrong, "<f4", "False", "3, 16, 2, 4, 16", clips, sizeof(float), 3 * CLIP) == 0);
    CHECK(an_wl_learn(&few, &l, before, after, why, sizeof(why)) != 0 && strstr(why, "laid out as (3, 16, 2, 4, 16), where clips of 8 rows and 8 columns"));
    few.height = 4, few.width = 16; /* as many numbers to a clip, and rows are not columns */
    CHECK(an_wl_learn(&few, &l, before, after, why, sizeof(why)) == 0);
    CHECK(numpy_sided(in_wrong, "<f4", "False", "3, 16, 2, 16, 4", clips, sizeof(float), 3 * CLIP) == 0);
    CHECK(an_wl_learn(&few, &l, before, after, why, sizeof(why)) != 0 && strstr(why, "where clips of 4 rows and 16 columns end in (4, 16)"));
    few.height = 8, few.width = 8;
    CHECK(numpy_sided(in_texts, "<f4", "False", "1, 5, 512", texts, sizeof(float), ROWS * WIDE) == 0);
    l.clips = in_clips, l.each = 0;
    CHECK(an_wl_learn(&few, &l, before, after, why, sizeof(why)) == 0);
    CHECK(numpy_sided(in_texts, "<f4", "False", "1, 512, 5", texts, sizeof(float), ROWS * WIDE) == 0);
    CHECK(an_wl_learn(&few, &l, before, after, why, sizeof(why)) != 0 && strstr(why, "laid out as (1, 512, 5), where rows of text end in (512)"));
    CHECK(numpy_out(in_texts, "<f4", "False", texts, sizeof(float), 3 * ROWS * WIDE) == 0);
    l.each = ROWS, l.rate = 2e-3;

    /* A text for each clip has to be there for each, the ones held back
     * too. */
    l.steps = 1, l.text = in_text;
    CHECK(an_wl_learn(&o, &l, before, after, why, sizeof(why)) != 0 && strstr(why, "not a text of 5 rows of 512 numbers for each of the 3 clips"));
    l.text = in_texts, l.clips = in_pair;
    CHECK(an_wl_learn(&o, &l, before, after, why, sizeof(why)) != 0 && strstr(why, "for each of the 2 clips"));
    l.clips = in_clips, l.each = 3;
    CHECK(an_wl_learn(&o, &l, before, after, why, sizeof(why)) != 0 && strstr(why, "not a text of 3 rows"));
    l.each = 0, l.text = in_text;

    /* Clips that are not whole (here two and a little more), or none left
     * to learn from, are refused. */
    CHECK(numpy_out(in_wrong, "<f4", "False", clips, sizeof(float), 2 * CLIP + 8) == 0);
    l.clips = in_wrong, l.steps = 1;
    CHECK(an_wl_learn(&o, &l, before, after, why, sizeof(why)) != 0 && strstr(why, "not whole clips of 2048"));
    l.clips = in_clips, l.held = 3;
    CHECK(an_wl_learn(&o, &l, before, after, why, sizeof(why)) != 0 && strstr(why, "besides the 3 held back"));
    l.held = 1, l.text = in_wrong;
    CHECK(an_wl_learn(&o, &l, before, after, why, sizeof(why)) != 0 && strstr(why, "rows of 512"));
    l.text = in_text, l.clips = "wan-time-no-such-file";
    CHECK(an_wl_learn(&o, &l, before, after, why, sizeof(why)) != 0 && strstr(why, "wan-time-no-such-file could not be read"));

    /* The words of `learn`: each lands where it belongs, and what is not a
     * number in its range, has no value, or is not known is refused. */
    {
        static char w[20][12] = {"wan_time", "learn", "m", "2", "8", "16", "c", "t", "7", "a", "--text-each", "5", "--held", "2", "--rate", "0.5",
                                 "--threads", "3", "--from", "ad"};
        char *words[20];
        an_wan_opts asked;
        an_wl_lesson told;
        for (int i = 0; i < 20; i++) words[i] = w[i];
        CHECK(lesson_from(20, words, &asked, &told) == 0 && asked.from && strcmp(asked.from, "ad") == 0 && lesson_from(19, words, &asked, &told) != 0);
        w[19][0] = '\0';
        CHECK(lesson_from(20, words, &asked, &told) != 0);
        CHECK(lesson_from(18, words, &asked, &told) == 0 && asked.from == NULL);
        CHECK(told.each == 5 && told.held == 2 && told.steps == 7 && told.rate == 0.5 && told.seed == 1 && strcmp(told.clips, "c") == 0 &&
              strcmp(told.text, "t") == 0);
        CHECK(asked.frames == 2 && asked.height == 8 && asked.width == 16 && asked.threads == 3 && asked.rank == 32 && strcmp(asked.weights, "m") == 0 &&
              strcmp(asked.out, "a") == 0);
        CHECK(lesson_from(10, words, &asked, &told) == 0 && told.each == 0 && told.held == 0 && told.rate == 1e-4);
        CHECK(lesson_from(17, words, &asked, &told) != 0 && lesson_from(11, words, &asked, &told) != 0);
        snprintf(w[11], sizeof(w[11]), "%s", "0");
        CHECK(lesson_from(18, words, &asked, &told) != 0);
        snprintf(w[11], sizeof(w[11]), "%s", "513");
        CHECK(lesson_from(18, words, &asked, &told) != 0);
        snprintf(w[11], sizeof(w[11]), "%s", "512"), snprintf(w[15], sizeof(w[15]), "%s", "1");
        CHECK(lesson_from(12, words, &asked, &told) == 0 && told.each == 512 && lesson_from(18, words, &asked, &told) != 0);
        snprintf(w[15], sizeof(w[15]), "%s", "0.5"), snprintf(w[16], sizeof(w[16]), "%s", "--thread");
        CHECK(lesson_from(16, words, &asked, &told) == 0 && lesson_from(18, words, &asked, &told) != 0);
    }

    CHECK(an_remove(in_clips) == 0 && an_remove(in_text) == 0 && an_remove(in_texts) == 0 && an_remove(in_wrong) == 0 && an_remove(in_pair) == 0 && an_remove(out) == 0);
    snprintf(why, sizeof(why), "%s.optimizer", out);
    CHECK(an_remove(why) == 0);
    return bad;
}

static int try_it(const char *path)
{
    an_wan_opts o;
    int bad;
    if (make(path, &SIZES[2]) != 0) return 1;
    memset(&o, 0, sizeof(o));
    o.weights = path, o.rank = 4, o.threads = 2, o.frames = 2, o.height = 8, o.width = 8;
    bad = steps_on(o, 2);
    if (try_learning(path) != 0) bad = 1;
    if (an_remove(path) != 0) {
        fprintf(stderr, "wan_time: %s could not be taken away again\n", path);
        bad = 1;
    }
    return bad;
}

int main(int argc, char **argv)
{
    if (argc == 4 && strcmp(argv[1], "make") == 0)
        for (int i = 0; i < 3; i++)
            if (strcmp(argv[3], SIZES[i].name) == 0) return make(argv[2], &SIZES[i]) == 0 ? 0 : 1;
    if (argc >= 6 && strcmp(argv[1], "step") == 0) return step(argc, argv);
    if (argc == 3 && strcmp(argv[1], "try") == 0) return try_it(argv[2]);
    if (argc >= 10 && strcmp(argv[1], "answer") == 0) return answer(argc, argv);
    if (argc >= 10 && strcmp(argv[1], "learn") == 0) return learn(argc, argv);
    if (argc == 3 && strcmp(argv[1], "lesson") == 0) return lesson_files(argv[2]);
    fprintf(stderr, "wan_time: make FILE 1.3b|5b|small, or step FILE FRAMES ROWS COLUMNS [--rank N] [--threads N] [--steps N] [--blocks N], or try FILE,\n"
                    "or answer FILE FRAMES ROWS COLUMNS SEEN TEXT TIME OUT [--threads N] [--after STEPS ADAPTER],\n"
                    "or learn FILE FRAMES ROWS COLUMNS CLIPS TEXT STEPS ADAPTER [--threads N] [--rank N] [--rate R] [--seed N] [--held K]\n"
                    "[--text-each ROWS] [--blocks N] [--from ADAPTER],\n"
                    "or lesson FOLDER, which writes a small model with clips and texts for the checks of the command\n");
    return 2;
}
