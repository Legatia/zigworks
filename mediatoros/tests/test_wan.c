/* The engine for video models of the Wan family (wan.c), on a model small
 * enough to work out the long way: its answers against the same arithmetic
 * written plainly in double precision, its slopes against the loss a little
 * to either side, and what it refuses.
 *
 * The long way here was written from the same reading of the model's source
 * (wan/modules/model.py of Wan 2.1) as the engine: it shows that the engine
 * does what was read, not that it was read right. That takes a real model. */
#include "../src/files.h"
#include "../src/safetensors.h"
#include "../src/wan.h"
#include "t.h"

#include <stdarg.h>
#include <stdint.h>
#include <stdlib.h>
#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <sys/stat.h>
#include <unistd.h>
#endif

enum { D = 32, HEADS = 2, HD = D / HEADS, FF = 40, CH = 3, PER = CH * 4, TD = 20, FREQ = 8, LAYERS = 3, RANK = 2, KINDS = 10 };
enum { F32, F16, BF16, I32 };

static char g_err[400];
static const char *g_from; /* an adapter for the next engine to go on from */
static uint32_t g_seed = 7;
static double g_scale = 1.0;  /* how much an adapter counts */
static double g_under = 1e-6; /* the small number under every root, as the model has it */

static float rnd(void) /* -1..1 */
{
    g_seed = g_seed * 1664525u + 1013904223u;
    return (float)(g_seed >> 8) / 8388608.0f - 1.0f;
}

/* ---------- a model, made up ------------------------------------------- */

typedef struct {
    char name[80];
    int dims, shape[5], as; /* as: how it is stored, when not as the rest of the file is */
    size_t count;
    float *data;
} piece;

static piece g_parts[200];
static int g_count;

/* Numbers by chance around `middle`, each one that 32, 16 and the other 16
 * bits to a number all hold exactly: a whole number of up to `bits` bits,
 * over a power of two. */
static float *add(const char *name, double middle, int bits, int shift, int dims, int s0, int s1, int s2, int s3, int s4)
{
    piece *p = &g_parts[g_count++];
    int most = (1 << bits) - 1;
    memset(p, 0, sizeof(*p));
    snprintf(p->name, sizeof(p->name), "%s", name);
    p->dims = dims;
    p->shape[0] = s0, p->shape[1] = s1, p->shape[2] = s2, p->shape[3] = s3, p->shape[4] = s4;
    p->count = 1;
    for (int i = 0; i < dims; i++) p->count *= (size_t)p->shape[i];
    p->data = (float *)malloc(p->count * sizeof(float));
    for (size_t i = 0; p->data && i < p->count; i++) {
        int k = (int)(rnd() * (float)(most + 1));
        k = k > most ? most : k < -most ? -most : k;
        p->data[i] = (float)(middle + (double)k / (double)(1 << (bits + shift)));
    }
    return p->data;
}

static void matrix(const char *name, int out, int in, int shift) { add(name, 0, 8, shift, 2, out, in, 0, 0, 0); }
static void row(const char *name, int n, int shift) { add(name, 0, 8, shift, 1, n, 0, 0, 0, 0); }
static void near_one(const char *name, int n) { add(name, 1, 2, 0, 1, n, 0, 0, 0, 0); }

static const char *const KIND_NAME[KINDS] = {"self_attn.q",  "self_attn.k",  "self_attn.v",  "self_attn.o", "cross_attn.q",
                                             "cross_attn.k", "cross_attn.v", "cross_attn.o", "ffn.0",       "ffn.2"};
static int kind_in(int kind) { return kind == 9 ? FF : D; }
static int kind_out(int kind) { return kind == 8 ? FF : D; }

static void forget(void)
{
    for (int i = 0; i < g_count; i++) free(g_parts[i].data);
    g_count = 0;
}

/* with_n3: whether its blocks even out before they look at the text. */
static void build(int with_n3)
{
    char name[80];
    forget();
    g_seed = 2025;
    add("patch_embedding.weight", 0, 8, 2, 5, D, CH, 1, 2, 2);
    row("patch_embedding.bias", D, 2);
    matrix("text_embedding.0.weight", D, TD, 2), row("text_embedding.0.bias", D, 2);
    matrix("text_embedding.2.weight", D, D, 2), row("text_embedding.2.bias", D, 2);
    matrix("time_embedding.0.weight", D, FREQ, 1), row("time_embedding.0.bias", D, 2);
    matrix("time_embedding.2.weight", D, D, 2), row("time_embedding.2.bias", D, 2);
    matrix("time_projection.1.weight", 6 * D, D, 3), row("time_projection.1.bias", 6 * D, 2);
    for (int l = 0; l < LAYERS; l++) {
        snprintf(name, sizeof(name), "blocks.%d.modulation", l);
        add(name, 0, 8, 1, 3, 1, 6, D, 0, 0);
        for (int kind = 0; kind < KINDS; kind++) {
            snprintf(name, sizeof(name), "blocks.%d.%s.weight", l, KIND_NAME[kind]);
            matrix(name, kind_out(kind), kind_in(kind), 2);
            snprintf(name, sizeof(name), "blocks.%d.%s.bias", l, KIND_NAME[kind]);
            row(name, kind_out(kind), 2);
        }
        static const char *const ROWS[4] = {"self_attn.norm_q", "self_attn.norm_k", "cross_attn.norm_q", "cross_attn.norm_k"};
        for (int i = 0; i < 4; i++) {
            snprintf(name, sizeof(name), "blocks.%d.%s.weight", l, ROWS[i]);
            near_one(name, D);
        }
        if (!with_n3) continue;
        snprintf(name, sizeof(name), "blocks.%d.norm3.weight", l);
        near_one(name, D);
        snprintf(name, sizeof(name), "blocks.%d.norm3.bias", l);
        row(name, D, 2);
    }
    matrix("head.head.weight", PER, D, 2), row("head.head.bias", PER, 2);
    add("head.modulation", 0, 8, 1, 3, 1, 2, D, 0, 0);
}

static piece *found(const char *name)
{
    for (int i = 0; i < g_count; i++)
        if (strcmp(g_parts[i].name, name) == 0) return &g_parts[i];
    return NULL;
}

static const float *num(const char *fmt, ...)
{
    char name[120];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(name, sizeof(name), fmt, ap);
    va_end(ap);
    piece *p = found(name);
    if (!p) {
        fprintf(stderr, "the test's model has no %s\n", name);
        exit(2);
    }
    return p->data;
}

static void without(const char *name)
{
    piece *p = found(name);
    if (!p) return;
    free(p->data);
    *p = g_parts[--g_count];
}

/* The file as the format has it: eight bytes of length, the list, the
 * numbers. Returns 0, or -1 when a number does not fit its kind exactly. */
static int write_model(const char *path, int kind, const char *prefix)
{
    static const char *const NAME[4] = {"F32", "F16", "BF16", "I32"};
    static const size_t SIZE[4] = {4, 2, 2, 4};
    size_t cap = 256 + (size_t)g_count * 320, len = 0, at = 0;
    char *head = (char *)malloc(cap);
    FILE *f = fopen(path, "wb");
    int bad = 0;
    if (!head || !f) {
        free(head);
        if (f) fclose(f);
        return -1;
    }
    len += (size_t)snprintf(head + len, cap - len, "{\"__metadata__\":{\"format\":\"pt\"}");
    for (int i = 0; i < g_count; i++) {
        const piece *p = &g_parts[i];
        int k = p->as ? p->as : kind;
        len += (size_t)snprintf(head + len, cap - len, ",\"%s%s\":{\"dtype\":\"%s\",\"shape\":[", prefix, p->name, NAME[k]);
        for (int d = 0; d < p->dims; d++) len += (size_t)snprintf(head + len, cap - len, "%s%d", d ? "," : "", p->shape[d]);
        len += (size_t)snprintf(head + len, cap - len, "],\"data_offsets\":[%llu,%llu]}", (unsigned long long)at, (unsigned long long)(at + p->count * SIZE[k]));
        at += p->count * SIZE[k];
    }
    head[len++] = '}';
    while (len % 8) head[len++] = ' ';
    for (int i = 0; i < 8; i++) fputc((int)((uint64_t)len >> (8 * i) & 255), f);
    fwrite(head, 1, len, f);
    for (int i = 0; i < g_count; i++) {
        const piece *p = &g_parts[i];
        int k = p->as ? p->as : kind;
        for (size_t n = 0; n < p->count; n++) {
            uint32_t u;
            memcpy(&u, &p->data[n], 4);
            if (k == F32) fwrite(&u, 4, 1, f);
            else if (k == I32) {
                int32_t whole = (int32_t)p->data[n];
                fwrite(&whole, 4, 1, f);
            } else if (k == BF16) {
                uint16_t top = (uint16_t)(u >> 16);
                bad |= (u & 0xffffu) != 0;
                fwrite(&top, 2, 1, f);
            } else { /* half the bits: one of sign, five of size, ten of the number */
                uint32_t sign = u >> 31, size = u >> 23 & 255u, rest = u & 0x7fffffu;
                int e = (int)size - 127 + 15;
                uint16_t half = (uint16_t)(sign << 15);
                if (size || rest) {
                    bad |= e < 1 || e > 30 || (rest & 0x1fffu) != 0;
                    half = (uint16_t)(half | (uint32_t)e << 10 | rest >> 13);
                }
                fwrite(&half, 2, 1, f);
            }
        }
    }
    bad |= ferror(f) != 0;
    bad |= fclose(f) != 0;
    free(head);
    return bad ? -1 : 0;
}

/* ---------- a clip, made up -------------------------------------------- */

typedef struct {
    int f, h, w, rows;
    float *clean, *noise, *text, *seen;
    double t;
} clip;

static clip a_clip(int f, int h, int w, int rows, double t, uint32_t seed)
{
    clip c = {f, h, w, rows, NULL, NULL, NULL, NULL, t};
    size_t n = (size_t)CH * f * h * w;
    c.clean = (float *)malloc(n * sizeof(float)), c.noise = (float *)malloc(n * sizeof(float)), c.seen = (float *)malloc(n * sizeof(float));
    c.text = (float *)malloc((size_t)(rows + 1) * TD * sizeof(float));
    g_seed = seed;
    for (size_t i = 0; i < n; i++) {
        c.clean[i] = rnd(), c.noise[i] = 1.5f * rnd();
        c.seen[i] = (float)((1.0 - t) * c.clean[i] + t * c.noise[i]);
    }
    for (int i = 0; i < rows * TD; i++) c.text[i] = rnd();
    return c;
}

static void no_clip(clip *c) { free(c->clean), free(c->noise), free(c->text), free(c->seen); }

static an_wan_sample sample_of(const clip *c)
{
    an_wan_sample s = {c->clean, c->noise, c->f, c->h, c->w, c->text, c->rows, c->t};
    return s;
}

/* ---------- the same model, worked out the long way ---------------------- */

/* Where the adapter of a matrix starts among the numbers that learn; NULL in
 * a block that does not learn. */
static const float *adapter(const float *p, int first, int l, int kind)
{
    size_t at = 0;
    if (!p || l < first) return NULL;
    for (int b = first; b <= l; b++)
        for (int k = 0; k < KINDS; k++) {
            if (b == l && k == kind) return p + at;
            at += (size_t)RANK * (size_t)(kind_in(k) + kind_out(k));
        }
    return NULL;
}

/* y = W x + bias, and with an adapter + scale * B (A x) */
static void by_matrix(const char *base, int in, int out, const double *x, double *y, const float *ab)
{
    const float *w = num("%s.weight", base), *b = num("%s.bias", base);
    for (int j = 0; j < out; j++) {
        y[j] = b[j];
        for (int i = 0; i < in; i++) y[j] += (double)w[j * in + i] * x[i];
    }
    for (int r = 0; ab && r < RANK; r++) {
        double through = 0;
        for (int i = 0; i < in; i++) through += (double)ab[r * in + i] * x[i];
        for (int j = 0; j < out; j++) y[j] += g_scale * through * ab[RANK * in + r * out + j];
    }
}

static void of_block(int l, int kind, const double *x, double *y, const float *p, int first)
{
    char base[80];
    snprintf(base, sizeof(base), "blocks.%d.%s", l, KIND_NAME[kind]);
    by_matrix(base, kind_in(kind), kind_out(kind), x, y, adapter(p, first, l, kind));
}

/* Minus the mean, over the spread. */
static void spread_out(const double *x, double *y)
{
    double mean = 0, var = 0;
    for (int i = 0; i < D; i++) mean += x[i] / D;
    for (int i = 0; i < D; i++) var += (x[i] - mean) * (x[i] - mean) / D;
    for (int i = 0; i < D; i++) y[i] = (x[i] - mean) / sqrt(var + g_under);
}

/* Over the root of the mean square of the whole row, times a weight each. */
static void levelled(double *x, const float *w)
{
    double ss = 0;
    for (int i = 0; i < D; i++) ss += x[i] * x[i];
    for (int i = 0; i < D; i++) x[i] = x[i] / sqrt(ss / D + g_under) * w[i];
}

/* The model's source makes three tables of turns, for a frame, a row and a
 * column, over dim numbers each: 1 / 10000^(2 j / dim) for j below dim / 2;
 * joins them, and cuts the joined table again at c - 2 (c / 3), c / 3 and
 * c / 3 pairs, c being the pairs of a head. Pairs are neighbours, turned as
 * one complex number times another. */
static void turned(double *v, int fi, int hi, int wi)
{
    const int dims[3] = {HD - 4 * (HD / 6), 2 * (HD / 6), 2 * (HD / 6)}, at[3] = {fi, hi, wi};
    double table[3][HD];
    int c = HD / 2;
    const int cut[3] = {c - 2 * (c / 3), c / 3, c / 3};
    for (int a = 0; a < 3; a++)
        for (int j = 0; j < dims[a] / 2; j++) table[a][j] = at[a] / pow(10000.0, 2.0 * j / dims[a]);
    for (int head = 0; head < HEADS; head++) {
        double *p = v + head * HD;
        int pair = 0;
        for (int a = 0; a < 3; a++)
            for (int j = 0; j < cut[a]; j++, pair++) {
                double re = p[2 * pair], im = p[2 * pair + 1], co = cos(table[a][j]), si = sin(table[a][j]);
                p[2 * pair] = re * co - im * si;
                p[2 * pair + 1] = re * si + im * co;
            }
    }
}

/* Every asking row looks at every asked one, each head for itself. */
static void looks(const double *q, int nq, const double *k, const double *v, int nk, double *o)
{
    double *p = (double *)malloc((size_t)nk * sizeof(double));
    for (int head = 0; p && head < HEADS; head++)
        for (int i = 0; i < nq; i++) {
            double top = -1e300, sum = 0;
            for (int j = 0; j < nk; j++) {
                p[j] = 0;
                for (int c = 0; c < HD; c++) p[j] += q[i * D + head * HD + c] * k[j * D + head * HD + c];
                p[j] /= sqrt((double)HD);
                top = p[j] > top ? p[j] : top;
            }
            for (int j = 0; j < nk; j++) p[j] = exp(p[j] - top), sum += p[j];
            for (int c = 0; c < HD; c++) {
                double got = 0;
                for (int j = 0; j < nk; j++) got += p[j] / sum * v[j * D + head * HD + c];
                o[i * D + head * HD + c] = got;
            }
        }
    free(p);
}

static double silu(double v) { return v / (1.0 + exp(-v)); }
static double gelu(double v) { return 0.5 * v * (1.0 + tanh(sqrt(2.0 / 3.14159265358979323846) * (v + 0.044715 * v * v * v))); }

/* What the model answers: out as seen, [CH][f][h][w]. tn: rows of text it was
 * made with. p: the numbers that learn, of the blocks from `first` on. */
static void long_way(const float *p, int first, int with_n3, int tn, const float *seen, int f, int h, int w, const float *text, int rows, double time, double *out)
{
    int gh = h / 2, gw = w / 2, n = f * gh * gw;
    size_t all = (size_t)n * D * sizeof(double), words = (size_t)tn * D * sizeof(double);
    double *x = (double *)malloc(all), *y = (double *)malloc(all), *q = (double *)malloc(all), *k = (double *)malloc(all), *v = (double *)malloc(all);
    double *o = (double *)malloc(all), *ctx = (double *)malloc(words), *ck = (double *)malloc(words), *cv = (double *)malloc(words);
    double waves[FREQ], mid[D], e[D], e0[6 * D], ee[6 * D], in[TD], tmp[D], wide[FF], last[PER];
    const float *pw = num("patch_embedding.weight"), *pb = num("patch_embedding.bias");
    if (!x || !y || !q || !k || !v || !o || !ctx || !ck || !cv) exit(2);
    /* a place: one frame, two rows, two columns, of every one of the coder's numbers */
    for (int i = 0; i < n; i++) {
        int fi = i / (gh * gw), hi = i / gw % gh, wi = i % gw;
        for (int c = 0; c < D; c++) {
            double sum = pb[c];
            for (int ch = 0; ch < CH; ch++)
                for (int kh = 0; kh < 2; kh++)
                    for (int kw = 0; kw < 2; kw++)
                        sum += (double)pw[((c * CH + ch) * 2 + kh) * 2 + kw] * seen[((ch * f + fi) * h + 2 * hi + kh) * w + 2 * wi + kw];
            x[i * D + c] = sum;
        }
    }
    /* the time: cosines first, then sines */
    for (int i = 0; i < FREQ / 2; i++) {
        double angle = time * pow(10000.0, -(double)i / (FREQ / 2));
        waves[i] = cos(angle), waves[FREQ / 2 + i] = sin(angle);
    }
    by_matrix("time_embedding.0", FREQ, D, waves, mid, NULL);
    for (int i = 0; i < D; i++) mid[i] = silu(mid[i]);
    by_matrix("time_embedding.2", D, D, mid, e, NULL);
    for (int i = 0; i < D; i++) mid[i] = silu(e[i]);
    by_matrix("time_projection.1", D, 6 * D, mid, e0, NULL);
    /* the text: rows that are missing are zeros, and count like the others */
    for (int r = 0; r < tn; r++) {
        for (int i = 0; i < TD; i++) in[i] = r < rows ? text[r * TD + i] : 0;
        by_matrix("text_embedding.0", TD, D, in, mid, NULL);
        for (int i = 0; i < D; i++) mid[i] = gelu(mid[i]);
        by_matrix("text_embedding.2", D, D, mid, ctx + r * D, NULL);
    }
    for (int l = 0; l < LAYERS; l++) {
        const float *mod = num("blocks.%d.modulation", l);
        for (int i = 0; i < 6 * D; i++) ee[i] = (double)mod[i] + e0[i];
        /* the places look at each other */
        for (int i = 0; i < n; i++) {
            int fi = i / (gh * gw), hi = i / gw % gh, wi = i % gw;
            spread_out(x + i * D, tmp);
            for (int c = 0; c < D; c++) tmp[c] = tmp[c] * (1.0 + ee[D + c]) + ee[c];
            of_block(l, 0, tmp, q + i * D, p, first);
            of_block(l, 1, tmp, k + i * D, p, first);
            of_block(l, 2, tmp, v + i * D, p, first);
            levelled(q + i * D, num("blocks.%d.self_attn.norm_q.weight", l));
            levelled(k + i * D, num("blocks.%d.self_attn.norm_k.weight", l));
            turned(q + i * D, fi, hi, wi), turned(k + i * D, fi, hi, wi);
        }
        looks(q, n, k, v, n, o);
        for (int i = 0; i < n; i++) {
            of_block(l, 3, o + i * D, tmp, p, first);
            for (int c = 0; c < D; c++) x[i * D + c] += tmp[c] * ee[2 * D + c];
        }
        /* and at the text */
        for (int r = 0; r < tn; r++) {
            of_block(l, 5, ctx + r * D, ck + r * D, p, first);
            of_block(l, 6, ctx + r * D, cv + r * D, p, first);
            levelled(ck + r * D, num("blocks.%d.cross_attn.norm_k.weight", l));
        }
        for (int i = 0; i < n; i++) {
            if (with_n3) {
                const float *nw = num("blocks.%d.norm3.weight", l), *nb = num("blocks.%d.norm3.bias", l);
                spread_out(x + i * D, tmp);
                for (int c = 0; c < D; c++) tmp[c] = tmp[c] * nw[c] + nb[c];
            } else memcpy(tmp, x + i * D, sizeof(tmp));
            of_block(l, 4, tmp, q + i * D, p, first);
            levelled(q + i * D, num("blocks.%d.cross_attn.norm_q.weight", l));
        }
        looks(q, n, ck, cv, tn, o);
        for (int i = 0; i < n; i++) {
            of_block(l, 7, o + i * D, tmp, p, first);
            for (int c = 0; c < D; c++) x[i * D + c] += tmp[c];
        }
        /* the middle */
        for (int i = 0; i < n; i++) {
            spread_out(x + i * D, tmp);
            for (int c = 0; c < D; c++) tmp[c] = tmp[c] * (1.0 + ee[4 * D + c]) + ee[3 * D + c];
            of_block(l, 8, tmp, wide, p, first);
            for (int c = 0; c < FF; c++) wide[c] = gelu(wide[c]);
            of_block(l, 9, wide, tmp, p, first);
            for (int c = 0; c < D; c++) x[i * D + c] += tmp[c] * ee[5 * D + c];
        }
    }
    /* the end: for each of a place's four spots, all of the coder's numbers */
    const float *hm = num("head.modulation");
    for (int i = 0; i < n; i++) {
        int fi = i / (gh * gw), hi = i / gw % gh, wi = i % gw;
        spread_out(x + i * D, tmp);
        for (int c = 0; c < D; c++) tmp[c] = tmp[c] * (1.0 + hm[D + c] + e[c]) + (hm[c] + e[c]);
        by_matrix("head.head", D, PER, tmp, last, NULL);
        for (int kh = 0; kh < 2; kh++)
            for (int kw = 0; kw < 2; kw++)
                for (int ch = 0; ch < CH; ch++) out[((ch * f + fi) * h + 2 * hi + kh) * w + 2 * wi + kw] = last[(kh * 2 + kw) * CH + ch];
    }
    free(x), free(y), free(q), free(k), free(v), free(o), free(ctx), free(ck), free(cv);
}

/* ---------- the engine against it --------------------------------------- */

static an_wan *opened(const char *file, int blocks, int threads, const char *out, int f, int h, int w, int tn, size_t keep, double alpha)
{
    an_wan_opts o;
    memset(&o, 0, sizeof(o));
    o.weights = file, o.out = out;
    o.frames = f, o.height = h, o.width = w, o.text = tn;
    o.heads = HEADS, o.threads = threads, o.rank = RANK, o.alpha = alpha, o.blocks = blocks, o.seed = 1, o.keep = keep;
    o.from = g_from;
    g_scale = alpha > 0 ? alpha / RANK : 1.0;
    return an_wan_open(&o, g_err, sizeof(g_err));
}

/* Both halves of every adapter count: as they start, B is nothing. */
static float *stirred(an_wan *w, size_t *n)
{
    float *p = an_wan_numbers(w, n);
    g_seed = 5;
    for (size_t i = 0; i < *n; i++) p[i] = 0.1f * rnd();
    return p;
}

/* How far the engine's answer and its loss are from the long way's, as a part
 * of the largest number in the answer. */
static double apart(an_wan *w, const float *p, int first, int with_n3, int tn, const clip *c)
{
    size_t n = (size_t)CH * c->f * c->h * c->w;
    float *got = (float *)malloc(n * sizeof(float));
    double *want = (double *)malloc(n * sizeof(double)), worst = 0, largest = 0, loss = 0, mine = -1;
    an_wan_sample s = sample_of(c);
    if (!got || !want) exit(2);
    long_way(p, first, with_n3, tn, c->seen, c->f, c->h, c->w, c->text, c->rows, 1000.0 * c->t, want);
    CHECK(an_wan_answer(w, c->seen, c->f, c->h, c->w, c->text, c->rows, 1000.0 * c->t, got) == 0);
    for (size_t i = 0; i < n; i++) {
        double off = fabs(got[i] - want[i]), right = (double)c->noise[i] - (double)c->clean[i];
        worst = off > worst ? off : worst;
        largest = fabs(want[i]) > largest ? fabs(want[i]) : largest;
        loss += (want[i] - right) * (want[i] - right) / (double)n;
    }
    CHECK(an_wan_loss(w, &s, &mine) == 0);
    CHECK_NEAR(mine, loss, 1e-5);
    CHECK(largest > 0.05); /* an answer of nothing would agree with anything small */
    free(got), free(want);
    return worst / largest;
}

static void answers(void)
{
    static const char *const FILES[3] = {"wan32.safetensors", "wan16.safetensors", "wanb16.safetensors"};
    const int shapes[5][4] = {{2, 4, 6, 5}, {1, 8, 6, 1}, {1, 2, 2, 5}, {3, 2, 4, 0}, {2, 6, 4, 3}};
    double worst = 0;
    build(1);
    for (int kind = 0; kind < 3; kind++) CHECK(write_model(FILES[kind], kind, "") == 0);
    for (int kind = 0; kind < 3; kind++)
        for (int blocks = 0; blocks < 2; blocks++) {
            an_wan *w = opened(FILES[kind], blocks, 1 + 2 * blocks, NULL, 2, 4, 6, 5, 0, 0);
            size_t n = 0;
            CHECK(w != NULL);
            if (!w) {
                fprintf(stderr, "  %s: %s\n", FILES[kind], g_err);
                continue;
            }
            CHECK(an_wan_channels(w) == CH && an_wan_text_width(w) == TD && an_wan_blocks(w) == LAYERS && !an_wan_remakes(w));
            const float *p = stirred(w, &n);
            CHECK(n == (size_t)RANK * (8 * 2 * D + 2 * (D + FF)) * (size_t)(blocks ? blocks : LAYERS));
            /* clips of one shape after another through the same engine: the marks of the places have to follow, also
             * where the next has as many places; and rows of text that are not given must not be the last clip's */
            for (int s = 0; s < 5; s++) {
                clip c = a_clip(shapes[s][0], shapes[s][1], shapes[s][2], shapes[s][3], 0.37 + 0.1 * s, 100u + (uint32_t)s);
                double off = apart(w, p, blocks ? LAYERS - blocks : 0, 1, 5, &c);
                worst = off > worst ? off : worst;
                no_clip(&c);
            }
            an_wan_close(w);
        }
    CHECK(worst < 2e-5);
    if (worst >= 2e-5) fprintf(stderr, "  the engine's answers are %.3g of their size off the long way's\n", worst);
    /* without an adapter the answer is the model's own: an adapter starts as no change */
    an_wan *w = opened(FILES[0], 0, 2, NULL, 2, 4, 6, 5, 0, 0);
    CHECK(w != NULL);
    if (w) {
        clip c = a_clip(2, 4, 6, 4, 0.8, 9);
        CHECK(apart(w, NULL, 0, 1, 5, &c) < 2e-5);
        no_clip(&c);
        an_wan_close(w);
    }
    /* a model whose blocks do not even out before the text, and one kept under a name of its own */
    build(0);
    CHECK(write_model("wan_plain.safetensors", F32, "model.diffusion_model.") == 0);
    w = opened("wan_plain.safetensors", 0, 2, NULL, 2, 4, 6, 5, 0, 0);
    CHECK(w != NULL);
    if (w) {
        size_t n = 0;
        const float *p = stirred(w, &n);
        clip c = a_clip(2, 4, 6, 2, 0.5, 11);
        CHECK(apart(w, p, 0, 0, 5, &c) < 2e-5);
        no_clip(&c);
        an_wan_close(w);
    } else fprintf(stderr, "  %s\n", g_err);
}

/* The small number under the roots tells only where a place's numbers are
 * small themselves. Three models, each with one thing at a thousandth part:
 * the clip's way in, what asks in the first block, what is asked of the text
 * in the last. For each the long way first shows that the number tells
 * there. One of the model's own parts has ten times as much unless it is
 * told, which is the mistake to be noticed. */
static void faint(void)
{
    static const char *const SMALL[6] = {"patch_embedding.weight",    "patch_embedding.bias",         "blocks.0.self_attn.q.weight",
                                         "blocks.0.self_attn.q.bias", "blocks.2.cross_attn.k.weight", "blocks.2.cross_attn.k.bias"};
    clip c = a_clip(2, 4, 6, 3, 0.45, 51);
    size_t count = (size_t)CH * c.f * c.h * c.w;
    double *as_is = (double *)malloc(count * sizeof(double)), *other = (double *)malloc(count * sizeof(double));
    if (!as_is || !other) exit(2);
    for (int which = 0; which < 3; which++) { /* the clip's way in, what asks, what is asked */
        double worst = 0, largest = 0;
        build(1);
        for (int i = 2 * which; i < 2 * which + 2; i++) {
            piece *p = found(SMALL[i]);
            for (size_t k = 0; k < p->count; k++) p->data[k] /= 1024.0f;
        }
        CHECK(write_model("wan_faint.safetensors", F32, "") == 0);
        an_wan *w = opened("wan_faint.safetensors", 0, 2, NULL, 2, 4, 6, 5, 0, 0);
        CHECK(w != NULL);
        if (!w) {
            fprintf(stderr, "  %s\n", g_err);
            continue;
        }
        long_way(NULL, 0, 1, 5, c.seen, c.f, c.h, c.w, c.text, c.rows, 1000.0 * c.t, as_is);
        g_under = 1e-5;
        long_way(NULL, 0, 1, 5, c.seen, c.f, c.h, c.w, c.text, c.rows, 1000.0 * c.t, other);
        g_under = 1e-6;
        for (size_t i = 0; i < count; i++) {
            worst = fabs(as_is[i] - other[i]) > worst ? fabs(as_is[i] - other[i]) : worst;
            largest = fabs(as_is[i]) > largest ? fabs(as_is[i]) : largest;
        }
        CHECK(worst > 0.003 * largest); /* it tells: by 6 parts in a thousand or more, where the engine has to be within 2 in a hundred thousand */
        if (!(worst > 0.003 * largest)) fprintf(stderr, "  part %d: ten times the number under the roots moves the answer by %.3g of its size\n", which, worst / largest);
        CHECK(apart(w, NULL, 0, 1, 5, &c) < 2e-5);
        an_wan_close(w);
    }
    free(as_is), free(other);
    no_clip(&c);
}

/* A clip long enough that the places ask in more than one strip, of each
 * other and of a text as long. */
static void long_clip(void)
{
    enum { TN = 400 };
    build(1);
    CHECK(write_model("wan32.safetensors", F32, "") == 0);
    for (int remade = 0; remade < 2; remade++) {
        an_wan *w = opened("wan32.safetensors", 0, 3, NULL, 4, 20, 20, TN, remade ? 1 : 0, 0);
        CHECK(w != NULL);
        if (!w) continue;
        CHECK(an_wan_remakes(w) == remade);
        size_t n = 0;
        const float *p = stirred(w, &n);
        clip c = a_clip(4, 20, 20, 7, 0.6, 21);
        CHECK(apart(w, p, 0, 1, TN, &c) < 2e-5);
        no_clip(&c);
        an_wan_close(w);
    }
}

/* The slope the engine works out, against the loss a little to either side.
 * Returns a copy of the slope, for the caller to free. */
static float *slopes_agree(const char *file, int blocks, int threads, const clip *c, int of, int oh, int ow, int tn, size_t keep, double alpha, int parts,
                           int remade)
{
    an_wan *w = opened(file, blocks, threads, NULL, of, oh, ow, tn, keep, alpha);
    an_wan_sample s = sample_of(c);
    size_t n = 0;
    CHECK(w != NULL);
    if (!w) {
        fprintf(stderr, "  %s\n", g_err);
        return NULL;
    }
    CHECK(an_wan_remakes(w) == remade);
    float *p = stirred(w, &n), *slope = (float *)malloc(n * sizeof(float)), *keep_p = (float *)malloc(n * sizeof(float));
    float *copy = (float *)malloc(n * sizeof(float));
    double at = 0, plain = 0, largest = 0;
    const float *g = an_wan_slope(w, &s, &at);
    CHECK(g != NULL && slope && keep_p && copy);
    if (g && slope && keep_p && copy) {
        memcpy(slope, g, n * sizeof(float)), memcpy(copy, g, n * sizeof(float)), memcpy(keep_p, p, n * sizeof(float));
        CHECK(an_wan_loss(w, &s, &plain) == 0);
        CHECK_NEAR(at, plain, 1e-6);
        const float h = 0.004f;
        int off = 0;
        g_seed = 77;
        for (int part = 0; part < parts; part++) {
            size_t from = n * (size_t)part / (size_t)parts, to = n * (size_t)(part + 1) / (size_t)parts;
            double want = 0, up = 0, down = 0;
            for (size_t i = from; i < to; i++) {
                float dir = rnd() < 0 ? -1.0f : 1.0f;
                want += (double)slope[i] * dir;
                p[i] = keep_p[i] + h * dir;
                slope[i] = dir; /* not needed again */
            }
            CHECK(an_wan_loss(w, &s, &up) == 0);
            for (size_t i = from; i < to; i++) p[i] = keep_p[i] - h * slope[i];
            CHECK(an_wan_loss(w, &s, &down) == 0);
            for (size_t i = from; i < to; i++) p[i] = keep_p[i];
            double found_slope = (up - down) / (2.0 * h);
            if (fabs(found_slope - want) > 2e-4 + 0.005 * fabs(want)) {
                off++;
                fprintf(stderr, "  %s, %d blocks learn, numbers %d to %d: the engine says %.5f, the loss itself %.5f\n", file, blocks, (int)from, (int)to, want,
                        found_slope);
            }
            largest = fabs(want) > largest ? fabs(want) : largest;
        }
        CHECK(off == 0);
        CHECK(largest > 0.02); /* or the test would pass with no slope at all */
    }
    free(slope), free(keep_p);
    an_wan_close(w);
    return copy;
}

static void slopes(void)
{
    clip c = a_clip(2, 4, 6, 3, 0.37, 31), tall = a_clip(4, 20, 20, 9, 0.55, 33);
    size_t all = (size_t)RANK * (8 * 2 * D + 2 * (D + FF)) * LAYERS;
    build(1);
    CHECK(write_model("wan32.safetensors", F32, "") == 0 && write_model("wan16.safetensors", F16, "") == 0);
    float *kept_all = slopes_agree("wan32.safetensors", 0, 3, &c, 2, 4, 6, 5, 0, 0, 64, 0);
    free(slopes_agree("wan16.safetensors", 0, 1, &c, 2, 4, 6, 5, 0, 0, 32, 0));
    free(slopes_agree("wan32.safetensors", 1, 2, &c, 2, 4, 6, 5, 0, 0, 32, 0)); /* only the last block learns */
    free(slopes_agree("wan32.safetensors", 2, 1, &c, 2, 4, 6, 5, 0, 3.0, 32, 0)); /* an adapter that counts one and a half times */
    /* opened for more than it is given, and with too little room to keep what every block made: made again on the way
     * back, the slope is the same */
    float *remade = slopes_agree("wan32.safetensors", 0, 2, &c, 4, 20, 20, 5, 1, 0, 32, 1);
    if (kept_all && remade) {
        double worst = 0, largest = 0;
        for (size_t i = 0; i < all; i++) {
            worst = fabs(kept_all[i] - remade[i]) > worst ? fabs(kept_all[i] - remade[i]) : worst;
            largest = fabs(kept_all[i]) > largest ? fabs(kept_all[i]) : largest;
        }
        CHECK(worst < 1e-4 * largest);
    }
    free(kept_all), free(remade);
    /* in more than one strip */
    free(slopes_agree("wan32.safetensors", 0, 3, &tall, 4, 20, 20, 400, 0, 0, 12, 0));
    free(slopes_agree("wan32.safetensors", 1, 2, &tall, 4, 20, 20, 400, 1, 0, 6, 0)); /* one block is under a megabyte */
    build(0);
    CHECK(write_model("wan_plain.safetensors", F32, "") == 0);
    free(slopes_agree("wan_plain.safetensors", 0, 2, &c, 2, 4, 6, 5, 0, 0, 32, 0));
    no_clip(&c), no_clip(&tall);
}

/* ---------- learning, and what is written ------------------------------- */

static void learns_and_saves(void)
{
    clip c = a_clip(2, 4, 6, 3, 0.4, 41);
    an_wan_sample s = sample_of(&c);
    char err[300] = "";
    build(1);
    CHECK(write_model("wan32.safetensors", F32, "") == 0);
    an_remove("wan_lora.safetensors"), an_remove("wan_lora.safetensors.part");
    an_wan *w = opened("wan32.safetensors", 2, 2, "wan_lora.safetensors", 2, 4, 6, 5, 0, 3.0);
    CHECK(w != NULL);
    if (!w) return;
    double first = 0, loss = 0, before = 0;
    CHECK(an_wan_loss(w, &s, &before) == 0);
    for (int step = 0; step < 60; step++) {
        CHECK(an_wan_step(w, &s, 0.01, &loss) == 0);
        if (step == 0) first = loss;
    }
    CHECK_NEAR(first, before, 1e-9); /* the loss a step tells is the one before it */
    CHECK(an_wan_loss(w, &s, &loss) == 0);
    CHECK(loss < 0.8 * first);
    if (!(loss < 0.8 * first)) fprintf(stderr, "  after 60 steps the loss is %.4f, from %.4f\n", loss, first);
    /* what is written is what was learned, under the names other programs read */
    size_t n = 0;
    const float *p = an_wan_numbers(w, &n);
    CHECK(an_wan_save(w) == 0);
    FILE *part = fopen("wan_lora.safetensors.part", "rb");
    CHECK(part == NULL);
    if (part) fclose(part);
    an_st *st = an_st_open("wan_lora.safetensors", err, sizeof(err));
    CHECK(st != NULL);
    if (st) {
        char note[16] = "";
        size_t at = 0;
        int right = 1;
        CHECK(an_st_count(st) == 2 * KINDS * 2);
        CHECK(an_st_note(st, "format", note, sizeof(note)) == 0 && strcmp(note, "pt") == 0);
        for (int l = 1; l < LAYERS; l++)
            for (int kind = 0; kind < KINDS; kind++) {
                char name[96];
                int in = kind_in(kind), out = kind_out(kind);
                float v = 0;
                snprintf(name, sizeof(name), "diffusion_model.blocks.%d.%s.lora_A.weight", l, KIND_NAME[kind]);
                const an_st_tensor *a = an_st_find(st, name);
                snprintf(name, sizeof(name), "diffusion_model.blocks.%d.%s.lora_B.weight", l, KIND_NAME[kind]);
                const an_st_tensor *b = an_st_find(st, name);
                right &= a && b && a->dims == 2 && b->dims == 2 && a->shape[0] == RANK && a->shape[1] == (uint64_t)in && b->shape[0] == (uint64_t)out &&
                         b->shape[1] == RANK && a->type == AN_ST_F32 && b->type == AN_ST_F32;
                if (!right) break;
                for (int r = 0; r < RANK; r++)
                    for (int i = 0; i < in; i++) right &= an_st_floats(a, (uint64_t)(r * in + i), 1, &v) == 0 && v == p[at + (size_t)(r * in + i)];
                /* B the other way round, and with how much the adapter counts multiplied in: a reader takes it once */
                for (int r = 0; r < RANK; r++)
                    for (int j = 0; j < out; j++)
                        right &= an_st_floats(b, (uint64_t)(j * RANK + r), 1, &v) == 0 && fabs(v - 1.5 * p[at + (size_t)(RANK * in + r * out + j)]) < 1e-7;
                at += (size_t)RANK * (size_t)(in + out);
            }
        CHECK(right);
        CHECK(at == n);
        an_st_close(st);
    }
    /* the adapter changes the answer, and the long way with the same numbers agrees */
    CHECK(apart(w, p, 1, 1, 5, &c) < 2e-5);
    an_wan_close(w);
    /* nowhere to write to */
    w = opened("wan32.safetensors", 1, 1, NULL, 2, 4, 6, 5, 0, 0);
    CHECK(w && an_wan_save(w) == -1 && strstr(an_wan_why(w), "no file was named"));
    an_wan_close(w);
    w = opened("wan32.safetensors", 1, 1, "no/such/folder/x.safetensors", 2, 4, 6, 5, 0, 0);
    CHECK(w && an_wan_save(w) == -1 && an_wan_why(w)[0]);
    an_wan_close(w);
    no_clip(&c);
}

/* ---------- going on from what was written ------------------------------ */

#define WHOLE "wan_whole.safetensors"
#define HALF "wan_half.safetensors"
#define MORE "wan_more.safetensors"
#define ALONE "wan_alone.safetensors"
#define ODD "wan_odd.safetensors"
#define ONE "wan_one.safetensors"
#define SCALED "wan_scaled.safetensors"
#define STUCK "wan_stuck.safetensors"

static unsigned char *whole_file(const char *path, size_t *len)
{
    FILE *f = an_fopen(path, "rb");
    unsigned char *b = NULL;
    long n = 0;
    *len = 0;
    if (!f) return NULL;
    if (fseek(f, 0, SEEK_END) == 0 && (n = ftell(f)) >= 0 && fseek(f, 0, SEEK_SET) == 0 && (b = (unsigned char *)malloc((size_t)n + 1)) != NULL &&
        fread(b, 1, (size_t)n, f) == (size_t)n)
        *len = (size_t)n;
    else free(b), b = NULL;
    fclose(f);
    return b;
}

static int put_file(const char *path, const unsigned char *b, size_t n)
{
    FILE *f = an_fopen(path, "wb");
    int ok = f && fwrite(b, 1, n, f) == n;
    if (f && fclose(f) != 0) ok = 0;
    return ok;
}

static int same_files(const char *a, const char *b)
{
    size_t na = 0, nb = 0;
    unsigned char *fa = whole_file(a, &na), *fb = whole_file(b, &nb);
    int same = fa && fb && na > 0 && na == nb && memcmp(fa, fb, na) == 0;
    free(fa), free(fb);
    return same;
}

static int copied(const char *from, const char *to)
{
    size_t n = 0;
    unsigned char *b = whole_file(from, &n);
    int ok = b && put_file(to, b, n);
    free(b);
    return ok;
}

static void make_folder(const char *path)
{
#if defined(_WIN32)
    wchar_t w[300];
    CHECK(MultiByteToWideChar(CP_UTF8, 0, path, -1, w, 300) && CreateDirectoryW(w, NULL));
#else
    CHECK(mkdir(path, 0700) == 0);
#endif
}

static void drop_folder(const char *path)
{
#if defined(_WIN32)
    wchar_t w[300];
    if (MultiByteToWideChar(CP_UTF8, 0, path, -1, w, 300)) RemoveDirectoryW(w);
#else
    rmdir(path);
#endif
}

/* Steps from..to of a run that learns from two clips in turn. */
static void steps_of(an_wan *w, const an_wan_sample *a, const an_wan_sample *b, int from, int to)
{
    double loss = 0;
    for (int i = from; i < to; i++) CHECK(an_wan_step(w, i % 2 ? b : a, 0.01, &loss) == 0);
}

static float *numbers_kept(an_wan *w, size_t *n)
{
    const float *p = an_wan_numbers(w, n);
    float *copy = (float *)malloc(*n * sizeof(float));
    if (copy) memcpy(copy, p, *n * sizeof(float));
    return copy;
}

/* How an engine went on from this adapter: 0, 1 or 2 as an_wan_went_on
 * tells, -1 when it would not. */
static int went_from(const char *from, int blocks, double alpha, long *steps)
{
    g_from = from;
    an_wan *w = opened("wan32.safetensors", blocks, 1, NULL, 2, 4, 6, 5, 0, alpha);
    int how = w ? an_wan_went_on(w) : -1;
    g_from = NULL;
    if (w && steps) *steps = an_wan_steps(w);
    an_wan_close(w);
    return how;
}

static int no_going_on(const char *from, int blocks, const char *why)
{
    int how = went_from(from, blocks, 0, NULL), ok = how == -1 && g_err[0] && strstr(g_err, why) != NULL;
    if (!ok) fprintf(stderr, "  wanted a refusal with \"%s\", got %s\"%s\"\n", why, how == -1 ? "" : "an engine and ", g_err);
    return ok;
}

/* One thing to change in an adapter's file as it is written again. */
typedef struct {
    const char *on;     /* the tensor, by its name; NULL: nothing is changed */
    const char *rename; /* its new name, or NULL */
    int dims;           /* its new shape: 0 as it is, 1 for a row of s0 numbers, 2 for s0 rows of s1, 3 for s2 of those */
    uint64_t s0, s1, s2;
    long at;            /* which of its numbers becomes v: -1 the last, -2 none */
    float v;
} change;

static int rewritten(const char *from, const char *to, change ch)
{
    static const an_st_text notes[1] = {{"format", "pt"}};
    char err[300] = "";
    an_st *st = an_st_open(from, err, sizeof(err));
    int count = st ? an_st_count(st) : 0, bad = !st, hit = 0;
    an_st_out *list = (an_st_out *)calloc((size_t)count + 1, sizeof(*list));
    float **mem = (float **)calloc((size_t)count + 1, sizeof(*mem));
    for (int i = 0; i < count && !bad && list && mem; i++) {
        const an_st_tensor *t = an_st_at(st, i);
        mem[i] = (float *)calloc((size_t)(2 * t->count + 1), sizeof(float)); /* room for a shape that says more */
        bad = !mem[i] || t->dims != 2 || an_st_floats(t, 0, t->count, mem[i]) != 0;
        if (bad) break;
        list[i].name = t->name, list[i].dims = 2, list[i].shape[0] = t->shape[0], list[i].shape[1] = t->shape[1], list[i].data = mem[i];
        if (!ch.on || strcmp(t->name, ch.on) != 0) continue;
        hit = 1;
        if (ch.rename) list[i].name = ch.rename;
        if (ch.dims) list[i].dims = ch.dims, list[i].shape[0] = ch.s0, list[i].shape[1] = ch.s1, list[i].shape[2] = ch.s2;
        if (ch.at != -2) mem[i][ch.at < 0 ? (long)t->count - 1 : ch.at] = ch.v;
    }
    if (!list || !mem || (ch.on && !hit)) bad = 1;
    if (!bad) bad = an_st_write(to, notes, 1, list, count, err, sizeof(err)) != 0;
    for (int i = 0; mem && i < count; i++) free(mem[i]);
    free(mem), free(list);
    an_st_close(st);
    return bad ? -1 : 0;
}

/* What an optimizer remembers, written by hand. A note that is NULL is left out. */
static int optimizer_file(const char *path, const char *made_for, const char *steps, const char *first, const float *m1, size_t n1, const float *m2, size_t n2)
{
    an_st_text notes[3];
    an_st_out list[2];
    char err[300] = "";
    int n_notes = 0;
    memset(list, 0, sizeof(list));
    notes[n_notes].key = "format", notes[n_notes++].text = "mediatoros-optimizer";
    if (made_for) notes[n_notes].key = "made_for", notes[n_notes++].text = made_for;
    if (steps) notes[n_notes].key = "steps", notes[n_notes++].text = steps;
    list[0].name = first, list[0].dims = 1, list[0].shape[0] = (uint64_t)n1, list[0].data = m1;
    list[1].name = "m2", list[1].dims = 1, list[1].shape[0] = (uint64_t)n2, list[1].data = m2;
    return an_st_write(path, notes, n_notes, list, 2, err, sizeof(err));
}

static void goes_on(void)
{
    static const char *const LEFT[] = {WHOLE, HALF, MORE, ALONE, ODD, ONE, SCALED, STUCK};
    clip c = a_clip(2, 4, 6, 3, 0.4, 61), c2 = a_clip(2, 4, 6, 3, 0.7, 62);
    an_wan_sample s = sample_of(&c), s2 = sample_of(&c2);
    char first_a[96], last_b[96], name[96], mark[40] = "", err[300] = "";
    size_t n = 0, len = 0;
    float *whole = NULL, *half = NULL, *scaled = NULL, *m1 = NULL, *m2 = NULL, *p;
    double loss = 0, was = 0;
    long steps = -1;
    unsigned char *bytes;
    an_wan *w;
    an_st *st;
    change ch;
    build(1);
    CHECK(write_model("wan32.safetensors", F32, "") == 0);
    for (size_t i = 0; i < sizeof(LEFT) / sizeof(LEFT[0]); i++) {
        snprintf(name, sizeof(name), "%s.optimizer", LEFT[i]);
        an_remove(LEFT[i]), an_remove(name);
    }
    snprintf(first_a, sizeof(first_a), "diffusion_model.blocks.1.%s.lora_A.weight", KIND_NAME[0]);
    snprintf(last_b, sizeof(last_b), "diffusion_model.blocks.%d.%s.lora_B.weight", LAYERS - 1, KIND_NAME[KINDS - 1]);

    /* twelve steps in one run */
    w = opened("wan32.safetensors", 2, 2, WHOLE, 2, 4, 6, 5, 0, 0);
    CHECK(w && an_wan_went_on(w) == 0 && an_wan_steps(w) == 0);
    if (w) {
        steps_of(w, &s, &s2, 0, 12);
        CHECK(an_wan_steps(w) == 12 && an_wan_save(w) == 0);
        whole = numbers_kept(w, &n);
        an_wan_close(w);
    }
    /* six and written; an engine that reads that takes six more and stands
     * where the one run stands, to the last bit, and writes the same files */
    w = opened("wan32.safetensors", 2, 2, HALF, 2, 4, 6, 5, 0, 0);
    CHECK(w != NULL);
    if (w) {
        steps_of(w, &s, &s2, 0, 6);
        CHECK(an_wan_save(w) == 0);
        half = numbers_kept(w, &n);
        an_wan_close(w);
    }
    CHECK(whole && half && memcmp(half, whole, n * sizeof(float)) != 0);
    if (!whole || !half) {
        free(whole), free(half), no_clip(&c), no_clip(&c2);
        return;
    }
    g_from = HALF;
    w = opened("wan32.safetensors", 2, 2, MORE, 2, 4, 6, 5, 0, 0);
    g_from = NULL;
    CHECK(w && an_wan_went_on(w) == 2 && an_wan_steps(w) == 6);
    if (w) {
        size_t n_more = 0;
        p = an_wan_numbers(w, &n_more);
        CHECK(n_more == n && memcmp(p, half, n * sizeof(float)) == 0);
        steps_of(w, &s, &s2, 6, 12);
        CHECK(an_wan_steps(w) == 12);
        CHECK(memcmp(p, whole, n * sizeof(float)) == 0);
        CHECK(an_wan_save(w) == 0);
        CHECK(same_files(MORE, WHOLE) && same_files(MORE ".optimizer", WHOLE ".optimizer"));
        CHECK(!same_files(MORE, HALF) && !same_files(MORE ".optimizer", HALF ".optimizer"));
        an_wan_close(w);
    }
    /* the adapter alone: the same numbers, an optimizer that begins anew, and so another way from there */
    CHECK(copied(HALF, ALONE));
    g_from = ALONE;
    w = opened("wan32.safetensors", 2, 2, NULL, 2, 4, 6, 5, 0, 0);
    g_from = NULL;
    CHECK(w && an_wan_went_on(w) == 1 && an_wan_steps(w) == 0);
    if (w) {
        p = an_wan_numbers(w, &n);
        CHECK(memcmp(p, half, n * sizeof(float)) == 0);
        steps_of(w, &s, &s2, 6, 12);
        CHECK(an_wan_steps(w) == 6 && memcmp(p, whole, n * sizeof(float)) != 0);
        an_wan_close(w);
    }

    /* An adapter that counts one and a half times comes back as it was but
     * for the last bit of a number, and does the same; and so it does in an
     * engine that counts it once, with other numbers. */
    w = opened("wan32.safetensors", 2, 2, SCALED, 2, 4, 6, 5, 0, 3.0);
    CHECK(w != NULL);
    if (w) {
        steps_of(w, &s, &s2, 0, 6);
        CHECK(an_wan_save(w) == 0 && an_wan_loss(w, &s, &was) == 0);
        scaled = numbers_kept(w, &n);
        an_wan_close(w);
    }
    for (int once = 0; once < 2 && scaled; once++) {
        g_from = SCALED;
        w = opened("wan32.safetensors", 2, 2, NULL, 2, 4, 6, 5, 0, once ? 0 : 3.0);
        g_from = NULL;
        CHECK(w && an_wan_went_on(w) == 2 && an_wan_steps(w) == 6);
        if (!w) continue;
        int alike = 1, bigger = 0; /* (a Windows header has `near` for itself) */
        p = an_wan_numbers(w, &n);
        for (size_t i = 0; i < n; i++) alike &= fabs((double)p[i] - scaled[i]) <= 1e-6 * fabs((double)scaled[i]), bigger += fabs((double)p[i]) > 1.4 * fabs((double)scaled[i]);
        CHECK(once ? !alike && bigger > (int)(n / 4) : alike);
        CHECK(an_wan_loss(w, &s, &loss) == 0);
        CHECK_NEAR(loss, was, 1e-5);
        an_wan_close(w);
    }
    free(scaled);

    /* What is no adapter of this engine's for these blocks. */
    CHECK(went_from("wan_none.safetensors", 2, 0, NULL) == -1 && g_err[0]);
    CHECK(no_going_on("wan32.safetensors", 2, "tensors, where an adapter of this model's last 2 blocks has 40"));
    CHECK(no_going_on(HALF, 1, "holds 40 tensors, where an adapter of this model's last 1 blocks has 20"));
    w = opened("wan32.safetensors", 1, 1, ONE, 2, 4, 6, 5, 0, 0);
    CHECK(w && an_wan_save(w) == 0);
    an_wan_close(w);
    CHECK(went_from(ONE, 1, 0, &steps) == 2 && steps == 0); /* written before any step: nothing is remembered, and that is taken */
    CHECK(no_going_on(ONE, 2, "holds 20 tensors, where an adapter of this model's last 2 blocks has 40"));
    {
        an_wan_opts o;
        memset(&o, 0, sizeof(o));
        o.weights = "wan32.safetensors", o.from = HALF, o.frames = 2, o.height = 4, o.width = 6, o.text = 5, o.heads = HEADS, o.threads = 1;
        o.rank = RANK + 1, o.blocks = 2;
        w = an_wan_open(&o, g_err, sizeof(g_err));
        CHECK(!w && strstr(g_err, "is no adapter of rank 3 for this model's last 2 blocks"));
        an_wan_close(w);
    }
    memset(&ch, 0, sizeof(ch));
    ch.at = -2;
    CHECK(rewritten(HALF, ODD, ch) == 0 && went_from(ODD, 2, 0, NULL) == 1); /* written again as it is, it is taken */
    ch.on = first_a, ch.rename = "diffusion_model.blocks.1.self_attn.q.lora_C.weight";
    CHECK(rewritten(HALF, ODD, ch) == 0 && no_going_on(ODD, 2, "lora_A.weight is not there or not of that shape"));
    ch.on = last_b, ch.rename = "diffusion_model.blocks.2.ffn.2.lora_b.weight";
    CHECK(rewritten(HALF, ODD, ch) == 0 && no_going_on(ODD, 2, "ffn.2.lora_B.weight is not there or not of that shape"));
    {
        /* each side of each half's shape */
        static const struct {
            int b, dims;
            uint64_t s0, s1, s2;
        } shape[] = {{0, 1, RANK * D, 0, 0}, {0, 2, 1, RANK * D, 0}, {0, 2, RANK, D - 1, 0},  {0, 2, RANK + 1, D, 0}, {0, 3, RANK, D, 1},
                     {1, 1, FF * RANK, 0, 0}, {1, 2, RANK, FF, 0},    {1, 2, FF, 1, 0},        {1, 2, FF - 1, RANK, 0}, {1, 3, FF, RANK, 1}};
        snprintf(name, sizeof(name), "diffusion_model.blocks.1.%s.lora_B.weight", KIND_NAME[8]);
        for (size_t i = 0; i < sizeof(shape) / sizeof(shape[0]); i++) {
            memset(&ch, 0, sizeof(ch));
            ch.on = shape[i].b ? name : first_a, ch.dims = shape[i].dims, ch.s0 = shape[i].s0, ch.s1 = shape[i].s1, ch.s2 = shape[i].s2, ch.at = -2;
            CHECK(rewritten(HALF, ODD, ch) == 0 && no_going_on(ODD, 2, shape[i].b ? "ffn.0.lora_B.weight is not there or not of that shape" : "self_attn.q.lora_A.weight is not there or not of that shape"));
        }
    }
    memset(&ch, 0, sizeof(ch));
    ch.on = first_a, ch.at = 3, ch.v = (float)NAN;
    CHECK(rewritten(HALF, ODD, ch) == 0 && no_going_on(ODD, 2, "holds something for blocks.1.self_attn.q that is no number"));
    ch.at = 0;
    CHECK(rewritten(HALF, ODD, ch) == 0 && no_going_on(ODD, 2, "holds something for blocks.1.self_attn.q that is no number"));
    ch.on = last_b, ch.at = -1, ch.v = (float)INFINITY;
    CHECK(rewritten(HALF, ODD, ch) == 0 && no_going_on(ODD, 2, "that is no number"));
    /* whole numbers where fractions belong: the first tensor of the file says so now */
    bytes = whole_file(HALF, &len);
    CHECK(bytes != NULL);
    if (bytes) {
        unsigned char *kind = NULL;
        for (size_t i = 0; i + 5 <= len && !kind; i++)
            if (memcmp(bytes + i, "\"F32\"", 5) == 0) kind = bytes + i + 1;
        CHECK(kind != NULL);
        if (kind) *kind = 'I';
        CHECK(put_file(ODD, bytes, len) && no_going_on(ODD, 2, "in a way that is no floating point"));
        free(bytes);
    }

    /* What the optimizer remembered belongs to one adapter. Another's is
     * not taken, nor this one's once a single number of the adapter is
     * another, the first or the last. */
    CHECK(copied(WHOLE ".optimizer", ALONE ".optimizer"));
    CHECK(no_going_on(ALONE, 2, ALONE ".optimizer was written for another adapter"));
    CHECK(copied(HALF ".optimizer", ALONE ".optimizer") && went_from(ALONE, 2, 0, &steps) == 2 && steps == 6);
    CHECK(copied(HALF ".optimizer", ODD ".optimizer"));
    memset(&ch, 0, sizeof(ch));
    ch.at = -2;
    CHECK(rewritten(HALF, ODD, ch) == 0 && went_from(ODD, 2, 0, &steps) == 2 && steps == 6);
    ch.on = first_a, ch.at = 0, ch.v = half[0] + 0.001f;
    CHECK(rewritten(HALF, ODD, ch) == 0 && no_going_on(ODD, 2, "was written for another adapter"));
    ch.on = last_b, ch.at = -1, ch.v = 0.001f;
    CHECK(rewritten(HALF, ODD, ch) == 0 && no_going_on(ODD, 2, "was written for another adapter"));

    /* And it is believed no more than the adapter. Written by hand as it
     * was, it is taken; then one thing at a time is wrong with it. */
    st = an_st_open(HALF ".optimizer", err, sizeof(err));
    CHECK(st && an_st_count(st) == 2 && an_st_note(st, "made_for", mark, sizeof(mark)) == 0 && strlen(mark) == 16);
    m1 = (float *)calloc(n + 1, sizeof(float)), m2 = (float *)calloc(n + 1, sizeof(float));
    if (st && m1 && m2) {
        const an_st_tensor *t1 = an_st_find(st, "m1"), *t2 = an_st_find(st, "m2");
        static const char *const no_steps[] = {"-1", "6x", "x", "", " ", "6 ", "2000000001", "99999999999999999999", NULL};
        int moved = 0;
        CHECK(t1 && t2 && t1->count == n && t2->count == n && an_st_floats(t1, 0, n, m1) == 0 && an_st_floats(t2, 0, n, m2) == 0);
        for (size_t i = 0; i < n; i++) moved += m1[i] != 0 && m2[i] > 0;
        CHECK(moved > (int)(n / 2)); /* it remembers something */
        an_st_close(st);
        st = NULL;
        memset(&ch, 0, sizeof(ch));
        ch.at = -2;
        CHECK(rewritten(HALF, ODD, ch) == 0);
        CHECK(optimizer_file(ODD ".optimizer", mark, "6", "m1", m1, n, m2, n) == 0 && went_from(ODD, 2, 0, &steps) == 2 && steps == 6);
        CHECK(optimizer_file(ODD ".optimizer", mark, "2000000000", "m1", m1, n, m2, n) == 0 && went_from(ODD, 2, 0, &steps) == 2 && steps == 2000000000L);
        for (size_t i = 0; i < sizeof(no_steps) / sizeof(no_steps[0]); i++)
            CHECK(optimizer_file(ODD ".optimizer", mark, no_steps[i], "m1", m1, n, m2, n) == 0 &&
                  no_going_on(ODD, 2, ODD ".optimizer is not what an optimizer remembers of an adapter of"));
        CHECK(optimizer_file(ODD ".optimizer", mark, "6", "m1", m1, n - 1, m2, n) == 0 && no_going_on(ODD, 2, "is not what an optimizer remembers"));
        CHECK(optimizer_file(ODD ".optimizer", mark, "6", "m1", m1, n, m2, n + 1) == 0 && no_going_on(ODD, 2, "is not what an optimizer remembers"));
        CHECK(optimizer_file(ODD ".optimizer", mark, "6", "m1", m1, n + 1, m2, n) == 0 && no_going_on(ODD, 2, "is not what an optimizer remembers"));
        CHECK(optimizer_file(ODD ".optimizer", mark, "6", "m1", m1, n, m2, n - 1) == 0 && no_going_on(ODD, 2, "is not what an optimizer remembers"));
        CHECK(optimizer_file(ODD ".optimizer", mark, "6", "m3", m1, n, m2, n) == 0 && no_going_on(ODD, 2, "is not what an optimizer remembers"));
        CHECK(optimizer_file(ODD ".optimizer", mark, "6", "m2", m1, n, m2, n) == -1); /* a name twice: the writer's own refusal */
        CHECK(optimizer_file(ODD ".optimizer", "0000000000000000", "6", "m1", m1, n, m2, n) == 0 && no_going_on(ODD, 2, "was written for another adapter"));
        CHECK(optimizer_file(ODD ".optimizer", NULL, "6", "m1", m1, n, m2, n) == 0 && no_going_on(ODD, 2, "was written for another adapter"));
        {
            float kept = m2[5];
            m2[5] = -1e-9f;
            CHECK(optimizer_file(ODD ".optimizer", mark, "6", "m1", m1, n, m2, n) == 0 && no_going_on(ODD, 2, "holds something no optimizer remembers"));
            m2[5] = kept, kept = m2[n - 1], m2[n - 1] = (float)INFINITY;
            CHECK(optimizer_file(ODD ".optimizer", mark, "6", "m1", m1, n, m2, n) == 0 && no_going_on(ODD, 2, "holds something no optimizer remembers"));
            m2[n - 1] = kept, kept = m1[0], m1[0] = (float)NAN;
            CHECK(optimizer_file(ODD ".optimizer", mark, "6", "m1", m1, n, m2, n) == 0 && no_going_on(ODD, 2, "holds something no optimizer remembers"));
            m1[0] = kept, kept = m1[n - 1], m1[n - 1] = -(float)INFINITY;
            CHECK(optimizer_file(ODD ".optimizer", mark, "6", "m1", m1, n, m2, n) == 0 && no_going_on(ODD, 2, "holds something no optimizer remembers"));
            m1[n - 1] = kept;
        }
        CHECK(put_file(ODD ".optimizer", (const unsigned char *)"no such file", 12) && went_from(ODD, 2, 0, NULL) == -1 && g_err[0]);
    }
    an_st_close(st);
    free(m1), free(m2);

    /* Where what the optimizer remembers cannot be written, nothing is; and
     * where it cannot take its place, the engine says that the adapter did. */
    w = opened("wan32.safetensors", 2, 1, STUCK, 2, 4, 6, 5, 0, 0);
    CHECK(w != NULL);
    if (w) {
        steps_of(w, &s, &s2, 0, 2);
        drop_folder(STUCK ".optimizer.part"), drop_folder(STUCK ".optimizer"), drop_folder(STUCK), an_remove(STUCK ".part");
        /* the adapter cannot take its place: it stays where it was written, and what the optimizer remembers is taken away */
        make_folder(STUCK);
        CHECK(an_wan_save(w) == -1 && strstr(an_wan_why(w), "it is in " STUCK ".part, which could not be renamed"));
        CHECK(an_name_free(STUCK ".part") == 0 && an_name_free(STUCK ".optimizer.part") == 1 && an_name_free(STUCK ".optimizer") == 1);
        drop_folder(STUCK);
        CHECK(an_remove(STUCK ".part") == 0);
        make_folder(STUCK ".optimizer.part");
        CHECK(an_wan_save(w) == -1 && an_wan_why(w)[0]);
        CHECK(an_name_free(STUCK) == 1 && an_name_free(STUCK ".part") == 1);
        drop_folder(STUCK ".optimizer.part");
        make_folder(STUCK ".optimizer");
        CHECK(an_wan_save(w) == -1 && strstr(an_wan_why(w), "the adapter is written, but what the optimizer remembers is in " STUCK ".optimizer.part"));
        CHECK(an_name_free(STUCK) == 0 && an_name_free(STUCK ".part") == 1);
        drop_folder(STUCK ".optimizer");
        CHECK(an_wan_save(w) == 0 && an_name_free(STUCK ".optimizer") == 0 && an_name_free(STUCK ".optimizer.part") == 1);
        CHECK(went_from(STUCK, 2, 0, &steps) == 2 && steps == 2);
        an_wan_close(w);
    }
    free(whole), free(half);
    no_clip(&c), no_clip(&c2);
}

/* ---------- what is refused --------------------------------------------- */

static int refused(const char *why)
{
    an_wan *w = opened("wan_bad.safetensors", 0, 1, NULL, 2, 4, 6, 5, 0, 0);
    int ok = !w && strstr(g_err, why) != NULL;
    if (!ok) fprintf(stderr, "  wanted a refusal with \"%s\", got %s\"%s\"\n", why, w ? "a model and " : "", g_err);
    an_wan_close(w);
    return ok;
}

static void refusals(void)
{
    clip c = a_clip(2, 4, 6, 3, 0.4, 51);
    an_wan_sample s = sample_of(&c);
    an_wan_opts o;
    double loss = 0;
    float out[CH * 2 * 4 * 6];
    /* a part that is missing, one too many, one of another shape, one that is no numbers with a point */
    build(1), without("blocks.1.cross_attn.norm_k.weight");
    CHECK(write_model("wan_bad.safetensors", F32, "") == 0 && refused("no blocks.1.cross_attn.norm_k.weight"));
    build(1), without("blocks.2.norm3.bias");
    CHECK(write_model("wan_bad.safetensors", F32, "") == 0 && refused("no blocks.2.norm3.bias"));
    build(1), without("head.modulation");
    CHECK(write_model("wan_bad.safetensors", F32, "") == 0 && refused("no head.modulation"));
    build(1), matrix("blocks.0.cross_attn.k_img.weight", D, D, 2);
    CHECK(write_model("wan_bad.safetensors", F32, "") == 0 && refused("blocks.0.cross_attn.k_img.weight, that this engine does not know"));
    build(1), matrix("img_emb.proj.1.weight", D, D, 2);
    CHECK(write_model("wan_bad.safetensors", F32, "x.") == 0 && refused("x.img_emb.proj.1.weight, that this engine does not know"));
    build(1), without("blocks.1.ffn.2.weight"), matrix("blocks.1.ffn.2.weight", D, FF + 1, 2);
    CHECK(write_model("wan_bad.safetensors", F32, "") == 0 && refused("blocks.1.ffn.2.weight is not 32 rows of 40 numbers"));
    build(1), without("blocks.0.self_attn.norm_q.weight"), near_one("blocks.0.self_attn.norm_q.weight", D + 1);
    CHECK(write_model("wan_bad.safetensors", F32, "") == 0 && refused("blocks.0.self_attn.norm_q.weight is not 32 numbers"));
    build(1), found("blocks.2.self_attn.v.weight")->as = I32;
    CHECK(write_model("wan_bad.safetensors", F32, "") == 0 && refused("blocks.2.self_attn.v.weight is stored in a way"));
    build(1), found("blocks.2.self_attn.v.bias")->as = I32;
    CHECK(write_model("wan_bad.safetensors", F32, "") == 0 && refused("blocks.2.self_attn.v.bias is not stored as numbers with a point"));
    /* places cut another way; no model at all; waves that do not come in twos */
    build(1), without("patch_embedding.weight"), add("patch_embedding.weight", 0, 8, 2, 5, D, CH, 2, 2, 2);
    CHECK(write_model("wan_bad.safetensors", F32, "") == 0 && refused("one frame by two by two"));
    build(1), without("patch_embedding.weight");
    CHECK(write_model("wan_bad.safetensors", F32, "") == 0 && refused("not a model this engine knows"));
    build(1), without("time_embedding.0.weight"), matrix("time_embedding.0.weight", D, FREQ + 1, 1);
    CHECK(write_model("wan_bad.safetensors", F32, "") == 0 && refused("9 waves"));
    build(1), without("blocks.0.modulation");
    CHECK(write_model("wan_bad.safetensors", F32, "") == 0 && refused("no blocks.0.modulation"));
    /* what lies beside the model under a name of its own is none of its business */
    build(1), matrix("blocks.9.something", D, D, 2);
    for (int i = 0; i + 1 < g_count; i++) memmove(g_parts[i].name + 2, g_parts[i].name, strlen(g_parts[i].name) + 1), memcpy(g_parts[i].name, "m.", 2);
    CHECK(write_model("wan_beside.safetensors", F32, "") == 0);
    an_wan *w = opened("wan_beside.safetensors", 0, 1, NULL, 2, 4, 6, 5, 0, 0);
    CHECK(w != NULL);
    an_wan_close(w);

    /* what it is asked for */
    build(1);
    CHECK(write_model("wan32.safetensors", F32, "") == 0);
    memset(&o, 0, sizeof(o));
    o.weights = "wan32.safetensors", o.frames = 2, o.height = 4, o.width = 6, o.text = 5, o.heads = HEADS, o.rank = RANK, o.threads = 1;
    CHECK(!an_wan_open(NULL, g_err, sizeof(g_err)) && strstr(g_err, "no model was named"));
    w = an_wan_open(&o, NULL, 0); /* nowhere to put a message: none is needed */
    CHECK(w != NULL);
    an_wan_close(w);
    o.rank = 0;
    CHECK(!an_wan_open(&o, g_err, sizeof(g_err)) && strstr(g_err, "rank 0"));
    o.rank = 257;
    CHECK(!an_wan_open(&o, g_err, sizeof(g_err)) && strstr(g_err, "rank 257"));
    o.rank = RANK, o.heads = 3;
    CHECK(!an_wan_open(&o, g_err, sizeof(g_err)) && strstr(g_err, "3 heads"));
    o.heads = 0; /* one for every 128 numbers: of 32 that is none */
    CHECK(!an_wan_open(&o, g_err, sizeof(g_err)) && strstr(g_err, "0 heads"));
    o.heads = HEADS, o.blocks = LAYERS + 1;
    CHECK(!an_wan_open(&o, g_err, sizeof(g_err)) && strstr(g_err, "4 blocks are to learn"));
    o.blocks = 0, o.height = 5;
    CHECK(!an_wan_open(&o, g_err, sizeof(g_err)) && strstr(g_err, "in twos"));
    o.height = 4, o.frames = 0;
    CHECK(!an_wan_open(&o, g_err, sizeof(g_err)) && strstr(g_err, "a frame at least"));
    o.frames = 1025;
    CHECK(!an_wan_open(&o, g_err, sizeof(g_err)));
    o.frames = 1000, o.height = 2000, o.width = 2000;
    CHECK(!an_wan_open(&o, g_err, sizeof(g_err)) && strstr(g_err, "is the most"));
    o.frames = 2, o.height = 4, o.width = 6, o.alpha = -1;
    CHECK(!an_wan_open(&o, g_err, sizeof(g_err)) && strstr(g_err, "counts"));
    o.alpha = 0, o.text = 5000;
    CHECK(!an_wan_open(&o, g_err, sizeof(g_err)) && strstr(g_err, "rows of text"));
    o.text = 5, o.weights = "no_such.safetensors";
    CHECK(!an_wan_open(&o, g_err, sizeof(g_err)) && strstr(g_err, "cannot read the weights"));
    o.weights = "wan32.safetensors";
    w = an_wan_open(&o, g_err, sizeof(g_err));
    CHECK(w != NULL);
    if (w) {
        clip big = a_clip(2, 4, 8, 3, 0.4, 52);
        an_wan_sample bs = sample_of(&big), odd = s;
        CHECK(an_wan_loss(w, &bs, &loss) == -1 && strstr(an_wan_why(w), "more than this was opened for, 12 places"));
        CHECK(an_wan_loss(w, &s, &loss) == 0 && an_wan_why(w)[0] == '\0'); /* and it goes on working */
        odd.height = 3;
        CHECK(an_wan_loss(w, &odd, &loss) == -1 && strstr(an_wan_why(w), "in twos"));
        odd = s, odd.rows = 6;
        CHECK(an_wan_loss(w, &odd, &loss) == -1 && strstr(an_wan_why(w), "6 rows of text, where the model takes 5"));
        odd = s, odd.rows = 2, odd.text = NULL;
        CHECK(an_wan_loss(w, &odd, &loss) == -1);
        odd = s, odd.t = 1.5;
        CHECK(an_wan_loss(w, &odd, &loss) == -1 && strstr(an_wan_why(w), "0 to 1"));
        odd = s, odd.t = (double)NAN;
        CHECK(an_wan_step(w, &odd, 0.01, &loss) == -1);
        odd = s, odd.noise = NULL;
        CHECK(an_wan_loss(w, &odd, &loss) == -1 && strstr(an_wan_why(w), "needs a clip and noise"));
        CHECK(an_wan_loss(w, NULL, &loss) == -1);
        CHECK(an_wan_answer(w, c.seen, 2, 4, 6, c.text, 3, 1000.5, out) == -1 && strstr(an_wan_why(w), "0 to 1000"));
        CHECK(an_wan_answer(w, c.seen, 2, 4, 6, c.text, 3, -1, out) == -1);
        CHECK(an_wan_answer(w, NULL, 2, 4, 6, c.text, 3, 10, out) == -1);
        CHECK(an_wan_answer(w, c.seen, 2, 4, 6, c.text, 3, 0, out) == 0 && an_wan_answer(w, c.seen, 2, 4, 6, c.text, 3, 1000, out) == 0);
        no_clip(&big);
    }
    an_wan_close(w);
    an_wan_close(NULL);
    no_clip(&c);
}

int main(void)
{
    answers();
    faint();
    long_clip();
    slopes();
    learns_and_saves();
    goes_on();
    refusals();
    forget();
    return t_report("wan");
}
