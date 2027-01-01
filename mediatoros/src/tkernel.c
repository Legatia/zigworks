#if !defined(_WIN32)
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE 1
#endif

#include "tkernel.h"

#include "gguf.h"
#include "threads.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#if defined(__x86_64__) || defined(_M_X64)
#define X86_64 1
#include <immintrin.h>
#if defined(_MSC_VER) && !defined(__clang__)
#include <intrin.h>
#define AVX2_FN
#define AVX_FN
#else
#include <cpuid.h>
#define AVX2_FN __attribute__((target("avx2,fma,f16c")))
#define AVX_FN __attribute__((target("avx")))
#endif
#endif

/* A block of the result is computed MR rows by NC columns at a time, held in
 * the processor's registers while the sum runs. */
#define MR 6
#define NC 16

static int imin(int a, int b) { return a < b ? a : b; }

/* ---------- numbers too small to count ---------------------------------- */

#if defined(X86_64)
#define TOO_SMALL 0x8040u /* what would come out too small is nothing, and what comes in too small is nothing */
unsigned an_tk_calm(void)
{
    unsigned was = _mm_getcsr();
    _mm_setcsr(was | TOO_SMALL);
    return was;
}

void an_tk_calm_end(unsigned was) { _mm_setcsr((_mm_getcsr() & ~TOO_SMALL) | (was & TOO_SMALL)); }
#else
unsigned an_tk_calm(void) { return 0; }
void an_tk_calm_end(unsigned was) { (void)was; }
#endif

/* ---------- threads ----------------------------------------------------- */

#define SLOTS 8

typedef struct {
    void *raw, *p;
    size_t bytes;
} scratch;

typedef struct {
    an_pool *pool;
    int index;
} worker_arg;

struct an_pool {
    int threads, started;
    an_thread *th;
    worker_arg *args;
    scratch *mem; /* [threads][SLOTS] */
    an_mutex m;
    an_cond wake, done;
    void (*fn)(void *, int, int);
    void *arg;
    int n, next, busy, quit;
};

/* Takes the next item, or waits for one. Returns -1 when the pool is closing. */
static int next_item(an_pool *p, int may_wait, void (**fn)(void *, int, int), void **arg)
{
    int item = -1;
    an_mutex_lock(&p->m);
    while (!p->quit && p->next >= p->n && may_wait) an_cond_wait(&p->wake, &p->m, 1.0);
    if (!p->quit && p->next < p->n) {
        item = p->next++;
        p->busy++;
        *fn = p->fn;
        *arg = p->arg;
    }
    an_mutex_unlock(&p->m);
    return item;
}

static void item_done(an_pool *p)
{
    an_mutex_lock(&p->m);
    if (--p->busy == 0 && p->next >= p->n) an_cond_wake_all(&p->done);
    an_mutex_unlock(&p->m);
}

static void worker(void *arg)
{
    worker_arg *w = (worker_arg *)arg;
    void (*fn)(void *, int, int) = NULL;
    void *fn_arg = NULL;
    int item;
    (void)an_tk_calm(); /* the thread is the pool's own: for as long as it lives */
    while ((item = next_item(w->pool, 1, &fn, &fn_arg)) >= 0) {
        fn(fn_arg, item, w->index);
        item_done(w->pool);
    }
}

an_pool *an_pool_new(int threads)
{
    an_pool *p = (an_pool *)calloc(1, sizeof(*p));
    if (!p || threads < 1 || threads > 1024) {
        free(p);
        return NULL;
    }
    (void)an_tk_name();
    p->threads = threads;
    p->th = (an_thread *)calloc((size_t)threads, sizeof(an_thread));
    p->args = (worker_arg *)calloc((size_t)threads, sizeof(worker_arg));
    p->mem = (scratch *)calloc((size_t)threads * SLOTS, sizeof(scratch));
    an_mutex_init(&p->m);
    an_cond_init(&p->wake);
    an_cond_init(&p->done);
    if (!p->th || !p->args || !p->mem) {
        an_pool_free(p);
        return NULL;
    }
    for (int i = 1; i < threads; i++) {
        p->args[i].pool = p;
        p->args[i].index = i;
        if (an_thread_start(&p->th[i], worker, &p->args[i]) != 0) break; /* fewer will do */
        p->started = i;
    }
    return p;
}

void an_pool_free(an_pool *p)
{
    if (!p) return;
    an_mutex_lock(&p->m);
    p->quit = 1;
    an_cond_wake_all(&p->wake);
    an_mutex_unlock(&p->m);
    for (int i = 1; i <= p->started; i++) an_thread_join(&p->th[i]);
    for (int i = 0; p->mem && i < p->threads * SLOTS; i++) free(p->mem[i].raw);
    an_mutex_free(&p->m);
    an_cond_free(&p->wake);
    an_cond_free(&p->done);
    free(p->th);
    free(p->args);
    free(p->mem);
    free(p);
}

int an_pool_threads(const an_pool *p) { return p->threads; }

void an_pool_run(an_pool *p, int n, void (*fn)(void *arg, int item, int worker), void *arg)
{
    void (*f)(void *, int, int) = NULL;
    void *a = NULL;
    int item;
    if (n <= 0) return;
    unsigned was = an_tk_calm(); /* the caller's thread works too, and is the caller's again after */
    an_mutex_lock(&p->m);
    p->fn = fn;
    p->arg = arg;
    p->n = n;
    p->next = 0;
    if (n > 1) an_cond_wake_all(&p->wake);
    an_mutex_unlock(&p->m);
    while ((item = next_item(p, 0, &f, &a)) >= 0) {
        f(a, item, 0);
        item_done(p);
    }
    an_mutex_lock(&p->m);
    while (p->busy > 0) an_cond_wait(&p->done, &p->m, 1.0);
    p->n = p->next = 0;
    an_mutex_unlock(&p->m);
    an_tk_calm_end(was);
}

int an_pool_reserve(an_pool *p, int slot, size_t bytes)
{
    if (slot < 0 || slot >= SLOTS || bytes > SIZE_MAX - 128) return -1;
    for (int i = 0; i < p->threads; i++) {
        scratch *s = &p->mem[i * SLOTS + slot];
        if (s->bytes >= bytes) continue;
        free(s->raw);
        s->bytes = 0;
        s->raw = malloc(bytes + 64);
        if (!s->raw) return -1;
        s->p = (char *)s->raw + (64 - (uintptr_t)s->raw % 64) % 64;
        s->bytes = bytes;
    }
    return 0;
}

void *an_pool_scratch(an_pool *p, int worker_index, int slot) { return p->mem[worker_index * SLOTS + slot].p; }

/* ---------- the plain code ---------------------------------------------- */

static float half_to_float(uint16_t h)
{
    uint32_t e = (h >> 10) & 31u, m = h & 1023u, bits;
    float f;
    if (e == 0) f = ldexpf((float)m, -24);
    else {
        bits = e == 31 ? 0x7f800000u | m << 13 : (e + 112u) << 23 | m << 13;
        memcpy(&f, &bits, 4);
    }
    return h & 0x8000u ? -f : f;
}

static void mk_plain(int k, const float **a, const float *bp, float *c)
{
    float acc[MR][NC];
    memset(acc, 0, sizeof(acc));
    for (int l = 0; l < k; l++, bp += NC)
        for (int r = 0; r < MR; r++) {
            float v = a[r][l];
            for (int j = 0; j < NC; j++) acc[r][j] += v * bp[j];
        }
    memcpy(c, acc, sizeof(acc));
}

static void q4_plain(const unsigned char *q, int blocks, float *out)
{
    for (int b = 0; b < blocks; b++, q += 18, out += 32) {
        float d = half_to_float((uint16_t)(q[0] | q[1] << 8));
        for (int j = 0; j < 16; j++) {
            out[j] = (float)((q[2 + j] & 15) - 8) * d;
            out[16 + j] = (float)((q[2 + j] >> 4) - 8) * d;
        }
    }
}

static void q8_plain(const unsigned char *q, int blocks, float *out)
{
    for (int b = 0; b < blocks; b++, q += 34, out += 32) {
        float d = half_to_float((uint16_t)(q[0] | q[1] << 8));
        for (int j = 0; j < 32; j++) out[j] = (float)(int8_t)q[2 + j] * d;
    }
}

/* The other ways of packing 32 numbers, as ggml's dequantize_row_* unpack
 * them (ggml/src/ggml-quants.c in llama.cpp): a step d, for some a least
 * value m, and for the 5-bit ones a fifth bit kept apart.
 *
 * These give the very numbers ggml gives, to the last bit, and the tests
 * hold them to that. It does not hang on the compiler: every product here is
 * of a step of 11 bits and whole numbers of a few bits, which a float holds
 * exactly, so the one sum or difference after it is all that is rounded. */
static float half_at(const unsigned char *p) { return half_to_float((uint16_t)(p[0] | p[1] << 8)); }

static void q4_1_plain(const unsigned char *q, int blocks, float *out)
{
    for (int b = 0; b < blocks; b++, q += 20, out += 32) {
        float d = half_at(q), m = half_at(q + 2);
        for (int j = 0; j < 16; j++) {
            float lo = (float)(q[4 + j] & 15) * d, hi = (float)(q[4 + j] >> 4) * d;
            out[j] = lo + m;
            out[16 + j] = hi + m;
        }
    }
}

static void q5_plain(const unsigned char *q, int blocks, int with_least, float *out)
{
    for (int b = 0; b < blocks; b++, q += with_least ? 24 : 22, out += 32) {
        const unsigned char *h = q + (with_least ? 4 : 2), *qs = h + 4;
        uint32_t fifth = (uint32_t)h[0] | (uint32_t)h[1] << 8 | (uint32_t)h[2] << 16 | (uint32_t)h[3] << 24;
        float d = half_at(q), m = with_least ? half_at(q + 2) : 0;
        int less = with_least ? 0 : 16;
        for (int j = 0; j < 16; j++) {
            int x0 = (int)((qs[j] & 15) | ((fifth >> j) & 1) << 4) - less;
            int x1 = (int)((qs[j] >> 4) | ((fifth >> (j + 16)) & 1) << 4) - less;
            float lo = (float)x0 * d, hi = (float)x1 * d;
            out[j] = with_least ? lo + m : lo; /* without one, nothing is added: a zero keeps its sign */
            out[16 + j] = with_least ? hi + m : hi;
        }
    }
}

/* The kinds with K in their name pack 256 numbers with one step for all, and
 * for each 16 or 32 of them a small whole number to scale it by. Here 64 of
 * the 256 are unpacked: the part `part` (0 to 3) of the block at p. */

/* Twelve bytes hold eight scales and eight least values of 6 bits each. */
static void scale_and_least(const unsigned char *q, int j, int *scale, int *least)
{
    if (j < 4) *scale = q[j] & 63, *least = q[j + 4] & 63;
    else *scale = (q[j + 4] & 15) | (q[j - 4] >> 6) << 4, *least = (q[j + 4] >> 4) | (q[j] >> 6) << 4;
}

static void q4k_part(const unsigned char *p, int part, float *out)
{
    const unsigned char *q = p + 16 + part * 32;
    float d = half_at(p), least = half_at(p + 2);
    int s1, m1, s2, m2;
    scale_and_least(p + 4, part * 2, &s1, &m1);
    scale_and_least(p + 4, part * 2 + 1, &s2, &m2);
    float d1 = d * (float)s1, l1 = least * (float)m1, d2 = d * (float)s2, l2 = least * (float)m2;
    for (int l = 0; l < 32; l++) {
        float lo = d1 * (float)(q[l] & 15), hi = d2 * (float)(q[l] >> 4);
        out[l] = lo - l1;
        out[32 + l] = hi - l2;
    }
}

static void q5k_part(const unsigned char *p, int part, float *out)
{
    const unsigned char *fifth = p + 16, *q = p + 48 + part * 32;
    float d = half_at(p), least = half_at(p + 2);
    int s1, m1, s2, m2;
    scale_and_least(p + 4, part * 2, &s1, &m1);
    scale_and_least(p + 4, part * 2 + 1, &s2, &m2);
    float d1 = d * (float)s1, l1 = least * (float)m1, d2 = d * (float)s2, l2 = least * (float)m2;
    for (int l = 0; l < 32; l++) {
        float lo = d1 * (float)((q[l] & 15) + ((fifth[l] >> (part * 2) & 1) << 4));
        float hi = d2 * (float)((q[l] >> 4) + ((fifth[l] >> (part * 2 + 1) & 1) << 4));
        out[l] = lo - l1;
        out[32 + l] = hi - l2;
    }
}

/* 6 bits each: four low ones in one place, two high ones in another, and a
 * scale for every 16. Two halves of 128, each laid out the same way. */
static void q6k_part(const unsigned char *p, int part, float *out)
{
    int half = part / 2, upper = part % 2;
    const unsigned char *low = p + half * 64, *high = p + 128 + half * 32;
    const int8_t *scales = (const int8_t *)p + 192 + half * 8 + upper * 4;
    float d = half_at(p + 208);
    for (int l = 0; l < 32; l++) {
        int a = upper ? low[l] >> 4 : low[l] & 15, b = upper ? low[l + 32] >> 4 : low[l + 32] & 15;
        int q1 = (a | ((high[l] >> (upper * 4)) & 3) << 4) - 32, q2 = (b | ((high[l] >> (upper * 4 + 2)) & 3) << 4) - 32;
        out[l] = d * (float)scales[l / 16] * (float)q1;
        out[32 + l] = d * (float)scales[2 + l / 16] * (float)q2;
    }
}

/* 3 bits each: two low ones four to a byte, the third in a place of its own
 * where a set bit stands for 0 and a clear one for -4; sixteen scales of 6
 * bits in twelve bytes. */
static void q3k_part(const unsigned char *p, int part, float *out)
{
    const unsigned char *third = p, *q = p + 32 + (part / 2) * 32, *packed = p + 96;
    float d = half_at(p + 108);
    for (int k = 0; k < 4; k++) {
        int is = part * 4 + k, shift = ((part % 2) * 2 + k / 2) * 2, bit = (part * 2 + k / 2), from = (k % 2) * 16;
        /* scale `is`: its low four bits are in byte is / 2 ... of the first eight, its high two in the last four */
        int low4 = is < 8 ? packed[is] & 15 : packed[is - 8] >> 4;
        int high2 = (packed[8 + is % 4] >> (2 * (is / 4))) & 3;
        float dl = d * (float)((low4 | high2 << 4) - 32);
        for (int l = 0; l < 16; l++) {
            int v = (q[from + l] >> shift) & 3;
            out[k * 16 + l] = dl * (float)(v - ((third[from + l] >> bit) & 1 ? 0 : 4));
        }
    }
}

/* 2 bits each, four to a byte; for every 16 a scale and a least value of 4
 * bits each. */
static void q2k_part(const unsigned char *p, int part, float *out)
{
    const unsigned char *scales = p, *q = p + 16 + (part / 2) * 32;
    float d = half_at(p + 80), least = half_at(p + 82);
    for (int k = 0; k < 4; k++) {
        int sc = scales[part * 4 + k], shift = ((part % 2) * 2 + k / 2) * 2, from = (k % 2) * 16;
        float dl = d * (float)(sc & 15), ml = least * (float)(sc >> 4);
        for (int l = 0; l < 16; l++) {
            float v = dl * (float)((q[from + l] >> shift) & 3);
            out[k * 16 + l] = v - ml;
        }
    }
}

static void k_parts(uint32_t type, const unsigned char *p, int from, int to, float *out)
{
    static const struct {
        void (*part)(const unsigned char *p, int part, float *out);
        int bytes;
    } kind[5] = {{q2k_part, 84}, {q3k_part, 110}, {q4k_part, 144}, {q5k_part, 176}, {q6k_part, 210}};
    int k = (int)type - AN_GGUF_Q2_K;
    for (int i = from; i < to; i += 64) kind[k].part(p + (size_t)(i / 256) * (size_t)kind[k].bytes, i % 256 / 64, out + (i - from));
}

static void axpys_plain(int n, int r, const float *coef, const float *rows, ptrdiff_t stride, float *y)
{
    for (int i = 0; i < r; i++) {
        const float *x = rows + i * stride;
        float c = coef[i];
        for (int j = 0; j < n; j++) y[j] += c * x[j];
    }
}

static void dots_plain(int n, int r, const float *x, const float *rows, ptrdiff_t stride, float *out)
{
    for (int i = 0; i < r; i++) {
        const float *w = rows + i * stride;
        float s[8] = {0};
        int j = 0;
        for (; j + 8 <= n; j += 8)
            for (int l = 0; l < 8; l++) s[l] += x[j + l] * w[j + l];
        for (; j < n; j++) s[0] += x[j] * w[j];
        out[i] = ((s[0] + s[1]) + (s[2] + s[3])) + ((s[4] + s[5]) + (s[6] + s[7]));
    }
}

/* exp, as in the Cephes library: the power of two apart, a polynomial for
 * the rest. */
static float exp_one(float x)
{
    if (x != x) return x; /* no number: it stays none, and is not turned into a whole one below */
    x = x > 88.0f ? 88.0f : (x < -87.0f ? -87.0f : x);
    float fn = floorf(x * 1.44269504f + 0.5f);
    x -= fn * 0.693359375f;
    x += fn * 2.12194440e-4f;
    float y = 1.9875691500e-4f;
    y = y * x + 1.3981999507e-3f;
    y = y * x + 8.3334519073e-3f;
    y = y * x + 4.1665795894e-2f;
    y = y * x + 1.6666665459e-1f;
    y = y * x + 5.0000001201e-1f;
    y = y * (x * x) + x + 1.0f;
    uint32_t bits = (uint32_t)((int)fn + 127) << 23;
    float scale;
    memcpy(&scale, &bits, 4);
    return y * scale;
}

static double exps_plain(float *x, int n, float shift)
{
    double sum = 0;
    for (int i = 0; i < n; i++) {
        x[i] = exp_one(x[i] - shift);
        sum += x[i];
    }
    return sum;
}

static void silu_plain(const float *g, const float *u, float *out, int n)
{
    for (int i = 0; i < n; i++) out[i] = g[i] / (1.0f + exp_one(-g[i])) * u[i];
}

static void silu_back_plain(const float *g, const float *u, const float *d, float *dg, float *du, int n)
{
    for (int i = 0; i < n; i++) {
        float s = 1.0f / (1.0f + exp_one(-g[i]));
        dg[i] = d[i] * u[i] * s * (1.0f + g[i] * (1.0f - s));
        du[i] = d[i] * g[i] * s;
    }
}

/* gelu as ggml computes it: 0.5 x (1 + tanh(sqrt(2 / pi) x (1 + 0.044715 x x))).
 * Half of one plus a tanh is the same curve as silu's, twice as steep: so it
 * is x / (1 + exp(-2 z)), with z what the tanh is taken of. */
#define GELU_TWICE 1.5957691216f /* 2 sqrt(2 / pi) */
#define GELU_CUBE 0.044715f

static void gelu_plain(const float *g, const float *u, float *out, int n)
{
    for (int i = 0; i < n; i++) {
        float x = g[i], z2 = GELU_TWICE * x * (1.0f + GELU_CUBE * x * x);
        out[i] = x / (1.0f + exp_one(-z2)) * u[i];
    }
}

static void gelu_back_plain(const float *g, const float *u, const float *d, float *dg, float *du, int n)
{
    for (int i = 0; i < n; i++) {
        float x = g[i], z2 = GELU_TWICE * x * (1.0f + GELU_CUBE * x * x);
        float s = 1.0f / (1.0f + exp_one(-z2));
        dg[i] = d[i] * u[i] * s * (1.0f + x * (1.0f - s) * GELU_TWICE * (1.0f + 3.0f * GELU_CUBE * x * x));
        du[i] = d[i] * x * s;
    }
}

typedef struct {
    const char *name;
    void (*mk)(int k, const float **a, const float *bp, float *c);
    void (*q4)(const unsigned char *q, int blocks, float *out);
    void (*axpys)(int n, int r, const float *coef, const float *rows, ptrdiff_t stride, float *y);
    void (*dots)(int n, int r, const float *x, const float *rows, ptrdiff_t stride, float *out);
    double (*exps)(float *x, int n, float shift);
    void (*silu)(const float *g, const float *u, float *out, int n);
    void (*silu_back)(const float *g, const float *u, const float *d, float *dg, float *du, int n);
    void (*gelu)(const float *g, const float *u, float *out, int n);
    void (*gelu_back)(const float *g, const float *u, const float *d, float *dg, float *du, int n);
} kernels;

static const kernels PLAIN = {"plain", mk_plain, q4_plain, axpys_plain, dots_plain, exps_plain, silu_plain, silu_back_plain, gelu_plain, gelu_back_plain};

/* ---------- for AVX2 ---------------------------------------------------- */

#if defined(X86_64)

/* Twelve running sums of eight: with two multiply-adds a cycle and four
 * cycles for each to finish, none waits for another. */
AVX2_FN static void mk_avx2(int k, const float **a, const float *bp, float *c)
{
    __m256 c00 = _mm256_setzero_ps(), c01 = c00, c10 = c00, c11 = c00, c20 = c00, c21 = c00;
    __m256 c30 = c00, c31 = c00, c40 = c00, c41 = c00, c50 = c00, c51 = c00;
    const float *a0 = a[0], *a1 = a[1], *a2 = a[2], *a3 = a[3], *a4 = a[4], *a5 = a[5];
    for (int l = 0; l < k; l++, bp += NC) {
        __m256 b0 = _mm256_loadu_ps(bp), b1 = _mm256_loadu_ps(bp + 8), v;
        v = _mm256_broadcast_ss(a0 + l);
        c00 = _mm256_fmadd_ps(v, b0, c00);
        c01 = _mm256_fmadd_ps(v, b1, c01);
        v = _mm256_broadcast_ss(a1 + l);
        c10 = _mm256_fmadd_ps(v, b0, c10);
        c11 = _mm256_fmadd_ps(v, b1, c11);
        v = _mm256_broadcast_ss(a2 + l);
        c20 = _mm256_fmadd_ps(v, b0, c20);
        c21 = _mm256_fmadd_ps(v, b1, c21);
        v = _mm256_broadcast_ss(a3 + l);
        c30 = _mm256_fmadd_ps(v, b0, c30);
        c31 = _mm256_fmadd_ps(v, b1, c31);
        v = _mm256_broadcast_ss(a4 + l);
        c40 = _mm256_fmadd_ps(v, b0, c40);
        c41 = _mm256_fmadd_ps(v, b1, c41);
        v = _mm256_broadcast_ss(a5 + l);
        c50 = _mm256_fmadd_ps(v, b0, c50);
        c51 = _mm256_fmadd_ps(v, b1, c51);
    }
    _mm256_storeu_ps(c, c00);
    _mm256_storeu_ps(c + 8, c01);
    _mm256_storeu_ps(c + 16, c10);
    _mm256_storeu_ps(c + 24, c11);
    _mm256_storeu_ps(c + 32, c20);
    _mm256_storeu_ps(c + 40, c21);
    _mm256_storeu_ps(c + 48, c30);
    _mm256_storeu_ps(c + 56, c31);
    _mm256_storeu_ps(c + 64, c40);
    _mm256_storeu_ps(c + 72, c41);
    _mm256_storeu_ps(c + 80, c50);
    _mm256_storeu_ps(c + 88, c51);
}

AVX2_FN static void q4_avx2(const unsigned char *q, int blocks, float *out)
{
    const __m128i low = _mm_set1_epi8(15), eight = _mm_set1_epi8(8);
    for (int b = 0; b < blocks; b++, q += 18, out += 32) {
        uint16_t h;
        memcpy(&h, q, 2);
        __m256 d = _mm256_broadcastss_ps(_mm_cvtph_ps(_mm_cvtsi32_si128(h)));
        __m128i x = _mm_loadu_si128((const __m128i *)(q + 2));
        __m128i lo = _mm_sub_epi8(_mm_and_si128(x, low), eight);
        __m128i hi = _mm_sub_epi8(_mm_and_si128(_mm_srli_epi16(x, 4), low), eight);
        _mm256_storeu_ps(out, _mm256_mul_ps(_mm256_cvtepi32_ps(_mm256_cvtepi8_epi32(lo)), d));
        _mm256_storeu_ps(out + 8, _mm256_mul_ps(_mm256_cvtepi32_ps(_mm256_cvtepi8_epi32(_mm_srli_si128(lo, 8))), d));
        _mm256_storeu_ps(out + 16, _mm256_mul_ps(_mm256_cvtepi32_ps(_mm256_cvtepi8_epi32(hi)), d));
        _mm256_storeu_ps(out + 24, _mm256_mul_ps(_mm256_cvtepi32_ps(_mm256_cvtepi8_epi32(_mm_srli_si128(hi, 8))), d));
    }
}

/* Four rows at a time, their products added to each other before they are
 * added to y, so that y is not waited for four times. */
AVX2_FN static void axpys_avx2(int n, int r, const float *coef, const float *rows, ptrdiff_t stride, float *y)
{
    int i = 0;
    for (; i + 4 <= r; i += 4) {
        const float *x0 = rows + i * stride, *x1 = x0 + stride, *x2 = x1 + stride, *x3 = x2 + stride;
        __m256 k0 = _mm256_broadcast_ss(coef + i), k1 = _mm256_broadcast_ss(coef + i + 1);
        __m256 k2 = _mm256_broadcast_ss(coef + i + 2), k3 = _mm256_broadcast_ss(coef + i + 3);
        int j = 0;
        for (; j + 8 <= n; j += 8) {
            __m256 s = _mm256_fmadd_ps(k1, _mm256_loadu_ps(x1 + j), _mm256_mul_ps(k0, _mm256_loadu_ps(x0 + j)));
            __m256 t = _mm256_fmadd_ps(k3, _mm256_loadu_ps(x3 + j), _mm256_mul_ps(k2, _mm256_loadu_ps(x2 + j)));
            _mm256_storeu_ps(y + j, _mm256_add_ps(_mm256_loadu_ps(y + j), _mm256_add_ps(s, t)));
        }
        for (; j < n; j++) y[j] += coef[i] * x0[j] + coef[i + 1] * x1[j] + coef[i + 2] * x2[j] + coef[i + 3] * x3[j];
    }
    for (; i < r; i++) {
        const float *x = rows + i * stride;
        __m256 k0 = _mm256_broadcast_ss(coef + i);
        int j = 0;
        for (; j + 8 <= n; j += 8) _mm256_storeu_ps(y + j, _mm256_fmadd_ps(k0, _mm256_loadu_ps(x + j), _mm256_loadu_ps(y + j)));
        for (; j < n; j++) y[j] += coef[i] * x[j];
    }
}

AVX2_FN static float sum8(__m256 v)
{
    __m128 s = _mm_add_ps(_mm256_castps256_ps128(v), _mm256_extractf128_ps(v, 1));
    s = _mm_add_ps(s, _mm_movehl_ps(s, s));
    s = _mm_add_ss(s, _mm_shuffle_ps(s, s, 1));
    return _mm_cvtss_f32(s);
}

AVX2_FN static void dots_avx2(int n, int r, const float *x, const float *rows, ptrdiff_t stride, float *out)
{
    for (int i = 0; i < r; i++) {
        const float *w = rows + i * stride;
        __m256 s0 = _mm256_setzero_ps(), s1 = s0, s2 = s0, s3 = s0;
        int j = 0;
        for (; j + 32 <= n; j += 32) {
            s0 = _mm256_fmadd_ps(_mm256_loadu_ps(x + j), _mm256_loadu_ps(w + j), s0);
            s1 = _mm256_fmadd_ps(_mm256_loadu_ps(x + j + 8), _mm256_loadu_ps(w + j + 8), s1);
            s2 = _mm256_fmadd_ps(_mm256_loadu_ps(x + j + 16), _mm256_loadu_ps(w + j + 16), s2);
            s3 = _mm256_fmadd_ps(_mm256_loadu_ps(x + j + 24), _mm256_loadu_ps(w + j + 24), s3);
        }
        for (; j + 8 <= n; j += 8) s0 = _mm256_fmadd_ps(_mm256_loadu_ps(x + j), _mm256_loadu_ps(w + j), s0);
        float s = sum8(_mm256_add_ps(_mm256_add_ps(s0, s1), _mm256_add_ps(s2, s3)));
        for (; j < n; j++) s += x[j] * w[j];
        out[i] = s;
    }
}

AVX2_FN static __m256 exp8(__m256 x)
{
    /* x second both times: of a number and one that is none, max and min give the second, and none has to stay none */
    x = _mm256_min_ps(_mm256_set1_ps(88.0f), _mm256_max_ps(_mm256_set1_ps(-87.0f), x));
    __m256 fn = _mm256_floor_ps(_mm256_fmadd_ps(x, _mm256_set1_ps(1.44269504f), _mm256_set1_ps(0.5f)));
    x = _mm256_fnmadd_ps(fn, _mm256_set1_ps(0.693359375f), x);
    x = _mm256_fmadd_ps(fn, _mm256_set1_ps(2.12194440e-4f), x);
    __m256 y = _mm256_set1_ps(1.9875691500e-4f);
    y = _mm256_fmadd_ps(y, x, _mm256_set1_ps(1.3981999507e-3f));
    y = _mm256_fmadd_ps(y, x, _mm256_set1_ps(8.3334519073e-3f));
    y = _mm256_fmadd_ps(y, x, _mm256_set1_ps(4.1665795894e-2f));
    y = _mm256_fmadd_ps(y, x, _mm256_set1_ps(1.6666665459e-1f));
    y = _mm256_fmadd_ps(y, x, _mm256_set1_ps(5.0000001201e-1f));
    y = _mm256_fmadd_ps(y, _mm256_mul_ps(x, x), _mm256_add_ps(x, _mm256_set1_ps(1.0f)));
    __m256i e = _mm256_slli_epi32(_mm256_add_epi32(_mm256_cvtps_epi32(fn), _mm256_set1_epi32(127)), 23);
    return _mm256_mul_ps(y, _mm256_castsi256_ps(e));
}

AVX2_FN static double exps_avx2(float *x, int n, float shift)
{
    const __m256 s = _mm256_set1_ps(shift);
    double sum = 0;
    int i = 0;
    while (i + 8 <= n) {
        __m256 part = _mm256_setzero_ps();
        int end = imin(n, i + 2048); /* short sums in float, the sum of them in double */
        for (; i + 8 <= end; i += 8) {
            __m256 e = exp8(_mm256_sub_ps(_mm256_loadu_ps(x + i), s));
            _mm256_storeu_ps(x + i, e);
            part = _mm256_add_ps(part, e);
        }
        sum += sum8(part);
    }
    for (; i < n; i++) {
        x[i] = exp_one(x[i] - shift);
        sum += x[i];
    }
    return sum;
}

AVX2_FN static __m256 sigmoid8(__m256 g)
{
    const __m256 one = _mm256_set1_ps(1.0f);
    return _mm256_div_ps(one, _mm256_add_ps(one, exp8(_mm256_sub_ps(_mm256_setzero_ps(), g))));
}

AVX2_FN static void silu_avx2(const float *g, const float *u, float *out, int n)
{
    int i = 0;
    for (; i + 8 <= n; i += 8) {
        __m256 x = _mm256_loadu_ps(g + i);
        _mm256_storeu_ps(out + i, _mm256_mul_ps(_mm256_mul_ps(x, sigmoid8(x)), _mm256_loadu_ps(u + i)));
    }
    silu_plain(g + i, u + i, out + i, n - i);
}

AVX2_FN static void silu_back_avx2(const float *g, const float *u, const float *d, float *dg, float *du, int n)
{
    const __m256 one = _mm256_set1_ps(1.0f);
    int i = 0;
    for (; i + 8 <= n; i += 8) {
        __m256 x = _mm256_loadu_ps(g + i), s = sigmoid8(x), dd = _mm256_loadu_ps(d + i);
        __m256 slope = _mm256_mul_ps(s, _mm256_fmadd_ps(x, _mm256_sub_ps(one, s), one));
        _mm256_storeu_ps(dg + i, _mm256_mul_ps(_mm256_mul_ps(dd, _mm256_loadu_ps(u + i)), slope));
        _mm256_storeu_ps(du + i, _mm256_mul_ps(dd, _mm256_mul_ps(x, s)));
    }
    silu_back_plain(g + i, u + i, d + i, dg + i, du + i, n - i);
}

AVX2_FN static __m256 gelu_inner8(__m256 x)
{
    __m256 cube = _mm256_fmadd_ps(_mm256_mul_ps(x, x), _mm256_set1_ps(GELU_CUBE), _mm256_set1_ps(1.0f));
    return sigmoid8(_mm256_mul_ps(_mm256_mul_ps(x, _mm256_set1_ps(GELU_TWICE)), cube));
}

AVX2_FN static void gelu_avx2(const float *g, const float *u, float *out, int n)
{
    int i = 0;
    for (; i + 8 <= n; i += 8) {
        __m256 x = _mm256_loadu_ps(g + i);
        _mm256_storeu_ps(out + i, _mm256_mul_ps(_mm256_mul_ps(x, gelu_inner8(x)), _mm256_loadu_ps(u + i)));
    }
    gelu_plain(g + i, u + i, out + i, n - i);
}

AVX2_FN static void gelu_back_avx2(const float *g, const float *u, const float *d, float *dg, float *du, int n)
{
    const __m256 one = _mm256_set1_ps(1.0f);
    int i = 0;
    for (; i + 8 <= n; i += 8) {
        __m256 x = _mm256_loadu_ps(g + i), s = gelu_inner8(x), dd = _mm256_loadu_ps(d + i);
        /* how fast twice z grows with x */
        __m256 steep = _mm256_mul_ps(_mm256_set1_ps(GELU_TWICE), _mm256_fmadd_ps(_mm256_mul_ps(x, x), _mm256_set1_ps(3.0f * GELU_CUBE), one));
        __m256 slope = _mm256_mul_ps(s, _mm256_fmadd_ps(_mm256_mul_ps(x, _mm256_sub_ps(one, s)), steep, one));
        _mm256_storeu_ps(dg + i, _mm256_mul_ps(_mm256_mul_ps(dd, _mm256_loadu_ps(u + i)), slope));
        _mm256_storeu_ps(du + i, _mm256_mul_ps(dd, _mm256_mul_ps(x, s)));
    }
    gelu_back_plain(g + i, u + i, d + i, dg + i, du + i, n - i);
}

static const kernels AVX2 = {"avx2", mk_avx2, q4_avx2, axpys_avx2, dots_avx2, exps_avx2, silu_avx2, silu_back_avx2, gelu_avx2, gelu_back_avx2};

/* ---------- for AVX alone ------------------------------------------------ */

/* Processors of 2011 to 2013, and cheaper ones long after, have the wide
 * registers without the multiply-add in one step and without whole numbers
 * in them. The sums, where nearly all the time goes, are written for them;
 * the rest is the plain code. */
#define MULADD(v, b, c) _mm256_add_ps(c, _mm256_mul_ps(v, b))

AVX_FN static void mk_avx(int k, const float **a, const float *bp, float *c)
{
    __m256 c00 = _mm256_setzero_ps(), c01 = c00, c10 = c00, c11 = c00, c20 = c00, c21 = c00;
    __m256 c30 = c00, c31 = c00, c40 = c00, c41 = c00, c50 = c00, c51 = c00;
    const float *a0 = a[0], *a1 = a[1], *a2 = a[2], *a3 = a[3], *a4 = a[4], *a5 = a[5];
    for (int l = 0; l < k; l++, bp += NC) {
        __m256 b0 = _mm256_loadu_ps(bp), b1 = _mm256_loadu_ps(bp + 8), v;
        v = _mm256_broadcast_ss(a0 + l);
        c00 = MULADD(v, b0, c00);
        c01 = MULADD(v, b1, c01);
        v = _mm256_broadcast_ss(a1 + l);
        c10 = MULADD(v, b0, c10);
        c11 = MULADD(v, b1, c11);
        v = _mm256_broadcast_ss(a2 + l);
        c20 = MULADD(v, b0, c20);
        c21 = MULADD(v, b1, c21);
        v = _mm256_broadcast_ss(a3 + l);
        c30 = MULADD(v, b0, c30);
        c31 = MULADD(v, b1, c31);
        v = _mm256_broadcast_ss(a4 + l);
        c40 = MULADD(v, b0, c40);
        c41 = MULADD(v, b1, c41);
        v = _mm256_broadcast_ss(a5 + l);
        c50 = MULADD(v, b0, c50);
        c51 = MULADD(v, b1, c51);
    }
    _mm256_storeu_ps(c, c00);
    _mm256_storeu_ps(c + 8, c01);
    _mm256_storeu_ps(c + 16, c10);
    _mm256_storeu_ps(c + 24, c11);
    _mm256_storeu_ps(c + 32, c20);
    _mm256_storeu_ps(c + 40, c21);
    _mm256_storeu_ps(c + 48, c30);
    _mm256_storeu_ps(c + 56, c31);
    _mm256_storeu_ps(c + 64, c40);
    _mm256_storeu_ps(c + 72, c41);
    _mm256_storeu_ps(c + 80, c50);
    _mm256_storeu_ps(c + 88, c51);
}

AVX_FN static void axpys_avx(int n, int r, const float *coef, const float *rows, ptrdiff_t stride, float *y)
{
    for (int i = 0; i < r; i++) {
        const float *x = rows + i * stride;
        __m256 k0 = _mm256_broadcast_ss(coef + i);
        int j = 0;
        for (; j + 8 <= n; j += 8) _mm256_storeu_ps(y + j, MULADD(k0, _mm256_loadu_ps(x + j), _mm256_loadu_ps(y + j)));
        for (; j < n; j++) y[j] += coef[i] * x[j];
    }
}

AVX_FN static void dots_avx(int n, int r, const float *x, const float *rows, ptrdiff_t stride, float *out)
{
    for (int i = 0; i < r; i++) {
        const float *w = rows + i * stride;
        __m256 s0 = _mm256_setzero_ps(), s1 = s0;
        float part[8], s = 0;
        int j = 0;
        for (; j + 16 <= n; j += 16) {
            s0 = MULADD(_mm256_loadu_ps(x + j), _mm256_loadu_ps(w + j), s0);
            s1 = MULADD(_mm256_loadu_ps(x + j + 8), _mm256_loadu_ps(w + j + 8), s1);
        }
        _mm256_storeu_ps(part, _mm256_add_ps(s0, s1));
        for (int q = 0; q < 8; q++) s += part[q];
        for (; j < n; j++) s += x[j] * w[j];
        out[i] = s;
    }
}

static const kernels AVX = {"avx", mk_avx, q4_plain, axpys_avx, dots_avx, exps_plain, silu_plain, silu_back_plain, gelu_plain, gelu_back_plain};

/* What the processor has, and whether the system keeps the wide registers
 * when it switches between programs: 0 nothing of this, 1 AVX, 2 also AVX2,
 * the multiply-add and the conversion of half floats. */
static int wide_level(void)
{
    unsigned a = 0, b = 0, c = 0, d = 0, lo;
#if defined(_MSC_VER) && !defined(__clang__)
    int r[4];
    __cpuid(r, 0);
    int most = r[0];
    __cpuid(r, 1);
    c = (unsigned)r[2];
    if (!(c & 1u << 27) || !(c & 1u << 28)) return 0;
    lo = (unsigned)_xgetbv(0);
    if (most >= 7) {
        __cpuidex(r, 7, 0);
        b = (unsigned)r[1];
    }
    (void)a;
    (void)d;
#else
    unsigned c7 = 0, hi;
    if (!__get_cpuid(1, &a, &b, &c, &d)) return 0;
    if (!(c & 1u << 27) || !(c & 1u << 28)) return 0;
    __asm__("xgetbv" : "=a"(lo), "=d"(hi) : "c"(0));
    (void)hi;
    b = 0;
    if (!__get_cpuid_count(7, 0, &a, &b, &c7, &d)) b = 0;
#endif
    if ((lo & 6u) != 6u) return 0;
    return (c & 1u << 12) && (c & 1u << 29) && (b & 1u << 5) ? 2 : 1;
}
#endif

static const kernels *K;

const char *an_tk_name(void)
{
    if (!K) {
#if defined(X86_64)
        int level = wide_level();
        K = level == 2 ? &AVX2 : level == 1 ? &AVX : &PLAIN;
#else
        K = &PLAIN;
#endif
    }
    return K->name;
}

int an_tk_use(const char *name)
{
    if (strcmp(name, "plain") == 0) K = &PLAIN;
#if defined(X86_64)
    else if (strcmp(name, "avx2") == 0 && wide_level() == 2) K = &AVX2;
    else if (strcmp(name, "avx") == 0 && wide_level() >= 1) K = &AVX;
#endif
    else return -1;
    return 0;
}

static const kernels *kernels_now(void)
{
    if (!K) (void)an_tk_name();
    return K;
}

/* ---------- weights ----------------------------------------------------- */

void an_tk_row(const an_tk_weight *w, int row, int from, int to, float *out)
{
    const unsigned char *p = w->data + (size_t)row * an_gguf_row_bytes(w->type, (uint64_t)w->in);
    switch (w->type) {
    case AN_GGUF_F32: memcpy(out, p + (size_t)from * 4, (size_t)(to - from) * 4); break;
    case AN_GGUF_F16:
        for (int i = from; i < to; i++) {
            uint16_t h;
            memcpy(&h, p + (size_t)i * 2, 2);
            out[i - from] = half_to_float(h);
        }
        break;
    case AN_GGUF_BF16:
        for (int i = from; i < to; i++) {
            uint32_t bits = (uint32_t)p[(size_t)i * 2] << 16 | (uint32_t)p[(size_t)i * 2 + 1] << 24;
            memcpy(out + (i - from), &bits, 4);
        }
        break;
    case AN_GGUF_Q4_0: kernels_now()->q4(p + (size_t)(from / 32) * 18, (to - from) / 32, out); break;
    case AN_GGUF_Q4_1: q4_1_plain(p + (size_t)(from / 32) * 20, (to - from) / 32, out); break;
    case AN_GGUF_Q5_0: q5_plain(p + (size_t)(from / 32) * 22, (to - from) / 32, 0, out); break;
    case AN_GGUF_Q5_1: q5_plain(p + (size_t)(from / 32) * 24, (to - from) / 32, 1, out); break;
    case AN_GGUF_Q8_0: q8_plain(p + (size_t)(from / 32) * 34, (to - from) / 32, out); break;
    case AN_GGUF_Q2_K:
    case AN_GGUF_Q3_K:
    case AN_GGUF_Q4_K:
    case AN_GGUF_Q5_K:
    case AN_GGUF_Q6_K: k_parts(w->type, p, from, to, out); break;
    default: memset(out, 0, (size_t)(to - from) * sizeof(float)); break;
    }
}

/* ---------- matrices ---------------------------------------------------- */

size_t an_tk_strips(int k, int n) { return (size_t)((n + NC - 1) / NC) * (size_t)k * NC; }

void an_tk_pack(const float *b, ptrdiff_t stride, int k, int n, float *bp)
{
    for (int j0 = 0; j0 < n; j0 += NC) {
        int cols = imin(NC, n - j0);
        for (int l = 0; l < k; l++, bp += NC) {
            memcpy(bp, b + l * stride + j0, (size_t)cols * sizeof(float));
            for (int j = cols; j < NC; j++) bp[j] = 0;
        }
    }
}

static void pack_t_strip(const float *bt, ptrdiff_t stride, int k, int cols, float *bp)
{
    for (int j = 0; j < NC; j++) {
        if (j < cols) {
            const float *src = bt + j * stride;
            for (int l = 0; l < k; l++) bp[(size_t)l * NC + j] = src[l];
        } else
            for (int l = 0; l < k; l++) bp[(size_t)l * NC + j] = 0;
    }
}

void an_tk_pack_t(const float *bt, ptrdiff_t stride, int k, int n, float *bp)
{
    for (int j0 = 0; j0 < n; j0 += NC) pack_t_strip(bt + j0 * stride, stride, k, imin(NC, n - j0), bp + (size_t)(j0 / NC) * k * NC);
}

typedef struct {
    const float *bt;
    ptrdiff_t stride;
    int k, n;
    float *bp;
} pack_job;

static void pack_item(void *arg, int item, int worker_index)
{
    const pack_job *j = (const pack_job *)arg;
    (void)worker_index;
    pack_t_strip(j->bt + (ptrdiff_t)item * NC * j->stride, j->stride, j->k, imin(NC, j->n - item * NC), j->bp + (size_t)item * j->k * NC);
}

void an_tk_pack_t_all(an_pool *p, const float *bt, ptrdiff_t stride, int k, int n, float *bp)
{
    pack_job j = {bt, stride, k, n, bp};
    an_pool_run(p, (n + NC - 1) / NC, pack_item, &j);
}

void an_tk_gemm(int m, int n, int k, const float *a, ptrdiff_t a_stride, const float *bp, float *c, ptrdiff_t c_stride, int add)
{
    const kernels *kn = kernels_now();
    float block[MR * NC];
    for (int i = 0; i < m; i += MR) {
        const float *rows[MR];
        int rn = imin(MR, m - i);
        for (int r = 0; r < MR; r++) rows[r] = a + (i + (r < rn ? r : 0)) * a_stride;
        for (int j = 0; j < n; j += NC) {
            int cols = imin(NC, n - j);
            kn->mk(k, rows, bp + (size_t)(j / NC) * k * NC, block);
            for (int r = 0; r < rn; r++) {
                float *dst = c + (i + r) * c_stride + j;
                if (add)
                    for (int q = 0; q < cols; q++) dst[q] += block[r * NC + q];
                else memcpy(dst, block + r * NC, (size_t)cols * sizeof(float));
            }
        }
    }
}

/* ----- a layer forwards: rows of W by strips of tokens ----- */

typedef struct {
    an_pool *pool;
    const kernels *kn;
    const an_tk_weight *w;
    const float *xp;
    float *y;
    ptrdiff_t y_stride;
    int n, add, batch;
} mul_job;

static void mul_item(void *arg, int item, int worker_index)
{
    const mul_job *j = (const mul_job *)arg;
    const an_tk_weight *w = j->w;
    float *rows = (float *)an_pool_scratch(j->pool, worker_index, 0), block[MR * NC];
    int r0 = item * j->batch, r1 = imin(r0 + j->batch, w->out), in = w->in;
    for (int r = r0; r < r1; r++) an_tk_row(w, r, 0, in, rows + (size_t)(r - r0) * in);
    for (int t0 = 0; t0 < j->n; t0 += NC) {
        const float *bp = j->xp + (size_t)(t0 / NC) * in * NC;
        int tokens = imin(NC, j->n - t0);
        for (int r = r0; r < r1; r += MR) {
            const float *a[MR];
            int rn = imin(MR, r1 - r);
            for (int q = 0; q < MR; q++) a[q] = rows + (size_t)(r - r0 + (q < rn ? q : 0)) * in;
            j->kn->mk(in, a, bp, block);
            for (int t = 0; t < tokens; t++) {
                float *dst = j->y + (t0 + t) * j->y_stride + r;
                if (j->add)
                    for (int q = 0; q < rn; q++) dst[q] += block[q * NC + t];
                else
                    for (int q = 0; q < rn; q++) dst[q] = block[q * NC + t];
            }
        }
    }
}

int an_tk_mul(an_pool *p, const an_tk_weight *w, const float *xp, int n, float *y, ptrdiff_t y_stride, int add)
{
    mul_job j = {p, kernels_now(), w, xp, y, y_stride, n, add, 0};
    /* as many rows as fit in the cache nearest but one to a core */
    j.batch = 65536 / w->in / MR * MR;
    if (j.batch < MR) j.batch = MR;
    if (an_pool_reserve(p, 0, (size_t)j.batch * (size_t)w->in * sizeof(float)) != 0) return -1;
    an_pool_run(p, (w->out + j.batch - 1) / j.batch, mul_item, &j);
    return 0;
}

/* ----- and backwards: strips of W's columns by rows of tokens ----- */

#define BACK_COLS 64   /* columns of W a thread takes at a time */
#define BACK_ROWS 512  /* and rows of it unpacked at a time */
#define HEAD_ROWS 256  /* the same for a matrix with very many rows */
#define MANY_ROWS 8192 /* from here on, threads share the rows out instead of the columns */

typedef struct {
    an_pool *pool;
    const kernels *kn;
    const an_tk_weight *w;
    const float *dy;
    ptrdiff_t dy_stride, dx_stride;
    float *dx;
    int n;
    unsigned char *used; /* per worker, when each has a sum of its own */
} back_job;

/* Rows j0..j1 and columns i0..i1 of W, added into dst[t][i - i0]. */
static void back_cell(const back_job *j, float *wp, int i0, int i1, int j0, int j1, float *dst, ptrdiff_t dst_stride)
{
    float part[BACK_COLS], block[MR * NC];
    int kc = j1 - j0, strips = (i1 - i0 + NC - 1) / NC;
    for (int r = j0; r < j1; r++)
        for (int i = i0; i < i1; i += BACK_COLS) {
            int cols = imin(BACK_COLS, i1 - i);
            an_tk_row(j->w, r, i, i + cols, part);
            for (int q = 0; q < cols; q += NC) {
                float *slot = wp + ((size_t)((i - i0 + q) / NC) * kc + (r - j0)) * NC;
                int take = imin(NC, cols - q);
                memcpy(slot, part + q, (size_t)take * sizeof(float));
                for (int z = take; z < NC; z++) slot[z] = 0;
            }
        }
    for (int t = 0; t < j->n; t += MR) {
        const float *a[MR];
        int tn = imin(MR, j->n - t);
        for (int q = 0; q < MR; q++) a[q] = j->dy + (t + (q < tn ? q : 0)) * j->dy_stride + j0;
        for (int s = 0; s < strips; s++) {
            int cols = imin(NC, i1 - i0 - s * NC);
            j->kn->mk(kc, a, wp + (size_t)s * kc * NC, block);
            for (int q = 0; q < tn; q++) {
                float *d = dst + (t + q) * dst_stride + s * NC;
                for (int c = 0; c < cols; c++) d[c] += block[q * NC + c];
            }
        }
    }
}

static void back_columns(void *arg, int item, int worker_index)
{
    const back_job *j = (const back_job *)arg;
    float *wp = (float *)an_pool_scratch(j->pool, worker_index, 0);
    int i0 = item * BACK_COLS, i1 = imin(i0 + BACK_COLS, j->w->in);
    for (int j0 = 0; j0 < j->w->out; j0 += BACK_ROWS)
        back_cell(j, wp, i0, i1, j0, imin(j0 + BACK_ROWS, j->w->out), j->dx + i0, j->dx_stride);
}

static void back_rows(void *arg, int item, int worker_index)
{
    const back_job *j = (const back_job *)arg;
    float *wp = (float *)an_pool_scratch(j->pool, worker_index, 0), *sum = (float *)an_pool_scratch(j->pool, worker_index, 1);
    int j0 = item * HEAD_ROWS;
    if (!j->used[worker_index]) {
        memset(sum, 0, (size_t)j->n * (size_t)j->w->in * sizeof(float));
        j->used[worker_index] = 1;
    }
    back_cell(j, wp, 0, j->w->in, j0, imin(j0 + HEAD_ROWS, j->w->out), sum, j->w->in);
}

int an_tk_mul_back(an_pool *p, const an_tk_weight *w, const float *dy, ptrdiff_t dy_stride, int n, float *dx, ptrdiff_t dx_stride)
{
    back_job j = {p, kernels_now(), w, dy, dy_stride, dx_stride, dx, n, NULL};
    if (w->out < MANY_ROWS) {
        if (an_pool_reserve(p, 0, (size_t)(BACK_COLS / NC) * BACK_ROWS * NC * sizeof(float)) != 0) return -1;
        an_pool_run(p, (w->in + BACK_COLS - 1) / BACK_COLS, back_columns, &j);
        return 0;
    }
    int threads = an_pool_threads(p);
    j.used = (unsigned char *)calloc((size_t)threads, 1);
    if (!j.used || an_pool_reserve(p, 0, an_tk_strips(HEAD_ROWS, w->in) * sizeof(float)) != 0 ||
        an_pool_reserve(p, 1, (size_t)n * (size_t)w->in * sizeof(float)) != 0) {
        free(j.used);
        return -1;
    }
    an_pool_run(p, (w->out + HEAD_ROWS - 1) / HEAD_ROWS, back_rows, &j);
    for (int t = 0; t < threads; t++) {
        const float *sum = (const float *)an_pool_scratch(p, t, 1);
        if (!j.used[t]) continue;
        for (int i = 0; i < n; i++) {
            float *d = dx + i * dx_stride;
            const float *s = sum + (size_t)i * w->in;
            for (int c = 0; c < w->in; c++) d[c] += s[c];
        }
    }
    free(j.used);
    return 0;
}

/* ---------- smaller pieces ---------------------------------------------- */

void an_tk_axpys(int n, int r, const float *coef, const float *rows, ptrdiff_t stride, float *y)
{
    kernels_now()->axpys(n, r, coef, rows, stride, y);
}

void an_tk_dots(int n, int r, const float *x, const float *rows, ptrdiff_t stride, float *out)
{
    kernels_now()->dots(n, r, x, rows, stride, out);
}

double an_tk_exps(float *x, int n, float shift) { return kernels_now()->exps(x, n, shift); }
void an_tk_silu_mul(const float *g, const float *u, float *out, int n) { kernels_now()->silu(g, u, out, n); }

void an_tk_gelu_mul(const float *g, const float *u, float *out, int n) { kernels_now()->gelu(g, u, out, n); }

void an_tk_gelu_mul_back(const float *g, const float *u, const float *d, float *dg, float *du, int n)
{
    kernels_now()->gelu_back(g, u, d, dg, du, n);
}

void an_tk_silu_mul_back(const float *g, const float *u, const float *d, float *dg, float *du, int n)
{
    kernels_now()->silu_back(g, u, d, dg, du, n);
}
