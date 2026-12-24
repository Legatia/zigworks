#include "mediatoros/tune.h"

#include "mediatoros/plan.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define LEAST_PIECES 4
#define MOST_CHECKS 8 /* each takes about as long as a third of a step */
#define MOST_PAIR_CHECKS 40 /* which are shorter */
#define RECENT 15

typedef struct {
    const an_trainer *b;
    void *t;
    const an_tune_opts *o;
    const an_tune_data *d;
    int *train, *check; /* which pieces or pairs */
    int32_t *pack;      /* several pairs, to make one step of them */
    int8_t *pack_learn;
    an_tune_progress p;
} tuning;

static int tfail(char *err, size_t errlen, const char *msg)
{
    if (err && errlen) an_strlcpy(err, msg, errlen);
    return -1;
}

static int stopped(const tuning *u, char *err, size_t errlen, const char *msg)
{
    const char *why = u->b->why ? u->b->why(u->t) : "";
    if (!why) why = ""; /* a trainer that returns nothing where "" is promised */
    if (err && errlen) snprintf(err, errlen, "%s%s%s", msg, why[0] ? ": " : "", why);
    return -1;
}

int an_tune_least(const an_trainer *b) { return LEAST_PIECES * b->piece + 1; }

/* A loss of exactly zero is as impossible as one that is no number: that is
 * what a library reports whose device has stopped working. */
static int makes_sense(double loss) { return loss > 0 && loss < 1e6; }

static void tell(tuning *u)
{
    if (u->o->progress) u->o->progress(u->o->user, &u->p);
}

static int check_now(tuning *u, char *err, size_t errlen)
{
    double sum = 0, one;
    u->p.check = u->p.other = 0;
    for (int i = 0; i < u->p.n_check; i++) {
        const int32_t *at;
        const int8_t *learn = NULL;
        int n = u->b->piece;
        if (u->d->n_pairs) { /* one at a time, as a question is asked */
            const int *s = u->d->start + u->check[i];
            at = u->d->tokens + s[0];
            learn = u->d->learn + s[0];
            n = s[1] - s[0];
        } else at = u->d->tokens + (size_t)u->check[i] * (size_t)n;
        if (u->b->loss(u->t, at, learn, n, &one) != 0 || !makes_sense(one))
            return stopped(u, err, errlen, "the model cannot be checked: the library or the device failed");
        sum += one;
    }
    if (u->o->other && u->o->n_other > 1 &&
        (u->b->loss(u->t, u->o->other, NULL, u->o->n_other, &u->p.other) != 0 || !makes_sense(u->p.other)))
        return stopped(u, err, errlen, "the model cannot be checked: the library or the device failed");
    u->p.check = sum / u->p.n_check;
    return 0;
}

static void shuffle(int *v, int n, uint64_t *state)
{
    for (int i = n - 1; i > 0; i--) {
        *state ^= *state << 13;
        *state ^= *state >> 7;
        *state ^= *state << 17;
        int j = (int)(*state % (uint64_t)(i + 1)), swap = v[i];
        v[i] = v[j];
        v[j] = swap;
    }
}

static int by_size(const void *a, const void *b)
{
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

static double middle(const double *v, int n)
{
    double s[RECENT];
    memcpy(s, v, (size_t)n * sizeof(*s));
    qsort(s, (size_t)n, sizeof(*s), by_size);
    return s[(n - 1) / 2];
}

/* Slow for the first few steps, while the averages the optimizer works with
 * are still poor, then down in a straight line. */
static double rate_at(double rate, int step, int steps)
{
    int slow = steps / 20 + 1;
    double r = rate * (1.0 - 0.9 * step / steps);
    return step < slow ? r * (step + 1) / (slow + 1) : r;
}

/* How many of the pairs, from the one given on, fit in one step together. */
static int fit(const tuning *u, const int *pair, int n)
{
    int used = 0, k = 0;
    for (; k < n; k++) {
        int len = u->d->start[pair[k] + 1] - u->d->start[pair[k]];
        if (used + len > u->b->piece) break;
        used += len;
    }
    return k;
}

/* Makes the step from the i-th place in u->train on. Returns how many places it
 * takes. Pairs in one step follow each other like a longer conversation. */
static int next_step(tuning *u, int i, const int32_t **tokens, const int8_t **learn)
{
    const an_tune_data *d = u->d;
    if (!d->n_pairs) {
        *tokens = d->tokens + (size_t)u->train[i] * (size_t)u->b->piece;
        *learn = NULL;
        return 1;
    }
    int k = fit(u, u->train + i, u->p.n_train - i), used = 0;
    for (int j = 0; j < k; j++) {
        int from = d->start[u->train[i + j]], len = d->start[u->train[i + j] + 1] - from;
        memcpy(u->pack + used, d->tokens + from, (size_t)len * sizeof(*u->pack));
        memcpy(u->pack_learn + used, d->learn + from, (size_t)len);
        used += len;
    }
    /* what is left over has no influence on what comes before it, and is not learned */
    for (; used <= u->b->piece; used++) u->pack[used] = 0, u->pack_learn[used] = 0;
    *tokens = u->pack;
    *learn = u->pack_learn;
    return k;
}

static int same_pair(const an_tune_data *d, int a, int b)
{
    int len = d->start[a + 1] - d->start[a];
    return len == d->start[b + 1] - d->start[b] &&
           memcmp(d->tokens + d->start[a], d->tokens + d->start[b], (size_t)len * sizeof(*d->tokens)) == 0;
}

/* Every pair has to fit in a step, and has to have something to learn that
 * is not its first token. */
static int pairs_ok(const an_trainer *b, const an_tune_data *d)
{
    if (!d->start || !d->learn || d->start[0] != 0 || d->start[d->n_pairs] != d->n) return 0;
    for (int i = 0; i < d->n_pairs; i++) {
        int from = d->start[i], to = d->start[i + 1], any = 0;
        if (to <= from || to - from > b->piece || to > d->n) return 0;
        for (int j = from + 1; j < to; j++) any |= d->learn[j];
        if (!any || d->learn[from]) return 0;
    }
    return 1;
}

static int count_steps(tuning *u, uint64_t state)
{
    long long steps = (long long)u->p.n_train * u->o->rounds;
    if (steps > 100000000) return -1;
    if (!u->d->n_pairs) return (int)steps;
    /* each round puts them together in another way, so go through them all */
    int *order = (int *)malloc((size_t)u->p.n_train * sizeof(int));
    if (!order) return -1;
    memcpy(order, u->train, (size_t)u->p.n_train * sizeof(int));
    steps = 0;
    for (int r = 0; r < u->o->rounds; r++) {
        shuffle(order, u->p.n_train, &state);
        for (int i = 0; i < u->p.n_train; i += fit(u, order + i, u->p.n_train - i)) steps++;
    }
    free(order);
    return (int)steps;
}

int an_tune(const an_trainer *b, void *t, const an_tune_data *d, const an_tune_opts *o, an_tune_result *r, char *err,
            size_t errlen)
{
    tuning u;
    int rc = -1;
    if (!r) return tfail(err, errlen, "missing argument");
    memset(r, 0, sizeof(*r));
    if (!b || !d || !d->tokens || !o || b->piece < 2 || o->rounds < 1 || o->rounds > 1000 || !(o->rate > 0 && o->rate <= 1))
        return tfail(err, errlen, "fine-tuning needs a text, 1 to 1000 rounds and a rate above 0 and up to 1");
    if (!d->n_pairs && d->n < an_tune_least(b)) {
        if (err && errlen)
            snprintf(err, errlen, "the text is too short to learn from and check with: %d tokens, and at least %d are needed (a token is about three quarters of a word)",
                     d->n, an_tune_least(b));
        return -1;
    }
    if (d->n_pairs && d->n_pairs < AN_TUNE_LEAST_PAIRS) {
        if (err && errlen)
            snprintf(err, errlen, "%d pairs are too few to learn from and check with: at least %d are needed", d->n_pairs, AN_TUNE_LEAST_PAIRS);
        return -1;
    }
    if (d->n_pairs && !pairs_ok(b, d)) return tfail(err, errlen, "a pair is empty, too long or has no answer");
    memset(&u, 0, sizeof(u));
    u.b = b;
    u.t = t;
    u.o = o;
    u.d = d;
    int all = d->n_pairs ? d->n_pairs : (d->n - 1) / b->piece;
    int aside = all / 10, most = d->n_pairs ? MOST_PAIR_CHECKS : MOST_CHECKS;
    aside = aside < 1 ? 1 : aside > most ? most : aside;
    u.train = (int *)malloc((size_t)all * sizeof(int));
    u.check = (int *)malloc((size_t)aside * sizeof(int));
    u.pack = (int32_t *)malloc(((size_t)b->piece + 1) * sizeof(int32_t));
    u.pack_learn = (int8_t *)malloc((size_t)b->piece + 1);
    if (!u.train || !u.check || !u.pack || !u.pack_learn) {
        tfail(err, errlen, "out of memory");
        goto done;
    }
    /* from all over, as its parts may be about different things */
    for (int k = 0; k < aside; k++) u.check[u.p.n_check++] = (int)(((long long)2 * k + 1) * all / (2 * aside));
    for (int i = 0, k = 0; i < all; i++) {
        int kept = k < aside && i == u.check[k];
        k += kept;
        /* the same pair twice: then both are kept aside, or it would be no check */
        for (int j = 0; d->n_pairs && !kept && j < aside; j++) kept = same_pair(d, i, u.check[j]);
        if (!kept) u.train[u.p.n_train++] = i;
    }
    if (u.p.n_train < 1) {
        tfail(err, errlen, "there is nothing left to train on, as all pairs are the same");
        goto done;
    }
    for (int k = 0; k < 3 && k < aside; k++) r->aside[r->n_aside++] = u.check[k];

    uint64_t state = o->seed * 2654435769u + 88172645463325252u;
    u.p.rounds = o->rounds;
    u.p.steps = count_steps(&u, state);
    if (u.p.steps < 1) {
        tfail(err, errlen, "that is too much to train on, or out of memory");
        goto done;
    }
    if (check_now(&u, err, errlen) != 0) goto done;
    r->check_before = r->check_after = u.p.check;
    r->other_before = r->other_after = u.p.other;
    tell(&u);

    double took[RECENT];
    for (int round = 1; round <= o->rounds; round++) {
        u.p.round = round;
        shuffle(u.train, u.p.n_train, &state);
        for (int i = 0; i < u.p.n_train;) {
            const int32_t *tokens;
            const int8_t *learn;
            double t0 = an_now_s();
            i += next_step(&u, i, &tokens, &learn);
            u.p.check = u.p.other = 0;
            u.p.saved = 0;
            if (b->step(t, tokens, learn, rate_at(o->rate, u.p.step, u.p.steps), &u.p.loss) != 0 || !makes_sense(u.p.loss)) {
                stopped(&u, err, errlen, "a training step failed: the library or the device gave no usable result");
                goto done;
            }
            took[u.p.step % RECENT] = an_now_s() - t0;
            r->steps = ++u.p.step;
            r->step_s = middle(took, u.p.step < RECENT ? u.p.step : RECENT);
            u.p.seconds_left = r->step_s * (u.p.steps - u.p.step);
            tell(&u);
        }
        if (check_now(&u, err, errlen) != 0) goto done;
        u.p.saved = u.p.check < r->check_after;
        if (u.p.saved) {
            if (b->save(t) != 0) {
                stopped(&u, err, errlen, "the result could not be written");
                goto done;
            }
            r->best_round = round;
            r->check_after = u.p.check;
            r->other_after = u.p.other;
        }
        tell(&u);
        if (!u.p.saved) break; /* from here on it would only learn the text by heart */
    }
    rc = 0;
done:
    free(u.train);
    free(u.check);
    free(u.pack);
    free(u.pack_learn);
    return rc;
}
