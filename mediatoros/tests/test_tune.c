/* The fine-tuning logic, with a made-up model that notes what it is shown. */
#include "mediatoros/tune.h"
#include "t.h"

#include "../src/threads.h"

#include <stdlib.h>

enum { PIECE = 4, MAX_SEEN = 4000 };

typedef struct {
    /* what it is told to do */
    const double *checks; /* what a check gives, one after the other; the last one stays */
    int n_checks;
    int fail_step, fail_save; /* the call that fails, from 1 */
    double bad_loss;          /* what the step fail_step reports instead of failing */
    /* what happened */
    int n_steps, n_saves, n_loss, check_calls, others;
    int step_at[MAX_SEEN], check_at[MAX_SEEN], n_check_at;
    double rate[MAX_SEEN];
    int wrong;
    int per_check; /* pieces in a check */
    int slow_step; /* the call that takes half a second */
} toy;

static int toy_loss(void *user, const int32_t *tok, const int8_t *learn, int n, double *out)
{
    toy *t = (toy *)user;
    if (learn) t->wrong++;
    if (tok[0] < 0) { /* the other text */
        t->others++;
        *out = 7.0 + t->n_steps;
        return n == 3 ? 0 : -1;
    }
    if (n != PIECE || tok[0] % PIECE || tok[n - 1] != tok[0] + n - 1) t->wrong++;
    if (t->n_check_at < MAX_SEEN) t->check_at[t->n_check_at++] = tok[0] / PIECE;
    int k = t->check_calls / t->per_check;
    t->check_calls++;
    *out = t->checks[k < t->n_checks ? k : t->n_checks - 1];
    return 0;
}

static int toy_step(void *user, const int32_t *tok, const int8_t *learn, double rate, double *loss)
{
    toy *t = (toy *)user;
    if (learn) t->wrong++;
    if (tok[0] % PIECE || tok[PIECE] != tok[0] + PIECE) t->wrong++;
    if (t->n_steps < MAX_SEEN) t->step_at[t->n_steps] = tok[0] / PIECE, t->rate[t->n_steps] = rate;
    t->n_steps++;
    if (t->n_steps == t->slow_step) an_sleep_s(0.5);
    *loss = 3.0;
    if (t->n_steps != t->fail_step) return 0;
    *loss = t->bad_loss;
    return t->bad_loss == 3.0 ? -1 : 0;
}

static int toy_save(void *user)
{
    toy *t = (toy *)user;
    return ++t->n_saves == t->fail_save ? -1 : 0;
}

static const char *toy_why(void *user)
{
    (void)user;
    return "the toy broke";
}

typedef struct {
    int steps, checks, kept, wrong, last_step;
    double left;
} heard;

static void on_progress(void *user, const an_tune_progress *p)
{
    heard *h = (heard *)user;
    if (p->check > 0) h->checks++, h->kept += p->saved;
    else {
        if (p->step != h->last_step + 1 || p->saved || p->loss != 3.0 || p->seconds_left < 0) h->wrong++;
        h->last_step = p->step;
        h->steps++;
        h->left = p->seconds_left;
    }
    if (p->step > p->steps || p->round > p->rounds || p->n_train < 1 || p->n_check < 1) h->wrong++;
}

static const char *no_why(void *user)
{
    (void)user;
    return NULL; /* where "" is promised */
}

static const an_trainer TOY = {PIECE, toy_loss, toy_step, toy_save, toy_why};
static const an_trainer *g_trainer = &TOY;
static int32_t g_text[4096];
static char g_err[300];

static an_tune_data text_of(int n)
{
    an_tune_data d;
    memset(&d, 0, sizeof(d));
    d.tokens = g_text;
    d.n = n;
    return d;
}

static int run(toy *t, int n, int rounds, an_tune_result *r, heard *h)
{
    static const int32_t other[3] = {-1, -2, -3};
    an_tune_opts o;
    int pieces = (n - 1) / PIECE, aside = pieces / 10;
    memset(&o, 0, sizeof(o));
    o.rounds = rounds;
    o.rate = 0.01;
    o.seed = 5;
    o.other = other;
    o.n_other = 3;
    o.user = h;
    if (h) o.progress = on_progress;
    t->per_check = aside < 1 ? 1 : aside > 8 ? 8 : aside;
    g_err[0] = 0;
    an_tune_data d = text_of(n);
    return an_tune(g_trainer, t, &d, &o, r, g_err, sizeof(g_err));
}

/* Filled in where it is, and not handed back: each toy is 64 KB, and a
 * compiler that keeps a place for every one handed back (Visual Studio does,
 * without optimizing) ran the test out of its 1 MB of stack. */
static void make(toy *t, const double *checks, int n)
{
    memset(t, 0, sizeof(*t));
    t->checks = checks;
    t->n_checks = n;
}

/* ---------- pairs: tokens are 1000 * pair + place, and the second half is the answer */

enum { ROOM = 20, PAIRS = 200 };
typedef struct {
    const int *start;
    int seen[PAIRS], checked[PAIRS], n_steps, wrong, tokens;
    int first[MAX_SEEN];
} pair_toy;

/* one whole pair at tok, with the right part to learn? Its length, or 0 */
static int whole(pair_toy *t, const int32_t *tok, const int8_t *learn, int room, int *pair)
{
    int p = tok[0] / 1000, len = t->start[p + 1] - t->start[p];
    if (len > room) return 0;
    for (int i = 0; i < len; i++)
        if (tok[i] != 1000 * p + i || learn[i] != (i >= len / 2)) return 0;
    *pair = p;
    return len;
}

static int pair_loss(void *user, const int32_t *tok, const int8_t *learn, int n, double *out)
{
    pair_toy *t = (pair_toy *)user;
    int p = 0;
    *out = 5.0 - t->n_steps * 0.001;
    if (!learn) return n == 3 ? 0 : -1; /* the other text */
    if (whole(t, tok, learn, n, &p) != n) t->wrong++;
    t->checked[p]++;
    return 0;
}

static int pair_step(void *user, const int32_t *tok, const int8_t *learn, double rate, double *loss)
{
    pair_toy *t = (pair_toy *)user;
    int at = 0, n = 0, p = 0;
    if (!learn || !(rate > 0)) return -1;
    while (at < ROOM && (tok[at] || learn[at])) {
        int len = whole(t, tok + at, learn + at, ROOM - at, &p);
        if (!len) {
            t->wrong++;
            break;
        }
        if (!n++ && t->n_steps < MAX_SEEN) t->first[t->n_steps] = p;
        t->seen[p]++;
        at += len;
    }
    t->tokens += at;
    if (!n) t->wrong++;
    for (; at <= ROOM; at++) t->wrong += tok[at] != 0 || learn[at] != 0;
    t->n_steps++;
    *loss = 3.0;
    return 0;
}

static int pair_save(void *user)
{
    (void)user;
    return 0;
}

static void test_pairs(void)
{
    an_trainer with = {ROOM, pair_loss, pair_step, pair_save, toy_why};
    static int32_t tok[PAIRS * ROOM], other[3] = {1, 2, 3};
    static int8_t learn[PAIRS * ROOM];
    static int start[PAIRS + 1];
    static pair_toy t;
    an_tune_data d = {tok, 0, 0, start, learn};
    an_tune_opts o;
    an_tune_result r;
    heard h;
    char err[300] = "";
    memset(&o, 0, sizeof(o));
    memset(&t, 0, sizeof(t));
    memset(&h, 0, sizeof(h));
    for (int p = 0; p < PAIRS; p++) { /* 4 to 20 tokens long; pair 0 begins with token 1000 * 0 + 0, which is 0 */
        int len = p % 9 == 3 ? ROOM : 4 + p * 7 % 11;
        for (int i = 0; i < len; i++) tok[start[p] + i] = 1000 * p + i, learn[start[p] + i] = i >= len / 2;
        start[p + 1] = start[p] + len;
    }
    /* leave out pair 0, whose first token looks like nothing */
    static int from1[PAIRS];
    for (int p = 1; p <= PAIRS; p++) from1[p - 1] = start[p] - start[1];
    d.tokens += start[1];
    d.learn += start[1];
    d.start = from1;
    d.n_pairs = PAIRS - 1;
    d.n = from1[PAIRS - 1];
    t.start = start;
    o.rounds = 3;
    o.rate = 0.01;
    o.seed = 3;
    o.other = other;
    o.n_other = 3;
    o.progress = on_progress;
    o.user = &h;

    CHECK(an_tune(&with, &t, &d, &o, &r, err, sizeof(err)) == 0);
    if (err[0]) fprintf(stderr, "%s\n", err);
    int aside = 0, used = 0, fewest = 0;
    for (int p = 1; p < PAIRS; p++) {
        CHECK(t.checked[p] ? t.checked[p] == 4 && t.seen[p] == 0 : t.seen[p] == 3);
        aside += t.checked[p] > 0;
        if (!t.checked[p]) used += start[p + 1] - start[p];
    }
    CHECK(t.wrong == 0 && aside == 19 && t.tokens == 3 * used);
    /* several share a step, so that little is wasted, and the count was right */
    fewest = 3 * used / ROOM;
    CHECK(t.n_steps >= fewest && t.n_steps < 1.5 * fewest);
    CHECK(h.wrong == 0 && h.steps == t.n_steps && h.left == 0 && h.checks == 4 && r.steps == t.n_steps && r.best_round == 3);
    CHECK(r.n_aside == 3 && t.checked[1 + r.aside[0]] == 4 && t.checked[1 + r.aside[1]] == 4 && t.checked[1 + r.aside[2]] == 4);
    CHECK(r.aside[0] < r.aside[1] && r.aside[1] < r.aside[2]);
    int same = 1;
    for (int i = 0; i < 20; i++) same &= t.first[i] == t.first[t.n_steps / 3 + i];
    CHECK(!same);

    /* a pair that is there twice is not learned if it is kept aside */
    static int32_t twice[20 * 4];
    static int8_t half[20 * 4];
    static int every4[21];
    for (int p = 0; p < 20; p++) {
        every4[p + 1] = 4 * (p + 1);
        for (int i = 0; i < 4; i++) twice[4 * p + i] = 1000 * (1 + p % 7) + i, half[4 * p + i] = i >= 2;
    }
    memset(&t, 0, sizeof(t));
    static int four[PAIRS + 1];
    for (int p = 0; p <= PAIRS; p++) four[p] = 4 * p;
    t.start = four;
    an_tune_data d2 = {twice, 80, 20, every4, half};
    o.rounds = 1;
    o.progress = NULL;
    CHECK(an_tune(&with, &t, &d2, &o, &r, err, sizeof(err)) == 0 && t.wrong == 0 && r.n_aside == 2);
    for (int k = 1; k <= 7; k++) CHECK(!(t.checked[k] && t.seen[k]) && (t.checked[k] || t.seen[k]));
    for (int i = 0; i < 80; i++) twice[i] = 1000 + i % 4;
    CHECK(an_tune(&with, &t, &d2, &o, &r, err, sizeof(err)) != 0 && strstr(err, "all pairs are the same"));

    /* too few, and what an_pairs_read would never hand over */
    d2.n_pairs = 9;
    d2.n = 36;
    CHECK(an_tune(&with, &t, &d2, &o, &r, err, sizeof(err)) != 0 && strstr(err, "9 pairs are too few") && strstr(err, "at least 10"));
    d2.n_pairs = 10;
    d2.n = 40;
    for (int p = 0; p < 10; p++) twice[4 * p] = 1000 * (p + 1), half[4 * p] = 0;
    CHECK(an_tune(&with, &t, &d2, &o, &r, err, sizeof(err)) == 0);
    d2.n = 41;
    CHECK(an_tune(&with, &t, &d2, &o, &r, err, sizeof(err)) != 0 && strstr(err, "a pair is empty"));
    d2.n = 40;
    half[8] = 1; /* the first token cannot be learned, as nothing comes before it */
    CHECK(an_tune(&with, &t, &d2, &o, &r, err, sizeof(err)) != 0);
    half[8] = half[10] = half[11] = 0; /* nothing to learn */
    CHECK(an_tune(&with, &t, &d2, &o, &r, err, sizeof(err)) != 0);
    half[10] = 1;
    CHECK(an_tune(&with, &t, &d2, &o, &r, err, sizeof(err)) == 0);
    with.piece = 3; /* longer than a step */
    CHECK(an_tune(&with, &t, &d2, &o, &r, err, sizeof(err)) != 0);
}

int main(void)
{
    static const double BETTER[] = {5, 4, 3, 2}, UPS[] = {5, 4, 3, 3.5, 1}, NEVER[] = {5, 5}, ONCE[] = {5, 4, 4};
    an_tune_result r;
    heard h;
    for (int i = 0; i < 4096; i++) g_text[i] = i;

    /* 50 whole pieces: 45 to learn from, 5 aside, none in both, all used */
    toy t;
    make(&t, BETTER, 4);
    memset(&h, 0, sizeof(h));
    CHECK(run(&t, 50 * PIECE + 3, 3, &r, &h) == 0);
    CHECK(t.wrong == 0 && t.n_steps == 3 * 45 && r.steps == 3 * 45 && t.check_calls == 4 * 5 && t.others == 4);
    int seen[50] = {0}, aside[50] = {0}, same = 1;
    for (int i = 0; i < t.n_check_at; i++) aside[t.check_at[i]]++;
    for (int i = 0; i < t.n_steps; i++) seen[t.step_at[i]]++;
    for (int i = 0; i < 50; i++) CHECK(aside[i] ? aside[i] == 4 && seen[i] == 0 : seen[i] == 3);
    for (int tenth = 0; tenth < 5; tenth++) { /* one from each fifth of the text */
        int n = 0;
        for (int i = 0; i < 10; i++) n += aside[10 * tenth + i] > 0;
        CHECK(n == 1);
    }
    int sorted = 1;
    for (int i = 0; i < 45; i++) {
        if (t.step_at[i] != t.step_at[45 + i]) same = 0;
        if (i && t.step_at[i] < t.step_at[i - 1]) sorted = 0;
    }
    CHECK(!same && !sorted); /* another order each round */
    CHECK(h.wrong == 0 && h.steps == 135 && h.checks == 4 && h.kept == 3 && h.left == 0);
    /* the rate: careful at first, never above what was asked, a tenth of it at the end */
    for (int i = 0; i < t.n_steps; i++) CHECK(t.rate[i] > 0 && t.rate[i] <= 0.01);
    CHECK(t.rate[0] < 0.003 && t.rate[10] > 0.008 && t.rate[134] < 0.0012 && t.rate[134] >= 0.001);
    CHECK(r.best_round == 3 && t.n_saves == 3 && r.check_before == 5 && r.check_after == 2);
    CHECK(r.other_before == 7 && r.other_after == 7 + 135);

    toy again;
    make(&again, BETTER, 4);
    CHECK(run(&again, 50 * PIECE + 3, 3, &r, NULL) == 0);
    CHECK(memcmp(again.step_at, t.step_at, sizeof(t.step_at)) == 0);

    /* one that was frozen for a while says nothing about the others */
    make(&again, BETTER, 4);
    again.slow_step = 130;
    CHECK(run(&again, 50 * PIECE + 3, 3, &r, NULL) == 0 && r.step_s >= 0 && r.step_s < 0.03);

    /* stops after the first round that made nothing better, and says which
     * model was kept, not which was last */
    make(&t, UPS, 5);
    memset(&h, 0, sizeof(h));
    CHECK(run(&t, 50 * PIECE + 1, 9, &r, &h) == 0);
    CHECK(r.best_round == 2 && t.n_saves == 2 && t.n_steps == 3 * 45 && r.check_after == 3 && r.other_after == 7 + 90);
    CHECK(h.kept == 2 && h.checks == 4);
    make(&t, ONCE, 3);
    CHECK(run(&t, 50 * PIECE + 1, 9, &r, NULL) == 0 && r.best_round == 1 && t.n_saves == 1); /* as good is not better */
    make(&t, NEVER, 2);
    CHECK(run(&t, 50 * PIECE + 1, 9, &r, NULL) == 0);
    CHECK(r.best_round == 0 && t.n_saves == 0 && t.n_steps == 45 && r.check_after == 5 && r.other_after == 7);

    /* the shortest text, one token less, and a long one */
    CHECK(an_tune_least(&TOY) == 17);
    make(&t, BETTER, 4);
    CHECK(run(&t, 17, 1, &r, NULL) == 0 && t.n_steps == 3 && t.check_calls == 2 && t.wrong == 0);
    make(&t, BETTER, 4);
    CHECK(run(&t, 16, 1, &r, NULL) != 0 && strstr(g_err, "16 tokens") && strstr(g_err, "17 are") && t.n_loss == 0 && t.n_steps == 0);
    make(&t, BETTER, 4);
    CHECK(run(&t, 4096, 1, &r, NULL) == 0 && t.check_calls == 2 * 8 && t.n_steps == 1023 - 8);

    /* what fails is not taken for a result, and what was kept before stays */
    static const double BAD[] = {3.0 /* returns -1 */, 0.0, -1.0, HUGE_VAL, NAN};
    for (int i = 0; i < 5; i++) {
        make(&t, BETTER, 4);
        t.bad_loss = BAD[i];
        t.fail_step = 45 + 7;
        CHECK(run(&t, 50 * PIECE + 1, 3, &r, NULL) != 0 && t.n_steps == 45 + 7);
        CHECK(strstr(g_err, "step failed") && strstr(g_err, ": the toy broke"));
        CHECK(r.best_round == 1 && r.check_after == 4 && t.n_saves == 1);
    }
    static const double NOTHING[] = {5, 0}, NOT_EVEN[] = {NAN};
    make(&t, NOTHING, 2);
    CHECK(run(&t, 50 * PIECE + 1, 3, &r, NULL) != 0 && strstr(g_err, "cannot be checked") && t.n_saves == 0 && r.best_round == 0);
    make(&t, NOT_EVEN, 1);
    CHECK(run(&t, 50 * PIECE + 1, 3, &r, NULL) != 0 && t.n_steps == 0);
    /* a loss too large to be one, from a trainer that adds no message, or has none to ask: the reason is
     * given without, and nothing is read where no message is */
    static const double TOO_LARGE[] = {1e7}, EDGE[] = {1e6}, JUST[] = {999999.0, 5, 4};
    static const an_trainer NULL_WHY = {PIECE, toy_loss, toy_step, toy_save, no_why}, NO_WHY = {PIECE, toy_loss, toy_step, toy_save, NULL};
    const an_trainer *const quiet[] = {&NULL_WHY, &NO_WHY};
    for (int i = 0; i < 2; i++) {
        g_trainer = quiet[i];
        make(&t, TOO_LARGE, 1);
        CHECK(run(&t, 50 * PIECE + 1, 3, &r, NULL) != 0 && t.n_steps == 0);
        CHECK(strcmp(g_err, "the model cannot be checked: the library or the device failed") == 0);
        make(&t, BETTER, 4);
        t.bad_loss = 0.0;
        t.fail_step = 3;
        CHECK(run(&t, 50 * PIECE + 1, 3, &r, NULL) != 0 && t.n_steps == 3);
        CHECK(strcmp(g_err, "a training step failed: the library or the device gave no usable result") == 0);
    }
    g_trainer = &TOY;
    make(&t, EDGE, 1);
    CHECK(run(&t, 50 * PIECE + 1, 3, &r, NULL) != 0 && t.n_steps == 0 && strstr(g_err, "cannot be checked: the library or the device failed: the toy broke"));
    make(&t, JUST, 3);
    CHECK(run(&t, 50 * PIECE + 1, 2, &r, NULL) == 0 && t.n_steps > 0);
    make(&t, BETTER, 4);
    t.fail_save = 2;
    CHECK(run(&t, 50 * PIECE + 1, 3, &r, NULL) != 0 && strstr(g_err, "could not be written") && r.best_round == 1 && r.check_after == 4);

    /* what makes no sense to ask for */
    an_tune_opts o;
    memset(&o, 0, sizeof(o));
    o.rounds = 1;
    o.rate = 0.1;
    make(&t, BETTER, 4);
    t.per_check = 1;
    an_tune_data d = text_of(100), none = text_of(100);
    none.tokens = NULL;
    CHECK(an_tune(&TOY, &t, &d, &o, &r, g_err, sizeof(g_err)) == 0); /* without a second text */
    static const double RATES[] = {0, -1, 1.5, NAN};
    for (int i = 0; i < 4; i++) {
        o.rate = RATES[i];
        CHECK(an_tune(&TOY, &t, &d, &o, &r, g_err, sizeof(g_err)) != 0);
    }
    o.rate = 0.1;
    o.rounds = 0;
    CHECK(an_tune(&TOY, &t, &d, &o, &r, g_err, sizeof(g_err)) != 0);
    o.rounds = 1001;
    CHECK(an_tune(&TOY, &t, &d, &o, &r, g_err, sizeof(g_err)) != 0);
    CHECK(an_tune(&TOY, &t, &none, &o, &r, g_err, sizeof(g_err)) != 0);
    test_pairs();
    return t_report("tune");
}
