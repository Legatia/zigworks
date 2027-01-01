/* The arithmetic of training, held against the same sums written out plainly,
 * once for each kind of code this processor can run. */
#include "../src/gguf.h"
#include "../src/tkernel.h"
#include "t.h"

#include <stdlib.h>

static uint32_t g_seed = 12345;
static float rnd(void) /* -1..1 */
{
    g_seed = g_seed * 1664525u + 1013904223u;
    return (float)(g_seed >> 8) / 8388608.0f - 1.0f;
}

static float *randoms(size_t n)
{
    float *p = (float *)malloc((n + 1) * sizeof(float));
    for (size_t i = 0; p && i < n; i++) p[i] = rnd();
    return p;
}

/* A half-precision number, worked out from its definition. */
static double half(uint16_t h)
{
    int e = (h >> 10) & 31, m = h & 1023;
    double v = e == 0 ? ldexp(m, -24) : ldexp(1024 + m, e - 25);
    return h & 0x8000 ? -v : v;
}

static uint16_t some_half(void)
{
    uint32_t size = (g_seed >> 20) % 0x0c00; /* before the sign is drawn: in one expression a compiler may take either first */
    return (uint16_t)(0x3000 + size + (rnd() < 0 ? 0x8000 : 0));
}

static double half_at(const unsigned char *b) { return half((uint16_t)(b[0] | b[1] << 8)); }

/* One number out of a group of 32 or 256 packed together, by the definition
 * of its kind (ggml/src/ggml-quants.c in llama.cpp), each on its own: which
 * the code under test never does. */
static double one(uint32_t type, const unsigned char *b, int i)
{
    int l = i % 32;
    switch (type) {
    case AN_GGUF_Q4_0: return ((i < 16 ? b[2 + i] & 15 : b[2 + i - 16] >> 4) - 8) * half_at(b);
    case AN_GGUF_Q4_1: return (i < 16 ? b[4 + i] & 15 : b[4 + i - 16] >> 4) * half_at(b) + half_at(b + 2);
    case AN_GGUF_Q5_0: return (((i < 16 ? b[6 + i] & 15 : b[6 + i - 16] >> 4) | ((b[2 + i / 8] >> i % 8) & 1) << 4) - 16) * half_at(b);
    case AN_GGUF_Q5_1: return ((i < 16 ? b[8 + i] & 15 : b[8 + i - 16] >> 4) | ((b[4 + i / 8] >> i % 8) & 1) << 4) * half_at(b) + half_at(b + 2);
    case AN_GGUF_Q8_0: return (int8_t)b[2 + i] * half_at(b);
    case AN_GGUF_Q2_K: { /* 16 scales with least values, 64 bytes of four numbers each, a step, a step for the least */
        int sc = b[i / 16], q = (b[16 + i / 128 * 32 + l] >> 2 * (i % 128 / 32)) & 3;
        return half_at(b + 80) * (sc & 15) * q - half_at(b + 82) * (sc >> 4);
    }
    case AN_GGUF_Q3_K: { /* 32 bytes of third bits, 64 of the two low ones, 12 of scales, a step */
        int g = i / 16, q = (b[32 + i / 128 * 32 + l] >> 2 * (i % 128 / 32)) & 3, third = (b[l] >> i / 32) & 1;
        int scale = (g < 8 ? b[96 + g] & 15 : b[96 + g - 8] >> 4) | ((b[104 + g % 4] >> 2 * (g / 4)) & 3) << 4;
        return half_at(b + 108) * (scale - 32) * (q - (third ? 0 : 4));
    }
    case AN_GGUF_Q4_K:
    case AN_GGUF_Q5_K: { /* two steps, 12 bytes of scales and least values, (32 of fifth bits,) 128 of the four low ones */
        const unsigned char *sc = b + 4, *qs = b + (type == AN_GGUF_Q4_K ? 16 : 48);
        int j = i / 32, q = i % 64 < 32 ? qs[i / 64 * 32 + l] & 15 : qs[i / 64 * 32 + l] >> 4;
        int scale = j < 4 ? sc[j] & 63 : (sc[j + 4] & 15) | (sc[j - 4] >> 6) << 4;
        int least = j < 4 ? sc[j + 4] & 63 : (sc[j + 4] >> 4) | (sc[j] >> 6) << 4;
        if (type == AN_GGUF_Q5_K) q |= ((b[16 + l] >> j) & 1) << 4;
        return half_at(b) * scale * q - half_at(b + 2) * least;
    }
    case AN_GGUF_Q6_K: { /* 128 bytes of the four low bits, 64 of the two high ones, 16 scales, a step */
        int h = i / 128, quarter = i % 128 / 32, low = b[h * 64 + l + quarter % 2 * 32], high = (b[128 + h * 32 + l] >> 2 * quarter) & 3;
        return half_at(b + 208) * (int8_t)b[192 + i / 16] * (((quarter < 2 ? low & 15 : low >> 4) | high << 4) - 32);
    }
    default: return 0;
    }
}

/* Where in a group its steps are: half-precision numbers. */
static int step_at(uint32_t type, int which)
{
    static const struct {
        uint32_t type;
        int at[2];
    } steps[] = {{AN_GGUF_Q4_0, {0, -1}}, {AN_GGUF_Q4_1, {0, 2}},   {AN_GGUF_Q5_0, {0, -1}},   {AN_GGUF_Q5_1, {0, 2}}, {AN_GGUF_Q8_0, {0, -1}},
                 {AN_GGUF_Q2_K, {80, 82}}, {AN_GGUF_Q3_K, {108, -1}}, {AN_GGUF_Q4_K, {0, 2}},  {AN_GGUF_Q5_K, {0, 2}}, {AN_GGUF_Q6_K, {208, -1}}};
    for (size_t i = 0; i < sizeof(steps) / sizeof(steps[0]); i++)
        if (steps[i].type == type) return steps[i].at[which];
    return -1;
}

/* A matrix as a file stores it, and the same as plain numbers. With `wild`
 * the steps of a packed kind are of any size a half can have, as nothing
 * says they are not; without, about one size, so that every number comes
 * out exactly whichever way it is worked out. */
static unsigned char *stored_as(uint32_t type, int in, int out, double *plain, int wild)
{
    size_t row = an_gguf_row_bytes(type, (uint64_t)in);
    int group = an_gguf_group(type), bytes = (int)an_gguf_row_bytes(type, (uint64_t)group);
    unsigned char *data = (unsigned char *)malloc(row * (size_t)out), *p = data;
    for (int r = 0; data && r < out; r++)
        for (int i = 0; i < in;) {
            if (type == AN_GGUF_F32) {
                float v = rnd();
                memcpy(p, &v, 4);
                plain[(size_t)r * in + i] = v;
                p += 4, i++;
            } else if (type == AN_GGUF_F16) {
                uint16_t h = some_half();
                memcpy(p, &h, 2);
                plain[(size_t)r * in + i] = half(h);
                p += 2, i++;
            } else if (type == AN_GGUF_BF16) { /* the upper half of a float */
                float v = 3.0f * rnd();
                uint32_t bits;
                memcpy(&bits, &v, 4);
                bits &= 0xffff0000u;
                memcpy(&v, &bits, 4);
                p[0] = (unsigned char)(bits >> 16), p[1] = (unsigned char)(bits >> 24);
                plain[(size_t)r * in + i] = v;
                p += 2, i++;
            } else {
                for (int k = 0; k < bytes; k++) {
                    rnd();
                    p[k] = (unsigned char)(g_seed >> 16);
                }
                for (int k = 0; k < 2; k++) {
                    int at = step_at(type, k);
                    uint16_t h = some_half();
                    if (at < 0) continue;
                    if (wild) h = (uint16_t)(p[at] | p[at + 1] << 8), h = (h & 0x7c00) == 0x7c00 ? h & 0xbfff : h; /* but a number */
                    memcpy(p + at, &h, 2);
                }
                for (int j = 0; j < group; j++) plain[(size_t)r * in + i + j] = one(type, p, j);
                p += bytes, i += group;
            }
        }
    return data;
}

static unsigned char *stored(uint32_t type, int in, int out, double *plain) { return stored_as(type, in, out, plain, 0); }

/* The same bytes unpacked by ggml itself (ggml-base.dll of llama.cpp b13604,
 * its dequantize_row_* and its two conversions of halves), all the floats it
 * gave run into one number. So the code is held against the one whose files
 * it reads, and not only against this file's reading of it; and with steps of
 * any size, against its rounding too. */
enum { GGML_IN = 768, GGML_OUT = 5 };
static const struct {
    uint32_t type;
    uint64_t ggml;
} GGML_GAVE[] = {
    {AN_GGUF_F16, 0xc180ef2a5c8fb276ull},  {AN_GGUF_BF16, 0xe0859b2cda935d0cull}, {AN_GGUF_Q4_0, 0x39f93ee828f462dcull},
    {AN_GGUF_Q4_1, 0x5ef860148fefa852ull}, {AN_GGUF_Q5_0, 0x2ba921a5737a1363ull}, {AN_GGUF_Q5_1, 0xd26e75a2a57d6496ull},
    {AN_GGUF_Q8_0, 0xa46fd4f0f55dd75bull}, {AN_GGUF_Q2_K, 0x011ea53b505fa264ull}, {AN_GGUF_Q3_K, 0xedec1df783cb6557ull},
    {AN_GGUF_Q4_K, 0xc5ad05340aa4b8baull}, {AN_GGUF_Q5_K, 0x42e62bbe73fbb2c9ull}, {AN_GGUF_Q6_K, 0x36bd2ecc82a804abull},
};

static unsigned char *ggml_bytes(uint32_t type, double *plain)
{
    g_seed = 20261223u + type;
    return stored_as(type, GGML_IN, GGML_OUT, plain, 1);
}

static uint64_t run_into_one(const float *v, size_t n)
{
    uint64_t h = 1469598103934665603ull;
    for (size_t i = 0; i < n; i++) {
        uint32_t bits;
        memcpy(&bits, &v[i], 4);
        for (int k = 0; k < 4; k++) h = (h ^ ((bits >> 8 * k) & 255u)) * 1099511628211ull;
    }
    return h;
}

static double worst(const float *got, const double *want, size_t n)
{
    double w = 0, scale = 1e-30;
    for (size_t i = 0; i < n; i++) scale = fabs(want[i]) > scale ? fabs(want[i]) : scale;
    for (size_t i = 0; i < n; i++) w = fabs(got[i] - want[i]) > w ? fabs(got[i] - want[i]) : w;
    return w / scale;
}

static void as_ggml_has_it(void)
{
    static double plain[GGML_IN * GGML_OUT];
    static float all[GGML_IN * GGML_OUT];
    for (size_t k = 0; k < sizeof(GGML_GAVE) / sizeof(GGML_GAVE[0]); k++) {
        unsigned char *data = ggml_bytes(GGML_GAVE[k].type, plain);
        an_tk_weight w = {data, GGML_GAVE[k].type, GGML_IN, GGML_OUT};
        CHECK(data != NULL);
        for (int r = 0; data && r < GGML_OUT; r++) an_tk_row(&w, r, 0, GGML_IN, all + r * GGML_IN);
        uint64_t got = run_into_one(all, GGML_IN * GGML_OUT);
        if (got != GGML_GAVE[k].ggml) fprintf(stderr, "kind %u: unpacked to %016llx, ggml to %016llx\n", (unsigned)GGML_GAVE[k].type, (unsigned long long)got, (unsigned long long)GGML_GAVE[k].ggml);
        CHECK(got == GGML_GAVE[k].ggml);
        /* and by this file's reading, as near as a float is to the exact sum */
        CHECK(worst(all, plain, GGML_IN * GGML_OUT) < 1e-6);
        free(data);
    }
}

static void layer(an_pool *pool, uint32_t type, int in, int out, int n)
{
    double *plain = (double *)malloc((size_t)in * out * sizeof(double));
    unsigned char *data = stored(type, in, out, plain);
    an_tk_weight w = {data, type, in, out};
    int ys = out + 3, xs = in + 5;
    float *x = randoms((size_t)n * xs), *xp = (float *)malloc(an_tk_strips(in, n) * sizeof(float));
    float *y = randoms((size_t)n * ys), *dy = randoms((size_t)n * ys), *dx = randoms((size_t)n * xs);
    float *row = (float *)malloc((size_t)in * sizeof(float));
    double *want = (double *)calloc((size_t)n * (size_t)(ys > xs ? ys : xs), sizeof(double));
    CHECK(plain && data && x && xp && y && dy && dx && row && want);

    /* rows, whole and in part */
    double off = 0;
    for (int r = 0; r < out; r += 1 + out / 7) {
        an_tk_row(&w, r, 0, in, row);
        off += worst(row, plain + (size_t)r * in, (size_t)in);
        /* in part: from a place where a kind that packs numbers may be cut, to another or to the end */
        int cut = an_gguf_group(type) == 256 ? 64 : 32, from = in >= 3 * cut ? cut : 0, to = in >= 3 * cut ? in - cut : in;
        an_tk_row(&w, r, from, to, row);
        off += worst(row, plain + (size_t)r * in + from, (size_t)(to - from));
        if (in >= 3 * cut) {
            an_tk_row(&w, r, in - 2 * cut, in, row);
            off += worst(row, plain + (size_t)r * in + in - 2 * cut, (size_t)(2 * cut));
        }
    }
    CHECK(off == 0);

    /* forwards: set, then added on top */
    an_tk_pack_t_all(pool, x, xs, in, n, xp);
    for (int add = 0; add < 2; add++) {
        for (int t = 0; t < n; t++)
            for (int j = 0; j < ys; j++) {
                double s = add || j >= out ? y[t * ys + j] : 0;
                for (int i = 0; j < out && i < in; i++) s += plain[(size_t)j * in + i] * x[t * xs + i];
                want[t * ys + j] = s;
            }
        CHECK(an_tk_mul(pool, &w, xp, n, y, ys, add) == 0);
        CHECK(worst(y, want, (size_t)n * ys) < 2e-5); /* what lies between the rows is untouched, too */
    }

    /* backwards: added to what was there */
    for (int t = 0; t < n; t++)
        for (int i = 0; i < xs; i++) {
            double s = dx[t * xs + i];
            for (int j = 0; i < in && j < out; j++) s += plain[(size_t)j * in + i] * dy[t * ys + j];
            want[t * xs + i] = s;
        }
    CHECK(an_tk_mul_back(pool, &w, dy, ys, n, dx, xs) == 0);
    CHECK(worst(dx, want, (size_t)n * xs) < 2e-5);

    free(plain), free(data), free(x), free(xp), free(y), free(dy), free(dx), free(row), free(want);
}

static void small_pieces(void)
{
    enum { M = 13, N = 37, K = 29 };
    float *a = randoms(M * (K + 2)), *b = randoms(K * (N + 1)), *bt = randoms(N * (K + 4)), *c = randoms(M * (N + 3));
    float *bp = (float *)malloc(an_tk_strips(K, N) * sizeof(float));
    double want[M * (N + 3)];
    CHECK(a && b && bt && c && bp);

    for (int from_t = 0; from_t < 2; from_t++)
        for (int add = 0; add < 2; add++) {
            if (from_t) an_tk_pack_t(bt, K + 4, K, N, bp);
            else an_tk_pack(b, N + 1, K, N, bp);
            for (int i = 0; i < M; i++)
                for (int j = 0; j < N + 3; j++) {
                    double s = add || j >= N ? c[i * (N + 3) + j] : 0;
                    for (int l = 0; j < N && l < K; l++) s += (double)a[i * (K + 2) + l] * (from_t ? bt[j * (K + 4) + l] : b[l * (N + 1) + j]);
                    want[i * (N + 3) + j] = s;
                }
            an_tk_gemm(M, N, K, a, K + 2, bp, c, N + 3, add);
            CHECK(worst(c, want, M * (N + 3)) < 1e-5);
        }

    /* sums of rows, and products with rows */
    for (int r = 1; r <= 9; r += 4) {
        float y[N + 1], coef[9], got[9];
        double wy[N + 1], wd[9];
        for (int j = 0; j <= N; j++) wy[j] = y[j] = rnd();
        for (int i = 0; i < r; i++) {
            coef[i] = rnd();
            wd[i] = 0;
            for (int j = 0; j < N; j++) {
                wy[j] += (double)coef[i] * b[i * (N + 1) + j];
                wd[i] += (double)bt[j] * b[i * (N + 1) + j];
            }
        }
        an_tk_axpys(N, r, coef, b, N + 1, y);
        an_tk_dots(N, r, bt, b, N + 1, got);
        CHECK(worst(y, wy, N + 1) < 1e-5 && worst(got, wd, (size_t)r) < 1e-5);
    }

    /* exp and what is built on it */
    enum { E = 1003 };
    float x[E], g[E], u[E], d[E], out[E], dg[E], du[E];
    double sum = 0, off = 0, off2 = 0;
    for (int i = 0; i < E; i++) {
        x[i] = 85.0f * rnd() + 1.5f;
        sum += exp((double)(float)(x[i] - 1.5f)); /* the difference as a float has it */
    }
    float keep[E];
    memcpy(keep, x, sizeof(x));
    CHECK_NEAR(an_tk_exps(x, E, 1.5f), sum, 1e-5);
    for (int i = 0; i < E; i++) {
        double e = exp((double)(float)(keep[i] - 1.5f)), rel = fabs(x[i] - e) / e;
        off = rel > off ? rel : off;
    }
    CHECK(off < 5e-7);
    float far[4] = {-1000.0f, 1000.0f, 0.0f, -0.0f};
    an_tk_exps(far, 4, 0);
    CHECK(far[0] >= 0 && far[0] < 1e-30f && far[1] > 1e30f && far[1] < INFINITY && far[2] == 1.0f && far[3] == 1.0f);
    /* what is no number stays none, where eight are done at once and in the rest at the end: a loss worked
     * out from it has to be no number too, which is how a run notices */
    float none[21], gn[21], un[21], on[21];
    for (int i = 0; i < 21; i++) none[i] = 0.25f * (float)i, gn[i] = 0.5f * (float)i - 4.0f, un[i] = 1.0f;
    none[3] = NAN, none[18] = NAN, gn[5] = NAN, gn[19] = NAN;
    double nsum = an_tk_exps(none, 21, 0.5f);
    CHECK(isnan(nsum) && isnan(none[3]) && isnan(none[18]));
    an_tk_silu_mul(gn, un, on, 21);
    CHECK(isnan(on[5]) && isnan(on[19]));
    for (int i = 0, sound = 0; i < 21; i++) {
        sound += !isnan(none[i]) + !isnan(on[i]);
        if (i == 20) CHECK(sound == 2 * 19); /* and only those */
    }

    for (int i = 0; i < E; i++) g[i] = 12.0f * rnd(), u[i] = rnd(), d[i] = rnd();
    an_tk_silu_mul(g, u, out, E);
    an_tk_silu_mul_back(g, u, d, dg, du, E);
    for (int i = 0; i < E; i++) {
        double s = 1 / (1 + exp(-(double)g[i])), silu = g[i] * s, slope = s * (1 + g[i] * (1 - s));
        off = fabs(out[i] - silu * u[i]);
        off2 = off > off2 ? off : off2;
        off = fabs(dg[i] - d[i] * u[i] * slope) + fabs(du[i] - d[i] * silu);
        off2 = off > off2 ? off : off2;
    }
    CHECK(off2 < 5e-6);
    /* the same with gelu: the form with a tanh, as ggml has it */
    off2 = 0;
    g[0] = 0.0f, g[1] = -0.0f, g[2] = 30.0f, g[3] = -30.0f, g[4] = 1e-6f, g[5] = -8.0f, g[6] = 8.0f;
    an_tk_gelu_mul(g, u, out, E);
    an_tk_gelu_mul_back(g, u, d, dg, du, E);
    for (int i = 0; i < E; i++) {
        double v = g[i], in = sqrt(2 / 3.14159265358979323846) * v * (1 + 0.044715 * v * v), th = tanh(in);
        double gelu = 0.5 * v * (1 + th), slope = 0.5 * (1 + th) + 0.5 * v * (1 - th * th) * sqrt(2 / 3.14159265358979323846) * (1 + 3 * 0.044715 * v * v);
        off = fabs(out[i] - gelu * u[i]);
        off2 = off > off2 ? off : off2;
        off = fabs(dg[i] - d[i] * u[i] * slope) + fabs(du[i] - d[i] * gelu);
        off2 = off > off2 ? off : off2;
    }
    CHECK(off2 < 5e-6);
    CHECK(out[0] == 0 && out[2] == 30.0f * u[2] && fabsf(out[3]) < 1e-20f);
    free(a), free(b), free(bt), free(c), free(bp);
}

/* Every item once, on a worker with memory of its own. */
enum { ITEMS = 5000 };
static struct {
    an_pool *pool;
    unsigned char done[ITEMS];
    int bad;
} g_work;

static void one_item(void *arg, int item, int worker)
{
    int *mine = (int *)an_pool_scratch(g_work.pool, worker, 3);
    (void)arg;
    if (worker < 0 || worker >= 4 || !mine) return;
    int before = mine[0];
    mine[0] = item;
    g_work.done[item]++;
    for (volatile int spin = 0; spin < 200; spin++) {
    }
    if (mine[0] != item) mine[1] = 1; /* another worker wrote here */
    (void)before;
}

static void workers(an_pool *pool)
{
    g_work.pool = pool;
    CHECK(an_pool_reserve(pool, 3, 2 * sizeof(int)) == 0);
    CHECK(an_pool_reserve(pool, 8, 1) == -1 && an_pool_reserve(pool, -1, 1) == -1);
    for (int w = 0; w < 4; w++) memset(an_pool_scratch(pool, w, 3), 0, 2 * sizeof(int));
    for (int round = 0; round < 3; round++) {
        memset(g_work.done, 0, sizeof(g_work.done));
        int n = round == 0 ? ITEMS : round == 1 ? 1 : 3;
        an_pool_run(pool, n, one_item, NULL);
        int wrong = 0;
        for (int i = 0; i < ITEMS; i++) wrong += g_work.done[i] != (i < n);
        CHECK(wrong == 0);
    }
    an_pool_run(pool, 0, one_item, NULL);
    for (int w = 0; w < 4; w++) CHECK(((int *)an_pool_scratch(pool, w, 3))[1] == 0);
    /* a larger piece is still each worker's own */
    CHECK(an_pool_reserve(pool, 3, 1 << 20) == 0);
    for (int w = 1; w < 4; w++) CHECK(an_pool_scratch(pool, w, 3) != an_pool_scratch(pool, 0, 3));
}

/* A number too small to count (below 1.2e-38) is nothing while the pool
 * works, on each of its threads, where the processor would take a hundred
 * times as long over it; the caller's own sums are as they were before and
 * after. */
enum { SMALL_ITEMS = 400 };
static struct {
    float got[SMALL_ITEMS];
    unsigned char by[SMALL_ITEMS];
} g_small;

static void small_item(void *arg, int item, int worker)
{
    volatile float a = 1e-30f, b = 1e-10f, faint = 1e-40f, large = 1e10f;
    (void)arg;
    for (volatile int spin = 0; spin < 2000; spin++) { /* so that the other threads get their turn */
    }
    g_small.got[item] = a * b + faint * large; /* one that comes out too small, one that comes in too small */
    g_small.by[item] = (unsigned char)worker;
}

static void too_small(an_pool *pool)
{
    volatile float a = 1e-30f, b = 1e-10f, faint = 1e-40f, large = 1e10f;
    int kept = 0, others = 0;
    CHECK(a * b > 0 && faint * large > 0);
    for (int round = 0; round < 50 && !others; round++) { /* until another thread than this one took a part */
        an_pool_run(pool, SMALL_ITEMS, small_item, NULL);
        for (int i = 0; i < SMALL_ITEMS; i++) kept += g_small.got[i] != 0, others += g_small.by[i] != 0;
    }
    CHECK(a * b > 0 && faint * large > 0); /* this thread is the caller's again */
    /* kept where the compiler has to work them out at once: left to itself it may do a sum later, after the
     * processor has been told otherwise again */
    volatile float inside, inside_in, between;
    unsigned was = an_tk_calm(), again = an_tk_calm();
    inside = a * b, inside_in = faint * large;
    an_tk_calm_end(again); /* asked twice, given back twice: the inner one leaves it as the outer one made it */
    between = a * b + faint * large;
    an_tk_calm_end(was);
    CHECK(a * b > 0 && faint * large > 0);
#if defined(__x86_64__) || defined(_M_X64)
    CHECK(kept == 0);
    CHECK(inside == 0 && inside_in == 0 && between == 0);
#else
    (void)kept, (void)inside, (void)inside_in, (void)between; /* other processors take such numbers in their stride */
#endif
}

int main(void)
{
    static const char *const kinds[] = {"plain", "avx", "avx2"};
    an_pool *pool = an_pool_new(4);
    int tried = 0;
    CHECK(pool && an_pool_threads(pool) == 4);
    if (pool) workers(pool);
    if (pool) too_small(pool);
    CHECK(an_pool_new(0) == NULL);
    CHECK(an_tk_use("nothing") == -1);
    for (int k = 0; pool && k < 3; k++) {
        if (an_tk_use(kinds[k]) != 0) continue; /* not on this processor */
        CHECK(strcmp(an_tk_name(), kinds[k]) == 0);
        tried++;
        static const uint32_t types[] = {AN_GGUF_Q4_0, AN_GGUF_Q8_0, AN_GGUF_F16, AN_GGUF_F32, AN_GGUF_BF16, AN_GGUF_Q4_1, AN_GGUF_Q5_0, AN_GGUF_Q5_1};
        for (int t = 0; t < 8; t++) {
            layer(pool, types[t], 96, 131, 37);
            layer(pool, types[t], 160, 7, 1);
            layer(pool, types[t], 32, 5, 16);
        }
        /* the kinds that pack 256 together */
        static const uint32_t packs[] = {AN_GGUF_Q2_K, AN_GGUF_Q3_K, AN_GGUF_Q4_K, AN_GGUF_Q5_K, AN_GGUF_Q6_K};
        for (int t = 0; t < 5; t++) {
            layer(pool, packs[t], 256, 67, 37);
            layer(pool, packs[t], 768, 7, 3);
            layer(pool, packs[t], 1280, 3, 21);
        }
        as_ggml_has_it();
        layer(pool, AN_GGUF_F32, 77, 19, 50);     /* a row length that is no multiple of anything */
        layer(pool, AN_GGUF_Q4_0, 64, 9001, 7);   /* so many rows that the threads share them out another way */
        layer(pool, AN_GGUF_Q4_0, 1088, 14, 21);  /* rows too long for more than a few at a time */
        small_pieces();
    }
    CHECK(tried >= 1);
    /* how many numbers each kind packs together, and how many bytes they take */
    CHECK(an_gguf_group(AN_GGUF_F32) == 1 && an_gguf_group(AN_GGUF_Q5_1) == 32 && an_gguf_group(AN_GGUF_Q3_K) == 256 && an_gguf_group(16) == 0);
    CHECK(an_gguf_row_bytes(AN_GGUF_Q4_K, 512) == 288 && an_gguf_row_bytes(AN_GGUF_Q6_K, 256) == 210 && an_gguf_row_bytes(AN_GGUF_Q2_K, 256) == 84);
    CHECK(an_gguf_row_bytes(AN_GGUF_Q3_K, 256) == 110 && an_gguf_row_bytes(AN_GGUF_Q5_K, 256) == 176 && an_gguf_row_bytes(AN_GGUF_BF16, 7) == 14);
    CHECK(an_gguf_row_bytes(AN_GGUF_Q4_1, 32) == 20 && an_gguf_row_bytes(AN_GGUF_Q5_0, 64) == 44 && an_gguf_row_bytes(AN_GGUF_Q5_1, 32) == 24);
    CHECK(an_gguf_row_bytes(AN_GGUF_Q4_K, 300) == 0 && an_gguf_row_bytes(AN_GGUF_Q4_0, 40) == 0 && an_gguf_row_bytes(16, 32) == 0);
    an_pool_free(pool);
    return t_report("tkernel");
}
