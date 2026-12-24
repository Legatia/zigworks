/* Which token comes next, chosen with chance.
 *
 * Taking the most likely token every time is right for an answer and wrong
 * for speech: a speech model that is a language model (OuteTTS) then writes
 * the same sound over and over. Its makers say how it has to be chosen
 * instead, in the terms of llama.cpp's samplers. The rules here are those,
 * each as that library applies it and in the library's order, so that
 * settings written for it mean the same here:
 *
 *   repeat   a token among the last `last` chosen has its score divided by
 *            this (multiplied, if the score is not above 0);
 *   top_k    only the k highest scores stay;
 *   top_p    of those, only the most likely, until they make up this share;
 *   min_p    of those, only the ones at least this share as likely as the
 *            most likely;
 *   temp     the scores that are left are divided by this, and one token is
 *            drawn with the chances that come of it.
 *
 * The draws are this program's own, from the seed: the same seed and scores
 * give the same tokens on every computer, but not the tokens llama.cpp
 * would draw. Only tokens chosen here count for the repeat rule, not the
 * text the model was given. */
#ifndef MEDIATOROS_PICK_H
#define MEDIATOROS_PICK_H

#include <stddef.h>
#include <stdint.h>

enum { AN_PICK_LAST_MAX = 1024 };

typedef struct {
    double repeat; /* above 0, up to 100; 1: no such rule */
    int last;      /* 0 to AN_PICK_LAST_MAX */
    int top_k;     /* 0: all */
    double top_p;  /* above 0, up to 1; 1: all */
    double min_p;  /* 0 to 1; 0: all */
    double temp;   /* above 0, up to 100 */
    uint64_t seed;
} an_pick_opts;

typedef struct an_picker an_picker;

/* NULL and a message if a setting is out of its range. */
an_picker *an_picker_new(const an_pick_opts *o, int n_vocab, char *err, size_t errlen);
void an_picker_free(an_picker *p);

/* One token out of n_vocab scores, remembered for the repeat rule. A score
 * that is not a number, or minus infinity, is a token that cannot come.
 * -1 if none can. Of equal scores the lower token is the more likely. */
int an_picker_next(an_picker *p, const float *scores);

#endif
