/* mediatoros/tune.h - fine-tuning: teaches a model from a text, or from pairs of
 * questions and answers, and finds out whether that worked.
 *
 * Part of it is kept aside and never trained on. How well the model
 * predicts it, before and after, says whether it learned something about the
 * subject or only the words it was shown. A second text, about nothing in
 * particular, shows what it lost in exchange.
 *
 * "Loss" is how surprised the model is by the next token, on average, in
 * natural logarithms: lower is better, and a model that knows nothing has
 * the logarithm of its vocabulary, about 12. */
#ifndef MEDIATOROS_TUNE_H
#define MEDIATOROS_TUNE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* What does the work. Each returns 0, or -1 if it failed. */
typedef struct {
    int piece; /* tokens in one training step */
    /* learn[i] is 1 if the model is to get token i right, given those before
     * it; NULL = all but the first. The loss is the average over these. */
    /* Changes nothing. n is at least 2. */
    int (*loss)(void *t, const int32_t *tokens, const int8_t *learn, int n, double *out);
    /* One step on tokens[0..piece]. The loss is the one from before the step. */
    int (*step)(void *t, const int32_t *tokens, const int8_t *learn, double rate, double *loss);
    int (*save)(void *t); /* keeps the model as it is now, in place of what was kept before */
    const char *(*why)(void *t); /* after a failure: more about it, or "". May be NULL */
} an_trainer;

/* A text, or pairs of questions and answers one after the other. */
typedef struct {
    const int32_t *tokens;
    int n;
    int n_pairs;         /* 0 = a text; the rest is for pairs */
    const int *start;    /* pair i is tokens[start[i]] up to, without, start[i + 1] */
    const int8_t *learn; /* for each token: 1 if it is part of an answer */
} an_tune_data;

typedef struct {
    int n_train, n_check; /* pieces or pairs trained on, and kept aside */
    int round, rounds;    /* from 1; round 0 is the check before anything */
    int step, steps;      /* of all rounds */
    double loss;          /* of the last step */
    double check, other;  /* set when a check is done, else 0 */
    int saved;            /* this check was the best so far, and the model was kept */
    double seconds_left;  /* a guess from the steps so far; 0 = none yet */
} an_tune_progress;

typedef struct {
    int rounds;    /* times over the whole text, at most */
    double rate;   /* how far each step goes. Falls to a tenth of this at the end */
    uint64_t seed; /* of the order the pieces are taken in */
    const int32_t *other; /* the second text, or NULL */
    int n_other;
    void (*progress)(void *user, const an_tune_progress *p); /* after every step and every check, or NULL */
    void *user;
} an_tune_opts;

typedef struct {
    double check_before, check_after; /* after = of the model that was kept */
    double other_before, other_after;
    int best_round; /* the round it was kept after; 0 = none was better than the model was, and nothing was kept */
    int steps;
    int aside[3], n_aside; /* some of the pieces or pairs that were kept aside */
    double step_s; /* seconds a step usually took: some take longer because the work was frozen meanwhile (src/giveway.h) */
} an_tune_result;

/* The fewest tokens of text, and pairs, it makes sense to train on. */
int an_tune_least(const an_trainer *b);
#define AN_TUNE_LEAST_PAIRS 10

/* Trains round by round, checks after each, keeps the best and stops when a
 * round made nothing better. Returns 0, or -1 with a message; r says even
 * then what has been kept. */
int an_tune(const an_trainer *b, void *t, const an_tune_data *d, const an_tune_opts *o, an_tune_result *r, char *err,
            size_t errlen);

#ifdef __cplusplus
}
#endif
#endif
