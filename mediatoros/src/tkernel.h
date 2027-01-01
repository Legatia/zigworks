/* Internal: the arithmetic that training spends its time in, and the threads
 * it runs on. Everything here computes in 32-bit floating point. Weights stay
 * in the file as they are stored there (4 bits each, mostly) and are unpacked
 * a few rows at a time, so a model takes no more memory to train than to run.
 *
 * One program holds the code for more than one kind of processor and picks at
 * the start: "avx2" for an x86 with AVX2 and FMA (2013 and later), "avx" for
 * one with AVX alone (2011 and later), "plain" for every other, which the
 * compiler turns into whatever the build allows. */
#ifndef MEDIATOROS_TKERNEL_H
#define MEDIATOROS_TKERNEL_H

#include <stddef.h>
#include <stdint.h>

/* ---------- threads ----------------------------------------------------- */

typedef struct an_pool an_pool;

/* threads counts the caller, who works along. NULL when out of memory. */
an_pool *an_pool_new(int threads);
void an_pool_free(an_pool *p);
int an_pool_threads(const an_pool *p);

/* Calls fn(arg, item, worker) once for each item below n, spread over the
 * threads, and returns when all are done. worker is below the number of
 * threads, and no two calls at the same time have the same one. */
void an_pool_run(an_pool *p, int n, void (*fn)(void *arg, int item, int worker), void *arg);

/* Memory of each worker's own, for use inside fn: an_pool_reserve, called
 * outside of fn, makes sure each worker has `bytes` in that slot (0 to 7), and
 * returns -1 when out of memory. What was in it is lost when it grows. */
int an_pool_reserve(an_pool *p, int slot, size_t bytes);
void *an_pool_scratch(an_pool *p, int worker, int slot);

/* A processor of Intel's or AMD's takes a hundred times as long over a number
 * smaller than the smallest ordinary one (below 1.2e-38), and training makes
 * such numbers: a slope behind a gelu that is far out, the square of a small
 * slope. Nothing that is learned depends on them. While a pool works they
 * count as nothing, on each of its threads. A caller with sums of its own
 * between two runs (a step of Adam) asks for the same with an_tk_calm, and
 * gives what that returned to an_tk_calm_end. On other processors both do
 * nothing. */
unsigned an_tk_calm(void);
void an_tk_calm_end(unsigned was);

/* ---------- which code -------------------------------------------------- */

const char *an_tk_name(void);
/* For tests: "avx2", "avx" or "plain". Returns -1 when this processor cannot. */
int an_tk_use(const char *name);

/* ---------- weights as stored ------------------------------------------- */

typedef struct {
    const unsigned char *data;
    uint32_t type; /* one of the AN_GGUF_ kinds */
    int in, out;   /* out rows of in numbers each */
} an_tk_weight;

/* Columns from..to of one row, as floats. Where a kind packs numbers
 * together, from is a multiple of 64 (32 will do for the kinds that pack 32),
 * and so is to, unless it is the end of the row. */
void an_tk_row(const an_tk_weight *w, int row, int from, int to, float *out);

/* ---------- matrices ---------------------------------------------------- */

/* The fast multiplications below take their right-hand matrix B, of k rows
 * and n columns, cut into strips of 16 columns, each stored row after row
 * (the last one filled up with zeros). This many floats: */
size_t an_tk_strips(int k, int n);
/* From b[row][column], rows `stride` floats apart. */
void an_tk_pack(const float *b, ptrdiff_t stride, int k, int n, float *bp);
/* From its transpose, bt[column][row]. */
void an_tk_pack_t(const float *bt, ptrdiff_t stride, int k, int n, float *bp);
/* The same on all threads, for a large one. */
void an_tk_pack_t_all(an_pool *p, const float *bt, ptrdiff_t stride, int k, int n, float *bp);

/* c[i][j] = sum over l of a[i][l] * B[l][j], for i below m and j below n;
 * with add, added to what c holds. On the calling thread only. */
void an_tk_gemm(int m, int n, int k, const float *a, ptrdiff_t a_stride, const float *bp, float *c, ptrdiff_t c_stride, int add);

/* y[t][j] = sum over i of W[j][i] * x[t][i] for t below n: what a layer
 * does to n tokens. xp is x packed with an_tk_pack_t (k = w->in, n = n).
 * Returns -1 when out of memory. */
int an_tk_mul(an_pool *p, const an_tk_weight *w, const float *xp, int n, float *y, ptrdiff_t y_stride, int add);

/* dx[t][i] += sum over j of dy[t][j] * W[j][i]: the same layer backwards. */
int an_tk_mul_back(an_pool *p, const an_tk_weight *w, const float *dy, ptrdiff_t dy_stride, int n, float *dx, ptrdiff_t dx_stride);

/* ---------- smaller pieces ---------------------------------------------- */

/* y[0..n) += sum over r of coef[r] * rows[r][0..n) */
void an_tk_axpys(int n, int r, const float *coef, const float *rows, ptrdiff_t stride, float *y);
/* out[r] = sum over i of x[i] * rows[r][i] */
void an_tk_dots(int n, int r, const float *x, const float *rows, ptrdiff_t stride, float *out);
/* x[i] = exp(x[i] - shift); returns their sum. Right to about 7 digits. */
double an_tk_exps(float *x, int n, float shift);
/* out = silu(g) * u, where silu(g) = g / (1 + exp(-g)) */
void an_tk_silu_mul(const float *g, const float *u, float *out, int n);
/* Given d, how much the result should change: the same for g and for u. */
void an_tk_silu_mul_back(const float *g, const float *u, const float *d, float *dg, float *du, int n);
/* The same two with gelu in the place of silu, in the form with a tanh. */
void an_tk_gelu_mul(const float *g, const float *u, float *out, int n);
void an_tk_gelu_mul_back(const float *g, const float *u, const float *d, float *dg, float *du, int n);

#endif
