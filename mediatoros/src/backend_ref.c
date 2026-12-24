/* Reference CPU backend: a small pre-norm decoder-only transformer with a
 * KV cache, single-threaded fp32, random weights.
 *
 * It is deliberately simple. Its job is to be a real prefill/decode workload
 * behind the backend interface, not to be fast: there is no threading, no
 * quantisation and no hand-written SIMD. The one hot loop is an_linear_f32,
 * written so the compiler can vectorise it.
 */
#include "mediatoros/backend.h"
#include "kernel.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

void an_linear_f32(float *restrict Y, const float *restrict X, const float *restrict Wt, const float *restrict b,
                   int n, int in, int out)
{
    for (int i = 0; i < n; i++) memcpy(Y + (size_t)i * (size_t)out, b, sizeof(float) * (size_t)out);
    for (int k = 0; k < in; k++) {
        const float *w = Wt + (size_t)k * (size_t)out;
        for (int i = 0; i < n; i++) {
            const float x = X[(size_t)i * (size_t)in + (size_t)k];
            float *y = Y + (size_t)i * (size_t)out;
            for (int j = 0; j < out; j++) y[j] += x * w[j];
        }
    }
}

typedef struct {
    float *ln1_g, *ln1_b;
    float *wqkv, *bqkv; /* [d x 3d] */
    float *wo, *bo;     /* [d x d]  */
    float *ln2_g, *ln2_b;
    float *w1, *b1;     /* [d x 4d] */
    float *w2, *b2;     /* [4d x d] */
} layer;

struct an_ref_model {
    an_ref_cfg cfg;
    layer *layers;
    float *lnf_g, *lnf_b;
    float *wte;         /* [vocab x d] */
    float *wpe;         /* [ctx x d]   */
    float *wout, *bout; /* [d x vocab] */
    float *block;       /* single allocation backing everything above */
    size_t n_floats;
};

struct an_ref_session {
    const an_ref_model *m;
    int pos;
    float *kcache, *vcache; /* [layers x ctx x d] each */
    float *x, *h, *att, *m2; /* [chunk x d] */
    float *qkv;              /* [chunk x 3d] */
    float *m1;               /* [chunk x 4d] */
    float *scores;           /* [ctx] */
    float *logits;           /* [vocab] */
    int have_logits;
};

static uint64_t mix(uint64_t *state)
{
    uint64_t z = (*state += 0x9E3779B97F4A7C15ull);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    return z ^ (z >> 31);
}

static void fill_uniform(float *p, size_t n, float scale, uint64_t *state)
{
    for (size_t i = 0; i < n; i++) {
        float u = (float)(mix(state) >> 40) * (1.0f / 16777216.0f); /* [0, 1) */
        p[i] = (2.0f * u - 1.0f) * scale;
    }
}

static void fill_const(float *p, size_t n, float v)
{
    for (size_t i = 0; i < n; i++) p[i] = v;
}

an_ref_model *an_ref_model_create(const an_ref_cfg *cfg, uint64_t seed, char *err, size_t errlen)
{
    if (!cfg || cfg->vocab < 2 || cfg->vocab > 1000000 || cfg->d_model < 4 || cfg->d_model > 16384 ||
        cfg->n_layers < 1 || cfg->n_layers > 256 || cfg->n_heads < 1 || cfg->d_model % cfg->n_heads != 0 ||
        cfg->ctx < 2 || cfg->ctx > 65536) {
        if (err && errlen) an_strlcpy(err, "reference model: configuration out of range", errlen);
        return NULL;
    }
    size_t d = (size_t)cfg->d_model, V = (size_t)cfg->vocab, T = (size_t)cfg->ctx, L = (size_t)cfg->n_layers;
    size_t per_layer = 2 * d + (d * 3 * d + 3 * d) + (d * d + d) + 2 * d + (d * 4 * d + 4 * d) + (4 * d * d + d);
    size_t total = L * per_layer + 2 * d + V * d + T * d + d * V + V;

    an_ref_model *m = (an_ref_model *)calloc(1, sizeof(*m));
    if (m) {
        m->layers = (layer *)calloc(L, sizeof(layer));
        m->block = (float *)malloc(total * sizeof(float));
    }
    if (!m || !m->layers || !m->block) {
        if (err && errlen) an_strlcpy(err, "reference model: out of memory", errlen);
        an_ref_model_free(m);
        return NULL;
    }
    m->cfg = *cfg;
    m->n_floats = total;

    uint64_t st = seed ^ 0xA5A5A5A55A5A5A5Aull;
    float *p = m->block;
    /* Variance-preserving scales: a unit-variance input gives a unit-variance
     * output, so attention scores spread out and context really matters. */
    const float ws = sqrtf(3.0f / (float)d);        /* layers fed by d inputs */
    const float ws4 = sqrtf(3.0f / (float)(4 * d)); /* the layer fed by 4d inputs */
    const float es = sqrtf(3.0f);                   /* embeddings */
#define TAKE(dst, count) do { (dst) = p; p += (count); } while (0)
    for (size_t l = 0; l < L; l++) {
        layer *y = &m->layers[l];
        TAKE(y->ln1_g, d); fill_const(y->ln1_g, d, 1.0f);
        TAKE(y->ln1_b, d); fill_const(y->ln1_b, d, 0.0f);
        TAKE(y->wqkv, d * 3 * d); fill_uniform(y->wqkv, d * 3 * d, ws, &st);
        TAKE(y->bqkv, 3 * d); fill_uniform(y->bqkv, 3 * d, 0.01f, &st);
        TAKE(y->wo, d * d); fill_uniform(y->wo, d * d, ws, &st);
        TAKE(y->bo, d); fill_uniform(y->bo, d, 0.01f, &st);
        TAKE(y->ln2_g, d); fill_const(y->ln2_g, d, 1.0f);
        TAKE(y->ln2_b, d); fill_const(y->ln2_b, d, 0.0f);
        TAKE(y->w1, d * 4 * d); fill_uniform(y->w1, d * 4 * d, ws, &st);
        TAKE(y->b1, 4 * d); fill_uniform(y->b1, 4 * d, 0.01f, &st);
        TAKE(y->w2, 4 * d * d); fill_uniform(y->w2, 4 * d * d, ws4, &st);
        TAKE(y->b2, d); fill_uniform(y->b2, d, 0.01f, &st);
    }
    TAKE(m->lnf_g, d); fill_const(m->lnf_g, d, 1.0f);
    TAKE(m->lnf_b, d); fill_const(m->lnf_b, d, 0.0f);
    TAKE(m->wte, V * d); fill_uniform(m->wte, V * d, es, &st);
    TAKE(m->wpe, T * d); fill_uniform(m->wpe, T * d, es, &st);
    TAKE(m->wout, d * V); fill_uniform(m->wout, d * V, ws, &st);
    TAKE(m->bout, V); fill_uniform(m->bout, V, 0.01f, &st);
#undef TAKE
    return m;
}

void an_ref_model_free(an_ref_model *m)
{
    if (!m) return;
    free(m->layers);
    free(m->block);
    free(m);
}

const an_ref_cfg *an_ref_model_cfg(const an_ref_model *m) { return &m->cfg; }

void an_ref_model_describe(const an_ref_model *m, an_model *out)
{
    double d = m->cfg.d_model, L = m->cfg.n_layers, V = m->cfg.vocab;
    memset(out, 0, sizeof(*out));
    an_strlcpy(out->name, "reference", sizeof(out->name));
    out->params = L * 12.0 * d * d + d * V; /* matrices multiplied on every token */
    out->bits = 32;
    out->n_layers = m->cfg.n_layers;
    out->d_model = m->cfg.d_model;
    out->kv_bits = 32;
    out->static_shapes = 0;
}

an_ref_session *an_ref_session_create(const an_ref_model *m)
{
    if (!m) return NULL;
    size_t d = (size_t)m->cfg.d_model, T = (size_t)m->cfg.ctx, L = (size_t)m->cfg.n_layers, C = AN_REF_MAX_CHUNK;
    an_ref_session *s = (an_ref_session *)calloc(1, sizeof(*s));
    if (!s) return NULL;
    s->m = m;
    s->kcache = (float *)malloc(L * T * d * sizeof(float));
    s->vcache = (float *)malloc(L * T * d * sizeof(float));
    s->x = (float *)malloc(C * d * sizeof(float));
    s->h = (float *)malloc(C * d * sizeof(float));
    s->att = (float *)malloc(C * d * sizeof(float));
    s->m2 = (float *)malloc(C * d * sizeof(float));
    s->qkv = (float *)malloc(C * 3 * d * sizeof(float));
    s->m1 = (float *)malloc(C * 4 * d * sizeof(float));
    s->scores = (float *)malloc(T * sizeof(float));
    s->logits = (float *)calloc((size_t)m->cfg.vocab, sizeof(float));
    if (!s->kcache || !s->vcache || !s->x || !s->h || !s->att || !s->m2 || !s->qkv || !s->m1 || !s->scores ||
        !s->logits) {
        an_ref_session_free(s);
        return NULL;
    }
    return s;
}

void an_ref_session_free(an_ref_session *s)
{
    if (!s) return;
    free(s->kcache);
    free(s->vcache);
    free(s->x);
    free(s->h);
    free(s->att);
    free(s->m2);
    free(s->qkv);
    free(s->m1);
    free(s->scores);
    free(s->logits);
    free(s);
}

void an_ref_session_reset(an_ref_session *s)
{
    s->pos = 0;
    s->have_logits = 0;
}

int an_ref_position(const an_ref_session *s) { return s->pos; }

const float *an_ref_logits(const an_ref_session *s) { return s->have_logits ? s->logits : NULL; }

int an_ref_argmax(const an_ref_session *s)
{
    if (!s->have_logits) return -1;
    int best = 0;
    for (int v = 1; v < s->m->cfg.vocab; v++)
        if (s->logits[v] > s->logits[best]) best = v;
    return best;
}

static void layer_norm(float *out, const float *in, const float *g, const float *b, int n, int d)
{
    for (int i = 0; i < n; i++) {
        const float *x = in + (size_t)i * (size_t)d;
        float *y = out + (size_t)i * (size_t)d;
        float mean = 0.0f, var = 0.0f;
        for (int k = 0; k < d; k++) mean += x[k];
        mean /= (float)d;
        for (int k = 0; k < d; k++) var += (x[k] - mean) * (x[k] - mean);
        float inv = 1.0f / sqrtf(var / (float)d + 1e-5f);
        for (int k = 0; k < d; k++) y[k] = (x[k] - mean) * inv * g[k] + b[k];
    }
}

static void gelu(float *x, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        float v = x[i];
        x[i] = 0.5f * v * (1.0f + tanhf(0.7978845608f * (v + 0.044715f * v * v * v)));
    }
}

/* One chunk of n <= AN_REF_MAX_CHUNK tokens at positions pos .. pos+n-1. */
static void forward_chunk(an_ref_session *s, const int32_t *tok, int n, int want_logits)
{
    const an_ref_model *m = s->m;
    const int d = m->cfg.d_model, H = m->cfg.n_heads, dh = d / H, T = m->cfg.ctx;
    const float inv_sqrt = 1.0f / sqrtf((float)dh);
    const int p0 = s->pos;
    const size_t sd = (size_t)d;

    for (int i = 0; i < n; i++) {
        const float *e = m->wte + (size_t)tok[i] * sd;
        const float *pe = m->wpe + (size_t)(p0 + i) * sd;
        float *x = s->x + (size_t)i * sd;
        for (int k = 0; k < d; k++) x[k] = e[k] + pe[k];
    }

    for (int l = 0; l < m->cfg.n_layers; l++) {
        const layer *y = &m->layers[l];
        float *K = s->kcache + (size_t)l * (size_t)T * sd;
        float *Vc = s->vcache + (size_t)l * (size_t)T * sd;

        layer_norm(s->h, s->x, y->ln1_g, y->ln1_b, n, d);
        an_linear_f32(s->qkv, s->h, y->wqkv, y->bqkv, n, d, 3 * d);
        for (int i = 0; i < n; i++) {
            const float *q = s->qkv + (size_t)i * 3 * sd;
            memcpy(K + (size_t)(p0 + i) * sd, q + d, sizeof(float) * sd);
            memcpy(Vc + (size_t)(p0 + i) * sd, q + 2 * d, sizeof(float) * sd);
        }
        for (int i = 0; i < n; i++) {
            const float *q = s->qkv + (size_t)i * 3 * sd;
            float *a = s->att + (size_t)i * sd;
            const int len = p0 + i + 1; /* causal: positions 0 .. p0+i */
            for (int hh = 0; hh < H; hh++) {
                const float *qh = q + hh * dh;
                float mx = -INFINITY, sum = 0.0f;
                for (int t = 0; t < len; t++) {
                    const float *kh = K + (size_t)t * sd + (size_t)(hh * dh);
                    float dot = 0.0f;
                    for (int k = 0; k < dh; k++) dot += qh[k] * kh[k];
                    s->scores[t] = dot * inv_sqrt;
                    if (s->scores[t] > mx) mx = s->scores[t];
                }
                for (int t = 0; t < len; t++) {
                    s->scores[t] = expf(s->scores[t] - mx);
                    sum += s->scores[t];
                }
                float *ah = a + hh * dh;
                for (int k = 0; k < dh; k++) ah[k] = 0.0f;
                for (int t = 0; t < len; t++) {
                    const float wgt = s->scores[t] / sum;
                    const float *vh = Vc + (size_t)t * sd + (size_t)(hh * dh);
                    for (int k = 0; k < dh; k++) ah[k] += wgt * vh[k];
                }
            }
        }
        an_linear_f32(s->h, s->att, y->wo, y->bo, n, d, d);
        for (size_t k = 0; k < (size_t)n * sd; k++) s->x[k] += s->h[k];

        layer_norm(s->h, s->x, y->ln2_g, y->ln2_b, n, d);
        an_linear_f32(s->m1, s->h, y->w1, y->b1, n, d, 4 * d);
        gelu(s->m1, (size_t)n * 4 * sd);
        an_linear_f32(s->m2, s->m1, y->w2, y->b2, n, 4 * d, d);
        for (size_t k = 0; k < (size_t)n * sd; k++) s->x[k] += s->m2[k];
    }

    s->pos += n;
    if (want_logits) {
        layer_norm(s->h, s->x + (size_t)(n - 1) * sd, m->lnf_g, m->lnf_b, 1, d);
        an_linear_f32(s->logits, s->h, m->wout, m->bout, 1, d, m->cfg.vocab);
        s->have_logits = 1;
    }
}

int an_ref_eval(an_ref_session *s, const int32_t *tokens, int n)
{
    if (!s || !tokens || n < 1) return -1;
    if (n > s->m->cfg.ctx - s->pos) return -1; /* context full */
    for (int i = 0; i < n; i++)
        if (tokens[i] < 0 || tokens[i] >= s->m->cfg.vocab) return -1;
    for (int done = 0; done < n;) {
        int c = n - done < AN_REF_MAX_CHUNK ? n - done : AN_REF_MAX_CHUNK;
        forward_chunk(s, tokens + done, c, done + c == n);
        done += c;
    }
    return 0;
}

/* ---------- generic backend glue -------------------------------------- */

static void *ref_session_new(void *model) { return an_ref_session_create((const an_ref_model *)model); }
static void ref_session_free(void *session) { an_ref_session_free((an_ref_session *)session); }
static int ref_eval(void *session, const int32_t *tokens, int n)
{
    return an_ref_eval((an_ref_session *)session, tokens, n);
}
static int ref_next(void *session) { return an_ref_argmax((const an_ref_session *)session); }

static int ref_vocab(const void *model) { return ((const an_ref_model *)model)->cfg.vocab; }
static int ref_ctx(const void *model) { return ((const an_ref_model *)model)->cfg.ctx; }
static void ref_describe(const void *model, an_model *out) { an_ref_model_describe((const an_ref_model *)model, out); }

const an_backend AN_BACKEND_REF = {"reference-cpu-f32", ref_session_new, ref_session_free, ref_eval, ref_next,
                                   ref_vocab,           ref_ctx,         ref_describe,     NULL,     NULL,
                                   NULL};

int an_generate(const an_backend *b, void *model, const int32_t *prompt, int n_prompt, int n_out, int chunk,
                int32_t *out, an_gen_timing *timing)
{
    if (!b || !model || !prompt || !out || n_prompt < 1 || n_out < 1) return -1;
    if (chunk <= 0) chunk = AN_PREFILL_CHUNK_DEFAULT;
    void *s = b->session_new(model);
    if (!s) return -1;
    int rc = -1, made = 0;
    double t0 = an_now_s(), t1 = 0.0, t2 = 0.0;
    for (int done = 0; done < n_prompt;) {
        int n = n_prompt - done < chunk ? n_prompt - done : chunk;
        if (b->eval(s, prompt + done, n) != 0) goto out;
        done += n;
    }
    {
        int tok = b->next_token(s);
        if (tok < 0) goto out;
        out[made++] = tok;
        t1 = an_now_s();
        while (made < n_out && !(b->is_end && b->is_end(model, tok))) {
            int32_t in = tok;
            if (b->eval(s, &in, 1) != 0) goto out;
            tok = b->next_token(s);
            if (tok < 0) goto out;
            out[made++] = tok;
        }
        t2 = an_now_s();
    }
    if (timing) {
        timing->prefill_s = t1 - t0;
        timing->decode_s = t2 - t1;
        timing->n_out = made;
    }
    rc = 0;
out:
    b->session_free(s);
    return rc;
}
