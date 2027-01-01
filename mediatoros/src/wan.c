#include "wan.h"

#include "files.h"
#include "gguf.h"
#include "mediatoros/caps.h"
#include "mediatoros/json.h"
#include "safetensors.h"
#include "tkernel.h"

#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* The ten matrices of a block, each of which gets an adapter: attention
 * among the places, attention towards the text, and the middle part. */
enum { SQ, SK, SV, SO, CQ, CK, CV, CO, UP, DOWN, KINDS };
static const char *const KIND_NAME[KINDS] = {"self_attn.q",  "self_attn.k",  "self_attn.v",  "self_attn.o", "cross_attn.q",
                                             "cross_attn.k", "cross_attn.v", "cross_attn.o", "ffn.0",       "ffn.2"};

#define SPREAD 0.02f            /* of an adapter's first numbers */
#define SPAN 8                  /* places a thread takes at a time for the small steps */
#define EPS 1e-6                /* under every root, as the model has it */
#define HEAD_WIDTH 128          /* numbers to a head, in every Wan */
#define TEXT_ROWS 512           /* rows of text, in every Wan */
#define MOST_ALONG 1024         /* places in one direction that the model's marks reach */
#define STRIP_NUMBERS (1 << 17) /* looks that one thread holds at a time */
#define MOST_PLACES (1 << 20)

typedef struct {
    an_tk_weight w[KINDS];
    float *bias[KINDS];
    float *mod;                                 /* [6][d]: shift, scale and gate for attention, and for the middle */
    float *q_norm, *k_norm, *cq_norm, *ck_norm; /* [d] */
    float *n3_w, *n3_b;                         /* [d]; NULL in a model that does not even out before the text */
    size_t a[KINDS], b[KINDS];                  /* where its adapters start among the numbers that learn */
} block;

/* What is kept of a block's way forwards, to find the way back. */
typedef struct {
    float *q, *k, *v, *o, *x1, *cq, *co, *x2; /* [cap][d] */
    float *u;                                 /* [cap][ff] */
    float *ck, *cv;                           /* [text_n][d] */
} kept;

struct an_wan {
    an_st *file;
    an_pool *pool;
    block *blocks;
    an_tk_weight patch, text0, text2, time0, time2, timep, head;
    float *patch_b, *text0_b, *text2_b, *time0_b, *time2_b, *timep_b, *head_b, *head_mod;
    int d, hd, heads, ff, layers, chans, per, text_d, text_n, freq, rank, first;
    int cap, most; /* places it was opened for; and that or the rows of text, whichever is more */
    int remake;
    float scale;

    float *p, *grad, *m1, *m2; /* the numbers that learn, their slope, and what the optimizer remembers */
    size_t n_p;
    long steps;
    int went_on;

    float *ins;   /* what came into each block that learns: [layers - first][cap][d] */
    float *store; /* a `kept` for each of them, unless they are made again on the way back */
    size_t per_block;
    kept loose; /* and one for all others */
    float *loose_mem;

    int n, f, gh, gw;                   /* the clip at hand: its places, and how they lie */
    float *x, *n1, *a, *dn, *dx;        /* [cap][d] */
    float *qn, *kn, *go, *gq, *gk, *gv; /* [most][d] */
    float *act, *gact, *gu;             /* [cap][ff] */
    float *ctx_in;                      /* [text_n][text_d] */
    float *ctx_mid, *ctx;               /* [text_n][d] */
    float *ctxp, *xp;                   /* the text, and any of the others, in strips */
    float *tok, *ans, *gans;            /* [cap][per] */
    float *cosv, *sinv;                 /* [cap][hd / 2] */
    int mf, mh, mw;                     /* the clip they were made for */
    float *ht, *dht;                    /* [rank][most] */
    float *e, *e0, *emod, *hrow;        /* what the time makes: [d], [6][d]; of the block at hand [6][d]; of the end [2][d] */
    float *row;
    double *dbl;
    char out[1024], part[1040], why[300];
    char opt[1040], opt_part[1056]; /* what the optimizer remembers, beside the adapter */
};

static int imin(int a, int b) { return a < b ? a : b; }
static int imax(int a, int b) { return a > b ? a : b; }

static int oom(an_wan *w)
{
    an_strlcpy(w->why, "out of memory", sizeof(w->why));
    return -1;
}

static int wrong(an_wan *w, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(w->why, sizeof(w->why), fmt, ap);
    va_end(ap);
    return -1;
}

/* ---------- a few places at a time, on all threads ---------------------- */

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

static void spans(an_wan *w, int n, void (*fn)(void *arg, int from, int to), void *arg)
{
    span_job j = {fn, arg, n};
    an_pool_run(w->pool, (n + SPAN - 1) / SPAN, span_item, &j);
}

static void zero(float *x, int n, int width) { memset(x, 0, (size_t)n * (size_t)width * sizeof(float)); }

static void pack(an_wan *w, const float *x, int width, int n) { an_tk_pack_t_all(w->pool, x, width, width, n, w->xp); }

/* ---------- evening out ------------------------------------------------- */

typedef struct {
    int d;
    const float *x, *mul, *add; /* mul and add: one row for all places, or NULL */
    float *y;
    const float *dy;
    float *out;
} even_job;

/* One over how far a place's numbers spread around their mean, and the mean.
 * Forwards and backwards ask here, so that they cannot differ. */
static float spread_of(const float *x, int d, float *mean_of)
{
    double mean = 0, var = 0;
    for (int c = 0; c < d; c++) mean += x[c];
    mean /= d;
    for (int c = 0; c < d; c++) var += (x[c] - mean) * (x[c] - mean);
    *mean_of = (float)mean;
    return (float)(1.0 / sqrt(var / d + EPS));
}

/* A place's numbers minus their mean, over how far they spread; then times
 * mul and plus add. */
static void even_rows(void *arg, int from, int to)
{
    const even_job *j = (const even_job *)arg;
    int d = j->d;
    for (int i = from; i < to; i++) {
        const float *x = j->x + (size_t)i * d;
        float *y = j->y + (size_t)i * d;
        float m, r = spread_of(x, d, &m);
        for (int c = 0; c < d; c++) y[c] = (x[c] - m) * r;
        if (j->mul)
            for (int c = 0; c < d; c++) y[c] *= j->mul[c];
        if (j->add)
            for (int c = 0; c < d; c++) y[c] += j->add[c];
    }
}

/* The same backwards: dy is what is wanted of y, and what that asks of x is
 * added to out. */
static void even_rows_back(void *arg, int from, int to)
{
    const even_job *j = (const even_job *)arg;
    int d = j->d;
    for (int i = from; i < to; i++) {
        const float *x = j->x + (size_t)i * d, *dy = j->dy + (size_t)i * d;
        float *out = j->out + (size_t)i * d;
        double sum = 0, pull = 0;
        float m, r = spread_of(x, d, &m);
        for (int c = 0; c < d; c++) {
            float z = (x[c] - m) * r, dz = j->mul ? dy[c] * j->mul[c] : dy[c];
            sum += dz;
            pull += (double)dz * z;
        }
        float all = (float)(sum / d), along = (float)(pull / d);
        for (int c = 0; c < d; c++) {
            float z = (x[c] - m) * r, dz = j->mul ? dy[c] * j->mul[c] : dy[c];
            out[c] += r * (dz - all - z * along);
        }
    }
}

static void even(an_wan *w, int n, const float *x, const float *mul, const float *add, float *y)
{
    even_job j = {w->d, x, mul, add, y, NULL, NULL};
    spans(w, n, even_rows, &j);
}

static void even_back(an_wan *w, int n, const float *x, const float *mul, const float *dy, float *out)
{
    even_job j = {w->d, x, mul, NULL, NULL, dy, out};
    spans(w, n, even_rows_back, &j);
}

/* ---------- what asks and what is asked: evened out, and turned --------- */

typedef struct {
    const an_wan *w;
    const float *x, *weight;
    float *y;  /* forwards */
    float *dy; /* backwards: what is wanted of y, which becomes what is wanted of x */
    int turned;
} rms_job;

/* In every head, pairs of neighbours are turned by an angle that grows with
 * the place: the first pairs by the frame, the next by the row, the rest by
 * the column. */
static void turn(const an_wan *w, float *y, int place, float way)
{
    int half = w->hd / 2;
    const float *c = w->cosv + (size_t)place * half, *s = w->sinv + (size_t)place * half;
    for (int h = 0; h < w->heads; h++) {
        float *p = y + h * w->hd;
        for (int i = 0; i < half; i++) {
            float u = p[2 * i], v = p[2 * i + 1], sn = s[i] * way;
            p[2 * i] = u * c[i] - v * sn;
            p[2 * i + 1] = u * sn + v * c[i];
        }
    }
}

/* One over the size of a place's numbers, the root of their mean square:
 * over the whole width, not head by head. Forwards and backwards ask here. */
static double size_of(const float *x, int d)
{
    double ss = 0;
    for (int c = 0; c < d; c++) ss += (double)x[c] * x[c];
    return 1.0 / sqrt(ss / d + EPS);
}

static void rms_rows(void *arg, int from, int to)
{
    const rms_job *j = (const rms_job *)arg;
    int d = j->w->d;
    for (int i = from; i < to; i++) {
        const float *x = j->x + (size_t)i * d;
        float *y = j->y + (size_t)i * d;
        float r = (float)size_of(x, d);
        for (int c = 0; c < d; c++) y[c] = x[c] * r * j->weight[c];
        if (j->turned) turn(j->w, y, i, 1.0f);
    }
}

static void rms_rows_back(void *arg, int from, int to)
{
    const rms_job *j = (const rms_job *)arg;
    int d = j->w->d;
    for (int i = from; i < to; i++) {
        const float *x = j->x + (size_t)i * d;
        float *dy = j->dy + (size_t)i * d;
        double pull = 0, r = size_of(x, d);
        if (j->turned) turn(j->w, dy, i, -1.0f);
        for (int c = 0; c < d; c++) pull += (double)dy[c] * j->weight[c] * x[c];
        float r1 = (float)r, r3 = (float)(r * r * r * pull / d);
        for (int c = 0; c < d; c++) dy[c] = dy[c] * j->weight[c] * r1 - x[c] * r3;
    }
}

static void rms(an_wan *w, int n, const float *x, const float *weight, float *y, int turned)
{
    rms_job j = {w, x, weight, y, NULL, turned};
    spans(w, n, rms_rows, &j);
}

static void rms_back(an_wan *w, int n, const float *x, const float *weight, float *dy, int turned)
{
    rms_job j = {w, x, weight, NULL, dy, turned};
    spans(w, n, rms_rows_back, &j);
}

/* ---------- a matrix of a block: y = W x + bias + scale * B (A x) -------- */

typedef struct {
    an_wan *w;
    const float *a, *bt; /* [rank][in], [rank][out]; a is NULL in a block that does not learn */
    float *ga, *gbt;
    const float *x; /* [n][in] */
    float *y;       /* forwards: [n][out] */
    const float *bias;
    const float *gy; /* backwards: [n][out] */
    float *gx;       /* [n][in], or NULL */
    int in, out, n;
} line_job;

static void line_rows(void *arg, int from, int to)
{
    const line_job *j = (const line_job *)arg;
    float h[256];
    for (int i = from; i < to; i++) {
        float *y = j->y + (size_t)i * j->out;
        for (int c = 0; c < j->out; c++) y[c] += j->bias[c];
        if (!j->a) continue;
        an_tk_dots(j->in, j->w->rank, j->x + (size_t)i * j->in, j->a, j->in, h);
        for (int r = 0; r < j->w->rank; r++) h[r] *= j->w->scale;
        an_tk_axpys(j->out, j->w->rank, h, j->bt, j->out, y);
    }
}

static void line_rows_back(void *arg, int from, int to)
{
    const line_job *j = (const line_job *)arg;
    const an_wan *w = j->w;
    float h[256], dh[256];
    for (int i = from; i < to; i++) {
        an_tk_dots(j->in, w->rank, j->x + (size_t)i * j->in, j->a, j->in, h);
        an_tk_dots(j->out, w->rank, j->gy + (size_t)i * j->out, j->bt, j->out, dh);
        for (int r = 0; r < w->rank; r++) {
            dh[r] *= w->scale;
            w->ht[(size_t)r * w->most + i] = h[r] * w->scale;
            w->dht[(size_t)r * w->most + i] = dh[r];
        }
        if (j->gx) an_tk_axpys(j->in, w->rank, dh, j->a, j->in, j->gx + (size_t)i * j->in);
    }
}

static void line_slopes(void *arg, int r, int worker)
{
    const line_job *j = (const line_job *)arg;
    const an_wan *w = j->w;
    (void)worker;
    an_tk_axpys(j->out, j->n, w->ht + (size_t)r * w->most, j->gy, j->out, j->gbt + (size_t)r * j->out);
    an_tk_axpys(j->in, j->n, w->dht + (size_t)r * w->most, j->x, j->in, j->ga + (size_t)r * j->in);
}

/* xp is x in strips. */
static int layer(an_wan *w, int l, int kind, const float *x, const float *xp, int n, float *y)
{
    const block *b = &w->blocks[l];
    const an_tk_weight *m = &b->w[kind];
    line_job j = {w, l >= w->first ? w->p + b->a[kind] : NULL, w->p + b->b[kind], NULL, NULL, x, y, b->bias[kind], NULL, NULL, m->in, m->out, n};
    if (an_tk_mul(w->pool, m, xp, n, y, m->out, 0) != 0) return oom(w);
    spans(w, n, line_rows, &j);
    return 0;
}

/* The same backwards: gy is what is wanted of its result. The adapter's slope
 * is added up, and what is wanted of its input is added to gx, unless that is
 * NULL. */
static int layer_back(an_wan *w, int l, int kind, const float *x, int n, const float *gy, float *gx)
{
    const block *b = &w->blocks[l];
    const an_tk_weight *m = &b->w[kind];
    line_job j = {w, w->p + b->a[kind], w->p + b->b[kind], w->grad + b->a[kind], w->grad + b->b[kind], x, NULL, NULL, gy, gx, m->in, m->out, n};
    if (gx && an_tk_mul_back(w->pool, m, gy, m->out, n, gx, m->in) != 0) return oom(w);
    spans(w, n, line_rows_back, &j);
    an_pool_run(w->pool, w->rank, line_slopes, &j);
    return 0;
}

/* ---------- attention --------------------------------------------------- */

/* nq places ask, nk places or rows of text are asked: every one of the first
 * looks at every one of the second, each head for itself. A thread takes a
 * head, and of that a strip of the asking places at a time, so that a long
 * clip takes no more memory than a short one. */
typedef struct {
    an_wan *w;
    int nq, nk, strip;
    const float *q, *k, *v; /* [nq][d], [nk][d], [nk][d]: the heads side by side */
    float *o;               /* forwards: [nq][d] */
    const float *go;        /* backwards: what is wanted of o */
    float *gq, *gk, *gv;
} look_job;

static int strip_of(int nq, int nk) { return imin(nq, imax(8, STRIP_NUMBERS / nk)); }

/* The longest strip there can be, for clips of up to `cap` places and a text
 * of `rows`: among themselves, places ask in strips no longer than the root
 * of STRIP_NUMBERS. */
static int longest_strip(int cap, int rows) { return imax(imin(cap, 363), strip_of(cap, rows)); }

/* Scores into looks: every row adds up to one. */
static void soften(float *p, int rows, int nk, float scale)
{
    for (int r = 0; r < rows; r++) {
        float *row = p + (size_t)r * nk, top = row[0] * scale;
        for (int s = 0; s < nk; s++) {
            row[s] *= scale;
            if (row[s] > top) top = row[s];
        }
        float inv = (float)(1.0 / an_tk_exps(row, nk, top));
        for (int s = 0; s < nk; s++) row[s] *= inv;
    }
}

static void look_head(void *arg, int h, int worker)
{
    const look_job *j = (const look_job *)arg;
    an_wan *w = j->w;
    int d = w->d, hd = w->hd, nk = j->nk;
    float *p = (float *)an_pool_scratch(w->pool, worker, 2), *kt = (float *)an_pool_scratch(w->pool, worker, 5);
    float *vp = kt + an_tk_strips(hd, nk), scale = (float)(1.0 / sqrt((double)hd));
    an_tk_pack_t(j->k + h * hd, d, hd, nk, kt);
    an_tk_pack(j->v + h * hd, d, nk, hd, vp);
    for (int r0 = 0; r0 < j->nq; r0 += j->strip) {
        int rows = imin(j->strip, j->nq - r0);
        an_tk_gemm(rows, nk, hd, j->q + (size_t)r0 * d + h * hd, d, kt, p, nk, 0);
        soften(p, rows, nk, scale);
        an_tk_gemm(rows, hd, nk, p, nk, vp, j->o + (size_t)r0 * d + h * hd, d, 0);
    }
}

/* out[column][row] */
static void flip(const float *m, int rows, int cols, float *out)
{
    for (int i = 0; i < rows; i++)
        for (int l = 0; l < cols; l++) out[(size_t)l * rows + i] = m[(size_t)i * cols + l];
}

static void look_head_back(void *arg, int h, int worker)
{
    const look_job *j = (const look_job *)arg;
    an_wan *w = j->w;
    int d = w->d, hd = w->hd, nk = j->nk;
    float *p = (float *)an_pool_scratch(w->pool, worker, 2), *g = (float *)an_pool_scratch(w->pool, worker, 3);
    float *turned = (float *)an_pool_scratch(w->pool, worker, 4), *kt = (float *)an_pool_scratch(w->pool, worker, 5);
    float *vt = kt + an_tk_strips(hd, nk), *kp = vt + an_tk_strips(hd, nk), *sp = (float *)an_pool_scratch(w->pool, worker, 6);
    float scale = (float)(1.0 / sqrt((double)hd));
    an_tk_pack_t(j->k + h * hd, d, hd, nk, kt);
    an_tk_pack_t(j->v + h * hd, d, hd, nk, vt);
    an_tk_pack(j->k + h * hd, d, nk, hd, kp);
    for (int r0 = 0; r0 < j->nq; r0 += j->strip) {
        int rows = imin(j->strip, j->nq - r0);
        const float *q = j->q + (size_t)r0 * d + h * hd, *go = j->go + (size_t)r0 * d + h * hd;
        an_tk_gemm(rows, nk, hd, q, d, kt, p, nk, 0);
        soften(p, rows, nk, scale);
        /* what is wanted of each look, then of each score before the looks were made to add up to one */
        an_tk_gemm(rows, nk, hd, go, d, vt, g, nk, 0);
        for (int r = 0; r < rows; r++) {
            float *gr = g + (size_t)r * nk;
            const float *pr = p + (size_t)r * nk;
            double mean = 0;
            for (int s = 0; s < nk; s++) mean += (double)pr[s] * gr[s];
            for (int s = 0; s < nk; s++) gr[s] = scale * pr[s] * (gr[s] - (float)mean);
        }
        an_tk_gemm(rows, hd, nk, g, nk, kp, j->gq + (size_t)r0 * d + h * hd, d, 0);
        /* what is asked gets its share from every strip */
        flip(g, rows, nk, turned);
        an_tk_pack(q, d, rows, hd, sp);
        an_tk_gemm(nk, hd, rows, turned, rows, sp, j->gk + h * hd, d, 1);
        flip(p, rows, nk, turned);
        an_tk_pack(go, d, rows, hd, sp);
        an_tk_gemm(nk, hd, rows, turned, rows, sp, j->gv + h * hd, d, 1);
    }
}

static void attend(an_wan *w, int nq, int nk, const float *q, const float *k, const float *v, float *o)
{
    look_job j = {w, nq, nk, strip_of(nq, nk), q, k, v, o, NULL, NULL, NULL, NULL};
    an_pool_run(w->pool, w->heads, look_head, &j);
}

static void attend_back(an_wan *w, int nq, int nk, const float *q, const float *k, const float *v, const float *go, float *gq, float *gk, float *gv)
{
    look_job j = {w, nq, nk, strip_of(nq, nk), q, k, v, NULL, go, gq, gk, gv};
    zero(gk, nk, w->d), zero(gv, nk, w->d);
    an_pool_run(w->pool, w->heads, look_head_back, &j);
}

/* ---------- the curve in the middle, and sums --------------------------- */

typedef struct {
    const float *u, *d; /* d: what is wanted of the result, or NULL forwards */
    float *out;
    int width;
} gelu_job;

/* The kernel has gelu(g) * u, for models with a gate; here u is one. */
static void gelu_rows(void *arg, int from, int to)
{
    const gelu_job *j = (const gelu_job *)arg;
    float ones[256], unused[256];
    size_t at = (size_t)from * j->width, end = (size_t)to * j->width;
    for (int i = 0; i < 256; i++) ones[i] = 1.0f;
    for (; at < end; at += 256) {
        int count = (int)(end - at < 256 ? end - at : 256);
        if (j->d) an_tk_gelu_mul_back(j->u + at, ones, j->d + at, j->out + at, unused, count);
        else an_tk_gelu_mul(j->u + at, ones, j->out + at, count);
    }
}

static void gelu(an_wan *w, int n, int width, const float *u, const float *d, float *out)
{
    gelu_job j = {u, d, out, width};
    spans(w, n, gelu_rows, &j);
}

static void plus(float *y, const float *bias, int n, int width)
{
    for (int i = 0; i < n; i++)
        for (int c = 0; c < width; c++) y[(size_t)i * width + c] += bias[c];
}

/* out = x + a * gate, where gate is one row for all places; without one, x + a */
static void added(const an_wan *w, int n, const float *x, const float *a, const float *gate, float *out)
{
    int d = w->d;
    for (int i = 0; i < n; i++) {
        const float *xi = x + (size_t)i * d, *ai = a + (size_t)i * d;
        float *o = out + (size_t)i * d;
        if (gate)
            for (int c = 0; c < d; c++) o[c] = xi[c] + ai[c] * gate[c];
        else
            for (int c = 0; c < d; c++) o[c] = xi[c] + ai[c];
    }
}

static void gated(const an_wan *w, int n, const float *dx, const float *gate, float *out)
{
    int d = w->d;
    for (int i = 0; i < n; i++)
        for (int c = 0; c < d; c++) out[(size_t)i * d + c] = dx[(size_t)i * d + c] * gate[c];
}

/* ---------- a block ----------------------------------------------------- */

/* The six rows that the time makes of a block's own: shift, scale and gate
 * for attention, then for the middle. The scales are kept as what to multiply
 * by, one more than they are. */
static void mods(an_wan *w, const block *b)
{
    int d = w->d;
    for (int i = 0; i < 6 * d; i++) w->emod[i] = b->mod[i] + w->e0[i];
    for (int i = 0; i < d; i++) w->emod[d + i] += 1.0f, w->emod[4 * d + i] += 1.0f;
}

/* w->x is what comes in, and what goes out. */
static int block_forward(an_wan *w, int l, int n, const kept *s)
{
    const block *b = &w->blocks[l];
    const float *m = w->emod;
    int d = w->d, tn = w->text_n;
    mods(w, b);
    even(w, n, w->x, m + d, m, w->n1);
    pack(w, w->n1, d, n);
    if (layer(w, l, SQ, w->n1, w->xp, n, s->q) != 0 || layer(w, l, SK, w->n1, w->xp, n, s->k) != 0 || layer(w, l, SV, w->n1, w->xp, n, s->v) != 0)
        return -1;
    rms(w, n, s->q, b->q_norm, w->qn, 1);
    rms(w, n, s->k, b->k_norm, w->kn, 1);
    attend(w, n, n, w->qn, w->kn, s->v, s->o);
    pack(w, s->o, d, n);
    if (layer(w, l, SO, s->o, w->xp, n, w->a) != 0) return -1;
    added(w, n, w->x, w->a, m + 2 * d, s->x1);

    if (b->n3_w) even(w, n, s->x1, b->n3_w, b->n3_b, w->n1);
    else memcpy(w->n1, s->x1, (size_t)n * d * sizeof(float));
    pack(w, w->n1, d, n);
    if (layer(w, l, CQ, w->n1, w->xp, n, s->cq) != 0 || layer(w, l, CK, w->ctx, w->ctxp, tn, s->ck) != 0 ||
        layer(w, l, CV, w->ctx, w->ctxp, tn, s->cv) != 0)
        return -1;
    rms(w, n, s->cq, b->cq_norm, w->qn, 0);
    rms(w, tn, s->ck, b->ck_norm, w->kn, 0);
    attend(w, n, tn, w->qn, w->kn, s->cv, s->co);
    pack(w, s->co, d, n);
    if (layer(w, l, CO, s->co, w->xp, n, w->a) != 0) return -1;
    added(w, n, s->x1, w->a, NULL, s->x2);

    even(w, n, s->x2, m + 4 * d, m + 3 * d, w->n1);
    pack(w, w->n1, d, n);
    if (layer(w, l, UP, w->n1, w->xp, n, s->u) != 0) return -1;
    gelu(w, n, w->ff, s->u, NULL, w->act);
    pack(w, w->act, w->ff, n);
    if (layer(w, l, DOWN, w->act, w->xp, n, w->a) != 0) return -1;
    added(w, n, s->x2, w->a, m + 5 * d, w->x);
    return 0;
}

/* dx is what is wanted of what the block gave, and becomes what is wanted of
 * what it was given, x0; without `further`, only the block's own adapters are
 * seen to. */
static int block_backward(an_wan *w, int l, int n, const float *x0, const kept *s, int further)
{
    const block *b = &w->blocks[l];
    const float *m = w->emod;
    int d = w->d, ff = w->ff, tn = w->text_n;
    float *gx = further ? w->dn : NULL;
    mods(w, b);
    /* the middle */
    gated(w, n, w->dx, m + 5 * d, w->a);
    gelu(w, n, ff, s->u, NULL, w->act);
    zero(w->gact, n, ff);
    if (layer_back(w, l, DOWN, w->act, n, w->a, w->gact) != 0) return -1;
    gelu(w, n, ff, s->u, w->gact, w->gu);
    even(w, n, s->x2, m + 4 * d, m + 3 * d, w->n1);
    zero(w->dn, n, d);
    if (layer_back(w, l, UP, w->n1, n, w->gu, w->dn) != 0) return -1;
    even_back(w, n, s->x2, m + 4 * d, w->dn, w->dx);
    /* towards the text */
    zero(w->go, n, d);
    if (layer_back(w, l, CO, s->co, n, w->dx, w->go) != 0) return -1;
    rms(w, n, s->cq, b->cq_norm, w->qn, 0);
    rms(w, tn, s->ck, b->ck_norm, w->kn, 0);
    attend_back(w, n, tn, w->qn, w->kn, s->cv, w->go, w->gq, w->gk, w->gv);
    rms_back(w, n, s->cq, b->cq_norm, w->gq, 0);
    rms_back(w, tn, s->ck, b->ck_norm, w->gk, 0);
    if (b->n3_w) even(w, n, s->x1, b->n3_w, b->n3_b, w->n1);
    else memcpy(w->n1, s->x1, (size_t)n * d * sizeof(float));
    zero(w->dn, n, d);
    if (layer_back(w, l, CQ, w->n1, n, w->gq, w->dn) != 0 || layer_back(w, l, CK, w->ctx, tn, w->gk, NULL) != 0 ||
        layer_back(w, l, CV, w->ctx, tn, w->gv, NULL) != 0)
        return -1;
    if (b->n3_w) even_back(w, n, s->x1, b->n3_w, w->dn, w->dx);
    else
        for (size_t i = 0; i < (size_t)n * d; i++) w->dx[i] += w->dn[i];
    /* among the places */
    gated(w, n, w->dx, m + 2 * d, w->a);
    zero(w->go, n, d);
    if (layer_back(w, l, SO, s->o, n, w->a, w->go) != 0) return -1;
    rms(w, n, s->q, b->q_norm, w->qn, 1);
    rms(w, n, s->k, b->k_norm, w->kn, 1);
    attend_back(w, n, n, w->qn, w->kn, s->v, w->go, w->gq, w->gk, w->gv);
    rms_back(w, n, s->q, b->q_norm, w->gq, 1);
    rms_back(w, n, s->k, b->k_norm, w->gk, 1);
    even(w, n, x0, m + d, m, w->n1);
    if (further) zero(w->dn, n, d);
    if (layer_back(w, l, SQ, w->n1, n, w->gq, gx) != 0 || layer_back(w, l, SK, w->n1, n, w->gk, gx) != 0 ||
        layer_back(w, l, SV, w->n1, n, w->gv, gx) != 0)
        return -1;
    if (further) even_back(w, n, x0, m + d, w->dn, w->dx);
    return 0;
}

/* per_block floats at `at`, shared out. */
static kept kept_in(const an_wan *w, float *at)
{
    kept s;
    size_t n = (size_t)w->cap, d = (size_t)w->d;
    s.q = at, at += n * d;
    s.k = at, at += n * d;
    s.v = at, at += n * d;
    s.o = at, at += n * d;
    s.x1 = at, at += n * d;
    s.cq = at, at += n * d;
    s.co = at, at += n * d;
    s.x2 = at, at += n * d;
    s.u = at, at += n * (size_t)w->ff;
    s.ck = at, at += (size_t)w->text_n * d;
    s.cv = at;
    return s;
}

static kept kept_of(const an_wan *w, int l) { return kept_in(w, w->store + (size_t)(l - w->first) * w->per_block); }

/* ---------- from a clip to the answer ----------------------------------- */

/* A row of numbers through a matrix the slow way: for the few that stand for
 * the time. */
static void through(const an_wan *w, const an_tk_weight *m, const float *bias, const double *x, double *y)
{
    for (int j = 0; j < m->out; j++) {
        double sum = bias[j];
        an_tk_row(m, j, 0, m->in, w->row);
        for (int i = 0; i < m->in; i++) sum += (double)w->row[i] * x[i];
        y[j] = sum;
    }
}

static double silu(double v) { return v / (1.0 + exp(-v)); }

/* The time as waves, slow ones and fast ones, and what three matrices make of
 * them: a row for the end, and six that every block adds to its own. */
static void time_rows(an_wan *w, double time)
{
    int half = w->freq / 2, d = w->d;
    double *s = w->dbl, *m = s + w->freq, *e = m + d, *e0 = e + d;
    for (int i = 0; i < half; i++) {
        double angle = time * pow(10000.0, -(double)i / half);
        s[i] = cos(angle), s[half + i] = sin(angle);
    }
    through(w, &w->time0, w->time0_b, s, m);
    for (int i = 0; i < d; i++) m[i] = silu(m[i]);
    through(w, &w->time2, w->time2_b, m, e);
    for (int i = 0; i < d; i++) w->e[i] = (float)e[i], m[i] = silu(e[i]);
    through(w, &w->timep, w->timep_b, m, e0);
    for (int i = 0; i < 6 * d; i++) w->e0[i] = (float)e0[i];
}

/* By how much each pair of a head is turned at each place of a clip of f
 * frames, gh rows and gw columns of places. */
static void marks(an_wan *w, int f, int gh, int gw)
{
    int half = w->hd / 2, third = half / 3, lead = half - 2 * third;
    if (f == w->mf && gh == w->mh && gw == w->mw) return;
    for (int i = 0; i < f * gh * gw; i++) {
        const int at[3] = {i / (gh * gw), i / gw % gh, i % gw};
        float *c = w->cosv + (size_t)i * half, *s = w->sinv + (size_t)i * half;
        for (int axis = 0; axis < 3; axis++) {
            int pairs = axis ? third : lead;
            for (int k = 0; k < pairs; k++, c++, s++) {
                double angle = at[axis] * pow(10000.0, -(double)k / pairs);
                *c = (float)cos(angle), *s = (float)sin(angle);
            }
        }
    }
    w->mf = f, w->mh = gh, w->mw = gw;
}

typedef struct {
    const an_wan *w;
    const float *one, *other; /* what is shown is a * one + b * other; other may be NULL */
    float a, b;
    int f, h, wd;
} cut_job;

/* Where number c of the spot (kh, kw) of place i lies in a clip. */
static size_t spot(int chan, int i, int kh, int kw, int f, int h, int wd)
{
    int gh = h / 2, gw = wd / 2, fi = i / (gh * gw), hi = i / gw % gh, wi = i % gw;
    return (((size_t)chan * f + fi) * h + 2 * hi + kh) * wd + 2 * wi + kw;
}

/* A place is two by two spots of one frame. For the matrix that takes a place
 * in, the four spots of the coder's first number come first, then the four of
 * its second; the answer comes the other way round (see forward). */
static void cut_rows(void *arg, int from, int to)
{
    const cut_job *j = (const cut_job *)arg;
    for (int i = from; i < to; i++) {
        float *t = j->w->tok + (size_t)i * j->w->per;
        for (int c = 0; c < j->w->chans; c++)
            for (int kh = 0; kh < 2; kh++)
                for (int kw = 0; kw < 2; kw++) {
                    size_t at = spot(c, i, kh, kw, j->f, j->h, j->wd);
                    *t++ = j->other ? j->a * j->one[at] + j->b * j->other[at] : j->one[at];
                }
    }
}

static int fits(an_wan *w, int f, int h, int wd, const float *text, int rows)
{
    if (f < 1 || h < 2 || wd < 2 || h % 2 || wd % 2)
        return wrong(w, "a clip of %d frames, %d rows and %d columns: it takes a frame at least, and rows and columns in twos", f, h, wd);
    if (f > MOST_ALONG || h / 2 > MOST_ALONG || wd / 2 > MOST_ALONG || (long long)f * (h / 2) * (wd / 2) > w->cap)
        return wrong(w, "a clip of %d frames, %d rows and %d columns is more than this was opened for, %d places", f, h, wd, w->cap);
    if (rows < 0 || rows > w->text_n || (rows > 0 && !text)) return wrong(w, "%d rows of text, where the model takes %d at most", rows, w->text_n);
    return 0;
}

/* Leaves the answer in w->ans, a row for each place: the four spots one after
 * the other, each with all of the coder's numbers. With keep, what the way
 * back needs is kept. */
static int forward(an_wan *w, const float *one, const float *other, double a, double b, int f, int h, int wd, const float *text, int rows, double time,
                   int keep)
{
    int d = w->d, tn = w->text_n, n;
    cut_job c = {w, one, other, (float)a, (float)b, f, h, wd};
    if (fits(w, f, h, wd, text, rows) != 0) return -1;
    if (!(time >= 0 && time <= 1000)) return wrong(w, "the time %g, where 0 to 1000 can be taken", time);
    n = f * (h / 2) * (wd / 2);
    w->n = n, w->f = f, w->gh = h / 2, w->gw = wd / 2;
    marks(w, f, h / 2, wd / 2);
    time_rows(w, time);
    /* the text: rows that are not given count as zeros, and are looked at like the others */
    memset(w->ctx_in, 0, (size_t)tn * w->text_d * sizeof(float));
    if (rows > 0) memcpy(w->ctx_in, text, (size_t)rows * w->text_d * sizeof(float));
    pack(w, w->ctx_in, w->text_d, tn);
    if (an_tk_mul(w->pool, &w->text0, w->xp, tn, w->ctx, d, 0) != 0) return oom(w);
    plus(w->ctx, w->text0_b, tn, d);
    gelu(w, tn, d, w->ctx, NULL, w->ctx_mid);
    pack(w, w->ctx_mid, d, tn);
    if (an_tk_mul(w->pool, &w->text2, w->xp, tn, w->ctx, d, 0) != 0) return oom(w);
    plus(w->ctx, w->text2_b, tn, d);
    an_tk_pack_t_all(w->pool, w->ctx, d, d, tn, w->ctxp);
    /* the clip, cut into places */
    spans(w, n, cut_rows, &c);
    pack(w, w->tok, w->per, n);
    if (an_tk_mul(w->pool, &w->patch, w->xp, n, w->x, d, 0) != 0) return oom(w);
    plus(w->x, w->patch_b, n, d);
    for (int l = 0; l < w->layers; l++) {
        kept s = w->loose;
        if (keep && l >= w->first) {
            memcpy(w->ins + (size_t)(l - w->first) * w->cap * d, w->x, (size_t)n * d * sizeof(float));
            if (!w->remake) s = kept_of(w, l);
        }
        if (block_forward(w, l, n, &s) != 0) return -1;
    }
    /* the end: evened out, shifted and scaled by the time, and one matrix */
    for (int i = 0; i < d; i++) w->hrow[i] = w->head_mod[i] + w->e[i], w->hrow[d + i] = 1.0f + w->head_mod[d + i] + w->e[i];
    even(w, n, w->x, w->hrow + d, w->hrow, w->n1);
    pack(w, w->n1, d, n);
    if (an_tk_mul(w->pool, &w->head, w->xp, n, w->ans, w->per, 0) != 0) return oom(w);
    plus(w->ans, w->head_b, n, w->per);
    return 0;
}

/* The loss on a sample; with slope, also how it grows with each number that
 * learns, in w->grad. */
static int run(an_wan *w, const an_wan_sample *s, int slope, double *loss)
{
    int d = w->d, n;
    double total = 0, count;
    w->why[0] = '\0';
    if (!s || !s->clean || !s->noise) return wrong(w, "a sample needs a clip and noise");
    if (!(s->t >= 0 && s->t <= 1)) return wrong(w, "%g of the sample is to be noise, where 0 to 1 can be taken", s->t);
    if (forward(w, s->clean, s->noise, 1.0 - s->t, s->t, s->frames, s->height, s->width, s->text, s->rows, 1000.0 * s->t, slope) != 0) return -1;
    n = w->n;
    count = (double)n * w->per;
    /* the right answer leads from the clean clip to the noise */
    for (int i = 0; i < n; i++)
        for (int kh = 0; kh < 2; kh++)
            for (int kw = 0; kw < 2; kw++)
                for (int c = 0; c < w->chans; c++) {
                    size_t at = spot(c, i, kh, kw, s->frames, s->height, s->width), here = (size_t)i * w->per + (size_t)(kh * 2 + kw) * w->chans + c;
                    double off = (double)w->ans[here] - ((double)s->noise[at] - (double)s->clean[at]);
                    total += off * off;
                    if (slope) w->gans[here] = (float)(2.0 * off / count);
                }
    *loss = total / count;
    if (!(*loss == *loss) || *loss > 1e30) return wrong(w, "the numbers ran away; a lower rate may help");
    if (!slope) return 0;
    memset(w->grad, 0, w->n_p * sizeof(float));
    zero(w->dn, n, d);
    if (an_tk_mul_back(w->pool, &w->head, w->gans, w->per, n, w->dn, d) != 0) return oom(w);
    zero(w->dx, n, d);
    even_back(w, n, w->x, w->hrow + d, w->dn, w->dx);
    for (int l = w->layers - 1; l >= w->first; l--) {
        const float *x0 = w->ins + (size_t)(l - w->first) * w->cap * d;
        kept k = w->loose;
        if (!w->remake) k = kept_of(w, l);
        else {
            memcpy(w->x, x0, (size_t)n * d * sizeof(float));
            if (block_forward(w, l, n, &k) != 0) return -1;
        }
        if (block_backward(w, l, n, x0, &k, l > w->first) != 0) return -1;
    }
    return 0;
}

/* ---------- what it is asked -------------------------------------------- */

int an_wan_answer(an_wan *w, const float *seen, int frames, int height, int width, const float *text, int rows, double time, float *out)
{
    w->why[0] = '\0';
    if (!seen || !out) return wrong(w, "no clip was given");
    if (forward(w, seen, NULL, 1.0, 0.0, frames, height, width, text, rows, time, 0) != 0) return -1;
    for (int i = 0; i < w->n; i++)
        for (int kh = 0; kh < 2; kh++)
            for (int kw = 0; kw < 2; kw++)
                for (int c = 0; c < w->chans; c++)
                    out[spot(c, i, kh, kw, frames, height, width)] = w->ans[(size_t)i * w->per + (size_t)(kh * 2 + kw) * w->chans + c];
    return 0;
}

int an_wan_loss(an_wan *w, const an_wan_sample *s, double *loss) { return run(w, s, 0, loss); }

/* Adam: each number moves against its slope, by a step that is evened out
 * over the steps before. */
int an_wan_step(an_wan *w, const an_wan_sample *s, double rate, double *loss)
{
    const float b1 = 0.9f, b2 = 0.999f;
    if (run(w, s, 1, loss) != 0) return -1;
    w->steps++;
    double c1 = 1.0 - pow(b1, (double)w->steps), c2 = 1.0 - pow(b2, (double)w->steps);
    float step = (float)(rate / c1), level = (float)(1.0 / sqrt(c2));
    unsigned was = an_tk_calm(); /* the square of a small slope is a number too small to count */
    for (size_t i = 0; i < w->n_p; i++) {
        float g = w->grad[i];
        w->m1[i] = b1 * w->m1[i] + (1 - b1) * g;
        w->m2[i] = b2 * w->m2[i] + (1 - b2) * g * g;
        w->p[i] -= step * w->m1[i] / (sqrtf(w->m2[i]) * level + 1e-8f);
    }
    an_tk_calm_end(was);
    return 0;
}

static void adapter_name(char *name, size_t cap, int l, int kind, int half)
{
    snprintf(name, cap, "diffusion_model.blocks.%d.%s.lora_%c.weight", l, KIND_NAME[kind], half ? 'B' : 'A');
}

/* What tells one adapter from another: all its numbers, as they lie in its
 * file, run through FNV-1a. No secret: it only keeps what an optimizer
 * remembered of one adapter from being used with another. */
enum { MARK_LEN = 17 };
static const uint64_t MARK_START = 0xcbf29ce484222325ull;

static uint64_t marked(uint64_t mark, const float *v, size_t n)
{
    const unsigned char *b = (const unsigned char *)v;
    for (size_t i = 0; i < n * sizeof(float); i++) mark = (mark ^ b[i]) * 0x100000001b3ull;
    return mark;
}

static void mark_text(char out[MARK_LEN], uint64_t mark) { snprintf(out, MARK_LEN, "%016llx", (unsigned long long)mark); }

/* What the optimizer remembers, for the adapter with this mark. */
static int save_optimizer(an_wan *w, uint64_t mark, char *err, size_t errlen)
{
    char made_for[MARK_LEN], steps[24];
    an_st_text notes[3] = {{"format", "mediatoros-optimizer"}, {"made_for", made_for}, {"steps", steps}};
    an_st_out list[2];
    memset(list, 0, sizeof(list));
    mark_text(made_for, mark);
    snprintf(steps, sizeof(steps), "%ld", w->steps);
    list[0].name = "m1", list[0].dims = 1, list[0].shape[0] = (uint64_t)w->n_p, list[0].data = w->m1;
    list[1].name = "m2", list[1].dims = 1, list[1].shape[0] = (uint64_t)w->n_p, list[1].data = w->m2;
    return an_st_write(w->opt_part, notes, 3, list, 2, err, errlen);
}

/* Under the names that ComfyUI, stable-diffusion.cpp and diffusers read:
 * lora_A is [rank][in], lora_B [out][rank]. None of them is told how much the
 * adapter counts, and each then takes it once: so that is multiplied into B. */
int an_wan_save(an_wan *w)
{
    static const an_st_text notes[1] = {{"format", "pt"}};
    int count = (w->layers - w->first) * KINDS * 2, at = 0, bad = 0;
    uint64_t mark = MARK_START;
    an_st_out *list = (an_st_out *)calloc((size_t)count, sizeof(*list));
    char *names = (char *)malloc((size_t)count * 80), err[300] = "";
    float *turned = (float *)malloc((w->n_p + 1) * sizeof(float)), *next = turned;
    w->why[0] = '\0';
    if (!w->out[0]) an_strlcpy(w->why, "no file was named to keep it in", sizeof(w->why));
    if (!w->out[0] || !list || !names || !turned) {
        free(list), free(names), free(turned);
        return w->out[0] ? oom(w) : -1;
    }
    for (int l = w->first; l < w->layers; l++)
        for (int kind = 0; kind < KINDS; kind++) {
            const block *b = &w->blocks[l];
            int in = b->w[kind].in, out = b->w[kind].out;
            const float *bt = w->p + b->b[kind];
            for (int j = 0; j < out; j++)
                for (int r = 0; r < w->rank; r++) next[(size_t)j * w->rank + r] = w->scale * bt[(size_t)r * out + j];
            for (int half = 0; half < 2; half++, at++) {
                char *name = names + (size_t)at * 80;
                adapter_name(name, 80, l, kind, half);
                list[at].name = name;
                list[at].dims = 2;
                list[at].shape[0] = half ? (uint64_t)out : (uint64_t)w->rank;
                list[at].shape[1] = half ? (uint64_t)w->rank : (uint64_t)in;
                list[at].data = half ? next : w->p + b->a[kind];
                mark = marked(mark, list[at].data, (size_t)w->rank * (size_t)(half ? out : in));
            }
            next += (size_t)out * w->rank;
        }
    /* both are written before either takes its place: a disk that fills up leaves the pair that was there */
    bad = an_st_write(w->part, notes, 1, list, count, err, sizeof(err));
    if (!bad) bad = save_optimizer(w, mark, err, sizeof(err));
    if (bad) {
        an_strlcpy(w->why, err, sizeof(w->why));
        an_remove(w->part), an_remove(w->opt_part); /* half a file: it would hold the space and be in the next run's way */
    } else if (an_replace(w->part, w->out) != 0) {
        snprintf(w->why, sizeof(w->why), "it is in %.250s, which could not be renamed", w->part);
        an_remove(w->opt_part);
        bad = -1;
    } else if (an_replace(w->opt_part, w->opt) != 0) {
        /* the adapter is the new one and what is beside it the old: its mark tells, and going on refuses the pair */
        snprintf(w->why, sizeof(w->why), "the adapter is written, but what the optimizer remembers is in %.200s, which could not be renamed", w->opt_part);
        bad = -1;
    }
    free(list), free(names), free(turned);
    return bad ? -1 : 0;
}

const char *an_wan_why(const an_wan *w) { return w->why; }
long an_wan_steps(const an_wan *w) { return w->steps; }
int an_wan_went_on(const an_wan *w) { return w->went_on; }
int an_wan_channels(const an_wan *w) { return w->chans; }
int an_wan_text_width(const an_wan *w) { return w->text_d; }
int an_wan_blocks(const an_wan *w) { return w->layers; }
int an_wan_remakes(const an_wan *w) { return w->remake; }

float *an_wan_numbers(an_wan *w, size_t *n)
{
    *n = w->n_p;
    return w->p;
}

const float *an_wan_slope(an_wan *w, const an_wan_sample *s, double *loss) { return run(w, s, 1, loss) == 0 ? w->grad : NULL; }

/* ---------- opening a model --------------------------------------------- */

typedef struct {
    an_wan *w;
    unsigned char *used;
    char prefix[64];
    char *err;
    size_t errlen;
    int bad;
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

static const an_st_tensor *there(const opening *o, const char *name)
{
    char full[200];
    snprintf(full, sizeof(full), "%s%s", o->prefix, name);
    return an_st_find(o->w->file, full);
}

static const an_st_tensor *part(opening *o, const char *name)
{
    const an_st_tensor *t = o->bad ? NULL : there(o, name);
    if (!t) refuse(o, "the model has no %s", name);
    else o->used[t - an_st_at(o->w->file, 0)] = 1;
    return t;
}

static an_tk_weight matrix(opening *o, const char *name, int in, int out)
{
    an_tk_weight m = {NULL, AN_GGUF_F32, in, out};
    const an_st_tensor *t = part(o, name);
    if (!t) return m;
    if (t->dims < 2 || t->shape[0] != (uint64_t)out || t->count != (uint64_t)out * (uint64_t)in) refuse(o, "the model's %s is not %d rows of %d numbers", name, out, in);
    else if (t->type == AN_ST_F16) m.type = AN_GGUF_F16;
    else if (t->type == AN_ST_BF16) m.type = AN_GGUF_BF16;
    else if (t->type != AN_ST_F32)
        refuse(o, "the model's %s is stored in a way this engine does not compute with: it takes a file with 16 or 32 bits to a number", name);
    m.data = t->data;
    return m;
}

static size_t by(size_t a, size_t b) { return b && a > SIZE_MAX / b ? SIZE_MAX : a * b; }

static float *floats(opening *o, size_t n)
{
    float *p = n <= SIZE_MAX / sizeof(float) ? (float *)calloc(n ? n : 1, sizeof(float)) : NULL;
    if (!p) refuse(o, "not enough memory to train this model on clips of %d places", o->w->cap);
    return p;
}

/* A row of the model's numbers, however they are stored. */
static float *row_of(opening *o, const char *name, int n)
{
    const an_st_tensor *t = part(o, name);
    float *p;
    if (!t) return NULL;
    if (t->count != (uint64_t)n) {
        refuse(o, "the model's %s is not %d numbers", name, n);
        return NULL;
    }
    p = floats(o, (size_t)n);
    if (p && an_st_floats(t, 0, (uint64_t)n, p) != 0) refuse(o, "the model's %s is not stored as numbers with a point", name);
    return p;
}

/* One side of a matrix whose other side is the model's width; 0 when it is not such a one. */
static int side(opening *o, const char *name, int which, int most)
{
    const an_st_tensor *t = part(o, name);
    if (!t) return 0;
    if (t->dims != 2 || t->shape[!which] != (uint64_t)o->w->d || t->shape[which] < 1 || t->shape[which] > (uint64_t)most) {
        refuse(o, "the model's %s is not a shape this engine knows", name);
        return 0;
    }
    return (int)t->shape[which];
}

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

static an_wan *fail(char *err, size_t errlen, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    if (err && errlen) vsnprintf(err, errlen, fmt, ap);
    va_end(ap);
    return NULL;
}

/* The numbers of an adapter this engine wrote, and what the optimizer
 * remembered of them. Nothing in either file is believed before it is
 * checked: they may have been written by anyone. */
static int go_on(an_wan *w, const char *from, char *err, size_t errlen)
{
    char why[300] = "", name[96], beside[1040], note[40] = "", mine[MARK_LEN], *end = NULL;
    int blocks = w->layers - w->first, want = blocks * KINDS * 2, bad = 0;
    an_st *st = an_st_open(from, why, sizeof(why)), *opt = NULL;
    float *turn = (float *)malloc((size_t)w->rank * (size_t)imax(w->d, w->ff) * sizeof(float));
    uint64_t mark = MARK_START;
    if (!st) fail(err, errlen, "%s", why);
    else if (!turn) fail(err, errlen, "out of memory");
    else if (an_st_count(st) != want)
        fail(err, errlen, "%s holds %d tensors, where an adapter of this model's last %d blocks has %d", from, an_st_count(st), blocks, want);
    bad = !st || !turn || an_st_count(st) != want;
    for (int l = w->first; l < w->layers && !bad; l++)
        for (int kind = 0; kind < KINDS && !bad; kind++) {
            const block *b = &w->blocks[l];
            size_t in = (size_t)b->w[kind].in, out = (size_t)b->w[kind].out, rank = (size_t)w->rank;
            float *a = w->p + b->a[kind], *bt = w->p + b->b[kind];
            const an_st_tensor *ta, *tb = NULL;
            adapter_name(name, sizeof(name), l, kind, 0);
            ta = an_st_find(st, name);
            if (ta && (ta->dims != 2 || ta->shape[0] != rank || ta->shape[1] != in)) ta = NULL;
            if (ta) { /* the name told is that of the half that is wrong */
                adapter_name(name, sizeof(name), l, kind, 1);
                tb = an_st_find(st, name);
                if (tb && (tb->dims != 2 || tb->shape[0] != out || tb->shape[1] != rank)) tb = NULL;
            }
            if (!ta || !tb) {
                fail(err, errlen, "%s is no adapter of rank %d for this model's last %d blocks: its %s is not there or not of that shape", from, w->rank, blocks, name);
                bad = 1;
            } else if (an_st_floats(ta, 0, rank * in, a) != 0 || an_st_floats(tb, 0, out * rank, turn) != 0) {
                fail(err, errlen, "%s holds blocks.%d.%s in a way that is no floating point", from, l, KIND_NAME[kind]);
                bad = 1;
            }
            if (bad) break;
            mark = marked(marked(mark, a, rank * in), turn, out * rank);
            for (size_t r = 0; r < rank; r++)
                for (size_t j = 0; j < out; j++) bt[r * out + j] = turn[j * rank + r] / w->scale;
            for (size_t i = 0; i < rank * (in + out) && !bad; i++) bad = !isfinite(a[i]); /* a and bt lie one after the other */
            if (bad) fail(err, errlen, "%s holds something for blocks.%d.%s that is no number", from, l, KIND_NAME[kind]);
        }
    an_st_close(st);
    free(turn);
    if (bad) return -1;
    w->went_on = 1;
    snprintf(beside, sizeof(beside), "%s.optimizer", from);
    if (an_name_free(beside) == 1) return 0; /* an adapter alone: the optimizer begins anew */
    mark_text(mine, mark);
    opt = an_st_open(beside, why, sizeof(why));
    if (!opt) {
        fail(err, errlen, "%s", why);
        return -1;
    }
    const an_st_tensor *m1 = an_st_find(opt, "m1"), *m2 = an_st_find(opt, "m2");
    long steps = an_st_note(opt, "steps", note, sizeof(note)) == 0 ? strtol(note, &end, 10) : 0;
    if (!end || end == note || *end || steps < 0 || steps > 2000000000L || !m1 || !m2 || m1->count != (uint64_t)w->n_p || m2->count != (uint64_t)w->n_p ||
        an_st_floats(m1, 0, (uint64_t)w->n_p, w->m1) != 0 || an_st_floats(m2, 0, (uint64_t)w->n_p, w->m2) != 0) {
        fail(err, errlen, "%s is not what an optimizer remembers of an adapter of %zu numbers", beside, w->n_p);
        bad = 1;
    } else if (an_st_note(opt, "made_for", note, sizeof(note)) != 0 || strcmp(note, mine) != 0) {
        fail(err, errlen, "%s was written for another adapter than the one beside it: without that file the optimizer begins anew", beside);
        bad = 1;
    }
    if (!bad) {
        int odd = 0;
        for (size_t i = 0; i < w->n_p && !odd; i++) odd = !isfinite(w->m1[i]) || !isfinite(w->m2[i]) || w->m2[i] < 0;
        if (odd) fail(err, errlen, "%s holds something no optimizer remembers: a slope's square below nothing, or no number", beside);
        bad = odd;
    }
    an_st_close(opt);
    if (bad) return -1;
    w->steps = steps;
    w->went_on = 2;
    return 0;
}

an_wan *an_wan_open(const an_wan_opts *opts, char *err, size_t errlen)
{
    static const char lead[] = "patch_embedding.weight";
    char name[120], why[300] = "";
    opening o = {NULL, NULL, "", err, errlen, 0};
    const an_st_tensor *t;
    long long cap;
    an_wan *w;
    int count, found = 0;
    if (err && errlen) err[0] = '\0';
    if (!opts || !opts->weights) return fail(err, errlen, "no model was named");
    if (opts->rank < 1 || opts->rank > 256) return fail(err, errlen, "an adapter of rank %d: 1 to 256 can be taken", opts->rank);
    if (!(opts->alpha >= 0 && opts->alpha <= 65536)) return fail(err, errlen, "an adapter that counts %g: 0 to 65536 can be taken", opts->alpha);
    if (opts->frames < 1 || opts->height < 2 || opts->width < 2 || opts->height % 2 || opts->width % 2 || opts->frames > MOST_ALONG ||
        opts->height / 2 > MOST_ALONG || opts->width / 2 > MOST_ALONG)
        return fail(err, errlen, "clips of %d frames, %d rows and %d columns: it takes a frame at least, rows and columns in twos, and %d places along each",
                    opts->frames, opts->height, opts->width, MOST_ALONG);
    cap = (long long)opts->frames * (opts->height / 2) * (opts->width / 2);
    if (cap > MOST_PLACES) return fail(err, errlen, "clips of %lld places: %d is the most", cap, MOST_PLACES);
    if (opts->text < 0 || opts->text > 4096) return fail(err, errlen, "%d rows of text: 4096 is the most", opts->text);
    if (opts->out && strlen(opts->out) >= sizeof(w->out)) return fail(err, errlen, "the name of the file to write is too long");
    if (opts->from && strlen(opts->from) >= sizeof(w->out)) return fail(err, errlen, "the name of the adapter to go on from is too long");
    w = (an_wan *)calloc(1, sizeof(*w));
    if (!w) return fail(err, errlen, "out of memory");
    o.w = w;
    w->cap = (int)cap;
    w->text_n = opts->text ? opts->text : TEXT_ROWS;
    w->most = imax(w->cap, w->text_n);
    w->rank = opts->rank;
    w->scale = (float)(opts->alpha > 0 ? opts->alpha / opts->rank : 1.0);
    if (opts->out) {
        an_strlcpy(w->out, opts->out, sizeof(w->out));
        snprintf(w->part, sizeof(w->part), "%s.part", w->out);
        snprintf(w->opt, sizeof(w->opt), "%s.optimizer", w->out);
        snprintf(w->opt_part, sizeof(w->opt_part), "%s.part", w->opt);
    }
    w->file = an_st_open(opts->weights, why, sizeof(why));
    if (!w->file) {
        fail(err, errlen, "%s", why);
        free(w);
        return NULL;
    }
    count = an_st_count(w->file);
    o.used = (unsigned char *)calloc((size_t)count + 1, 1);
    if (!o.used) refuse(&o, "out of memory");
    /* a file may hold the model under a name of its own, as ComfyUI's do */
    for (int i = 0; !o.bad && i < count && !found; i++) {
        const char *full = an_st_at(w->file, i)->name;
        size_t len = strlen(full), tail = sizeof(lead) - 1;
        if (len < tail || len - tail >= sizeof(o.prefix) || strcmp(full + len - tail, lead) != 0) continue;
        if (len > tail && full[len - tail - 1] != '.') continue;
        memcpy(o.prefix, full, len - tail);
        o.prefix[len - tail] = '\0';
        found = 1;
    }
    if (!found) refuse(&o, "%s is not a model this engine knows: it has no patch_embedding.weight, which every Wan has", opts->weights);

    /* its sizes, from the shapes of its parts */
    t = part(&o, lead);
    if (t && (t->dims != 5 || t->shape[2] != 1 || t->shape[3] != 2 || t->shape[4] != 2 || t->shape[0] < 2 || t->shape[0] > 16384 || t->shape[1] < 1 ||
              t->shape[1] > 1024))
        refuse(&o, "the model cuts a clip into places another way than one frame by two by two, which is all this engine knows");
    else if (t) w->d = (int)t->shape[0], w->chans = (int)t->shape[1], w->per = w->chans * 4;
    w->text_d = side(&o, "text_embedding.0.weight", 1, 65536);
    w->freq = side(&o, "time_embedding.0.weight", 1, 4096);
    w->ff = side(&o, "blocks.0.ffn.0.weight", 0, 1 << 18);
    if (!o.bad && w->freq % 2) refuse(&o, "the model makes %d waves of the time, which is not a number in twos", w->freq);
    for (w->layers = 0; !o.bad && w->layers < 1000; w->layers++) {
        snprintf(name, sizeof(name), "blocks.%d.modulation", w->layers);
        if (!there(&o, name)) break;
    }
    if (!o.bad && w->layers == 0) refuse(&o, "the model has no blocks.0.modulation");
    if (!o.bad) {
        w->heads = opts->heads > 0 ? opts->heads : w->d / HEAD_WIDTH;
        if (w->heads < 1 || w->d % w->heads || (w->d / w->heads) % 2)
            refuse(&o, "a model %d wide with %d heads: each head needs the same number of pairs; say how many heads it has", w->d, w->heads);
        else w->hd = w->d / w->heads;
        if (opts->blocks < 0 || opts->blocks > w->layers) refuse(&o, "%d blocks are to learn, of a model that has %d", opts->blocks, w->layers);
        w->first = opts->blocks > 0 ? w->layers - opts->blocks : 0;
    }

    /* its parts */
    if (!o.bad) {
        int d = w->d;
        w->patch = matrix(&o, lead, w->per, d), w->patch_b = row_of(&o, "patch_embedding.bias", d);
        w->text0 = matrix(&o, "text_embedding.0.weight", w->text_d, d), w->text0_b = row_of(&o, "text_embedding.0.bias", d);
        w->text2 = matrix(&o, "text_embedding.2.weight", d, d), w->text2_b = row_of(&o, "text_embedding.2.bias", d);
        w->time0 = matrix(&o, "time_embedding.0.weight", w->freq, d), w->time0_b = row_of(&o, "time_embedding.0.bias", d);
        w->time2 = matrix(&o, "time_embedding.2.weight", d, d), w->time2_b = row_of(&o, "time_embedding.2.bias", d);
        w->timep = matrix(&o, "time_projection.1.weight", d, 6 * d), w->timep_b = row_of(&o, "time_projection.1.bias", 6 * d);
        w->head = matrix(&o, "head.head.weight", d, w->per), w->head_b = row_of(&o, "head.head.bias", w->per);
        w->head_mod = row_of(&o, "head.modulation", 2 * d);
        w->blocks = (block *)calloc((size_t)w->layers + 1, sizeof(block));
        if (!w->blocks) refuse(&o, "out of memory");
    }
    for (int l = 0; !o.bad && l < w->layers; l++) {
        block *b = &w->blocks[l];
        int d = w->d;
        for (int kind = 0; kind < KINDS; kind++) {
            int in = kind == DOWN ? w->ff : d, out = kind == UP ? w->ff : d;
            snprintf(name, sizeof(name), "blocks.%d.%s.weight", l, KIND_NAME[kind]);
            b->w[kind] = matrix(&o, name, in, out);
            snprintf(name, sizeof(name), "blocks.%d.%s.bias", l, KIND_NAME[kind]);
            b->bias[kind] = row_of(&o, name, out);
            if (l < w->first) continue;
            b->a[kind] = w->n_p;
            b->b[kind] = w->n_p + (size_t)w->rank * (size_t)in;
            w->n_p += (size_t)w->rank * ((size_t)in + (size_t)out);
        }
        static const char *const rows[4] = {"self_attn.norm_q", "self_attn.norm_k", "cross_attn.norm_q", "cross_attn.norm_k"};
        float **into[4] = {&b->q_norm, &b->k_norm, &b->cq_norm, &b->ck_norm};
        for (int i = 0; i < 4; i++) {
            snprintf(name, sizeof(name), "blocks.%d.%s.weight", l, rows[i]);
            *into[i] = row_of(&o, name, d);
        }
        snprintf(name, sizeof(name), "blocks.%d.modulation", l);
        b->mod = row_of(&o, name, 6 * d);
        /* all blocks even out before they look at the text, or none does */
        if (there(&o, "blocks.0.norm3.weight")) {
            snprintf(name, sizeof(name), "blocks.%d.norm3.weight", l);
            b->n3_w = row_of(&o, name, d);
            snprintf(name, sizeof(name), "blocks.%d.norm3.bias", l);
            b->n3_b = row_of(&o, name, d);
        }
    }
    for (int i = 0; !o.bad && i < count; i++) {
        const char *full = an_st_at(w->file, i)->name;
        if (!o.used[i] && strncmp(full, o.prefix, strlen(o.prefix)) == 0)
            refuse(&o, "the model has a part, %s, that this engine does not know and would leave out", full);
    }
    free(o.used);

    /* memory */
    if (!o.bad) {
        size_t n = (size_t)w->cap, d = (size_t)w->d, ff = (size_t)w->ff, tn = (size_t)w->text_n, most = (size_t)w->most, half = (size_t)w->hd / 2;
        size_t learning = (size_t)(w->layers - w->first), limit = opts->keep ? opts->keep : 8192;
        int widest = imax(imax(w->d, w->ff), imax(w->text_d, w->per)), threads = opts->threads > 0 ? opts->threads : (an_online_cores() + 1) / 2;
        /* a strip of places times all that they look at is never more than this */
        size_t looks = (size_t)imax(8 * w->most, STRIP_NUMBERS), heads_packed = 2 * an_tk_strips(w->hd, w->most) + an_tk_strips(w->most, w->hd);
        w->per_block = by(n, 8 * d + ff) + 2 * tn * d;
        w->remake = by(by(learning, w->per_block), sizeof(float)) > by(limit, 1048576);
        w->pool = an_pool_new(threads);
        if (!w->pool) refuse(&o, "cannot start %d threads", threads);
        w->p = floats(&o, w->n_p), w->grad = floats(&o, w->n_p), w->m1 = floats(&o, w->n_p), w->m2 = floats(&o, w->n_p);
        w->ins = floats(&o, by(by(learning, n), d));
        if (!w->remake) w->store = floats(&o, by(learning, w->per_block));
        w->loose_mem = floats(&o, w->per_block);
        if (w->loose_mem) w->loose = kept_in(w, w->loose_mem);
        w->x = floats(&o, n * d), w->n1 = floats(&o, n * d), w->a = floats(&o, n * d), w->dn = floats(&o, n * d), w->dx = floats(&o, n * d);
        w->qn = floats(&o, most * d), w->kn = floats(&o, most * d), w->go = floats(&o, most * d);
        w->gq = floats(&o, most * d), w->gk = floats(&o, most * d), w->gv = floats(&o, most * d);
        w->act = floats(&o, by(n, ff)), w->gact = floats(&o, by(n, ff)), w->gu = floats(&o, by(n, ff));
        w->ctx_in = floats(&o, tn * (size_t)w->text_d), w->ctx_mid = floats(&o, tn * d), w->ctx = floats(&o, tn * d);
        w->ctxp = floats(&o, an_tk_strips(w->d, w->text_n)), w->xp = floats(&o, an_tk_strips(widest, w->most));
        w->tok = floats(&o, n * (size_t)w->per), w->ans = floats(&o, n * (size_t)w->per), w->gans = floats(&o, n * (size_t)w->per);
        w->cosv = floats(&o, n * half), w->sinv = floats(&o, n * half);
        w->ht = floats(&o, (size_t)w->rank * most), w->dht = floats(&o, (size_t)w->rank * most);
        w->e = floats(&o, d), w->e0 = floats(&o, 6 * d), w->emod = floats(&o, 6 * d), w->hrow = floats(&o, 2 * d);
        w->row = floats(&o, (size_t)imax(w->freq, w->d));
        w->dbl = (double *)calloc((size_t)w->freq + 8 * d, sizeof(double));
        if (!w->dbl) refuse(&o, "out of memory");
        if (w->pool && (an_pool_reserve(w->pool, 2, looks * sizeof(float)) != 0 || an_pool_reserve(w->pool, 3, looks * sizeof(float)) != 0 ||
                        an_pool_reserve(w->pool, 4, looks * sizeof(float)) != 0 || an_pool_reserve(w->pool, 5, heads_packed * sizeof(float)) != 0 ||
                        an_pool_reserve(w->pool, 6, an_tk_strips(longest_strip(w->cap, w->text_n), w->hd) * sizeof(float)) != 0))
            refuse(&o, "not enough memory to train this model on clips of %d places", w->cap);
    }
    if (o.bad) {
        an_wan_close(w);
        return NULL;
    }
    /* every adapter starts as no change at all: A by chance, B nothing */
    uint64_t state = 0x6d656469ull + opts->seed;
    for (int l = w->first; l < w->layers; l++)
        for (int kind = 0; kind < KINDS; kind++) {
            float *a = w->p + w->blocks[l].a[kind];
            for (size_t i = 0; i < (size_t)w->rank * (size_t)w->blocks[l].w[kind].in; i++) a[i] = SPREAD * bell(&state);
        }
    if (opts->from && go_on(w, opts->from, err, errlen) != 0) {
        an_wan_close(w);
        return NULL;
    }
    return w;
}

void an_wan_close(an_wan *w)
{
    if (!w) return;
    for (int l = 0; w->blocks && l < w->layers; l++) {
        block *b = &w->blocks[l];
        for (int kind = 0; kind < KINDS; kind++) free(b->bias[kind]);
        free(b->mod), free(b->q_norm), free(b->k_norm), free(b->cq_norm), free(b->ck_norm), free(b->n3_w), free(b->n3_b);
    }
    free(w->blocks);
    free(w->patch_b), free(w->text0_b), free(w->text2_b), free(w->time0_b), free(w->time2_b), free(w->timep_b), free(w->head_b), free(w->head_mod);
    free(w->p), free(w->grad), free(w->m1), free(w->m2), free(w->ins), free(w->store), free(w->loose_mem);
    free(w->x), free(w->n1), free(w->a), free(w->dn), free(w->dx);
    free(w->qn), free(w->kn), free(w->go), free(w->gq), free(w->gk), free(w->gv);
    free(w->act), free(w->gact), free(w->gu), free(w->ctx_in), free(w->ctx_mid), free(w->ctx), free(w->ctxp), free(w->xp);
    free(w->tok), free(w->ans), free(w->gans), free(w->cosv), free(w->sinv), free(w->ht), free(w->dht);
    free(w->e), free(w->e0), free(w->emod), free(w->hrow), free(w->row), free(w->dbl);
    an_pool_free(w->pool);
    an_st_close(w->file);
    free(w);
}
