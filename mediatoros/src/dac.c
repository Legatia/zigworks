/* The sound codec of a speech model. See dac.h.
 *
 * The arithmetic is tkernel.h's: a convolution is laid out as one matrix
 * multiplication, the columns of the sound a few at a time, on all threads. */
#include "dac.h"

#include "mediatoros/caps.h"
#include "sound.h"
#include "tkernel.h"

#include <limits.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define NC 16         /* columns in one strip of tkernel.h's matrices */
#define MOST_BLOCKS 8 /* the codec has four */
#define MOST_BOOKS 32 /* and two */
#define UNITS 3
/* What a weights file may ask for. The numbers below are worked out of the
 * file's layers, and a file can be made to say anything: with these two no
 * length of sound in here comes near what an int holds. */
#define MOST_HOP 16384  /* samples to one step of codes; the codec has 320 */
#define MOST_REACH 256  /* steps of codes to either side that a sample depends on */

static int imin(int a, int b) { return a < b ? a : b; }

typedef struct {
    int out, in, taps, stride, pad, dilation;
    float *a; /* out rows of taps * in: tap after tap, each the weights for every channel in */
    float *bias;
} conv;

/* A convolution backwards, which makes `stride` samples of one: its taps are
 * twice its stride, so every sample out comes of two samples in. */
typedef struct {
    int out, in, stride, pad;
    float *a; /* for each place in a stride: out rows of 2 * in, for the sample in and the one before it */
    float *bias;
} upconv;

typedef struct {
    int ch;
    float *alpha, *inv;
} snake;

typedef struct {
    snake s1, s2;
    conv c1, c2;
} unit;

typedef struct {
    unit u[UNITS];
    snake s;
    conv down;
} enc_block;

typedef struct {
    snake s;
    upconv up;
    unit u[UNITS];
} dec_block;

typedef struct {
    conv in, out;
    float *book;  /* size rows of dim */
    double *even; /* each row brought to length 1 */
} book;

struct an_dac {
    an_pool *pool;
    int hop, n_books, book_size, book_dim, latent, n_enc, n_dec;
    int context; /* steps of codes that sound depends on, to either side */
    long rate;
    conv enc_first, enc_last, dec_first, dec_last;
    snake enc_s, dec_s;
    enc_block enc[MOST_BLOCKS];
    dec_block dec[MOST_BLOCKS];
    book books[MOST_BOOKS];
};

/* ---------- the weights -------------------------------------------------- */

typedef struct {
    const an_pth *w;
    char why[300];
} loader;

static int lfail(loader *l, const char *fmt, const char *name)
{
    if (!l->why[0]) snprintf(l->why, sizeof(l->why), fmt, name);
    return -1;
}

static const an_pth_tensor *tensor(const loader *l, const char *base, const char *end)
{
    char name[260];
    snprintf(name, sizeof(name), "%s%s", base, end);
    return an_pth_find(l->w, name);
}

/* A layer's weights are stored as a direction and a length for each row
 * (the first index), in one of two ways of naming them, or plainly. */
static int weight(loader *l, const char *base, const an_pth_tensor **g, const an_pth_tensor **v)
{
    int plain = 0;
    *g = tensor(l, base, ".weight_g"), *v = tensor(l, base, ".weight_v");
    if (!*v && !*g) *g = tensor(l, base, ".parametrizations.weight.original0"), *v = tensor(l, base, ".parametrizations.weight.original1");
    if (!*v && !*g) *v = tensor(l, base, ".weight"), plain = 1;
    if (!*v || (!plain && !*g) || (*v)->dims != 3 || (*v)->count == 0 || (*g && (*g)->count != (size_t)(*v)->shape[0]))
        return lfail(l, "the weights file has no layer %s of the kind a sound codec has", base);
    return 0;
}

static int has_layer(const loader *l, const char *base)
{
    return tensor(l, base, ".weight_v") || tensor(l, base, ".parametrizations.weight.original1") || tensor(l, base, ".weight");
}

/* scale[row]: what each number of that row is multiplied by. */
static double *scales(const an_pth_tensor *g, const an_pth_tensor *v)
{
    int rows = v->shape[0];
    size_t each = v->count / (size_t)rows;
    double *s = (double *)malloc((size_t)rows * sizeof(double));
    if (!s) return NULL;
    for (int r = 0; r < rows; r++) {
        double sum = 0;
        for (size_t i = 0; i < each; i++) sum += (double)v->data[(size_t)r * each + i] * (double)v->data[(size_t)r * each + i];
        s[r] = !g ? 1.0 : sum > 0 ? (double)g->data[r] / sqrt(sum) : 0.0;
    }
    return s;
}

static float *bias_of(loader *l, const char *base, int n)
{
    const an_pth_tensor *b = tensor(l, base, ".bias");
    float *out;
    if (!b || b->count != (size_t)n) {
        lfail(l, "the weights file has no layer %s of the kind a sound codec has", base);
        return NULL;
    }
    out = (float *)malloc((size_t)n * sizeof(float));
    if (out) memcpy(out, b->data, (size_t)n * sizeof(float));
    else lfail(l, "out of memory%s", "");
    return out;
}

/* stride 0: taps are twice the stride, as where the codec steps down. */
static int load_conv(loader *l, const char *base, conv *c, int stride, int dilation)
{
    const an_pth_tensor *g, *v;
    double *s;
    if (weight(l, base, &g, &v) != 0) return -1;
    c->out = v->shape[0], c->in = v->shape[1], c->taps = v->shape[2], c->dilation = dilation;
    /* the size first: what follows multiplies with it */
    if ((double)c->taps * c->in > 1e6 || c->out > 100000) return lfail(l, "the layer %s of the weights file is too large", base);
    if (stride == 0) {
        if (c->taps % 2 != 0) return lfail(l, "the weights file has no layer %s of the kind a sound codec has", base);
        c->stride = c->taps / 2, c->pad = (c->stride + 1) / 2;
    } else {
        if (c->taps % 2 != 1) return lfail(l, "the weights file has no layer %s of the kind a sound codec has", base);
        c->stride = 1, c->pad = dilation * (c->taps - 1) / 2; /* the taps are a million at most, and the dilation is 9 at most */
    }
    s = scales(g, v);
    c->a = (float *)malloc((size_t)c->out * c->taps * c->in * sizeof(float));
    c->bias = bias_of(l, base, c->out);
    if (!s || !c->a || !c->bias) {
        free(s);
        return lfail(l, "out of memory%s", "");
    }
    /* the direction, times the length it is to have over the length it has */
    for (int o = 0; o < c->out; o++)
        for (int i = 0; i < c->in; i++)
            for (int k = 0; k < c->taps; k++)
                c->a[((size_t)o * c->taps + k) * c->in + i] = (float)((double)v->data[((size_t)o * c->in + i) * c->taps + k] * s[o]);
    free(s);
    return 0;
}

static int load_up(loader *l, const char *base, upconv *u)
{
    const an_pth_tensor *g, *v;
    double *s;
    int taps;
    size_t k2;
    if (weight(l, base, &g, &v) != 0) return -1;
    u->in = v->shape[0], u->out = v->shape[1], taps = v->shape[2];
    if (taps % 2 != 0 || taps < 2) return lfail(l, "the weights file has no layer %s of the kind a sound codec has", base);
    u->stride = taps / 2, u->pad = (u->stride + 1) / 2;
    if ((double)u->in * 2 > 1e6 || u->out > 100000) return lfail(l, "the layer %s of the weights file is too large", base);
    k2 = (size_t)2 * u->in;
    s = scales(g, v);
    u->a = (float *)malloc((size_t)u->stride * u->out * k2 * sizeof(float));
    u->bias = bias_of(l, base, u->out);
    if (!s || !u->a || !u->bias) {
        free(s);
        return lfail(l, "out of memory%s", "");
    }
    for (int i = 0; i < u->in; i++)
        for (int o = 0; o < u->out; o++)
            for (int k = 0; k < taps; k++) {
                float w = (float)((double)v->data[((size_t)i * u->out + o) * taps + k] * s[i]);
                int r = k % u->stride;
                u->a[((size_t)r * u->out + o) * k2 + (k < u->stride ? 0 : u->in) + i] = w;
            }
    free(s);
    return 0;
}

static int load_snake(loader *l, const char *name, snake *s, int ch)
{
    const an_pth_tensor *a = an_pth_find(l->w, name);
    if (!a || a->count != (size_t)ch) return lfail(l, "the weights file has no %s of the kind a sound codec has", name);
    s->ch = ch;
    s->alpha = (float *)malloc((size_t)ch * sizeof(float));
    s->inv = (float *)malloc((size_t)ch * sizeof(float));
    if (!s->alpha || !s->inv) return lfail(l, "out of memory%s", "");
    for (int c = 0; c < ch; c++) s->alpha[c] = a->data[c], s->inv[c] = 1.0f / (a->data[c] + 1e-9f);
    return 0;
}

static int load_unit(loader *l, const char *base, unit *u, int ch, int dilation)
{
    char name[220];
    snprintf(name, sizeof(name), "%s.block.0.alpha", base);
    if (load_snake(l, name, &u->s1, ch) != 0) return -1;
    snprintf(name, sizeof(name), "%s.block.1", base);
    if (load_conv(l, name, &u->c1, 1, dilation) != 0) return -1;
    snprintf(name, sizeof(name), "%s.block.2.alpha", base);
    if (load_snake(l, name, &u->s2, u->c1.out) != 0) return -1;
    snprintf(name, sizeof(name), "%s.block.3", base);
    if (load_conv(l, name, &u->c2, 1, 1) != 0) return -1;
    if (u->c1.in != ch || u->c2.in != u->c1.out || u->c2.out != ch) return lfail(l, "the layers of %s in the weights file do not fit each other", base);
    return 0;
}

static void free_conv(conv *c)
{
    free(c->a);
    free(c->bias);
}

static void free_snake(snake *s)
{
    free(s->alpha);
    free(s->inv);
}

static void free_unit(unit *u)
{
    free_snake(&u->s1), free_snake(&u->s2);
    free_conv(&u->c1), free_conv(&u->c2);
}

void an_dac_free(an_dac *d)
{
    if (!d) return;
    free_conv(&d->enc_first), free_conv(&d->enc_last), free_conv(&d->dec_first), free_conv(&d->dec_last);
    free_snake(&d->enc_s), free_snake(&d->dec_s);
    for (int i = 0; i < MOST_BLOCKS; i++) {
        for (int j = 0; j < UNITS; j++) free_unit(&d->enc[i].u[j]), free_unit(&d->dec[i].u[j]);
        free_snake(&d->enc[i].s), free_snake(&d->dec[i].s);
        free_conv(&d->enc[i].down);
        free(d->dec[i].up.a);
        free(d->dec[i].up.bias);
    }
    for (int i = 0; i < MOST_BOOKS; i++) {
        free_conv(&d->books[i].in), free_conv(&d->books[i].out);
        free(d->books[i].book);
        free(d->books[i].even);
    }
    an_pool_free(d->pool);
    free(d);
}

/* One more layer that makes the steps longer: *hop times its stride, which
 * is refused where it is more than any codec has. Asked layer by layer, so
 * that the product is never a number that does not fit. */
static int longer(loader *l, int64_t *hop, int stride)
{
    if (stride < 1 || *hop * stride > MOST_HOP) /* a stride fits an int, and *hop is no more than MOST_HOP */
        return lfail(l, "the weights file is of a codec with more samples to a step than this one takes%s", "");
    *hop *= stride;
    return 0;
}

static int load(loader *l, an_dac *d)
{
    static const int DILATION[UNITS] = {1, 3, 9};
    char name[200];
    long numbers[4];
    int ch;
    int64_t enc_hop = 1, dec_hop = 1;
    double reach, per_step;
    /* sound to codes */
    if (load_conv(l, "encoder.block.0", &d->enc_first, 1, 1) != 0) return -1;
    if (d->enc_first.in != 1) return lfail(l, "the weights file is of a codec for more than one channel of sound%s", "");
    ch = d->enc_first.out;
    for (d->n_enc = 0;; d->n_enc++) {
        enc_block *b = &d->enc[d->n_enc];
        snprintf(name, sizeof(name), "encoder.block.%d.block.4", d->n_enc + 1);
        if (!has_layer(l, name)) break;
        if (d->n_enc == MOST_BLOCKS) return lfail(l, "the weights file is of a codec with more steps than this one knows%s", "");
        for (int j = 0; j < UNITS; j++) {
            snprintf(name, sizeof(name), "encoder.block.%d.block.%d", d->n_enc + 1, j);
            if (load_unit(l, name, &b->u[j], ch, DILATION[j]) != 0) return -1;
        }
        snprintf(name, sizeof(name), "encoder.block.%d.block.3.alpha", d->n_enc + 1);
        if (load_snake(l, name, &b->s, ch) != 0) return -1;
        snprintf(name, sizeof(name), "encoder.block.%d.block.4", d->n_enc + 1);
        if (load_conv(l, name, &b->down, 0, 1) != 0) return -1;
        if (b->down.in != ch) return lfail(l, "the layers of %s in the weights file do not fit each other", name);
        ch = b->down.out;
        if (longer(l, &enc_hop, b->down.stride) != 0) return -1;
    }
    if (d->n_enc < 1) return lfail(l, "the weights file is not that of a sound codec of this kind%s", "");
    snprintf(name, sizeof(name), "encoder.block.%d.alpha", d->n_enc + 1);
    if (load_snake(l, name, &d->enc_s, ch) != 0) return -1;
    snprintf(name, sizeof(name), "encoder.block.%d", d->n_enc + 2);
    if (load_conv(l, name, &d->enc_last, 1, 1) != 0) return -1;
    if (d->enc_last.in != ch) return lfail(l, "the layers of %s in the weights file do not fit each other", name);
    d->latent = d->enc_last.out;
    /* the code books */
    for (d->n_books = 0;; d->n_books++) {
        book *b = &d->books[d->n_books];
        const an_pth_tensor *t;
        snprintf(name, sizeof(name), "quantizer.quantizers.%d.codebook.weight", d->n_books);
        if (!(t = an_pth_find(l->w, name))) break;
        if (d->n_books == MOST_BOOKS) return lfail(l, "the weights file is of a codec with more code books than this one knows%s", "");
        if (t->dims != 2 || t->shape[0] < 1 || t->shape[1] < 1 || (d->n_books && (t->shape[0] != d->book_size || t->shape[1] != d->book_dim)))
            return lfail(l, "the code book %s of the weights file is of no kind this knows", name);
        d->book_size = t->shape[0], d->book_dim = t->shape[1];
        b->book = (float *)malloc(t->count * sizeof(float));
        b->even = (double *)malloc(t->count * sizeof(double));
        if (!b->book || !b->even) return lfail(l, "out of memory%s", "");
        memcpy(b->book, t->data, t->count * sizeof(float));
        for (int r = 0; r < d->book_size; r++) {
            double sum = 0, len;
            for (int k = 0; k < d->book_dim; k++) sum += (double)t->data[(size_t)r * d->book_dim + k] * (double)t->data[(size_t)r * d->book_dim + k];
            len = sqrt(sum) > 1e-12 ? sqrt(sum) : 1e-12;
            for (int k = 0; k < d->book_dim; k++) b->even[(size_t)r * d->book_dim + k] = (double)t->data[(size_t)r * d->book_dim + k] / len;
        }
        snprintf(name, sizeof(name), "quantizer.quantizers.%d.in_proj", d->n_books);
        if (load_conv(l, name, &b->in, 1, 1) != 0) return -1;
        snprintf(name, sizeof(name), "quantizer.quantizers.%d.out_proj", d->n_books);
        if (load_conv(l, name, &b->out, 1, 1) != 0) return -1;
        if (b->in.in != d->latent || b->in.out != d->book_dim || b->in.taps != 1 || b->out.in != d->book_dim || b->out.out != d->latent || b->out.taps != 1)
            return lfail(l, "the layers of %s in the weights file do not fit each other", name);
    }
    if (d->n_books < 1) return lfail(l, "the weights file has no code books: it is not that of a sound codec of this kind%s", "");
    /* codes to sound */
    if (load_conv(l, "decoder.model.0", &d->dec_first, 1, 1) != 0) return -1;
    if (d->dec_first.in != d->latent) return lfail(l, "the layers of %s in the weights file do not fit each other", "decoder.model.0");
    ch = d->dec_first.out;
    reach = (double)d->dec_first.pad, per_step = 1;
    for (d->n_dec = 0;; d->n_dec++) {
        dec_block *b = &d->dec[d->n_dec];
        snprintf(name, sizeof(name), "decoder.model.%d.block.1", d->n_dec + 1);
        if (!has_layer(l, name)) break;
        if (d->n_dec == MOST_BLOCKS) return lfail(l, "the weights file is of a codec with more steps than this one knows%s", "");
        snprintf(name, sizeof(name), "decoder.model.%d.block.0.alpha", d->n_dec + 1);
        if (load_snake(l, name, &b->s, ch) != 0) return -1;
        snprintf(name, sizeof(name), "decoder.model.%d.block.1", d->n_dec + 1);
        if (load_up(l, name, &b->up) != 0) return -1;
        if (b->up.in != ch) return lfail(l, "the layers of %s in the weights file do not fit each other", name);
        ch = b->up.out;
        reach += 1 / per_step;
        per_step *= b->up.stride;
        if (longer(l, &dec_hop, b->up.stride) != 0) return -1;
        for (int j = 0; j < UNITS; j++) {
            snprintf(name, sizeof(name), "decoder.model.%d.block.%d", d->n_dec + 1, j + 2);
            if (load_unit(l, name, &b->u[j], ch, DILATION[j]) != 0) return -1;
            reach += (b->u[j].c1.pad + b->u[j].c2.pad) / per_step;
        }
    }
    snprintf(name, sizeof(name), "decoder.model.%d.alpha", d->n_dec + 1);
    if (d->n_dec < 1 || load_snake(l, name, &d->dec_s, ch) != 0) return lfail(l, "the weights file is not that of a sound codec of this kind%s", "");
    snprintf(name, sizeof(name), "decoder.model.%d", d->n_dec + 2);
    if (load_conv(l, name, &d->dec_last, 1, 1) != 0) return -1;
    if (d->dec_last.in != ch || d->dec_last.out != 1) return lfail(l, "the layers of %s in the weights file do not fit each other", name);
    reach += d->dec_last.pad / per_step;
    if (enc_hop != dec_hop) return lfail(l, "the weights file is of a codec that does not give back as many samples as it takes%s", "");
    if (!(reach <= MOST_REACH)) return lfail(l, "the weights file is of a codec whose layers reach further than this one takes%s", "");
    d->hop = (int)enc_hop;
    d->context = (int)ceil(reach) + 2;
    if (an_pth_numbers(l->w, "sample_rate", numbers, 4) != 1 || numbers[0] < 1000 || numbers[0] > 768000)
        return lfail(l, "the weights file does not say how many samples a second its sound has%s", "");
    d->rate = numbers[0];
    return 0;
}

an_dac *an_dac_new(const an_pth *weights, int threads, char *err, size_t errlen)
{
    an_dac *d = (an_dac *)calloc(1, sizeof(*d));
    loader l;
    memset(&l, 0, sizeof(l));
    l.w = weights;
    if (!d) lfail(&l, "out of memory%s", "");
    else if (load(&l, d) == 0) {
        if (threads <= 0) threads = (an_online_cores() + 1) / 2;
        d->pool = an_pool_new(threads < 1 ? 1 : threads);
        if (!d->pool) lfail(&l, "the threads for the sound codec could not be started%s", "");
    }
    if (l.why[0]) {
        if (err && errlen) snprintf(err, errlen, "%s", l.why);
        an_dac_free(d);
        return NULL;
    }
    return d;
}

an_dac *an_dac_open(const char *path, int threads, char *err, size_t errlen)
{
    an_pth *w = an_pth_open(path, err, errlen);
    an_dac *d;
    char why[300];
    if (!w) return NULL;
    d = an_dac_new(w, threads, why, sizeof(why));
    an_pth_free(w);
    if (!d && err && errlen) snprintf(err, errlen, "%.200s: %s", path, why);
    return d;
}

int an_dac_hop(const an_dac *d) { return d->hop; }
int an_dac_books(const an_dac *d) { return d->n_books; }
int an_dac_book_size(const an_dac *d) { return d->book_size; }
long an_dac_rate(const an_dac *d) { return d->rate; }

/* ---------- the layers at work ------------------------------------------- */

/* Sound on its way through: ch rows of n numbers. */
typedef struct {
    float *x;
    int ch, n;
} act;

static int act_new(act *a, int ch, int n)
{
    a->ch = ch, a->n = n;
    a->x = (float *)malloc(((size_t)ch * (size_t)(n > 0 ? n : 1)) * sizeof(float));
    return a->x ? 0 : -1;
}

/* As many columns at a time as keep a worker's piece of the sound near it. */
static int columns(int k)
{
    int cols = 262144 / (k > 0 ? k : 1) / NC * NC;
    return cols < NC ? NC : cols > 1024 ? 1024 : cols;
}

typedef struct {
    an_pool *pool;
    const conv *c;
    const float *x;
    float *y;
    int n_in, n_out, cols;
} conv_job;

static void conv_item(void *arg, int item, int worker)
{
    const conv_job *j = (const conv_job *)arg;
    const conv *c = j->c;
    int k_all = c->taps * c->in, j0 = item * j->cols, cols = imin(j->cols, j->n_out - j0);
    float *bp = (float *)an_pool_scratch(j->pool, worker, 0);
    for (int s0 = 0; s0 < cols; s0 += NC) {
        float *strip = bp + (size_t)(s0 / NC) * k_all * NC;
        int live = imin(NC, cols - s0);
        for (int k = 0; k < c->taps; k++) {
            int64_t t0 = (int64_t)(j0 + s0) * c->stride + (int64_t)k * c->dilation - c->pad;
            for (int i = 0; i < c->in; i++) {
                float *dst = strip + ((size_t)k * c->in + i) * NC;
                const float *src = j->x + (size_t)i * j->n_in;
                if (c->stride == 1 && live == NC && t0 >= 0 && t0 + NC <= j->n_in) memcpy(dst, src + t0, NC * sizeof(float));
                else
                    for (int q = 0; q < NC; q++) {
                        int64_t t = t0 + (int64_t)q * c->stride;
                        dst[q] = q < live && t >= 0 && t < j->n_in ? src[t] : 0.0f;
                    }
            }
        }
    }
    an_tk_gemm(c->out, cols, k_all, c->a, k_all, bp, j->y + j0, j->n_out, 0);
    for (int o = 0; o < c->out; o++) {
        float *row = j->y + (size_t)o * j->n_out + j0, b = c->bias[o];
        for (int q = 0; q < cols; q++) row[q] += b;
    }
}

static int conv_run(an_dac *d, const conv *c, const act *in, act *out)
{
    conv_job j;
    int64_t span = (int64_t)in->n + 2 * (int64_t)c->pad - (int64_t)c->dilation * (c->taps - 1) - 1;
    int n_out = span < 0 ? 0 : span / c->stride < INT_MAX ? (int)(span / c->stride) + 1 : -1;
    out->x = NULL;
    if (n_out < 0 || act_new(out, c->out, n_out) != 0) return -1; /* longer than an int counts: nothing in here is */
    if (n_out == 0) return 0;
    j.pool = d->pool, j.c = c, j.x = in->x, j.y = out->x, j.n_in = in->n, j.n_out = n_out, j.cols = columns(c->taps * c->in);
    if (an_pool_reserve(d->pool, 0, (size_t)j.cols * c->taps * c->in * sizeof(float)) != 0) {
        free(out->x);
        out->x = NULL;
        return -1;
    }
    an_pool_run(d->pool, (n_out + j.cols - 1) / j.cols, conv_item, &j);
    return 0;
}

typedef struct {
    an_pool *pool;
    const upconv *u;
    const float *x;
    float *y;
    int n_in, n_out, cols;
} up_job;

/* Sample q of the sound that goes in and the one before it make the samples
 * q * stride .. q * stride + stride - 1 of what comes out, before the ends
 * are cut off. */
static void up_item(void *arg, int item, int worker)
{
    const up_job *j = (const up_job *)arg;
    const upconv *u = j->u;
    int k2 = 2 * u->in, q0 = item * j->cols, cols = imin(j->cols, j->n_in + 1 - q0);
    float *bp = (float *)an_pool_scratch(j->pool, worker, 0), *tmp = (float *)an_pool_scratch(j->pool, worker, 1);
    for (int s0 = 0; s0 < cols; s0 += NC) {
        float *strip = bp + (size_t)(s0 / NC) * k2 * NC;
        int live = imin(NC, cols - s0);
        for (int i = 0; i < u->in; i++) {
            const float *src = j->x + (size_t)i * j->n_in;
            float *now = strip + (size_t)i * NC, *before = strip + ((size_t)u->in + i) * NC;
            for (int q = 0; q < NC; q++) {
                int t = q0 + s0 + q;
                now[q] = q < live && t < j->n_in ? src[t] : 0.0f;
                before[q] = q < live && t >= 1 && t - 1 < j->n_in ? src[t - 1] : 0.0f;
            }
        }
    }
    for (int r = 0; r < u->stride; r++) {
        an_tk_gemm(u->out, cols, k2, u->a + (size_t)r * u->out * k2, k2, bp, tmp, j->cols, 0);
        for (int o = 0; o < u->out; o++) {
            float *row = j->y + (size_t)o * j->n_out, b = u->bias[o];
            const float *got = tmp + (size_t)o * j->cols;
            for (int q = 0; q < cols; q++) {
                int64_t p = (int64_t)(q0 + q) * u->stride + r - u->pad;
                if (p >= 0 && p < j->n_out) row[p] = got[q] + b;
            }
        }
    }
}

static int up_run(an_dac *d, const upconv *u, const act *in, act *out)
{
    up_job j;
    int64_t n_out = ((int64_t)in->n + 1) * u->stride - 2 * (int64_t)u->pad;
    out->x = NULL;
    if (in->n < 1 || n_out < 1) return act_new(out, u->out, 0);
    if (n_out > INT_MAX || act_new(out, u->out, (int)n_out) != 0) return -1; /* longer than an int counts: nothing in here is */
    j.pool = d->pool, j.u = u, j.x = in->x, j.y = out->x, j.n_in = in->n, j.n_out = (int)n_out, j.cols = columns(2 * u->in);
    if (an_pool_reserve(d->pool, 0, (size_t)j.cols * 2 * u->in * sizeof(float)) != 0 || an_pool_reserve(d->pool, 1, (size_t)j.cols * u->out * sizeof(float)) != 0) {
        free(out->x);
        out->x = NULL;
        return -1;
    }
    an_pool_run(d->pool, (in->n + 1 + j.cols - 1) / j.cols, up_item, &j);
    return 0;
}

typedef struct {
    const snake *s;
    float *x;
    int n;
} snake_job;

/* x + sin(alpha x)^2 / alpha, each channel with an alpha of its own */
static void snake_item(void *arg, int item, int worker)
{
    const snake_job *j = (const snake_job *)arg;
    float *row = j->x + (size_t)item * j->n, a = j->s->alpha[item], inv = j->s->inv[item];
    (void)worker;
    for (int t = 0; t < j->n; t++) {
        float s = sinf(a * row[t]);
        row[t] = row[t] + inv * (s * s);
    }
}

static void snake_run(an_dac *d, const snake *s, act *x)
{
    snake_job j;
    j.s = s, j.x = x->x, j.n = x->n;
    if (x->n > 0) an_pool_run(d->pool, x->ch, snake_item, &j);
}

/* What came in, plus what two convolutions make of it. */
static int unit_run(an_dac *d, const unit *u, act *x)
{
    act a, b, c;
    size_t all = (size_t)x->ch * (size_t)x->n;
    if (act_new(&a, x->ch, x->n) != 0) return -1;
    memcpy(a.x, x->x, all * sizeof(float));
    snake_run(d, &u->s1, &a);
    if (conv_run(d, &u->c1, &a, &b) != 0) {
        free(a.x);
        return -1;
    }
    free(a.x);
    snake_run(d, &u->s2, &b);
    if (conv_run(d, &u->c2, &b, &c) != 0) {
        free(b.x);
        return -1;
    }
    free(b.x);
    for (size_t i = 0; i < all; i++) x->x[i] += c.x[i];
    free(c.x);
    return 0;
}

/* Replaces x by what a layer makes of it. */
static int step_conv(an_dac *d, const conv *c, act *x)
{
    act y;
    if (conv_run(d, c, x, &y) != 0) return -1;
    free(x->x);
    *x = y;
    return 0;
}

/* Samples to what the code books are asked about: latent rows, a column for each step. */
static int encoder(an_dac *d, const float *sound, int n, act *z)
{
    if (act_new(z, 1, n) != 0) return -1;
    memcpy(z->x, sound, (size_t)n * sizeof(float));
    if (step_conv(d, &d->enc_first, z) != 0) goto oom;
    for (int i = 0; i < d->n_enc; i++) {
        for (int j = 0; j < UNITS; j++)
            if (unit_run(d, &d->enc[i].u[j], z) != 0) goto oom;
        snake_run(d, &d->enc[i].s, z);
        if (step_conv(d, &d->enc[i].down, z) != 0) goto oom;
    }
    snake_run(d, &d->enc_s, z);
    if (step_conv(d, &d->enc_last, z) != 0) goto oom;
    return 0;
oom:
    free(z->x);
    z->x = NULL;
    return -1;
}

/* And back: z is used up. */
static int decoder(an_dac *d, act *z)
{
    if (step_conv(d, &d->dec_first, z) != 0) goto oom;
    for (int i = 0; i < d->n_dec; i++) {
        act y;
        snake_run(d, &d->dec[i].s, z);
        if (up_run(d, &d->dec[i].up, z, &y) != 0) goto oom;
        free(z->x);
        *z = y;
        for (int j = 0; j < UNITS; j++)
            if (unit_run(d, &d->dec[i].u[j], z) != 0) goto oom;
    }
    snake_run(d, &d->dec_s, z);
    if (step_conv(d, &d->dec_last, z) != 0) goto oom;
    for (int t = 0; t < z->n; t++) z->x[t] = tanhf(z->x[t]);
    return 0;
oom:
    free(z->x);
    z->x = NULL;
    return -1;
}

/* ---------- the code books ----------------------------------------------- */

/* The nearest entry of each book in turn, each for what the books before it
 * left over. Both are brought to length 1 before they are compared. */
static int to_codes(an_dac *d, act *z, int *codes, int steps)
{
    for (int b = 0; b < d->n_books; b++) {
        const book *bk = &d->books[b];
        act e, picked, back;
        int dim = d->book_dim;
        if (conv_run(d, &bk->in, z, &e) != 0) return -1;
        if (act_new(&picked, dim, z->n) != 0) {
            free(e.x);
            return -1;
        }
        for (int t = 0; t < z->n; t++) {
            double v[64], sum = 0, len, ee = 0, best = 0;
            int at = 0;
            for (int k = 0; k < dim; k++) v[k] = (double)e.x[(size_t)k * e.n + t], sum += v[k] * v[k];
            len = sqrt(sum) > 1e-12 ? sqrt(sum) : 1e-12;
            for (int k = 0; k < dim; k++) v[k] /= len, ee += v[k] * v[k];
            for (int r = 0; r < d->book_size; r++) {
                const double *u = bk->even + (size_t)r * dim;
                double dot = 0, uu = 0, dist;
                for (int k = 0; k < dim; k++) dot += v[k] * u[k], uu += u[k] * u[k];
                dist = ee - 2 * dot + uu;
                if (r == 0 || dist < best) best = dist, at = r;
            }
            if (t < steps) codes[(size_t)b * steps + t] = at;
            for (int k = 0; k < dim; k++) picked.x[(size_t)k * picked.n + t] = bk->book[(size_t)at * dim + k];
        }
        free(e.x);
        if (conv_run(d, &bk->out, &picked, &back) != 0) {
            free(picked.x);
            return -1;
        }
        free(picked.x);
        for (size_t i = 0; i < (size_t)z->ch * (size_t)z->n; i++) z->x[i] -= back.x[i];
        free(back.x);
    }
    return 0;
}

/* What the books' entries stand for, added up: steps `from` to `to`. */
static int from_codes(an_dac *d, const int *codes, int steps, int from, int to, act *z)
{
    int n = to - from, dim = d->book_dim;
    if (act_new(z, d->latent, n) != 0) return -1;
    memset(z->x, 0, (size_t)d->latent * (size_t)(n > 0 ? n : 1) * sizeof(float));
    for (int b = 0; b < d->n_books; b++) {
        const book *bk = &d->books[b];
        act picked, back;
        if (act_new(&picked, dim, n) != 0) goto oom;
        for (int t = 0; t < n; t++)
            for (int k = 0; k < dim; k++) picked.x[(size_t)k * n + t] = bk->book[(size_t)codes[(size_t)b * steps + from + t] * dim + k];
        if (conv_run(d, &bk->out, &picked, &back) != 0) {
            free(picked.x);
            goto oom;
        }
        free(picked.x);
        for (size_t i = 0; i < (size_t)z->ch * (size_t)n; i++) z->x[i] += back.x[i];
        free(back.x);
    }
    return 0;
oom:
    free(z->x);
    z->x = NULL;
    return -1;
}

/* ---------- pieces, as the speech model's library cuts them --------------- */

int *an_dac_encode(an_dac *d, const float *sound, size_t n, int level, int *steps, char *err, size_t errlen)
{
    size_t piece = (size_t)ceil(5.0 * (double)d->rate / d->hop) * (size_t)d->hop, total = (n + (size_t)d->hop - 1) / (size_t)d->hop;
    float *x = (float *)malloc((n ? n : 1) * sizeof(float)), *part = (float *)malloc(piece * sizeof(float));
    int *codes = total <= 0x7fffffff / (size_t)d->n_books ? (int *)malloc((total ? total : 1) * (size_t)d->n_books * sizeof(int)) : NULL;
    int done = 0, ok = x && part && codes && d->book_dim <= 64;
    if (ok) {
        memcpy(x, sound, n * sizeof(float));
        if (level && an_loud_level(x, n, d->rate) != 0) ok = 0;
    }
    for (size_t at = 0; ok && at < n; at += piece) {
        size_t len = n - at < piece ? n - at : piece, padded = (len + (size_t)d->hop - 1) / (size_t)d->hop * (size_t)d->hop;
        int here = (int)(padded / (size_t)d->hop);
        act z;
        memcpy(part, x + at, len * sizeof(float));
        memset(part + len, 0, (padded - len) * sizeof(float));
        if (encoder(d, part, (int)padded, &z) != 0) {
            ok = 0;
            break;
        }
        /* each piece's codes side by side with the others': a book is a row of all steps */
        if (z.n != here) ok = -1;
        else {
            int *mine = (int *)malloc((size_t)here * (size_t)d->n_books * sizeof(int));
            if (!mine || to_codes(d, &z, mine, here) != 0) ok = 0;
            else
                for (int b = 0; b < d->n_books; b++) memcpy(codes + (size_t)b * total + done, mine + (size_t)b * here, (size_t)here * sizeof(int));
            free(mine);
        }
        free(z.x);
        done += here;
    }
    free(x);
    free(part);
    if (ok != 1) {
        free(codes);
        if (err && errlen)
            snprintf(err, errlen, "%s", ok == 0 ? (d->book_dim > 64 ? "the code books of this codec are wider than this one takes" : "out of memory")
                                                : "the codec gave another number of steps than its layers say");
        return NULL;
    }
    *steps = (int)total;
    return codes;
}

/* One piece of codes to sound, a stretch at a time with enough around it
 * that the stretches fit together as if made in one. Adds to out and *n. */
static int decode_piece(an_dac *d, const int *codes, int steps, int from, int to, float *out, size_t *n)
{
    int around = d->context, stretch = around * 8 > 192 ? around * 8 : 192;
    size_t made = 0;
    for (int a = from; a < to; a += stretch) {
        int b = imin(a + stretch, to), left = imin(around, a - from), right = imin(around, to - b);
        size_t skip = (size_t)left * (size_t)d->hop, want = (size_t)(b - a) * (size_t)d->hop;
        act z;
        if (from_codes(d, codes, steps, a - left, b + right, &z) != 0 || decoder(d, &z) != 0) return -1;
        if ((size_t)z.n < skip) want = 0;
        else if ((size_t)z.n - skip < want) want = (size_t)z.n - skip; /* the last stretch comes out a few samples short */
        memcpy(out + made, z.x + skip, want * sizeof(float));
        made += want;
        free(z.x);
    }
    /* a short fade at both ends, so that pieces do not click against each other */
    {
        size_t fade = (size_t)((double)d->rate * 0.015);
        if (fade > made / 2) fade = made / 2;
        for (size_t i = 0; i < fade; i++) {
            float w = fade > 1 ? (float)((double)i / (double)(fade - 1)) : 0.0f;
            out[i] *= w;
            out[made - 1 - i] *= w;
        }
    }
    *n += made;
    return 0;
}

float *an_dac_decode(an_dac *d, const int *codes, int steps, int level, size_t *n, char *err, size_t errlen)
{
    float *out;
    size_t made = 0;
    if (steps < 0 || d->book_dim > 64) steps = -1;
    for (size_t i = 0; steps >= 0 && i < (size_t)steps * (size_t)d->n_books; i++)
        if (codes[i] < 0 || codes[i] >= d->book_size) {
            if (err && errlen) snprintf(err, errlen, "%d is no code of this codec: its books have %d entries", codes[i], d->book_size);
            return NULL;
        }
    out = steps >= 0 ? (float *)malloc(((size_t)steps * (size_t)d->hop + 1) * sizeof(float)) : NULL;
    for (int at = 0; out && at < steps; at += 2048)
        if (decode_piece(d, codes, steps, at, imin(at + 2048, steps), out + made, &made) != 0) {
            free(out);
            out = NULL;
        }
    if (out && level && an_loud_level(out, made, d->rate) != 0) {
        free(out);
        out = NULL;
    }
    if (!out) {
        if (err && errlen) snprintf(err, errlen, "out of memory");
        return NULL;
    }
    *n = made;
    return out;
}
