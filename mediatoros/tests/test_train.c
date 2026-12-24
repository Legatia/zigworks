/* The training engine on a model small enough to check by brute force: the
 * test writes the model file itself, so the reader is tested with it. */
#if !defined(_WIN32)
#define _POSIX_C_SOURCE 200809L /* setrlimit: a file that may not grow stands in for a full disk */
#define _DEFAULT_SOURCE 1
#endif
#include "../src/gguf.h"
#include "../src/tkernel.h"
#include "mediatoros/train.h"
#include "t.h"
#include "tiny_model.h"

#if !defined(_WIN32)
#include <signal.h>
#include <sys/resource.h>
#endif

enum { PIECE = 12, RANK = 4 };

/* ---------- checks ------------------------------------------------------ */

static char g_err[400];

static an_train *opened(const char *file, int blocks, int threads, const char *out, an_trainer *tr)
{
    an_train_opts o = {file, out, PIECE, threads, RANK, blocks, 7};
    an_train *t = an_train_open(&o, tr, g_err, sizeof(g_err));
    if (!t) fprintf(stderr, "%s: %s\n", file, g_err);
    return t;
}

static int refused(const model *m, const char *why)
{
    an_trainer tr;
    an_train_opts o = {"test_train_bad.gguf", NULL, PIECE, 1, RANK, 0, 1};
    g_err[0] = '\0';
    if (write_model("test_train_bad.gguf", m) != 0) return 0;
    an_train *t = an_train_open(&o, &tr, g_err, sizeof(g_err));
    int ok = !t && strstr(g_err, why) != NULL;
    if (!ok) fprintf(stderr, "wanted \"%s\", got \"%s\"\n", why, t ? "a model" : g_err);
    an_train_close(t);
    return ok;
}

#if !defined(_WIN32)
/* A whole file, to be freed; NULL when it is not there. */
static unsigned char *whole_file(const char *path, long *n)
{
    FILE *f = fopen(path, "rb");
    unsigned char *p = NULL;
    *n = -1;
    if (!f) return NULL;
    if (fseek(f, 0, SEEK_END) == 0 && (*n = ftell(f)) >= 0 && fseek(f, 0, SEEK_SET) == 0 && (p = (unsigned char *)malloc((size_t)*n + 1)) != NULL &&
        fread(p, 1, (size_t)*n, f) != (size_t)*n) {
        free(p);
        p = NULL;
    }
    fclose(f);
    return p;
}
#endif

static void some_tokens(int32_t *tok, int8_t *learn)
{
    g_seed = 31;
    for (int i = 0; i < PIECE; i++) {
        rnd();
        tok[i] = (int32_t)((g_seed >> 10) % VOCAB);
        learn[i] = i % 3 != 1;
    }
}

/* The slope the engine works out, against the loss a little to either side. */
static void slopes_agree_with(const char *file, int blocks, int threads, const int8_t *learn_or_null, int layers, int with_rows)
{
    enum { ROWS = 4, AT = 2 };
    static float rows[ROWS * D];
    an_trainer tr;
    an_train *t = opened(file, blocks, threads, NULL, &tr);
    int32_t tok[PIECE];
    int8_t learn[PIECE];
    size_t n = 0;
    CHECK(t != NULL);
    if (!t) return;
    some_tokens(tok, learn);
    if (with_rows) { /* rows in place of some tokens, as a picture's are */
        g_seed = 77;
        for (int i = 0; i < ROWS * D; i++) rows[i] = 0.5f * rnd();
        for (int k = 0; k < ROWS; k++) tok[AT + k] = VOCAB + k;
        an_train_rows(t, rows, ROWS);
    }
    const int8_t *mask = learn_or_null ? learn : NULL;
    float *p = an_train_numbers(t, &n), *slope = (float *)malloc(n * sizeof(float)), *keep = (float *)malloc(n * sizeof(float));
    CHECK(n == (size_t)RANK * 512 * (size_t)(blocks ? blocks : layers));
    g_seed = 5;
    for (size_t i = 0; i < n; i++) p[i] = 0.1f * rnd(); /* so that both halves of every adapter count */
    double at = 0, plain = 0, largest = 0;
    const float *g = an_train_slope(t, tok, mask, PIECE, &at);
    CHECK(g != NULL && slope && keep);
    if (g && slope && keep) {
        memcpy(slope, g, n * sizeof(float));
        memcpy(keep, p, n * sizeof(float));
        CHECK(tr.loss(t, tok, mask, PIECE, &plain) == 0);
        CHECK_NEAR(at, plain, 1e-6);
        enum { PARTS = 64 };
        /* rows by chance are larger than a token's numbers and the loss bends more: with the wider step one part in
         * 64 of one kind was 5% off, with half of it and less none was */
        const float h = with_rows ? 0.002f : 0.004f;
        int off = 0;
        for (int part = 0; part < PARTS; part++) {
            size_t from = n * (size_t)part / PARTS, to = n * (size_t)(part + 1) / PARTS;
            double want = 0, up = 0, down = 0;
            for (size_t i = from; i < to; i++) {
                float dir = rnd() < 0 ? -1.0f : 1.0f;
                want += (double)slope[i] * dir;
                p[i] = keep[i] + h * dir;
                slope[i] = dir; /* not needed again */
            }
            CHECK(tr.loss(t, tok, mask, PIECE, &up) == 0);
            for (size_t i = from; i < to; i++) p[i] = keep[i] - h * slope[i];
            CHECK(tr.loss(t, tok, mask, PIECE, &down) == 0);
            for (size_t i = from; i < to; i++) p[i] = keep[i];
            double found = (up - down) / (2.0 * h);
            if (fabs(found - want) > 2e-3 + 0.02 * fabs(want)) {
                off++;
                fprintf(stderr, "  %s, %d blocks learn%s, numbers %d to %d: the engine says %.5f, the loss itself %.5f\n", file, blocks,
                        with_rows ? ", with rows" : "", (int)from, (int)to, want, found);
            }
            largest = fabs(want) > largest ? fabs(want) : largest;
        }
        CHECK(off == 0);
        CHECK(largest > 0.05); /* or the test would pass with no slope at all */
    }
    free(slope), free(keep);
    an_train_close(t);
}

static void slopes_agree(const char *file, int blocks, int threads, const int8_t *learn_or_null, int layers)
{
    slopes_agree_with(file, blocks, threads, learn_or_null, layers, 0);
}

/* ---------- the same model, worked out the long way ---------------------- */

static const float *numbers_of(const an_gguf *g, const char *fmt, int l)
{
    char name[96];
    snprintf(name, sizeof(name), fmt, l);
    const an_gguf_tensor *t = an_gguf_find(g, name);
    return t ? (const float *)(const void *)t->data : NULL;
}

static void by_matrix(const float *w, int in, int out, const double *x, double *y)
{
    for (int j = 0; j < out; j++) {
        y[j] = 0;
        for (int i = 0; i < in; i++) y[j] += (double)w[j * in + i] * x[i];
    }
}

static void evened(const double *x, const float *w, int n, double *y)
{
    double ss = 0;
    for (int i = 0; i < n; i++) ss += x[i] * x[i];
    for (int i = 0; i < n; i++) y[i] = x[i] / sqrt(ss / n + 0.02) * w[i];
}

/* Whether a block looks back only so far, and whether it marks places. */
static int narrow(const model *m, int l) { return tiny_window(m, l) != 0; }
static int marks(const model *m, int l)
{
    int rest = tiny_kind_of(m)->rest;
    return !rest || (l + 1) % rest != 0;
}

/* Evens out each head's part, where the kind does that, and turns it by the
 * token's place. */
static void head_parts(double *v, const float *w, int heads, int place, const model *m, int l)
{
    const tiny_kind *kind = tiny_kind_of(m);
    for (int h = 0; h < heads; h++) {
        double tmp[HD];
        if (w) evened(v + h * HD, w, HD, tmp);
        else memcpy(tmp, v + h * HD, sizeof(tmp));
        for (int i = 0; marks(m, l) && i < HD / 2; i++) {
            double theta = place * pow(narrow(m, l) ? TINY_BASE_NARROW : TINY_BASE, -2.0 * i / HD);
            int one = kind->halves ? i : 2 * i, other = kind->halves ? i + HD / 2 : 2 * i + 1;
            double a = tmp[one], b = tmp[other];
            if (kind->factors && !m->no_factors) theta /= TINY_FACTORS[i];
            tmp[one] = a * cos(theta) - b * sin(theta);
            tmp[other] = a * sin(theta) + b * cos(theta);
        }
        memcpy(v + h * HD, tmp, sizeof(tmp));
    }
}

static void plus_bias(double *v, const float *bias, int n)
{
    for (int i = 0; bias && i < n; i++) v[i] += bias[i];
}

/* Scores for every token after each of n tokens; the file must hold plain floats.
 * A token from VOCAB on is a row of g_rows, taken as it is. */
static const float *g_rows;
static int long_way(const char *file, const model *m, const int32_t *tok, int n, double *scores)
{
    enum { DQ = HEADS * HD, DK = KV * HD };
    static double x[PIECE][D], q[PIECE][DQ], k[PIECE][DK], v[PIECE][DK];
    double n1[D], o[DQ], a[D], g[FF], u[FF], act[FF];
    const tiny_kind *kind = tiny_kind_of(m);
    an_gguf *f = an_gguf_open(file, g_err, sizeof(g_err));
    if (!f) return -1;
    const float *embd = numbers_of(f, "token_embd.weight", 0), *head = numbers_of(f, "output.weight", 0);
    for (int t = 0; t < n; t++)
        for (int i = 0; i < D; i++)
            x[t][i] = tok[t] >= VOCAB ? g_rows[(tok[t] - VOCAB) * D + i] : embd[tok[t] * D + i] * (kind->scaled ? sqrt((double)D) : 1.0);
    for (int l = 0; l < tiny_layers(m); l++) {
        for (int t = 0; t < n; t++) {
            evened(x[t], numbers_of(f, "blk.%d.attn_norm.weight", l), D, n1);
            by_matrix(numbers_of(f, "blk.%d.attn_q.weight", l), D, DQ, n1, q[t]);
            by_matrix(numbers_of(f, "blk.%d.attn_k.weight", l), D, DK, n1, k[t]);
            by_matrix(numbers_of(f, "blk.%d.attn_v.weight", l), D, DK, n1, v[t]);
            plus_bias(q[t], numbers_of(f, "blk.%d.attn_q.bias", l), DQ);
            plus_bias(k[t], numbers_of(f, "blk.%d.attn_k.bias", l), DK);
            plus_bias(v[t], numbers_of(f, "blk.%d.attn_v.bias", l), DK);
            head_parts(q[t], numbers_of(f, "blk.%d.attn_q_norm.weight", l), HEADS, t, m, l);
            head_parts(k[t], numbers_of(f, "blk.%d.attn_k_norm.weight", l), KV, t, m, l);
        }
        for (int t = 0; t < n; t++) {
            int from = narrow(m, l) && t >= tiny_window(m, l) ? t - tiny_window(m, l) + 1 : 0;
            for (int h = 0; h < HEADS; h++) {
                int kv = h / (HEADS / KV); /* heads next to each other share keys and values */
                double look[PIECE], sum = 0;
                for (int s = from; s <= t; s++) { /* only at itself and what came before */
                    look[s] = 0;
                    for (int i = 0; i < HD; i++) look[s] += q[t][h * HD + i] * k[s][kv * HD + i];
                    look[s] = exp(look[s] / sqrt((double)HD));
                    sum += look[s];
                }
                for (int i = 0; i < HD; i++) {
                    o[h * HD + i] = 0;
                    for (int s = from; s <= t; s++) o[h * HD + i] += look[s] / sum * v[s][kv * HD + i];
                }
            }
            by_matrix(numbers_of(f, "blk.%d.attn_output.weight", l), DQ, D, o, a);
            if (kind->after) memcpy(n1, a, sizeof(a)), evened(n1, numbers_of(f, "blk.%d.post_attention_norm.weight", l), D, a);
            for (int i = 0; i < D; i++) x[t][i] += a[i];
            evened(x[t], numbers_of(f, "blk.%d.ffn_norm.weight", l), D, n1);
            by_matrix(numbers_of(f, "blk.%d.ffn_gate.weight", l), D, FF, n1, g);
            by_matrix(numbers_of(f, "blk.%d.ffn_up.weight", l), D, FF, n1, u);
            for (int i = 0; i < FF; i++)
                act[i] = (kind->gelu ? 0.5 * g[i] * (1 + tanh(sqrt(2 / 3.14159265358979323846) * g[i] * (1 + 0.044715 * g[i] * g[i]))) : g[i] / (1 + exp(-g[i]))) * u[i];
            by_matrix(numbers_of(f, "blk.%d.ffn_down.weight", l), FF, D, act, a);
            if (kind->after) memcpy(n1, a, sizeof(a)), evened(n1, numbers_of(f, "blk.%d.post_ffw_norm.weight", l), D, a);
            for (int i = 0; i < D; i++) x[t][i] += a[i];
        }
    }
    for (int t = 0; t < n; t++) {
        evened(x[t], numbers_of(f, "output_norm.weight", 0), D, n1);
        by_matrix(head, D, VOCAB, n1, scores + (size_t)t * VOCAB);
    }
    an_gguf_close(f);
    return 0;
}

static void same_as_the_long_way(an_train *t, const char *file, const model *m, const int32_t *tok)
{
    static double want[PIECE * VOCAB];
    static float got[PIECE * VOCAB], again[PIECE * VOCAB];
    int32_t other[PIECE];
    double off = 0;
    CHECK(long_way(file, m, tok, PIECE, want) == 0);
    CHECK(an_train_scores(t, tok, PIECE, 0, PIECE, got) == 0);
    for (int i = 0; i < PIECE * VOCAB; i++) off = fabs(got[i] - want[i]) > off ? fabs(got[i] - want[i]) : off;
    if (off >= 2e-4) fprintf(stderr, "%s: a score is off by %g\n", file, off);
    CHECK(off < 2e-4);
    /* a token changes nothing before it, and something from its own place on */
    memcpy(other, tok, sizeof(other));
    other[7] = (other[7] + 1) % VOCAB;
    CHECK(an_train_scores(t, other, PIECE, 0, PIECE, again) == 0);
    CHECK(memcmp(got, again, 7 * VOCAB * sizeof(float)) == 0);
    for (int place = 7; place < PIECE; place++) CHECK(memcmp(got + place * VOCAB, again + place * VOCAB, VOCAB * sizeof(float)) != 0);
    /* a few places only are the same as those places among all */
    CHECK(an_train_scores(t, tok, PIECE, 3, 2, again) == 0 && memcmp(again, got + 3 * VOCAB, 2 * VOCAB * sizeof(float)) == 0);
    CHECK(an_train_scores(t, tok, PIECE, PIECE - 1, 2, again) == -1 && an_train_scores(t, tok, PIECE, -1, 1, again) == -1);
}

/* Rows given in place of tokens, as those of a picture are that another model
 * has looked at. */
static void rows_in_place(an_train *t, const an_trainer *tr, const char *file, const model *m, const int32_t *tok)
{
    enum { ROWS = 5, AT = 3 };
    static double want[PIECE * VOCAB];
    static float got[PIECE * VOCAB], plain[PIECE * VOCAB], rows[ROWS * D];
    int32_t mixed[PIECE], wrong[PIECE];
    int8_t learn[PIECE];
    const tiny_kind *kind = tiny_kind_of(m);
    double off = 0, loss = 0, by_hand = 0;
    int counted = 0, differ = 0;
    an_gguf *f = an_gguf_open(file, g_err, sizeof(g_err));
    CHECK(f != NULL && an_train_width(t) == D);
    if (!f) return;
    /* the model's own numbers for a token, given as a row, are that token */
    const float *embd = numbers_of(f, "token_embd.weight", 0);
    memcpy(mixed, tok, sizeof(mixed));
    for (int k = 0; k < ROWS; k++) {
        for (int i = 0; i < D; i++) rows[k * D + i] = embd[tok[AT + k] * D + i] * (kind->scaled ? sqrtf((float)D) : 1.0f);
        mixed[AT + k] = VOCAB + k;
    }
    an_gguf_close(f);
    an_train_rows(t, rows, ROWS);
    CHECK(an_train_scores(t, tok, PIECE, 0, PIECE, plain) == 0 && an_train_scores(t, mixed, PIECE, 0, PIECE, got) == 0);
    for (int i = 0; i < PIECE * VOCAB; i++) off = fabs(got[i] - plain[i]) > off ? fabs(got[i] - plain[i]) : off;
    if (off >= 1e-5) fprintf(stderr, "%s: a token's own numbers as a row move a score by %g\n", file, off);
    CHECK(off < 1e-5);
    /* and which row is which counts: two of them the other way round are other tokens */
    mixed[AT] = VOCAB + 1, mixed[AT + 1] = VOCAB;
    CHECK(tok[AT] != tok[AT + 1] && an_train_scores(t, mixed, PIECE, 0, PIECE, got) == 0);
    CHECK(memcmp(got, plain, AT * VOCAB * sizeof(float)) == 0);
    for (int place = AT; place < PIECE; place++) differ += memcmp(got + place * VOCAB, plain + place * VOCAB, VOCAB * sizeof(float)) != 0;
    CHECK(differ == PIECE - AT);
    mixed[AT] = VOCAB, mixed[AT + 1] = VOCAB + 1;

    /* rows that are no token's, against the long way */
    g_seed = 77;
    for (int i = 0; i < ROWS * D; i++) rows[i] = 0.5f * rnd();
    g_rows = rows;
    CHECK(long_way(file, m, mixed, PIECE, want) == 0);
    g_rows = NULL;
    CHECK(an_train_scores(t, mixed, PIECE, 0, PIECE, got) == 0);
    off = 0;
    for (int i = 0; i < PIECE * VOCAB; i++) off = fabs(got[i] - want[i]) > off ? fabs(got[i] - want[i]) : off;
    if (off >= 2e-4) fprintf(stderr, "%s: with rows a score is off by %g\n", file, off);
    CHECK(off < 2e-4);

    /* a row is never something to learn: the loss is over the places a token follows */
    for (int mask = 0; mask < 2; mask++) {
        by_hand = 0, counted = 0;
        for (int i = 0; i < PIECE; i++) learn[i] = i % 3 != 1;
        for (int i = 0; i + 1 < PIECE; i++) {
            double sum = 0;
            if (mixed[i + 1] >= VOCAB || (mask && !learn[i + 1])) continue;
            for (int v = 0; v < VOCAB; v++) sum += exp(want[i * VOCAB + v]);
            by_hand += log(sum) - want[i * VOCAB + mixed[i + 1]];
            counted++;
        }
        CHECK(counted > 0 && counted <= PIECE - 1 - ROWS && (mask || counted == PIECE - 1 - ROWS));
        CHECK(tr->loss(t, mixed, mask ? learn : NULL, PIECE, &loss) == 0);
        CHECK_NEAR(loss, by_hand / counted, 2e-4);
    }
    int32_t only[4] = {tok[0], VOCAB, VOCAB + 1, VOCAB + 2};
    CHECK(tr->loss(t, only, NULL, 4, &loss) == -1 && strstr(tr->why(t), "none of the tokens"));

    /* no more rows than were given, and none once they are taken back */
    memcpy(wrong, mixed, sizeof(wrong));
    wrong[AT] = VOCAB + ROWS;
    CHECK(tr->loss(t, wrong, NULL, PIECE, &loss) == -1 && strstr(tr->why(t), "not one the model knows"));
    wrong[AT] = 2147483647;
    CHECK(tr->loss(t, wrong, NULL, PIECE, &loss) == -1);
    wrong[AT] = -1;
    CHECK(tr->loss(t, wrong, NULL, PIECE, &loss) == -1);
    an_train_rows(t, rows, 2);
    wrong[AT] = VOCAB + 2;
    CHECK(tr->loss(t, wrong, NULL, PIECE, &loss) == -1);
    wrong[AT] = VOCAB + 1;
    for (int k = 2; k < ROWS; k++) wrong[AT + k] = tok[AT + k];
    CHECK(tr->loss(t, wrong, NULL, PIECE, &loss) == 0);
    an_train_rows(t, rows, 0);
    CHECK(tr->loss(t, mixed, NULL, PIECE, &loss) == -1 && strstr(tr->why(t), "not one the model knows"));
    an_train_rows(t, NULL, 3);
    CHECK(tr->loss(t, mixed, NULL, PIECE, &loss) == -1);
    an_train_rows(t, rows, ROWS);
    CHECK(tr->loss(t, mixed, NULL, PIECE, &loss) == 0);
    an_train_rows(t, NULL, 0);
    CHECK(tr->loss(t, mixed, NULL, PIECE, &loss) == -1 && tr->loss(t, tok, NULL, PIECE, &loss) == 0);
}

/* Another kind of model: the engine against the long way, the same numbers
 * stored in two ways, and its slopes. Returns the loss, to tell kinds apart. */
static double a_kind(const char *arch, int layers, int window, int no_factors, const int32_t *tok, const int8_t *learn)
{
    model m = {AN_GGUF_F32, arch, NULL, NULL, NULL, NULL, 0, 0, 0, 0, layers, window, no_factors, NULL, 0, 0, NULL, 0}, packed = m;
    an_trainer tr;
    double a = 0, b = 0;
    int count = tiny_layers(&m);
    packed.type = AN_GGUF_Q4_0;
    CHECK(write_model("test_train_kind.gguf", &m) == 0 && write_model("test_train_kind4.gguf", &packed) == 0);
    an_train *t = opened("test_train_kind.gguf", 0, 2, NULL, &tr), *u = opened("test_train_kind4.gguf", 0, 3, NULL, &tr);
    CHECK(t && u);
    if (t && u) {
        same_as_the_long_way(t, "test_train_kind.gguf", &m, tok);
        CHECK(tr.loss(t, tok, learn, PIECE, &a) == 0 && tr.loss(u, tok, learn, PIECE, &b) == 0);
        CHECK_NEAR(a, b, 1e-5);
        rows_in_place(t, &tr, "test_train_kind.gguf", &m, tok);
    }
    an_train_close(t), an_train_close(u);
    slopes_agree("test_train_kind.gguf", 0, 2, learn, count);
    slopes_agree_with("test_train_kind.gguf", 0, 1, NULL, count, 1);
    slopes_agree("test_train_kind4.gguf", 1, 1, NULL, count); /* only the last block learns */
    CHECK(remove("test_train_kind.gguf") == 0 && remove("test_train_kind4.gguf") == 0);
    return a;
}

static double loss_from_scores(an_train *t, const int32_t *tok, const int8_t *learn, int n)
{
    float *s = (float *)malloc((size_t)n * VOCAB * sizeof(float));
    double total = 0;
    int counted = 0;
    if (!s || an_train_scores(t, tok, n, 0, n, s) != 0) {
        free(s);
        return -1;
    }
    for (int i = 0; i + 1 < n; i++) {
        const float *z = s + (size_t)i * VOCAB;
        double sum = 0;
        if (learn && !learn[i + 1]) continue;
        for (int v = 0; v < VOCAB; v++) sum += exp((double)z[v]);
        total += log(sum) - z[tok[i + 1]];
        counted++;
    }
    free(s);
    return total / counted;
}

int main(void)
{
    static const char *const kinds[] = {"plain", "avx", "avx2"};
    model f32 = {AN_GGUF_F32, NULL, NULL, NULL, NULL, NULL, 0, 0, 0, 0, 0, 0, 0, NULL, 0, 0, NULL, 0}, q4 = f32, bad;
    an_trainer tr;
    int32_t tok[PIECE];
    int8_t learn[PIECE];
    double a = 0, b = 0, c = 0;
    q4.type = AN_GGUF_Q4_0;
    CHECK(write_model("test_train_f32.gguf", &f32) == 0 && write_model("test_train_q4.gguf", &q4) == 0);
    some_tokens(tok, learn);

    for (int k = 0; k < 3; k++) {
        if (an_tk_use(kinds[k]) != 0) continue; /* not on this processor */
        /* the same numbers stored in two ways give the same loss, on one thread or four */
        an_train *t = opened("test_train_f32.gguf", 0, 1, NULL, &tr), *u = opened("test_train_q4.gguf", 0, 4, NULL, &tr);
        CHECK(t && u);
        if (t && u) {
            CHECK(an_train_vocab(t) == VOCAB);
            CHECK(tr.loss(t, tok, learn, PIECE, &a) == 0 && tr.loss(u, tok, learn, PIECE, &b) == 0);
            CHECK_NEAR(a, b, 1e-5);
            CHECK(a > 1.0 && a < 20.0);
            CHECK_NEAR(loss_from_scores(t, tok, learn, PIECE), a, 1e-5);
            same_as_the_long_way(t, "test_train_f32.gguf", &f32, tok);
            rows_in_place(t, &tr, "test_train_f32.gguf", &f32, tok);
            /* fewer tokens, and all of them to learn */
            CHECK(tr.loss(t, tok, NULL, 5, &c) == 0);
            CHECK_NEAR(loss_from_scores(t, tok, NULL, 5), c, 1e-5);
            /* what cannot be asked */
            int32_t wrong[PIECE];
            int8_t none[PIECE] = {1, 0};
            memcpy(wrong, tok, sizeof(tok));
            wrong[3] = VOCAB;
            CHECK(tr.loss(t, wrong, NULL, PIECE, &c) == -1 && strstr(tr.why(t), "not one the model knows"));
            wrong[3] = -1;
            CHECK(tr.loss(t, wrong, NULL, PIECE, &c) == -1);
            CHECK(tr.loss(t, tok, none, PIECE, &c) == -1 && strstr(tr.why(t), "none of the tokens"));
            CHECK(tr.loss(t, tok, NULL, 1, &c) == -1 && tr.loss(t, tok, NULL, PIECE + 1, &c) == -1);
            /* with nothing to add the message is empty, never missing: whoever asks reads its first letter */
            CHECK(tr.loss(t, tok, NULL, PIECE, &c) == 0 && tr.why(t) != NULL && tr.why(t)[0] == '\0');
            CHECK(tr.save(t) == -1 && strstr(tr.why(t), "no file was named"));
        }
        an_train_close(t), an_train_close(u);

        slopes_agree("test_train_f32.gguf", 0, 3, learn, LAYERS);
        slopes_agree("test_train_f32.gguf", 1, 1, NULL, LAYERS); /* only the last block learns */
        slopes_agree("test_train_q4.gguf", 0, 2, NULL, LAYERS);
        slopes_agree_with("test_train_f32.gguf", 0, 2, learn, LAYERS, 1); /* with rows where some tokens were */
        slopes_agree_with("test_train_q4.gguf", 1, 1, NULL, LAYERS, 1);

        /* the other kinds of model, and what each can come with; no two give the same loss */
        double losses[9];
        losses[0] = a;
        losses[1] = a_kind("qwen2", 0, 0, 0, tok, learn);
        losses[2] = a_kind("llama", 0, 0, 0, tok, learn);
        losses[3] = a_kind("llama", 0, 0, 1, tok, learn);              /* no factors for its turns */
        losses[4] = a_kind("smollm3", SOME_LAYERS, 0, 0, tok, learn);  /* its fourth block marks no places */
        losses[5] = a_kind("gemma3", 0, 0, 0, tok, learn);
        losses[6] = a_kind("gemma3", SOME_LAYERS, 5, 0, tok, learn);   /* two blocks with a window, two without */
        losses[7] = a_kind("gemma3", 0, PIECE, 0, tok, learn);         /* a window nothing falls out of: only the turns differ */
        losses[8] = a_kind("gemma3", MOST_LAYERS, -5, 0, tok, learn);  /* which blocks is not said: all but the sixth */
        for (int i = 0; i < 9; i++)
            for (int j = 0; j < i; j++) CHECK(fabs(losses[i] - losses[j]) > 1e-4);
    }

    /* steps bring the loss down, and what is saved is what was learned */
    an_train *t = opened("test_train_q4.gguf", 1, 2, "test_train_adapter.gguf", &tr);
    CHECK(t != NULL);
    if (t) {
        size_t n = 0;
        float *p = an_train_numbers(t, &n);
        double first = 0, last = 0, now = 0;
        CHECK(tr.piece == PIECE);
        CHECK(tr.loss(t, tok, learn, PIECE, &first) == 0);
        for (int i = 0; i < 40; i++) CHECK(tr.step(t, tok, learn, 0.01, &last) == 0);
        CHECK(tr.loss(t, tok, learn, PIECE, &now) == 0);
        CHECK(now < 0.5 * first && last < first);
        CHECK(tr.save(t) == 0);
#if !defined(_WIN32)
        /* a write that fails half way, as on a full disk: the adapter kept before is as it was, and nothing
         * is left beside it that would hold the space and be in the next run's way */
        {
            struct rlimit was, low;
            long kept = 0, now_long = 0;
            unsigned char *before = whole_file("test_train_adapter.gguf", &kept), *after;
            void (*sig)(int) = signal(SIGXFSZ, SIG_IGN); /* or the system ends the program instead of refusing the write */
            CHECK(before && kept > 2000); /* more than the 1000 bytes a file may have below */
            CHECK(tr.step(t, tok, learn, 0.01, &last) == 0); /* so that a new adapter would differ */
            CHECK(getrlimit(RLIMIT_FSIZE, &was) == 0);
            low = was, low.rlim_cur = 1000;
            int limited = setrlimit(RLIMIT_FSIZE, &low), saved = tr.save(t);
            CHECK(setrlimit(RLIMIT_FSIZE, &was) == 0);
            signal(SIGXFSZ, sig);
            CHECK(limited == 0 && saved == -1 && strstr(tr.why(t), "is the disk full?"));
            after = whole_file("test_train_adapter.gguf", &now_long);
            CHECK(after && now_long == kept && before && memcmp(before, after, (size_t)kept) == 0);
            free(before), free(after);
            after = whole_file("test_train_adapter.gguf.part", &now_long);
            CHECK(!after && now_long == -1);
            free(after);
            CHECK(tr.save(t) == 0); /* and with room again it is written */
        }
#endif
        an_gguf *g = an_gguf_open("test_train_adapter.gguf", g_err, sizeof(g_err));
        CHECK(g != NULL);
        if (g) {
            char text[32];
            double alpha = 0;
            const an_gguf_tensor *qa = an_gguf_find(g, "blk.1.attn_q.weight.lora_a"), *db = an_gguf_find(g, "blk.1.ffn_down.weight.lora_b");
            CHECK(an_gguf_count(g) == 14 && !an_gguf_find(g, "blk.0.attn_q.weight.lora_a"));
            CHECK(an_gguf_text(g, "general.type", text, sizeof(text)) == 0 && strcmp(text, "adapter") == 0);
            CHECK(an_gguf_text(g, "adapter.type", text, sizeof(text)) == 0 && strcmp(text, "lora") == 0);
            CHECK(an_gguf_text(g, "general.architecture", text, sizeof(text)) == 0 && strcmp(text, "qwen3") == 0);
            CHECK(an_gguf_number(g, "adapter.lora.alpha", &alpha) == 0 && alpha == 2 * RANK);
            CHECK(qa && qa->n_dims == 2 && qa->dim[0] == D && qa->dim[1] == RANK && qa->type == AN_GGUF_F32);
            CHECK(db && db->n_dims == 2 && db->dim[0] == RANK && db->dim[1] == D);
            /* the first adapter's A is the first of the numbers; the last one's B, turned, the last */
            CHECK(qa && memcmp(qa->data, p, (size_t)RANK * D * sizeof(float)) == 0);
            int wrong = 0;
            for (int j = 0; db && j < D; j++)
                for (int r = 0; r < RANK; r++) {
                    float v;
                    memcpy(&v, db->data + ((size_t)j * RANK + r) * 4, 4);
                    wrong += v != p[n - (size_t)RANK * D + (size_t)r * D + j] || v == 0;
                }
            CHECK(wrong == 0);
            an_gguf_close(g);
        }
        an_train_close(t);
    }
    /* the same seed, the same start; and before the first step an adapter changes nothing */
    an_train *one = opened("test_train_f32.gguf", 0, 1, NULL, &tr), *two = opened("test_train_f32.gguf", 0, 1, NULL, &tr);
    an_train_opts other = {"test_train_f32.gguf", NULL, PIECE, 1, RANK, 0, 8};
    an_train *three = an_train_open(&other, &tr, g_err, sizeof(g_err));
    CHECK(one && two && three);
    if (one && two && three) {
        size_t n = 0, m = 0;
        float *p = an_train_numbers(one, &n), *q = an_train_numbers(two, &m), *r = an_train_numbers(three, &m);
        double spread = 0;
        int nothing = 0;
        CHECK(n == m && memcmp(p, q, n * sizeof(float)) == 0 && memcmp(p, r, n * sizeof(float)) != 0);
        for (size_t i = 0; i < (size_t)RANK * D; i++) spread += (double)p[i] * p[i];
        CHECK_NEAR(sqrt(spread / (RANK * D)), 0.02, 0.25);
        for (size_t i = 0; i < n; i++) nothing += p[i] == 0;
        CHECK(nothing == RANK * 256 * LAYERS); /* every B, and no A */
        CHECK(tr.loss(one, tok, learn, PIECE, &a) == 0);
        for (size_t i = 0; i < n; i++) p[i] = p[i] != 0 ? 0.3f : 0; /* A may be anything while B is nothing */
        CHECK(tr.loss(one, tok, learn, PIECE, &b) == 0);
        CHECK(a == b);
    }
    an_train_close(one), an_train_close(two), an_train_close(three);

    /* files and wishes that are refused */
    an_train_opts o = {"test_train_f32.gguf", NULL, PIECE, 1, 0, 0, 1};
    CHECK(!an_train_open(&o, &tr, g_err, sizeof(g_err)) && strstr(g_err, "rank"));
    o.rank = 257;
    CHECK(!an_train_open(&o, &tr, g_err, sizeof(g_err)));
    o.rank = 4, o.piece = 1;
    CHECK(!an_train_open(&o, &tr, g_err, sizeof(g_err)));
    o.piece = 65;
    CHECK(!an_train_open(&o, &tr, g_err, sizeof(g_err)) && strstr(g_err, "64 is its most"));
    o.piece = PIECE, o.gguf = "test_train_nowhere.gguf";
    CHECK(!an_train_open(&o, &tr, g_err, sizeof(g_err)) && strstr(g_err, "cannot be opened"));
    o.gguf = "test_train_f32.gguf", o.out = "";
    CHECK(!an_train_open(&o, &tr, g_err, sizeof(g_err)));
    CHECK(!an_train_open(NULL, &tr, g_err, sizeof(g_err)));

    bad = f32, bad.arch = "mamba";
    CHECK(refused(&bad, "of the kind \"mamba\"; this engine can train qwen3, qwen2, llama, smollm3 and gemma3"));
    bad = f32, bad.without = "blk.1.ffn_up.weight";
    CHECK(refused(&bad, "has no blk.1.ffn_up.weight"));
    bad = f32, bad.without = "blk.0.attn_k_norm.weight";
    CHECK(refused(&bad, "has no blk.0.attn_k_norm.weight"));
    bad = f32, bad.without = "token_embd.weight";
    CHECK(refused(&bad, "no table of tokens"));
    bad = f32, bad.odd = "blk.0.attn_v.weight";
    CHECK(refused(&bad, "blk.0.attn_v.weight is stored in a way (kind 16)"));
    bad = f32, bad.wide = "blk.1.attn_output.weight";
    CHECK(refused(&bad, "blk.1.attn_output.weight is not 32 by 32"));
    bad = f32, bad.extra = "qwen3.rope.scaling.type";
    CHECK(refused(&bad, "marks the places of tokens"));
    bad = f32, bad.extra = "qwen3.attention.causal"; /* a text where a number is expected */
    CHECK(refused(&bad, "does not say its qwen3.attention.causal as a number"));
    bad = f32, bad.context = 8;
    CHECK(refused(&bad, "8 is its most"));
    /* what a kind does not have is not passed over: it would be left out of the sums */
    bad = f32, bad.also = "blk.0.attn_output.bias";
    CHECK(refused(&bad, "has a part, blk.0.attn_output.bias, that this engine does not know"));
    bad = f32, bad.also = "rope_freqs.weight";
    CHECK(refused(&bad, "has a part, rope_freqs.weight,"));
    bad = f32, bad.window = 5;
    CHECK(refused(&bad, "looks back only 5 tokens in some blocks"));
    bad = f32, bad.arch = "gemma3", bad.cap = 30.0f;
    CHECK(refused(&bad, "caps its scores"));
    bad = f32, bad.arch = "gemma3", bad.without = "blk.1.post_ffw_norm.weight";
    CHECK(refused(&bad, "has no blk.1.post_ffw_norm.weight"));
    /* notes that say the model is built another way */
    bad = f32, bad.count = "qwen3.expert_count", bad.count_is = 4;
    CHECK(refused(&bad, "attention is built in a way this engine does not know"));
    bad = f32, bad.count = "qwen3.expert_count", bad.count_is = 0.5;
    CHECK(refused(&bad, "qwen3.expert_count is 0.5, which is no whole number"));
    bad = f32, bad.count = "qwen3.attention.causal", bad.count_is = 0;
    CHECK(refused(&bad, "attention is built in a way this engine does not know"));
    bad = f32, bad.count = "qwen3.rope.scaling.factor", bad.count_is = 2;
    CHECK(refused(&bad, "marks the places of tokens"));
    bad = f32, bad.count = "qwen3.rope.dimension_count", bad.count_is = 4;
    CHECK(refused(&bad, "marks the places of tokens"));
    bad = f32, bad.arch = "gemma3", bad.window = -5, bad.extra = "gemma3.attention.sliding_window_pattern"; /* which blocks, not as a number */
    CHECK(refused(&bad, "does not say its gemma3.attention.sliding_window_pattern as a number"));
    /* a number that is refused is not worked with on the way out: as a count this one is below nothing */
    bad = f32, bad.count = "qwen3.attention.key_length", bad.count_is = 4294967295.0;
    CHECK(refused(&bad, "qwen3.attention.key_length is 4.29497e+09, which this engine cannot work with"));
    bad = f32, bad.count = "qwen3.attention.head_count", bad.count_is = 4294967295.0;
    CHECK(refused(&bad, "qwen3.attention.head_count is 4.29497e+09, which this engine cannot work with"));
    bad = f32, bad.count = "qwen3.embedding_length", bad.count_is = 32.5;
    CHECK(refused(&bad, "qwen3.embedding_length is 32.5, which is no whole number"));
    /* a note about attention or the places of tokens that the engine does not read may say the model is
     * built another way; it is named, not passed over */
    bad = f32, bad.count = "qwen3.rope.scaling.attn_factor", bad.count_is = 2.5;
    CHECK(refused(&bad, "has a note, qwen3.rope.scaling.attn_factor, that this engine does not know"));
    bad = f32, bad.extra = "qwen3.attention.some_new_scheme";
    CHECK(refused(&bad, "has a note, qwen3.attention.some_new_scheme, that this engine does not know"));
    bad = f32, bad.arch = "gemma3", bad.window = 5, bad.count = "gemma3.attention.shared_kv_layers", bad.count_is = 2;
    CHECK(refused(&bad, "has a note, gemma3.attention.shared_kv_layers,"));
    /* a name too long to hold is no end of the list: it is refused as far as it was read, and what comes
     * after one that does not matter is still looked at */
    static char long_name[260];
    memset(long_name, 'x', sizeof(long_name) - 1);
    memcpy(long_name, "qwen3.attention.", 16);
    bad = f32, bad.extra = long_name;
    CHECK(refused(&bad, "has a note, qwen3.attention.xxxxxxxx"));
    memcpy(long_name, "other.attention.", 16);
    bad = f32, bad.extra = long_name, bad.count = "qwen3.rope.scaling.attn_factor", bad.count_is = 2.5;
    CHECK(refused(&bad, "has a note, qwen3.rope.scaling.attn_factor, that this engine does not know"));
    /* one that only begins alike, or is another kind's, is none of its business */
    static const char *const NO_MATTER[] = {"qwen3.attention_notes", "qwen3.ropeless", "qwen2.rope.scaling.attn_factor", "attention.new", "qwen3", "qwen3_attention.new"};
    for (int i = 0; i < 6; i++) {
        bad = f32, bad.extra = NO_MATTER[i];
        CHECK(write_model("test_train_bad.gguf", &bad) == 0);
        an_train *fine = opened("test_train_bad.gguf", 0, 1, NULL, &tr);
        CHECK(fine != NULL);
        an_train_close(fine);
    }
    bad = f32, bad.arch = "qwen2", bad.without = "blk.0.attn_k.bias"; /* a kind may do without */
    CHECK(write_model("test_train_bad.gguf", &bad) == 0);
    an_train *lean = opened("test_train_bad.gguf", 0, 1, NULL, &tr);
    CHECK(lean != NULL);
    an_train_close(lean);
    /* cut short anywhere, it is refused: nothing is read past the end */
    int let_in = 0;
    for (int cut = 1; cut < 60000; cut += cut < 300 ? 1 : 997) {
        an_train_opts co = {"test_train_bad.gguf", NULL, PIECE, 1, RANK, 0, 1};
        bad = q4, bad.cut = cut;
        if (write_model("test_train_bad.gguf", &bad) != 0) break;
        an_train *x = an_train_open(&co, &tr, g_err, sizeof(g_err));
        let_in += x != NULL;
        an_train_close(x);
    }
    CHECK(let_in == 0);
    /* without a matrix of its own for the scores, the table of tokens serves */
    bad = f32, bad.no_head = 1;
    CHECK(write_model("test_train_tied.gguf", &bad) == 0);
    an_train *tied = opened("test_train_tied.gguf", 0, 1, NULL, &tr);
    CHECK(tied && tr.loss(tied, tok, learn, PIECE, &c) == 0 && fabs(c - a) > 1e-3);
    an_train_close(tied);
    /* dimensions of one at the end are no dimensions: the same model, to the last bit */
    bad = f32, bad.ones = 1;
    CHECK(write_model("test_train_tied.gguf", &bad) == 0);
    tied = opened("test_train_tied.gguf", 0, 1, NULL, &tr);
    CHECK(tied && tr.loss(tied, tok, learn, PIECE, &c) == 0 && c == a);
    an_train_close(tied);
    /* a note that says what goes without saying changes nothing either */
    bad = f32, bad.count = "qwen3.rope.scaling.factor", bad.count_is = 1;
    CHECK(write_model("test_train_tied.gguf", &bad) == 0);
    tied = opened("test_train_tied.gguf", 0, 1, NULL, &tr);
    CHECK(tied && tr.loss(tied, tok, learn, PIECE, &c) == 0 && c == a);
    an_train_close(tied);
    /* and nothing is held open: on Windows a file in use cannot be removed */
    static const char *const mine[] = {"test_train_f32.gguf", "test_train_q4.gguf", "test_train_bad.gguf", "test_train_tied.gguf",
                                       "test_train_adapter.gguf"};
    for (int i = 0; i < 5; i++) CHECK(remove(mine[i]) == 0);
    return t_report("train");
}
