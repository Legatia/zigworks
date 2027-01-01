#include "mediatoros/train.h"

#include "files.h"
#include "gguf.h"
#include "mediatoros/caps.h"
#include "mediatoros/json.h"
#include "tkernel.h"

#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* The seven matrices of a block, each of which gets an adapter. */
enum { Q, K, V, O, GATE, UP, DOWN, KINDS };
static const char *const KIND_NAME[KINDS] = {"attn_q", "attn_k", "attn_v", "attn_output", "ffn_gate", "ffn_up", "ffn_down"};

#define SPREAD 0.02f   /* of an adapter's first numbers */
#define HEAD_AT_ONCE 64 /* places whose scores for every token are held at a time */
#define SPAN 8          /* tokens a thread takes at a time for the small steps */

/* The kinds of model this engine knows, by the name a file gives itself, and
 * what sets each apart. They are built as llama.cpp builds them
 * (src/models/<name>.cpp there), which is what the files are made for. */
typedef struct {
    const char *name;
    unsigned char halves;  /* a token's place turns numbers half a head apart; without, neighbours */
    unsigned char qk_norm; /* what asks and what is asked are evened out, head by head */
    unsigned char after;   /* what attention and the middle give is evened out as well */
    unsigned char gelu;    /* in the middle; without, silu */
    unsigned char scaled;  /* a token's numbers start multiplied by the root of how many they are */
    unsigned char windows; /* five blocks of six look back only so far, and count places their own way */
    unsigned char rest;    /* every so-many-th block marks no places at all */
    unsigned char factors; /* the file may slow each turn by a factor of its own */
} family;

static const family FAMILIES[] = {
    {"qwen3", 1, 1, 0, 0, 0, 0, 0, 0},
    {"qwen2", 1, 0, 0, 0, 0, 0, 0, 0},
    {"llama", 0, 0, 0, 0, 0, 0, 0, 1},
    {"smollm3", 0, 0, 0, 0, 0, 0, 4, 0},
    {"gemma3", 1, 1, 1, 1, 1, 1, 0, 0},
};
#define FAMILY_NAMES "qwen3, qwen2, llama, smollm3 and gemma3"

typedef struct {
    an_tk_weight w[KINDS];
    float *bias[3]; /* added to what Q, K and V give; NULL where the model has none */
    float *attn_norm, *q_norm, *k_norm, *ffn_norm, *after_attn, *after_ffn;
    const float *cosv, *sinv; /* how its tokens' places turn, [piece][hd / 2]; NULL for a block that marks none */
    int window;               /* how many tokens it looks back, itself counted; 0 = all */
    size_t a[KINDS], b[KINDS]; /* where its adapters start among the numbers that learn */
} block;

/* What is kept of a block's way forwards, to find the way back. a1 and a2
 * are what attention and the middle gave before they were evened out, in the
 * kinds that do that. */
typedef struct {
    float *x, *q, *k, *v, *o, *x2, *g, *u, *a1, *a2;
} kept;

struct an_train {
    an_gguf *file;
    an_pool *pool;
    block *blocks;
    const family *fam;
    an_tk_weight embd, head;
    float *out_norm;
    int piece, d, dq, dk, hd, heads, kv_heads, ff, layers, vocab, rank, first;
    float eps, scale;
    float looks_scale;        /* what the scores of attention are multiplied by */
    float embd_scale;         /* and a token's numbers, at the start */
    const float *rows;        /* [n_rows][d]: what stands in for tokens, the caller's; token vocab + k is row k */
    int n_rows;
    float *cosv[2], *sinv[2]; /* [piece][hd / 2]: for blocks that see everything, and for those with a window */

    float *p, *grad, *m1, *m2; /* the numbers that learn, their slope, and what the optimizer remembers */
    size_t n_p;
    long steps;

    float *store; /* a `kept` for each block that learns */
    size_t per_block;
    kept loose; /* and one for the others */
    float *loose_mem;

    float *x, *n1, *a, *dn, *dx, *hfin, *gh;      /* [piece][d] */
    float *qn, *go, *gq, *gkq, *gvq;              /* [piece][dq] */
    float *kn, *gk, *gv;                          /* [piece][dk] */
    float *act, *gact, *gg, *gu;                  /* [piece][ff] */
    float *xp;                                    /* any of them, in strips */
    float *ht, *dht;                              /* [rank][piece] */
    float *hsel, *hp, *scores, *dsel;             /* for HEAD_AT_ONCE places */
    char arch[64], out[1024], part[1040], why[300];
};

static int imin(int a, int b) { return a < b ? a : b; }

static int fail(char *err, size_t errlen, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    if (err && errlen) vsnprintf(err, errlen, fmt, ap);
    va_end(ap);
    return -1;
}

static int oom(an_train *t)
{
    an_strlcpy(t->why, "out of memory", sizeof(t->why));
    return -1;
}

/* ---------- a few tokens at a time, on all threads ----------------------- */

typedef struct {
    void (*fn)(void *arg, int from, int to);
    void *arg;
    int n;
} span_job;

static void span_item(void *arg, int item, int worker)
{
    const span_job *j = (const span_job *)arg;
    (void)worker;
    j->fn(j->arg, item * SPAN, imin(j->n, item * SPAN + SPAN));
}

static void spans(an_train *t, int n, void (*fn)(void *arg, int from, int to), void *arg)
{
    span_job j = {fn, arg, n};
    an_pool_run(t->pool, (n + SPAN - 1) / SPAN, span_item, &j);
}

/* ---------- the norm, and the turn that marks a token's place ----------- */

typedef struct {
    const an_train *t;
    const float *x, *w; /* rows of parts * width numbers; the weights of one part, or NULL for no norm */
    float *y;
    float *dy; /* backwards: what is wanted of y, and where to put what is wanted of x */
    float *out;
    const float *c, *s; /* cosines and sines of the turn, or NULL for none */
    int width, parts, add;
} norm_job;

/* Pairs of numbers are turned by an angle that grows with the token's place:
 * the two of a pair are half the width apart, or next to each other. */
static void turn(const an_train *t, float *y, const float *c, const float *s, int half, float way)
{
    int step = t->fam->halves ? 1 : 2, apart = t->fam->halves ? half : 1;
    for (int i = 0; i < half; i++) {
        float *p = y + i * step, u = p[0], v = p[apart], sn = s[i] * way;
        p[0] = u * c[i] - v * sn;
        p[apart] = u * sn + v * c[i];
    }
}

static void norm_rows(void *arg, int from, int to)
{
    const norm_job *j = (const norm_job *)arg;
    int width = j->width, half = width / 2;
    for (int tok = from; tok < to; tok++)
        for (int part = 0; part < j->parts; part++) {
            const float *x = j->x + ((size_t)tok * j->parts + part) * width;
            float *y = j->y + ((size_t)tok * j->parts + part) * width;
            if (j->w) {
                double ss = 0;
                for (int i = 0; i < width; i++) ss += (double)x[i] * x[i];
                float r = (float)(1.0 / sqrt(ss / width + j->t->eps));
                for (int i = 0; i < width; i++) y[i] = x[i] * r * j->w[i];
            } else memcpy(y, x, (size_t)width * sizeof(float));
            if (j->c) turn(j->t, y, j->c + (size_t)tok * half, j->s + (size_t)tok * half, half, 1.0f);
        }
}

/* dy is changed where there is a turn to undo. out may be dy. */
static void norm_rows_back(void *arg, int from, int to)
{
    const norm_job *j = (const norm_job *)arg;
    int width = j->width, half = width / 2;
    for (int tok = from; tok < to; tok++)
        for (int part = 0; part < j->parts; part++) {
            size_t at = ((size_t)tok * j->parts + part) * width;
            const float *x = j->x + at;
            float *dy = j->dy + at, *out = j->out + at;
            if (j->c) turn(j->t, dy, j->c + (size_t)tok * half, j->s + (size_t)tok * half, half, -1.0f);
            if (!j->w) {
                if (j->add)
                    for (int i = 0; i < width; i++) out[i] += dy[i];
                else if (out != dy) memcpy(out, dy, (size_t)width * sizeof(float));
                continue;
            }
            double ss = 0, pull = 0;
            for (int i = 0; i < width; i++) {
                ss += (double)x[i] * x[i];
                pull += (double)dy[i] * j->w[i] * x[i];
            }
            double r = 1.0 / sqrt(ss / width + j->t->eps);
            float r1 = (float)r, r3 = (float)(r * r * r * pull / width);
            if (j->add)
                for (int i = 0; i < width; i++) out[i] += dy[i] * j->w[i] * r1 - x[i] * r3;
            else
                for (int i = 0; i < width; i++) out[i] = dy[i] * j->w[i] * r1 - x[i] * r3;
        }
}

/* turned: the block whose turn is applied after the norm, or NULL. */
static void norm(an_train *t, int n, const float *x, const float *w, float *y, int width, int parts, const block *turned)
{
    norm_job j = {t, x, w, y, NULL, NULL, turned ? turned->cosv : NULL, turned ? turned->sinv : NULL, width, parts, 0};
    spans(t, n, norm_rows, &j);
}

static void norm_back(an_train *t, int n, const float *x, const float *w, float *dy, float *out, int width, int parts, const block *turned, int add)
{
    norm_job j = {t, x, w, NULL, dy, out, turned ? turned->cosv : NULL, turned ? turned->sinv : NULL, width, parts, add};
    spans(t, n, norm_rows_back, &j);
}

/* ---------- an adapter: y += scale * B (A x) ----------------------------- */

typedef struct {
    an_train *t;
    const float *a, *bt; /* [rank][in], [rank][out] */
    float *ga, *gbt;
    const float *x;
    ptrdiff_t x_stride;
    float *y;            /* forwards */
    const float *gy;     /* backwards: [n][out] */
    float *gx;           /* [n][in], or NULL */
    int in, out, n;
} lora_job;

static void lora_rows(void *arg, int from, int to)
{
    const lora_job *j = (const lora_job *)arg;
    float h[256];
    for (int tok = from; tok < to; tok++) {
        an_tk_dots(j->in, j->t->rank, j->x + tok * j->x_stride, j->a, j->in, h);
        for (int r = 0; r < j->t->rank; r++) h[r] *= j->t->scale;
        an_tk_axpys(j->out, j->t->rank, h, j->bt, j->out, j->y + (size_t)tok * j->out);
    }
}

static void lora_rows_back(void *arg, int from, int to)
{
    const lora_job *j = (const lora_job *)arg;
    const an_train *t = j->t;
    float h[256], dh[256];
    for (int tok = from; tok < to; tok++) {
        an_tk_dots(j->in, t->rank, j->x + tok * j->x_stride, j->a, j->in, h);
        an_tk_dots(j->out, t->rank, j->gy + (size_t)tok * j->out, j->bt, j->out, dh);
        for (int r = 0; r < t->rank; r++) {
            dh[r] *= t->scale;
            t->ht[(size_t)r * t->piece + tok] = h[r] * t->scale;
            t->dht[(size_t)r * t->piece + tok] = dh[r];
        }
        if (j->gx) an_tk_axpys(j->in, t->rank, dh, j->a, j->in, j->gx + (size_t)tok * j->in);
    }
}

static void lora_slopes(void *arg, int r, int worker)
{
    const lora_job *j = (const lora_job *)arg;
    const an_train *t = j->t;
    (void)worker;
    an_tk_axpys(j->out, j->n, t->ht + (size_t)r * t->piece, j->gy, j->out, j->gbt + (size_t)r * j->out);
    an_tk_axpys(j->in, j->n, t->dht + (size_t)r * t->piece, j->x, j->x_stride, j->ga + (size_t)r * j->in);
}

/* One matrix of a block, with its adapter when the block learns. */
static int layer(an_train *t, int l, int kind, const float *x, ptrdiff_t x_stride, int n, float *y)
{
    const block *b = &t->blocks[l];
    const an_tk_weight *w = &b->w[kind];
    if (an_tk_mul(t->pool, w, t->xp, n, y, w->out, 0) != 0) return oom(t);
    if (kind <= V && b->bias[kind])
        for (int tok = 0; tok < n; tok++)
            for (int i = 0; i < w->out; i++) y[(size_t)tok * w->out + i] += b->bias[kind][i];
    if (l >= t->first) {
        lora_job j = {t, t->p + b->a[kind], t->p + b->b[kind], NULL, NULL, x, x_stride, y, NULL, NULL, w->in, w->out, n};
        spans(t, n, lora_rows, &j);
    }
    return 0;
}

/* The same backwards: gy is what is wanted of its result. The adapter's slope
 * is added up, and what is wanted of its input is added to gx, unless that is
 * NULL. */
static int layer_back(an_train *t, int l, int kind, const float *x, ptrdiff_t x_stride, int n, const float *gy, float *gx)
{
    const block *b = &t->blocks[l];
    const an_tk_weight *w = &b->w[kind];
    lora_job j = {t, t->p + b->a[kind], t->p + b->b[kind], t->grad + b->a[kind], t->grad + b->b[kind], x, x_stride, NULL, gy, gx, w->in, w->out, n};
    if (gx && an_tk_mul_back(t->pool, w, gy, w->out, n, gx, w->in) != 0) return oom(t);
    spans(t, n, lora_rows_back, &j);
    an_pool_run(t->pool, t->rank, lora_slopes, &j);
    return 0;
}

/* ---------- attention --------------------------------------------------- */

typedef struct {
    an_train *t;
    int n, window;
    const float *q, *k, *v; /* [n][dq], [n][dk], [n][dk] */
    float *o;
    const float *go;
    float *gq, *gkq, *gvq;
} attn_job;

/* The first token that the one at `row` looks at. */
static int looks_from(const attn_job *j, int row) { return j->window > 0 && row >= j->window ? row - j->window + 1 : 0; }

/* How much each token of a head looks at each one before it: rows that add
 * up to one. */
static float *attn_looks(const attn_job *j, int h, int worker)
{
    const an_train *t = j->t;
    int n = j->n, hd = t->hd, kv = h / (t->heads / t->kv_heads);
    float *p = (float *)an_pool_scratch(t->pool, worker, 2), *bp = (float *)an_pool_scratch(t->pool, worker, 5);
    float scale = t->looks_scale;
    an_tk_pack_t(j->k + (size_t)kv * hd, t->dk, hd, n, bp);
    an_tk_gemm(n, n, hd, j->q + (size_t)h * hd, t->dq, bp, p, n, 0);
    for (int row = 0; row < n; row++) {
        int first = looks_from(j, row);
        float *r = p + (size_t)row * n, top = r[first] * scale;
        for (int s = first; s <= row; s++) {
            r[s] *= scale;
            if (r[s] > top) top = r[s];
        }
        float inv = (float)(1.0 / an_tk_exps(r + first, row + 1 - first, top));
        for (int s = 0; s < first; s++) r[s] = 0;
        for (int s = first; s <= row; s++) r[s] *= inv;
        for (int s = row + 1; s < n; s++) r[s] = 0;
    }
    return p;
}

static void attn_head(void *arg, int h, int worker)
{
    const attn_job *j = (const attn_job *)arg;
    const an_train *t = j->t;
    int n = j->n, hd = t->hd, kv = h / (t->heads / t->kv_heads);
    float *p = attn_looks(j, h, worker), *bp = (float *)an_pool_scratch(t->pool, worker, 5);
    an_tk_pack(j->v + (size_t)kv * hd, t->dk, n, hd, bp);
    an_tk_gemm(n, hd, n, p, n, bp, j->o + (size_t)h * hd, t->dq, 0);
}

static void flip(const float *m, int n, float *out)
{
    for (int i = 0; i < n; i++)
        for (int l = 0; l < n; l++) out[(size_t)l * n + i] = m[(size_t)i * n + l];
}

static void attn_head_back(void *arg, int h, int worker)
{
    const attn_job *j = (const attn_job *)arg;
    const an_train *t = j->t;
    int n = j->n, hd = t->hd, kv = h / (t->heads / t->kv_heads);
    float *p = attn_looks(j, h, worker), *bp = (float *)an_pool_scratch(t->pool, worker, 5);
    float *g = (float *)an_pool_scratch(t->pool, worker, 3), *turned = (float *)an_pool_scratch(t->pool, worker, 4);
    float scale = t->looks_scale;
    const float *go = j->go + (size_t)h * hd;
    /* what is wanted of each look, then of each score before the looks were made to add up to one */
    an_tk_pack_t(j->v + (size_t)kv * hd, t->dk, hd, n, bp);
    an_tk_gemm(n, n, hd, go, t->dq, bp, g, n, 0);
    for (int row = 0; row < n; row++) {
        float *gr = g + (size_t)row * n;
        const float *pr = p + (size_t)row * n;
        double mean = 0;
        int first = looks_from(j, row);
        for (int s = first; s <= row; s++) mean += (double)pr[s] * gr[s];
        for (int s = 0; s < first; s++) gr[s] = 0;
        for (int s = first; s <= row; s++) gr[s] = scale * pr[s] * (gr[s] - (float)mean);
        for (int s = row + 1; s < n; s++) gr[s] = 0;
    }
    an_tk_pack(j->k + (size_t)kv * hd, t->dk, n, hd, bp);
    an_tk_gemm(n, hd, n, g, n, bp, j->gq + (size_t)h * hd, t->dq, 0);
    flip(g, n, turned);
    an_tk_pack(j->q + (size_t)h * hd, t->dq, n, hd, bp);
    an_tk_gemm(n, hd, n, turned, n, bp, j->gkq + (size_t)h * hd, t->dq, 0);
    flip(p, n, turned);
    an_tk_pack(go, t->dq, n, hd, bp);
    an_tk_gemm(n, hd, n, turned, n, bp, j->gvq + (size_t)h * hd, t->dq, 0);
}

/* Several heads ask with the same keys and values: what each wants of them
 * is added up. */
static void fold(const an_train *t, int n, const float *per_head, float *out)
{
    int group = t->heads / t->kv_heads, hd = t->hd;
    for (int tok = 0; tok < n; tok++)
        for (int kv = 0; kv < t->kv_heads; kv++) {
            float *o = out + (size_t)tok * t->dk + (size_t)kv * hd;
            memcpy(o, per_head + (size_t)tok * t->dq + (size_t)kv * group * hd, (size_t)hd * sizeof(float));
            for (int e = 1; e < group; e++) {
                const float *more = per_head + (size_t)tok * t->dq + ((size_t)kv * group + e) * hd;
                for (int i = 0; i < hd; i++) o[i] += more[i];
            }
        }
}

/* ---------- the middle of a block: g and u from two matrices ------------ */

typedef struct {
    const float *g, *u, *d;
    float *out, *dg, *du;
    int ff, gelu;
} silu_job;

static void silu_rows(void *arg, int from, int to)
{
    const silu_job *j = (const silu_job *)arg;
    size_t at = (size_t)from * j->ff;
    int count = (to - from) * j->ff;
    if (j->gelu) {
        if (j->d) an_tk_gelu_mul_back(j->g + at, j->u + at, j->d + at, j->dg + at, j->du + at, count);
        else an_tk_gelu_mul(j->g + at, j->u + at, j->out + at, count);
    } else if (j->d) an_tk_silu_mul_back(j->g + at, j->u + at, j->d + at, j->dg + at, j->du + at, count);
    else an_tk_silu_mul(j->g + at, j->u + at, j->out + at, count);
}

/* ---------- a block ----------------------------------------------------- */

static void pack(an_train *t, const float *x, int width, int n) { an_tk_pack_t_all(t->pool, x, width, width, n, t->xp); }

static void zero(float *x, int n, int width) { memset(x, 0, (size_t)n * (size_t)width * sizeof(float)); }

/* x is what comes in, and what goes out. */
static int block_forward(an_train *t, int l, int n, const kept *s)
{
    const block *b = &t->blocks[l];
    int after = t->fam->after;
    size_t row = (size_t)t->d * sizeof(float);
    if (s->x) memcpy(s->x, t->x, (size_t)n * row);
    norm(t, n, t->x, b->attn_norm, t->n1, t->d, 1, NULL);
    pack(t, t->n1, t->d, n);
    if (layer(t, l, Q, t->n1, t->d, n, s->q) != 0 || layer(t, l, K, t->n1, t->d, n, s->k) != 0 || layer(t, l, V, t->n1, t->d, n, s->v) != 0)
        return -1;
    norm(t, n, s->q, b->q_norm, t->qn, t->hd, t->heads, b);
    norm(t, n, s->k, b->k_norm, t->kn, t->hd, t->kv_heads, b);
    attn_job at = {t, n, b->window, t->qn, t->kn, s->v, s->o, NULL, NULL, NULL, NULL};
    an_pool_run(t->pool, t->heads, attn_head, &at);
    pack(t, s->o, t->dq, n);
    if (layer(t, l, O, s->o, t->dq, n, after ? s->a1 : t->a) != 0) return -1;
    if (after) norm(t, n, s->a1, b->after_attn, t->a, t->d, 1, NULL);
    for (size_t i = 0; i < (size_t)n * t->d; i++) s->x2[i] = t->x[i] + t->a[i];

    norm(t, n, s->x2, b->ffn_norm, t->n1, t->d, 1, NULL);
    pack(t, t->n1, t->d, n);
    if (layer(t, l, GATE, t->n1, t->d, n, s->g) != 0 || layer(t, l, UP, t->n1, t->d, n, s->u) != 0) return -1;
    silu_job sj = {s->g, s->u, NULL, t->act, NULL, NULL, t->ff, t->fam->gelu};
    spans(t, n, silu_rows, &sj);
    pack(t, t->act, t->ff, n);
    if (layer(t, l, DOWN, t->act, t->ff, n, after ? s->a2 : t->a) != 0) return -1;
    if (after) norm(t, n, s->a2, b->after_ffn, t->a, t->d, 1, NULL);
    for (size_t i = 0; i < (size_t)n * t->d; i++) t->x[i] = s->x2[i] + t->a[i];
    return 0;
}

/* dx is what is wanted of what the block gave, and becomes what is wanted of
 * what it was given; without `further`, only the block's own adapters are
 * seen to. */
static int block_backward(an_train *t, int l, int n, const kept *s, int further)
{
    const block *b = &t->blocks[l];
    int after = t->fam->after;
    const float *want = t->dx; /* of what a half of the block gave, before it was evened out */
    silu_job sj = {s->g, s->u, NULL, t->act, NULL, NULL, t->ff, t->fam->gelu};
    spans(t, n, silu_rows, &sj);
    if (after) norm_back(t, n, s->a2, b->after_ffn, t->dx, t->a, t->d, 1, NULL, 0), want = t->a;
    zero(t->gact, n, t->ff);
    if (layer_back(t, l, DOWN, t->act, t->ff, n, want, t->gact) != 0) return -1;
    silu_job back = {s->g, s->u, t->gact, NULL, t->gg, t->gu, t->ff, t->fam->gelu};
    spans(t, n, silu_rows, &back);
    norm(t, n, s->x2, b->ffn_norm, t->n1, t->d, 1, NULL);
    zero(t->dn, n, t->d);
    if (layer_back(t, l, GATE, t->n1, t->d, n, t->gg, t->dn) != 0 || layer_back(t, l, UP, t->n1, t->d, n, t->gu, t->dn) != 0) return -1;
    norm_back(t, n, s->x2, b->ffn_norm, t->dn, t->dx, t->d, 1, NULL, 1);

    want = t->dx;
    if (after) norm_back(t, n, s->a1, b->after_attn, t->dx, t->a, t->d, 1, NULL, 0), want = t->a;
    zero(t->go, n, t->dq);
    if (layer_back(t, l, O, s->o, t->dq, n, want, t->go) != 0) return -1;
    norm(t, n, s->q, b->q_norm, t->qn, t->hd, t->heads, b);
    norm(t, n, s->k, b->k_norm, t->kn, t->hd, t->kv_heads, b);
    attn_job at = {t, n, b->window, t->qn, t->kn, s->v, NULL, t->go, t->gq, t->gkq, t->gvq};
    an_pool_run(t->pool, t->heads, attn_head_back, &at);
    fold(t, n, t->gkq, t->gk);
    fold(t, n, t->gvq, t->gv);
    norm_back(t, n, s->q, b->q_norm, t->gq, t->gq, t->hd, t->heads, b, 0);
    norm_back(t, n, s->k, b->k_norm, t->gk, t->gk, t->hd, t->kv_heads, b, 0);
    norm(t, n, s->x, b->attn_norm, t->n1, t->d, 1, NULL);
    if (further) zero(t->dn, n, t->d);
    float *gx = further ? t->dn : NULL;
    if (layer_back(t, l, Q, t->n1, t->d, n, t->gq, gx) != 0 || layer_back(t, l, K, t->n1, t->d, n, t->gk, gx) != 0 ||
        layer_back(t, l, V, t->n1, t->d, n, t->gv, gx) != 0)
        return -1;
    if (further) norm_back(t, n, s->x, b->attn_norm, t->dn, t->dx, t->d, 1, NULL, 1);
    return 0;
}

/* ---------- from tokens to a loss, and back ----------------------------- */

typedef struct {
    an_train *t;
    const int32_t *tokens;
} embed_job;

static void embed_rows(void *arg, int from, int to)
{
    const embed_job *j = (const embed_job *)arg;
    const an_train *t = j->t;
    for (int i = from; i < to; i++) {
        float *x = t->x + (size_t)i * t->d;
        if (j->tokens[i] >= t->vocab) { /* a row that was given: taken as it is, as llama.cpp takes one */
            memcpy(x, t->rows + (size_t)(j->tokens[i] - t->vocab) * t->d, (size_t)t->d * sizeof(float));
            continue;
        }
        an_tk_row(&t->embd, j->tokens[i], 0, t->d, x);
        if (t->embd_scale != 1.0f)
            for (int c = 0; c < t->d; c++) x[c] *= t->embd_scale;
    }
}

/* per_block floats at `at`, shared out. */
static kept kept_in(const an_train *t, float *at)
{
    kept s;
    size_t n = (size_t)t->piece;
    s.x = at, at += n * t->d;
    s.q = at, at += n * t->dq;
    s.k = at, at += n * t->dk;
    s.v = at, at += n * t->dk;
    s.o = at, at += n * t->dq;
    s.x2 = at, at += n * t->d;
    s.g = at, at += n * t->ff;
    s.u = at, at += n * t->ff;
    s.a1 = t->fam->after ? at : NULL, at += n * t->d;
    s.a2 = t->fam->after ? at : NULL;
    return s;
}

static kept kept_of(const an_train *t, int l) { return kept_in(t, t->store + (size_t)(l - t->first) * t->per_block); }

static int through_blocks(an_train *t, const int32_t *tokens, int n, int keep)
{
    embed_job e = {t, tokens};
    if (n < 1 || n > t->piece) {
        snprintf(t->why, sizeof(t->why), "%d tokens, where 1 to %d can be taken", n, t->piece);
        return -1;
    }
    for (int i = 0; i < n; i++)
        if (tokens[i] < 0 || tokens[i] - t->vocab >= t->n_rows) {
            snprintf(t->why, sizeof(t->why), "token %d is not one the model knows", (int)tokens[i]);
            return -1;
        }
    spans(t, n, embed_rows, &e);
    for (int l = 0; l < t->layers; l++) {
        kept s = keep && l >= t->first ? kept_of(t, l) : t->loose;
        if (block_forward(t, l, n, &s) != 0) return -1;
    }
    norm(t, n, t->x, t->out_norm, t->hfin, t->d, 1, NULL);
    return 0;
}

/* Scores for every token the model knows, at `count` places. */
static int scores_at(an_train *t, const int *place, int count)
{
    for (int i = 0; i < count; i++) memcpy(t->hsel + (size_t)i * t->d, t->hfin + (size_t)place[i] * t->d, (size_t)t->d * sizeof(float));
    an_tk_pack_t_all(t->pool, t->hsel, t->d, t->d, count, t->hp);
    return an_tk_mul(t->pool, &t->head, t->hp, count, t->scores, t->vocab, 0) != 0 ? oom(t) : 0;
}

typedef struct {
    an_train *t;
    const int32_t *tokens;
    const int *place;
    double loss[HEAD_AT_ONCE];
    float each; /* 0: the loss only */
} loss_job;

static void loss_row(void *arg, int i, int worker)
{
    loss_job *j = (loss_job *)arg;
    float *s = j->t->scores + (size_t)i * j->t->vocab, top = s[0];
    int want = j->tokens[j->place[i] + 1], n = j->t->vocab;
    (void)worker;
    for (int v = 1; v < n; v++)
        if (s[v] > top) top = s[v];
    double right = s[want], sum = an_tk_exps(s, n, top);
    j->loss[i] = log(sum) + top - right;
    if (j->each == 0) return;
    float k = (float)(j->each / sum);
    for (int v = 0; v < n; v++) s[v] *= k;
    s[want] -= j->each;
}

/* Whether the model is to get what stands at place i right. A row that was
 * given is never that: the model has a score for every token and none for a row. */
static int to_learn(const an_train *t, const int32_t *tokens, const int8_t *learn, int i)
{
    return (!learn || learn[i]) && tokens[i] < t->vocab;
}

static int run(an_train *t, const int32_t *tokens, const int8_t *learn, int n, int slope, double *loss)
{
    int place[HEAD_AT_ONCE], counted = 0;
    double total = 0;
    if (through_blocks(t, tokens, n, slope) != 0) return -1;
    for (int i = 0; i + 1 < n; i++) counted += to_learn(t, tokens, learn, i + 1);
    if (!counted) {
        an_strlcpy(t->why, "none of the tokens is one to learn", sizeof(t->why));
        return -1;
    }
    if (slope) zero(t->gh, n, t->d);
    for (int i = 0; i + 1 < n;) {
        loss_job j;
        int count = 0;
        for (; i + 1 < n && count < HEAD_AT_ONCE; i++)
            if (to_learn(t, tokens, learn, i + 1)) place[count++] = i;
        if (!count) break;
        if (scores_at(t, place, count) != 0) return -1;
        j.t = t, j.tokens = tokens, j.place = place, j.each = slope ? 1.0f / (float)counted : 0;
        an_pool_run(t->pool, count, loss_row, &j);
        for (int c = 0; c < count; c++) total += j.loss[c];
        if (!slope) continue;
        zero(t->dsel, count, t->d);
        if (an_tk_mul_back(t->pool, &t->head, t->scores, t->vocab, count, t->dsel, t->d) != 0) return oom(t);
        for (int c = 0; c < count; c++) memcpy(t->gh + (size_t)place[c] * t->d, t->dsel + (size_t)c * t->d, (size_t)t->d * sizeof(float));
    }
    *loss = total / counted;
    if (!(*loss == *loss) || *loss > 1e30) {
        an_strlcpy(t->why, "the numbers ran away; a lower --rate may help", sizeof(t->why));
        return -1;
    }
    if (!slope) return 0;
    memset(t->grad, 0, t->n_p * sizeof(float));
    norm_back(t, n, t->x, t->out_norm, t->gh, t->dx, t->d, 1, NULL, 0);
    for (int l = t->layers - 1; l >= t->first; l--) {
        kept s = kept_of(t, l);
        if (block_backward(t, l, n, &s, l > t->first) != 0) return -1;
    }
    return 0;
}

/* ---------- what the trainer is asked ----------------------------------- */

static int train_loss(void *user, const int32_t *tokens, const int8_t *learn, int n, double *out)
{
    an_train *t = (an_train *)user;
    t->why[0] = '\0';
    if (n < 2) {
        an_strlcpy(t->why, "a loss needs two tokens at least", sizeof(t->why));
        return -1;
    }
    return run(t, tokens, learn, n, 0, out);
}

/* Adam: each number moves against its slope, by a step that is evened out
 * over the steps before. */
static int train_step(void *user, const int32_t *tokens, const int8_t *learn, double rate, double *loss)
{
    an_train *t = (an_train *)user;
    const float b1 = 0.9f, b2 = 0.999f;
    t->why[0] = '\0';
    if (run(t, tokens, learn, t->piece, 1, loss) != 0) return -1;
    t->steps++;
    double c1 = 1.0 - pow(b1, (double)t->steps), c2 = 1.0 - pow(b2, (double)t->steps);
    float step = (float)(rate / c1), even = (float)(1.0 / sqrt(c2));
    unsigned was = an_tk_calm(); /* the square of a small slope is a number too small to count */
    for (size_t i = 0; i < t->n_p; i++) {
        float g = t->grad[i];
        t->m1[i] = b1 * t->m1[i] + (1 - b1) * g;
        t->m2[i] = b2 * t->m2[i] + (1 - b2) * g * g;
        t->p[i] -= step * t->m1[i] / (sqrtf(t->m2[i]) * even + 1e-8f);
    }
    an_tk_calm_end(was);
    return 0;
}

static int train_save(void *user)
{
    an_train *t = (an_train *)user;
    int count = (t->layers - t->first) * KINDS * 2, at = 0, bad = 0;
    an_gguf_out *list = (an_gguf_out *)calloc((size_t)count, sizeof(*list));
    char *names = (char *)malloc((size_t)count * 64), err[300] = "";
    float *turned = (float *)malloc((t->n_p + 1) * sizeof(float)), *next = turned;
    t->why[0] = '\0';
    if (!t->out[0]) an_strlcpy(t->why, "no file was named to keep it in", sizeof(t->why));
    if (!t->out[0] || !list || !names || !turned) {
        free(list), free(names), free(turned);
        return t->out[0] ? oom(t) : -1;
    }
    for (int l = t->first; l < t->layers; l++)
        for (int kind = 0; kind < KINDS; kind++) {
            const block *b = &t->blocks[l];
            int in = b->w[kind].in, out = b->w[kind].out;
            /* A as it is; B is kept here as [rank][out], and the file has it as [out][rank] */
            const float *bt = t->p + b->b[kind];
            for (int j = 0; j < out; j++)
                for (int r = 0; r < t->rank; r++) next[(size_t)j * t->rank + r] = bt[(size_t)r * out + j];
            for (int half = 0; half < 2; half++, at++) {
                char *name = names + (size_t)at * 64;
                snprintf(name, 64, "blk.%d.%s.weight.lora_%c", l, KIND_NAME[kind], half ? 'b' : 'a');
                list[at].name = name;
                list[at].dim[0] = half ? (uint64_t)t->rank : (uint64_t)in;
                list[at].dim[1] = half ? (uint64_t)out : (uint64_t)t->rank;
                list[at].data = half ? next : t->p + b->a[kind];
            }
            next += (size_t)out * t->rank;
        }
    /* llama.cpp scales an adapter by alpha / rank */
    bad = an_gguf_write_adapter(t->part, t->arch, t->scale * (float)t->rank, list, count, err, sizeof(err));
    if (bad) {
        an_strlcpy(t->why, err, sizeof(t->why));
        an_remove(t->part); /* half a file: it would hold the space and be in the next run's way */
    } else if (an_replace(t->part, t->out) != 0) {
        snprintf(t->why, sizeof(t->why), "it is in %.250s, which could not be renamed", t->part);
        bad = -1;
    }
    free(list), free(names), free(turned);
    return bad ? -1 : 0;
}

static const char *train_why(void *user)
{
    const an_train *t = (const an_train *)user;
    return t->why; /* "" when there is nothing to add, as tune.h has it */
}

int an_train_vocab(const an_train *t) { return t->vocab; }
int an_train_width(const an_train *t) { return t->d; }

void an_train_rows(an_train *t, const float *rows, int n)
{
    t->rows = n > 0 ? rows : NULL;
    t->n_rows = t->rows ? n : 0;
}

int an_train_scores(an_train *t, const int32_t *tokens, int n, int from, int count, float *out)
{
    int place[HEAD_AT_ONCE];
    if (from < 0 || count < 1 || from > n - count || through_blocks(t, tokens, n, 0) != 0) return -1;
    for (int done = 0; done < count;) {
        int now = imin(HEAD_AT_ONCE, count - done);
        for (int i = 0; i < now; i++) place[i] = from + done + i;
        if (scores_at(t, place, now) != 0) return -1;
        memcpy(out + (size_t)done * t->vocab, t->scores, (size_t)now * t->vocab * sizeof(float));
        done += now;
    }
    return 0;
}

float *an_train_numbers(an_train *t, size_t *n)
{
    *n = t->n_p;
    return t->p;
}

const float *an_train_slope(an_train *t, const int32_t *tokens, const int8_t *learn, int n, double *loss)
{
    return run(t, tokens, learn, n, 1, loss) == 0 ? t->grad : NULL;
}

/* ---------- opening ----------------------------------------------------- */

typedef struct {
    an_train *t;
    char *err;
    size_t errlen;
    int bad;
    unsigned char *used; /* for each part of the file, whether the engine computes with it */
} opening;

static void refuse(opening *o, const char *fmt, ...)
{
    va_list ap;
    if (o->bad) return; /* the first reason is the one to tell */
    o->bad = 1;
    if (!o->err || !o->errlen) return;
    va_start(ap, fmt);
    vsnprintf(o->err, o->errlen, fmt, ap);
    va_end(ap);
}

static const char *key_of(const opening *o, const char *what, char *key, size_t max)
{
    snprintf(key, max, "%s.%s", o->t->arch, what);
    return key;
}

/* A note of the model's kind that is a number from low to high: one that
 * must be there when dflt is below 0, or else dflt when it is not. */
/* What takes the place of a number that was refused, so that nothing is
 * worked out from it on the way out: the usual value, or the lowest allowed. */
static double harmless(double dflt, double low, double high) { return dflt >= low && dflt <= high ? dflt : low; }

static double measure(opening *o, const char *what, double dflt, double low, double high)
{
    char key[128];
    double v = dflt;
    key_of(o, what, key, sizeof(key));
    if (an_gguf_number(o->t->file, key, &v) != 0 && (dflt < 0 || an_gguf_has(o->t->file, key)))
        refuse(o, "the model does not say its %s as a number, which is how this engine reads it", key);
    else if (!(v >= low && v <= high)) refuse(o, "the model's %s is %g, which this engine cannot work with", key, v);
    else return v;
    return harmless(dflt, low, high);
}

/* The same for a count: a whole number. */
static double number(opening *o, const char *what, double dflt, double low, double high)
{
    double v = measure(o, what, dflt, low, high);
    if (v == floor(v)) return v;
    refuse(o, "the model's %s.%s is %g, which is no whole number", o->t->arch, what, v);
    return harmless(dflt, low, high);
}

/* The notes about attention and about the places of tokens say how the model
 * is built. One of them that this engine does not read may say it is built
 * another way, so it is a reason not to train, as a part nobody asked for is. */
static void no_other_notes(opening *o)
{
    static const char *const READ[] = {"attention.head_count",    "attention.head_count_kv",  "attention.layer_norm_rms_epsilon",
                                       "attention.key_length",    "attention.value_length",   "attention.causal",
                                       "attention.sliding_window", "attention.sliding_window_pattern", "rope.dimension_count",
                                       "rope.scaling.type",       "rope.scaling.factor",      "rope.scale_linear",
                                       "rope.freq_base",          "rope.freq_base_swa"};
    char name[200];
    size_t arch = strlen(o->t->arch);
    for (uint64_t i = 0; !o->bad && an_gguf_note_name(o->t->file, i, name, sizeof(name)) <= 0; i++) {
        const char *rest = name + arch + 1;
        int known = 0;
        if (strncmp(name, o->t->arch, arch) != 0 || name[arch] != '.') continue;
        if (strncmp(rest, "attention.", 10) != 0 && strncmp(rest, "rope.", 5) != 0) continue;
        for (size_t k = 0; k < sizeof(READ) / sizeof(READ[0]); k++) known |= strcmp(rest, READ[k]) == 0;
        if (!known) refuse(o, "the model has a note, %s, that this engine does not know and would pass over", name);
    }
}

/* A part of the model by its name. Whatever is asked for here counts as
 * used; a part nobody asked for is a reason not to train. */
static const an_gguf_tensor *part(opening *o, const char *name)
{
    const an_gguf_tensor *g = an_gguf_find(o->t->file, name);
    if (g && o->used) o->used[g - an_gguf_at(o->t->file, 0)] = 1;
    return g;
}

static an_tk_weight matrix(opening *o, const char *name, int in, int out)
{
    an_tk_weight w = {NULL, 0, in, out};
    const an_gguf_tensor *g = part(o, name);
    if (!g) refuse(o, "the model has no %s", name);
    else if (g->n_dims != 2 || g->dim[0] != (uint64_t)in || g->dim[1] != (uint64_t)out)
        refuse(o, "the model's %s is not %d by %d", name, in, out);
    else if (!g->data) refuse(o, "the model's %s is stored in a way (kind %u) that this engine cannot compute with; it can with " AN_GGUF_KINDS, name, (unsigned)g->type);
    else w.data = g->data, w.type = g->type;
    return w;
}

/* A row of numbers that is kept unpacked: the weights of a norm, or what is
 * added to a matrix's result. */
static float *row_of(opening *o, const char *name, int n)
{
    an_tk_weight w = {NULL, 0, n, 1};
    const an_gguf_tensor *g = part(o, name);
    float *out = (float *)malloc((size_t)n * sizeof(float));
    if (!out) refuse(o, "out of memory");
    else if (!g || g->n_dims != 1 || g->dim[0] != (uint64_t)n || !g->data || (g->type != AN_GGUF_F32 && g->type != AN_GGUF_F16))
        refuse(o, "the model has no %s of %d numbers that this engine can read", name, n);
    else {
        w.data = g->data, w.type = g->type;
        an_tk_row(&w, 0, 0, n, out);
    }
    return out;
}

static float *row_if_there(opening *o, const char *name, int n) { return an_gguf_find(o->t->file, name) ? row_of(o, name, n) : NULL; }

/* Numbers from a bell curve, the same for the same seed on every system. */
static float bell(uint64_t *state)
{
    double u[2];
    for (int i = 0; i < 2; i++) {
        uint64_t z = (*state += 0x9e3779b97f4a7c15ull);
        z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ull;
        z = (z ^ (z >> 27)) * 0x94d049bb133111ebull;
        u[i] = ((double)((z ^ (z >> 31)) >> 11) + 0.5) / 9007199254740992.0;
    }
    return (float)(sqrt(-2.0 * log(u[0])) * cos(6.283185307179586 * u[1]));
}

static float *floats(opening *o, size_t n)
{
    float *p = n <= SIZE_MAX / sizeof(float) ? (float *)calloc(n ? n : 1, sizeof(float)) : NULL;
    if (!p) refuse(o, "not enough memory to train this model with pieces of %d tokens", o->t->piece);
    return p;
}

an_train *an_train_open(const an_train_opts *opts, an_trainer *trainer, char *err, size_t errlen)
{
    an_train *t = (an_train *)calloc(1, sizeof(*t));
    opening o = {t, err, errlen, 0, NULL};
    char text[64], name[96];
    if (!t || !opts || !opts->gguf || !trainer) {
        fail(err, errlen, t ? "a model file is needed" : "out of memory");
        free(t);
        return NULL;
    }
    if (opts->rank < 1 || opts->rank > 256 || opts->blocks < 0 || opts->piece < 0 || opts->piece == 1 || opts->threads < 0) {
        fail(err, errlen, "fine-tuning needs a rank from 1 to 256, and pieces of 2 tokens or more");
        free(t);
        return NULL;
    }
    if (opts->out && (an_strlcpy(t->out, opts->out, sizeof(t->out)) != 0 || !opts->out[0])) {
        fail(err, errlen, "the name of the adapter file is empty or too long");
        free(t);
        return NULL;
    }
    snprintf(t->part, sizeof(t->part), "%s.part", t->out);
    t->file = an_gguf_open(opts->gguf, err, errlen);
    if (!t->file) {
        free(t);
        return NULL;
    }
    if (an_gguf_text(t->file, "general.architecture", t->arch, sizeof(t->arch)) != 0) refuse(&o, "the model does not say what kind it is");
    for (size_t i = 0; !o.bad && !t->fam && i < sizeof(FAMILIES) / sizeof(FAMILIES[0]); i++)
        if (strcmp(t->arch, FAMILIES[i].name) == 0) t->fam = &FAMILIES[i];
    if (!o.bad && !t->fam) refuse(&o, "the model is of the kind \"%s\"; this engine can train " FAMILY_NAMES, t->arch);
    o.used = (unsigned char *)calloc((size_t)an_gguf_count(t->file) + 1, 1);
    if (!o.used) refuse(&o, "out of memory");
    if (!o.bad) {
        t->layers = (int)number(&o, "block_count", -1, 1, 512);
        t->d = (int)number(&o, "embedding_length", -1, 2, 65536);
        t->ff = (int)number(&o, "feed_forward_length", -1, 2, 262144);
        t->heads = (int)number(&o, "attention.head_count", -1, 1, 1024);
        t->kv_heads = (int)number(&o, "attention.head_count_kv", t->heads, 1, 1024);
        t->eps = (float)measure(&o, "attention.layer_norm_rms_epsilon", -1, 0, 0.1);
    }
    int window = 0, pattern = 6;
    if (!o.bad) {
        const family *fam = t->fam;
        double factor = 1;
        t->hd = (int)number(&o, "attention.key_length", t->d / t->heads, 2, 65536);
        int longest = (int)number(&o, "context_length", 1 << 30, 2, 1 << 30);
        t->piece = opts->piece ? opts->piece : 256;
        if ((int)number(&o, "attention.value_length", t->hd, 2, 65536) != t->hd || t->hd % 2 || t->heads % t->kv_heads ||
            number(&o, "attention.causal", 1, 0, 1) != 1 || number(&o, "expert_count", 0, 0, 1 << 20) != 0)
            refuse(&o, "the model's attention is built in a way this engine does not know");
        /* the places of tokens: every pair of a head turned, at the speed the base gives, and no other scheme on top */
        if ((int)number(&o, "rope.dimension_count", t->hd, 0, 65536) != t->hd ||
            (an_gguf_text(t->file, key_of(&o, "rope.scaling.type", name, sizeof(name)), text, sizeof(text)) == 0 && strcmp(text, "none") != 0 &&
             strcmp(text, "linear") != 0) ||
            (an_gguf_number(t->file, key_of(&o, "rope.scaling.factor", name, sizeof(name)), &factor) == 0 && factor != 0 && factor != 1) ||
            (an_gguf_number(t->file, key_of(&o, "rope.scale_linear", name, sizeof(name)), &factor) == 0 && factor != 0 && factor != 1))
            refuse(&o, "the model marks the places of tokens in a way this engine does not know");
        window = (int)number(&o, "attention.sliding_window", 0, 0, 1 << 30);
        if (window > 0 && !fam->windows) refuse(&o, "the model looks back only %d tokens in some blocks, which this engine does not do for the kind \"%s\"", window, t->arch);
        if (window > 0) pattern = (int)number(&o, "attention.sliding_window_pattern", 6, 0, 512);
        if (measure(&o, "final_logit_softcapping", 0, 0, 1e9) != 0) refuse(&o, "the model caps its scores at the end, which this engine does not do");
        if (t->piece > longest) refuse(&o, "the model cannot take pieces of %d tokens: %d is its most", t->piece, longest);
        t->dq = t->heads * t->hd;
        t->dk = t->kv_heads * t->hd;
        t->rank = opts->rank;
        t->scale = 2.0f; /* alpha of twice the rank, as the library this replaces had it */
        t->first = opts->blocks > 0 && opts->blocks < t->layers ? t->layers - opts->blocks : 0;
        /* as llama.cpp has them: one size of the largest of the kind is scaled by another rule */
        t->looks_scale = 1.0f / sqrtf((float)(fam->windows && t->layers == 62 ? t->d / t->heads : t->hd));
        t->embd_scale = fam->scaled ? sqrtf((float)t->d) : 1.0f;
    }
    /* the turns, for every place a token can have */
    for (int which = 0; !o.bad && which < (window > 0 ? 2 : 1); which++) {
        int half = t->hd / 2;
        double base = measure(&o, which ? "rope.freq_base_swa" : "rope.freq_base", 10000, 1, 1e9);
        float *slower = !which && t->fam->factors ? row_if_there(&o, "rope_freqs.weight", half) : NULL;
        t->cosv[which] = floats(&o, (size_t)t->piece * half);
        t->sinv[which] = floats(&o, (size_t)t->piece * half);
        /* one multiplication after another, in float, as llama.cpp does it */
        float by = powf((float)base, -2.0f / (float)t->hd);
        for (int pos = 0; !o.bad && pos < t->piece; pos++) {
            float theta = (float)pos;
            for (int i = 0; i < half; i++, theta *= by) {
                float angle = slower ? theta / slower[i] : theta;
                t->cosv[which][(size_t)pos * half + i] = cosf(angle);
                t->sinv[which][(size_t)pos * half + i] = sinf(angle);
            }
        }
        free(slower);
    }
    /* the matrices */
    if (!o.bad) {
        const an_gguf_tensor *words = an_gguf_find(t->file, "token_embd.weight");
        if (!words || words->n_dims != 2 || words->dim[1] < 2 || words->dim[1] > (1u << 24)) refuse(&o, "the model has no table of tokens");
        else {
            t->vocab = (int)words->dim[1];
            t->embd = matrix(&o, "token_embd.weight", t->d, t->vocab);
            t->head = an_gguf_find(t->file, "output.weight") ? matrix(&o, "output.weight", t->d, t->vocab) : t->embd;
            t->out_norm = row_of(&o, "output_norm.weight", t->d);
        }
        t->blocks = (block *)calloc((size_t)t->layers, sizeof(block));
        if (!t->blocks) refuse(&o, "out of memory");
    }
    for (int l = 0; !o.bad && l < t->layers; l++) {
        block *b = &t->blocks[l];
        const family *fam = t->fam;
        const int in[KINDS] = {t->d, t->d, t->d, t->dq, t->d, t->d, t->ff};
        const int out[KINDS] = {t->dq, t->dk, t->dk, t->d, t->ff, t->ff, t->d};
        for (int kind = 0; kind < KINDS; kind++) {
            snprintf(name, sizeof(name), "blk.%d.%s.weight", l, KIND_NAME[kind]);
            b->w[kind] = matrix(&o, name, in[kind], out[kind]);
            if (kind <= V) {
                snprintf(name, sizeof(name), "blk.%d.%s.bias", l, KIND_NAME[kind]);
                b->bias[kind] = row_if_there(&o, name, out[kind]);
            }
            if (l < t->first) continue;
            b->a[kind] = t->n_p;
            b->b[kind] = t->n_p + (size_t)t->rank * in[kind];
            t->n_p += (size_t)t->rank * ((size_t)in[kind] + out[kind]);
        }
        static const char *const norms[6] = {"attn_norm", "ffn_norm", "attn_q_norm", "attn_k_norm", "post_attention_norm", "post_ffw_norm"};
        float **into[6] = {&b->attn_norm, &b->ffn_norm, &b->q_norm, &b->k_norm, &b->after_attn, &b->after_ffn};
        for (int i = 0; i < 6; i++) {
            if ((i == 2 || i == 3) && !fam->qk_norm) continue;
            if (i >= 4 && !fam->after) continue;
            snprintf(name, sizeof(name), "blk.%d.%s.weight", l, norms[i]);
            *into[i] = row_of(&o, name, i == 2 || i == 3 ? t->hd : t->d);
        }
        /* with windows, all blocks have one but the last of every `pattern`; those count places by a base of their own */
        int narrow = window > 0 && (pattern == 0 || l % pattern < pattern - 1);
        b->window = narrow ? window : 0;
        if (!fam->rest || (l + 1) % fam->rest != 0) b->cosv = t->cosv[narrow], b->sinv = t->sinv[narrow];
    }
    for (int i = 0; !o.bad && i < an_gguf_count(t->file); i++)
        if (!o.used[i]) refuse(&o, "the model has a part, %s, that this engine does not know and would leave out", an_gguf_at(t->file, i)->name);
    if (!o.bad) no_other_notes(&o);
    free(o.used);
    /* memory */
    if (!o.bad) {
        size_t n = (size_t)t->piece, d = (size_t)t->d, dq = (size_t)t->dq, dk = (size_t)t->dk, ff = (size_t)t->ff;
        size_t widest = d > dq ? d : dq;
        widest = widest > ff ? widest : ff;
        int threads = opts->threads > 0 ? opts->threads : (an_online_cores() + 1) / 2;
        t->per_block = n * (2 * d + 2 * dq + 2 * dk + 2 * ff + (t->fam->after ? 2 * d : 0));
        t->pool = an_pool_new(threads);
        if (!t->pool) refuse(&o, "cannot start %d threads", threads);
        t->p = floats(&o, t->n_p), t->grad = floats(&o, t->n_p), t->m1 = floats(&o, t->n_p), t->m2 = floats(&o, t->n_p);
        t->store = floats(&o, (size_t)(t->layers - t->first) * t->per_block);
        t->loose_mem = floats(&o, t->per_block);
        if (t->loose_mem) t->loose = kept_in(t, t->loose_mem), t->loose.x = NULL; /* what came in is not kept */
        t->x = floats(&o, n * d), t->n1 = floats(&o, n * d), t->a = floats(&o, n * d), t->dn = floats(&o, n * d);
        t->dx = floats(&o, n * d), t->hfin = floats(&o, n * d), t->gh = floats(&o, n * d);
        t->qn = floats(&o, n * dq), t->go = floats(&o, n * dq), t->gq = floats(&o, n * dq), t->gkq = floats(&o, n * dq), t->gvq = floats(&o, n * dq);
        t->kn = floats(&o, n * dk), t->gk = floats(&o, n * dk), t->gv = floats(&o, n * dk);
        t->act = floats(&o, n * ff), t->gact = floats(&o, n * ff), t->gg = floats(&o, n * ff), t->gu = floats(&o, n * ff);
        t->xp = floats(&o, an_tk_strips((int)widest, t->piece));
        t->ht = floats(&o, (size_t)t->rank * n), t->dht = floats(&o, (size_t)t->rank * n);
        t->hsel = floats(&o, HEAD_AT_ONCE * d), t->dsel = floats(&o, HEAD_AT_ONCE * d);
        t->hp = floats(&o, an_tk_strips(t->d, HEAD_AT_ONCE)), t->scores = floats(&o, (size_t)HEAD_AT_ONCE * t->vocab);
        size_t strips = an_tk_strips(t->hd, t->piece), other = an_tk_strips(t->piece, t->hd);
        strips = strips > other ? strips : other;
        if (t->pool && (an_pool_reserve(t->pool, 2, n * n * sizeof(float)) != 0 || an_pool_reserve(t->pool, 3, n * n * sizeof(float)) != 0 ||
                        an_pool_reserve(t->pool, 4, n * n * sizeof(float)) != 0 || an_pool_reserve(t->pool, 5, strips * sizeof(float)) != 0))
            refuse(&o, "not enough memory to train this model with pieces of %d tokens", t->piece);
    }
    if (o.bad) {
        an_train_close(t);
        return NULL;
    }
    /* every adapter starts as no change at all: A by chance, B nothing */
    uint64_t state = 0x6d656469ull + opts->seed;
    for (int l = t->first; l < t->layers; l++)
        for (int kind = 0; kind < KINDS; kind++) {
            float *a = t->p + t->blocks[l].a[kind];
            for (size_t i = 0; i < (size_t)t->rank * t->blocks[l].w[kind].in; i++) a[i] = SPREAD * bell(&state);
        }
    trainer->piece = t->piece;
    trainer->loss = train_loss;
    trainer->step = train_step;
    trainer->save = train_save;
    trainer->why = train_why;
    return t;
}

void an_train_close(an_train *t)
{
    if (!t) return;
    for (int l = 0; t->blocks && l < t->layers; l++) {
        block *b = &t->blocks[l];
        float *rows[] = {b->attn_norm, b->q_norm, b->k_norm, b->ffn_norm, b->after_attn, b->after_ffn, b->bias[0], b->bias[1], b->bias[2]};
        for (size_t i = 0; i < sizeof(rows) / sizeof(rows[0]); i++) free(rows[i]);
    }
    float *all[] = {t->out_norm, t->cosv[0], t->sinv[0], t->cosv[1], t->sinv[1], t->p,  t->grad, t->m1,  t->m2,   t->store, t->loose_mem, t->x,
                    t->n1,       t->a,       t->dn,      t->dx,      t->hfin,    t->gh, t->qn,   t->go,  t->gq,   t->gkq,   t->gvq,       t->kn,
                    t->gk,       t->gv,      t->act,     t->gact,    t->gg,      t->gu, t->xp,   t->ht,  t->dht,  t->hsel,  t->hp,        t->scores,
                    t->dsel};
    for (size_t i = 0; i < sizeof(all) / sizeof(all[0]); i++) free(all[i]);
    free(t->blocks);
    an_pool_free(t->pool);
    an_gguf_close(t->file);
    free(t);
}
