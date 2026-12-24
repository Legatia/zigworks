/* The layer that sorts rows by kind: on rows made up here, where it is known
 * what there is to find and what there is not. */
#include "../src/files.h"
#include "../src/gguf.h"
#include "mediatoros/sort.h"
#include "t.h"

#include <stdint.h>
#include <stdlib.h>

static char g_err[400];
static uint32_t g_seed = 1;

static double rnd(void) /* -1 to 1 */
{
    g_seed = g_seed * 1664525u + 1013904223u;
    return (double)(g_seed >> 8) / 8388608.0 - 1.0;
}

static double bell(void) { return (rnd() + rnd() + rnd() + rnd()) * 0.866; } /* about as wide as 1 */

/* per rows of each of `kinds` kinds, one after the other: every kind has a
 * centre of its own, `apart` from nothing, and each row is `noise` off it. */
static float *clusters(int kinds, int per, int width, double apart, double noise, int *kind, uint32_t seed)
{
    float *rows = (float *)malloc((size_t)kinds * per * width * sizeof(float)), centre[64][64];
    g_seed = seed;
    for (int k = 0; k < kinds; k++)
        for (int c = 0; c < width; c++) centre[k][c] = (float)(apart * rnd());
    for (int k = 0; rows && k < kinds; k++)
        for (int i = 0; i < per; i++) {
            kind[k * per + i] = k;
            for (int c = 0; c < width; c++) rows[((size_t)k * per + i) * width + c] = centre[k][c] + (float)(noise * bell());
        }
    return rows;
}

static const char *const NAMES[6] = {"invoice", "receipt", "letter", "photo", "plan", "other"};
static const an_sort_opts PLAIN = {0, 0, 1, "made up"};

static void tells_apart(void)
{
    enum { KINDS = 3, PER = 40, WIDTH = 24, N = KINDS * PER };
    int kind[N], fresh_kind[N];
    an_sort_result r;
    float *rows = clusters(KINDS, PER, WIDTH, 1.0, 0.3, kind, 5);
    an_sorter *s = rows ? an_sort_train(rows, N, WIDTH, kind, NAMES, KINDS, &PLAIN, &r, g_err, sizeof(g_err)) : NULL;
    CHECK(s != NULL);
    if (!s) return;
    CHECK(r.n_check == KINDS * (PER / 5) && r.n_train == N - r.n_check);
    CHECK(r.right == r.n_check && r.guess_right == PER / 5);
    CHECK(r.best_round > 0 && r.best_round <= r.rounds && r.rounds <= 400);
    CHECK(r.loss < 0.1 && r.loss_guess > 1.0 && r.loss_guess < 1.2); /* the logarithm of 3 is 1.0986 */
    for (int k = 0; k < KINDS; k++) CHECK(r.checked[k] == PER / 5 && r.right_of[k] == PER / 5);
    CHECK(an_sort_kinds(s) == KINDS && an_sort_width(s) == WIDTH && strcmp(an_sort_name(s, 1), "receipt") == 0);
    CHECK(an_sort_name(s, KINDS)[0] == '\0' && an_sort_name(s, -1)[0] == '\0' && strcmp(an_sort_rows_from(s), "made up") == 0);

    /* rows it has never seen, from around the same centres */
    float *fresh = clusters(KINDS, PER, WIDTH, 1.0, 0.3, fresh_kind, 5);
    for (int i = 0; fresh && i < N; i++) {
        for (int c = 0; c < WIDTH; c++) fresh[i * WIDTH + c] += (float)(0.3 * bell());
        double sure[KINDS], sum = 0;
        int said = an_sort_tell(s, fresh + i * WIDTH, sure);
        for (int k = 0; k < KINDS; k++) sum += sure[k];
        CHECK(said == fresh_kind[i] && sure[said] > 0.5);
        CHECK_NEAR(sum, 1.0, 1e-9);
    }
    /* something that is no number has no kind */
    float broken[WIDTH];
    memcpy(broken, rows, sizeof(broken));
    broken[7] = (float)NAN;
    CHECK(an_sort_tell(s, broken, NULL) == -1);
    broken[7] = (float)INFINITY;
    CHECK(an_sort_tell(s, broken, NULL) == -1);
    CHECK(an_sort_tell(s, rows, NULL) == 0);
    free(fresh), free(rows);
    an_sort_free(s);
}

/* What the numbers are measured in is no business of the layer: one of them
 * in millionths, one in millions, one far from 0. And two that never change
 * tell nothing and do no harm. */
static void units_do_not_matter(void)
{
    enum { KINDS = 2, PER = 30, WIDTH = 8, N = KINDS * PER };
    int kind[N];
    an_sort_result plain, r;
    float *rows = clusters(KINDS, PER, WIDTH, 1.0, 0.25, kind, 9);
    CHECK(rows != NULL);
    if (!rows) return;
    for (int i = 0; i < N; i++) rows[i * WIDTH + 1] = 42.0f, rows[i * WIDTH + 4] = 0.0f;
    an_sorter *s = an_sort_train(rows, N, WIDTH, kind, NAMES, KINDS, &PLAIN, &plain, g_err, sizeof(g_err));
    CHECK(s != NULL && plain.right == plain.n_check && isfinite(plain.loss) && plain.loss < 0.1);
    an_sort_free(s);
    for (int i = 0; i < N; i++) {
        rows[i * WIDTH + 0] *= 1e-6f;
        rows[i * WIDTH + 3] *= 1e6f;
        rows[i * WIDTH + 2] += 1000.0f;
    }
    s = an_sort_train(rows, N, WIDTH, kind, NAMES, KINDS, &PLAIN, &r, g_err, sizeof(g_err));
    CHECK(s != NULL);
    if (s) {
        int right = 0;
        CHECK(r.right == r.n_check && r.best_round == plain.best_round);
        CHECK(fabs(r.loss - plain.loss) < 0.01); /* far from 0 a number is kept less exactly, so not to the last digit */
        for (int i = 0; i < N; i++) right += an_sort_tell(s, rows + i * WIDTH, NULL) == kind[i];
        CHECK(right == N);
    }
    an_sort_free(s), free(rows);
}

/* Rows that say nothing about their kind, and more numbers in each than there
 * are rows: every one of them can be learned by heart. Only the rows kept
 * aside show that nothing was learned. */
static void finds_nothing_in_noise(void)
{
    enum { KINDS = 3, PER = 20, WIDTH = 60, N = KINDS * PER };
    int kind[N];
    an_sort_result r;
    float *rows = clusters(KINDS, PER, WIDTH, 0.0, 1.0, kind, 21);
    an_sort_opts o = PLAIN;
    o.pull = -1; /* nothing holds it back */
    an_sorter *s = rows ? an_sort_train(rows, N, WIDTH, kind, NAMES, KINDS, &o, &r, g_err, sizeof(g_err)) : NULL;
    CHECK(s != NULL);
    if (s) {
        CHECK(r.n_check == 12 && r.guess_right == 4);
        CHECK(r.right <= 9);                  /* 4 by chance; all 12 if it had learned from the rows it is checked with */
        CHECK(r.loss <= r.loss_guess + 1e-9); /* what is kept is never worse than what there was before */
        CHECK(r.loss > r.loss_guess - 0.25);
        CHECK(r.rounds < 400);                /* it gave up, as nothing got better */
    }
    an_sort_free(s), free(rows);
}

/* Pulled hard toward nothing, it can only say what there is most of. */
static void pull_holds_back(void)
{
    enum { WIDTH = 10, MANY = 30, FEW = 10, N = MANY + FEW };
    int kind[N], both[2 * MANY];
    an_sort_result r;
    float *two = clusters(2, MANY, WIDTH, 1.0, 0.3, both, 33), rows[N * WIDTH];
    CHECK(two != NULL);
    if (!two) return;
    memcpy(rows, two, sizeof(rows)); /* all of the first kind, and ten of the second */
    memcpy(kind, both, sizeof(kind));
    an_sort_opts o = PLAIN;
    an_sorter *s = an_sort_train(rows, N, WIDTH, kind, NAMES, 2, &o, &r, g_err, sizeof(g_err));
    CHECK(s && r.right == r.n_check && r.n_check == 8 && r.guess_right == 6 && r.checked[0] == 6 && r.checked[1] == 2);
    an_sort_free(s);
    o.pull = 1e6;
    s = an_sort_train(rows, N, WIDTH, kind, NAMES, 2, &o, &r, g_err, sizeof(g_err));
    CHECK(s && r.right == 6 && r.right_of[1] == 0);
    an_sort_free(s);
    /* and pulled a little, its weights stay smaller than with nothing holding them */
    double size[2] = {0, 0};
    for (int i = 0; i < 2; i++) {
        size_t n = 0;
        o.pull = i ? 0.5 : -1;
        s = an_sort_train(rows, N, WIDTH, kind, NAMES, 2, &o, &r, g_err, sizeof(g_err));
        double *w = s ? an_sort_numbers(s, &n) : NULL;
        CHECK(w && n == 2 * (WIDTH + 1) && r.right == r.n_check);
        for (size_t j = 0; w && j < n; j++)
            if (j % (WIDTH + 1) != WIDTH) size[i] += w[j] * w[j];
        an_sort_free(s);
    }
    CHECK(size[1] > 0 && size[1] < size[0] / 2);
    free(two);
}

static void slopes_agree(void)
{
    enum { KINDS = 4, WIDTH = 6, N = 9, ALL = KINDS * (WIDTH + 1) };
    float rows[N * WIDTH];
    int kind[N];
    double slope[ALL], keep[ALL];
    const double pull = 0.3, h = 1e-5;
    size_t n = 0;
    an_sorter *s = an_sort_blank(WIDTH, KINDS);
    CHECK(s != NULL);
    if (!s) return;
    double *w = an_sort_numbers(s, &n), largest = 0;
    CHECK(n == ALL);
    g_seed = 77;
    for (int i = 0; i < ALL; i++) w[i] = keep[i] = rnd();
    for (int i = 0; i < N * WIDTH; i++) rows[i] = (float)rnd();
    for (int i = 0; i < N; i++) kind[i] = (i * 7 + 1) % KINDS;
    CHECK(an_sort_slope(s, rows, N, kind, pull, slope) == 0);
    for (int i = 0; i < ALL; i++) {
        double side[2];
        for (int d = 0; d < 2; d++) {
            double sq = 0;
            w[i] = keep[i] + (d ? -h : h);
            for (int j = 0; j < ALL; j++)
                if (j % (WIDTH + 1) != WIDTH) sq += w[j] * w[j]; /* what is added to a kind's score is not pulled */
            side[d] = an_sort_loss(s, rows, N, kind) + pull * 0.5 * sq;
        }
        w[i] = keep[i];
        double found = (side[0] - side[1]) / (2 * h);
        CHECK(fabs(found - slope[i]) < 1e-7 + 1e-6 * fabs(found));
        largest = fabs(found) > largest ? fabs(found) : largest;
    }
    CHECK(largest > 0.05);
    /* all weights at nothing: every kind is as likely as any other */
    for (int i = 0; i < ALL; i++) w[i] = 0;
    CHECK_NEAR(an_sort_loss(s, rows, N, kind), log((double)KINDS), 1e-12);
    an_sort_free(s);
    CHECK(an_sort_blank(0, 2) == NULL && an_sort_blank(4, 1) == NULL && an_sort_blank(4, AN_SORT_MOST + 1) == NULL);
    CHECK(an_sort_blank(AN_SORT_WIDEST + 1, 2) == NULL);
}

static int refused(const float *rows, int n, int width, const int *kind, const char *const *names, int kinds, const an_sort_opts *o, const char *why)
{
    an_sort_result r;
    g_err[0] = '\0';
    an_sorter *s = an_sort_train(rows, n, width, kind, names, kinds, o, &r, g_err, sizeof(g_err));
    int ok = !s && strstr(g_err, why) != NULL;
    if (!ok) fprintf(stderr, "wanted \"%s\", got \"%s\"\n", why, s ? "a layer" : g_err);
    an_sort_free(s);
    return ok;
}

static void what_is_refused(void)
{
    enum { KINDS = 2, PER = 6, WIDTH = 4, N = KINDS * PER };
    int kind[N], other[N];
    an_sort_result r;
    float *rows = clusters(KINDS, PER, WIDTH, 1.0, 0.2, kind, 3), broken[N * WIDTH];
    char longest[AN_SORT_NAME + 1];
    CHECK(rows != NULL);
    if (!rows) return;
    an_sorter *s = an_sort_train(rows, N, WIDTH, kind, NAMES, KINDS, &PLAIN, &r, g_err, sizeof(g_err));
    CHECK(s != NULL && r.n_check == 2);
    an_sort_free(s);
    CHECK(refused(rows, N, WIDTH, kind, NAMES, 1, &PLAIN, "kinds"));
    CHECK(refused(rows, N, WIDTH, kind, NAMES, AN_SORT_MOST + 1, &PLAIN, "kinds"));
    CHECK(refused(rows, N, 0, kind, NAMES, KINDS, &PLAIN, "rows of 0 numbers"));
    CHECK(refused(rows, 0, WIDTH, kind, NAMES, KINDS, &PLAIN, "no rows"));
    CHECK(refused(NULL, N, WIDTH, kind, NAMES, KINDS, &PLAIN, "nothing to learn from"));
    /* one row short of a kind */
    CHECK(refused(rows, N - 2, WIDTH, kind, NAMES, KINDS, &PLAIN, "4 of the kind \"receipt\" are too few"));
    CHECK(refused(rows, N, WIDTH, kind, NAMES, 3, &PLAIN, "0 of the kind \"letter\""));
    memcpy(other, kind, sizeof(other));
    other[5] = KINDS;
    CHECK(refused(rows, N, WIDTH, other, NAMES, KINDS, &PLAIN, "row 6 is of kind 2"));
    other[5] = -1;
    CHECK(refused(rows, N, WIDTH, other, NAMES, KINDS, &PLAIN, "row 6 is of kind -1"));
    memcpy(broken, rows, sizeof(broken));
    broken[2 * WIDTH + 1] = (float)NAN;
    CHECK(refused(broken, N, WIDTH, kind, NAMES, KINDS, &PLAIN, "row 3 has something in it that is not a number"));
    broken[2 * WIDTH + 1] = (float)-INFINITY;
    CHECK(refused(broken, N, WIDTH, kind, NAMES, KINDS, &PLAIN, "row 3 has"));
    /* names that could not be shown or kept */
    memset(longest, 'a', AN_SORT_NAME);
    longest[AN_SORT_NAME] = '\0';
    const char *const none[2] = {"a", ""}, *const twice[2] = {"a", "a"}, *const bell_in_it[2] = {"a", "b\a"}, *const not_text[2] = {"a", "\xff\xfe"};
    const char *const too_long[2] = {"a", longest}, *const missing[2] = {"a", NULL};
    CHECK(refused(rows, N, WIDTH, kind, none, KINDS, &PLAIN, "kind 2 has no name"));
    CHECK(refused(rows, N, WIDTH, kind, missing, KINDS, &PLAIN, "kind 2 has no name"));
    CHECK(refused(rows, N, WIDTH, kind, twice, KINDS, &PLAIN, "two kinds are called \"a\""));
    CHECK(refused(rows, N, WIDTH, kind, bell_in_it, KINDS, &PLAIN, "kind 2 has no name"));
    CHECK(refused(rows, N, WIDTH, kind, not_text, KINDS, &PLAIN, "kind 2 has no name"));
    CHECK(refused(rows, N, WIDTH, kind, too_long, KINDS, &PLAIN, "kind 2 has no name"));
    longest[AN_SORT_NAME - 1] = '\0'; /* one byte shorter is fine */
    s = an_sort_train(rows, N, WIDTH, kind, too_long, KINDS, &PLAIN, &r, g_err, sizeof(g_err));
    CHECK(s != NULL && strlen(an_sort_name(s, 1)) == AN_SORT_NAME - 1);
    an_sort_free(s);
    an_sort_opts o = PLAIN;
    o.rounds = -1;
    CHECK(refused(rows, N, WIDTH, kind, NAMES, KINDS, &o, "rounds"));
    char made[300];
    memset(made, 'x', sizeof(made) - 1);
    made[sizeof(made) - 1] = '\0';
    o = PLAIN, o.rows_from = made;
    CHECK(refused(rows, N, WIDTH, kind, NAMES, KINDS, &o, "too long a name"));
    free(rows);
}

/* ---------- the file ---------------------------------------------------- */

static long size_of(const char *path)
{
    FILE *f = fopen(path, "rb");
    long n = -1;
    if (!f) return -1;
    if (fseek(f, 0, SEEK_END) == 0) n = ftell(f);
    fclose(f);
    return n;
}

static int same_files(const char *a, const char *b)
{
    FILE *f = fopen(a, "rb"), *g = fopen(b, "rb");
    int same = f && g, x = 0, y = 0;
    while (same && x != EOF) x = fgetc(f), y = fgetc(g), same = x == y;
    if (f) fclose(f);
    if (g) fclose(g);
    return same;
}

static int not_loaded(const char *path, const char *why)
{
    g_err[0] = '\0';
    an_sorter *s = an_sort_load(path, g_err, sizeof(g_err));
    int ok = !s && strstr(g_err, why) != NULL;
    if (!ok) fprintf(stderr, "%s: wanted \"%s\", got \"%s\"\n", path, why, s ? "a layer" : g_err);
    an_sort_free(s);
    return ok;
}

/* What may be wrong with a file that is otherwise a layer of two kinds and three numbers. */
typedef struct {
    const char *type;
    double version, kinds, width;
    const char *second; /* the name of the second kind; NULL = none */
    int no_from, no_scale, wide_bias;
    float a_weight, a_scale, a_mean, a_bias;
} damage;

static int write_damaged(const char *path, const damage *d)
{
    float weight[6] = {1, 2, 3, 4, 5, 6}, bias[2] = {0.5f, -0.5f}, mean[3] = {0, 1, 2}, scale[3] = {1, 1, 1};
    an_gguf_note notes[8] = {
        {"general.architecture", "mediatoros-sorter", 0, 0}, {"general.type", d->type, 0, 0},
        {"mediatoros.sorter.version", NULL, d->version, 1},  {"mediatoros.sorter.kinds", NULL, d->kinds, 1},
        {"mediatoros.sorter.width", NULL, d->width, 1},      {"mediatoros.sorter.kind.0", "yes", 0, 0},
    };
    int n = 6;
    weight[4] = d->a_weight, scale[1] = d->a_scale, mean[2] = d->a_mean, bias[1] = d->a_bias;
    if (d->second) notes[n].key = "mediatoros.sorter.kind.1", notes[n].text = d->second, n++;
    if (!d->no_from) notes[n].key = "mediatoros.sorter.rows_from", notes[n].text = "made up", n++;
    const an_gguf_out t[4] = {
        {"sorter.weight", {3, 2}, weight}, {"sorter.bias", {d->wide_bias ? 1 : 2, d->wide_bias ? 2 : 1}, bias}, {"sorter.mean", {3, 1}, mean},
        {"sorter.scale", {3, 1}, scale},
    };
    return an_gguf_write(path, notes, n, t, d->no_scale ? 3 : 4, g_err, sizeof(g_err));
}

static void kept_in_a_file(void)
{
    enum { KINDS = 4, PER = 15, WIDTH = 12, N = KINDS * PER };
    static const char *const FILES[3] = {"test_sort_a.gguf", "test_sort_b.gguf", "test_sort_c.gguf"};
    int kind[N];
    an_sort_result r;
    float *rows = clusters(KINDS, PER, WIDTH, 1.0, 0.6, kind, 14);
    an_sort_opts o = PLAIN;
    CHECK(rows != NULL);
    if (!rows) return;
    for (int i = 0; i < 3; i++) {
        o.seed = i == 2 ? 2 : 1; /* the third keeps other rows aside */
        an_sorter *s = an_sort_train(rows, N, WIDTH, kind, NAMES, KINDS, &o, &r, g_err, sizeof(g_err));
        CHECK(s && an_sort_save(s, FILES[i], g_err, sizeof(g_err)) == 0);
        an_sort_free(s);
    }
    CHECK(same_files(FILES[0], FILES[1]) && !same_files(FILES[0], FILES[2])); /* the same rows and seed, the same file */
    CHECK(size_of("test_sort_a.gguf.part") == -1);

    o.seed = 1;
    an_sorter *s = an_sort_train(rows, N, WIDTH, kind, NAMES, KINDS, &o, &r, g_err, sizeof(g_err)), *back = an_sort_load(FILES[0], g_err, sizeof(g_err));
    CHECK(s && back);
    if (s && back) {
        CHECK(an_sort_kinds(back) == KINDS && an_sort_width(back) == WIDTH && strcmp(an_sort_rows_from(back), "made up") == 0);
        for (int k = 0; k < KINDS; k++) CHECK(strcmp(an_sort_name(back, k), NAMES[k]) == 0);
        for (int i = 0; i < N; i++) { /* to the last digit */
            double a[KINDS], b[KINDS];
            CHECK(an_sort_tell(s, rows + i * WIDTH, a) == an_sort_tell(back, rows + i * WIDTH, b) && memcmp(a, b, sizeof(a)) == 0);
        }
        /* written over one that was there, and nowhere when there is no such folder */
        CHECK(an_sort_save(back, FILES[2], g_err, sizeof(g_err)) == 0 && same_files(FILES[0], FILES[2]));
        g_err[0] = '\0';
        CHECK(an_sort_save(back, "test_sort_no_such_folder/x.gguf", g_err, sizeof(g_err)) == -1 && g_err[0] != '\0');
    }
    an_sort_free(s), an_sort_free(back);

    /* cut short anywhere, it is not a layer */
    long whole = size_of(FILES[0]);
    FILE *f = fopen(FILES[0], "rb");
    unsigned char *bytes = (unsigned char *)malloc(whole > 0 ? (size_t)whole : 1);
    CHECK(f && bytes && whole > 400 && fread(bytes, 1, (size_t)whole, f) == (size_t)whole);
    if (f) fclose(f);
    for (long cut = 0; bytes && cut < whole; cut += cut < 700 ? 37 : 97) {
        FILE *g = fopen("test_sort_cut.gguf", "wb");
        CHECK(g && fwrite(bytes, 1, (size_t)cut, g) == (size_t)cut);
        if (g) fclose(g);
        an_sorter *half = an_sort_load("test_sort_cut.gguf", g_err, sizeof(g_err));
        CHECK(half == NULL);
        an_sort_free(half);
    }
    free(bytes);
    CHECK(not_loaded("test_sort_none.gguf", ""));

    /* a file that is like a layer but for one thing */
    const damage good = {"mediatoros.sorter", 1, 2, 3, "no", 0, 0, 0, 5, 1, 2, -0.5f};
    damage d = good;
    CHECK(write_damaged("test_sort_bad.gguf", &d) == 0);
    back = an_sort_load("test_sort_bad.gguf", g_err, sizeof(g_err));
    CHECK(back != NULL);
    if (back) {
        float row[3] = {1, 1, 2}; /* evened out to 1, 0, 0: scores 1.5 and 3.5 */
        double sure[2];
        CHECK(an_sort_tell(back, row, sure) == 1 && strcmp(an_sort_name(back, 1), "no") == 0);
        CHECK_NEAR(sure[1], 1.0 / (1.0 + exp(-2.0)), 1e-9);
    }
    an_sort_free(back);
#define DAMAGED(change, why)                                    \
    do {                                                        \
        d = good;                                               \
        change;                                                 \
        CHECK(write_damaged("test_sort_bad.gguf", &d) == 0);    \
        CHECK(not_loaded("test_sort_bad.gguf", why));           \
    } while (0)
    DAMAGED(d.type = "adapter", "not a layer that sorts");
    DAMAGED(d.version = 2, "newer version");
    DAMAGED(d.kinds = 1, "sizes");
    DAMAGED(d.kinds = AN_SORT_MOST + 1, "sizes");
    DAMAGED(d.kinds = 3, "damaged"); /* more kinds than there are weights for */
    DAMAGED(d.width = 0, "sizes");
    DAMAGED(d.width = 4, "damaged");
    DAMAGED(d.width = AN_SORT_WIDEST + 1, "sizes");
    DAMAGED(d.second = NULL, "damaged");
    DAMAGED(d.second = "yes", "damaged"); /* the first kind's name */
    DAMAGED(d.second = "n\no", "damaged");
    DAMAGED(d.no_from = 1, "damaged");
    DAMAGED(d.no_scale = 1, "damaged");
    DAMAGED(d.wide_bias = 1, "damaged");
    DAMAGED(d.a_weight = (float)NAN, "damaged");
    DAMAGED(d.a_bias = (float)INFINITY, "damaged");
    DAMAGED(d.a_mean = (float)NAN, "damaged");
    DAMAGED(d.a_scale = -1, "damaged");
    DAMAGED(d.a_scale = (float)INFINITY, "damaged");
#undef DAMAGED
    /* an adapter is a file of the same format, and no layer */
    float two[4] = {1, 2, 3, 4};
    const an_gguf_out lora = {"blk.0.attn_q.weight.lora_a", {2, 2}, two};
    CHECK(an_gguf_write_adapter("test_sort_bad.gguf", "qwen3", 16, &lora, 1, g_err, sizeof(g_err)) == 0);
    CHECK(not_loaded("test_sort_bad.gguf", "not a layer that sorts"));

    for (int i = 0; i < 3; i++) CHECK(remove(FILES[i]) == 0);
    CHECK(remove("test_sort_bad.gguf") == 0 && remove("test_sort_cut.gguf") == 0);
    free(rows);
}

int main(void)
{
    tells_apart();
    units_do_not_matter();
    finds_nothing_in_noise();
    pull_holds_back();
    slopes_agree();
    what_is_refused();
    kept_in_a_file();
    return t_report("sort");
}
