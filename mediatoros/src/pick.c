/* Which token comes next, chosen with chance. See pick.h.
 *
 * The rules follow llama.cpp's llama-sampling.cpp at release b13604:
 * penalties, top_k, top_p, min_p, temp, dist. */
#include "mediatoros/pick.h"

#include <float.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    double score;
    int32_t token;
} cand;

struct an_picker {
    an_pick_opts o;
    int n_vocab, n_last, at;
    int32_t last[AN_PICK_LAST_MAX];
    uint64_t state;
    cand *c;             /* n_vocab */
    unsigned char *seen; /* n_vocab, all 0 between calls */
};

static uint64_t splitmix(uint64_t *state)
{
    uint64_t z = (*state += 0x9E3779B97F4A7C15ull);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    return z ^ (z >> 31);
}

/* a before b: the higher score, and of equal ones the lower token */
static int before(const cand *a, const cand *b) { return a->score > b->score || (a->score == b->score && a->token < b->token); }

static int by_rank(const void *a, const void *b)
{
    const cand *x = (const cand *)a, *y = (const cand *)b;
    return before(x, y) ? -1 : before(y, x) ? 1 : 0;
}

/* h[0..n) is a heap with the last in rank on top; the one at i may be too far up. */
static void sink(cand *h, int n, int i)
{
    for (;;) {
        int l = 2 * i + 1, r = l + 1, worst = i;
        if (l < n && before(&h[worst], &h[l])) worst = l;
        if (r < n && before(&h[worst], &h[r])) worst = r;
        if (worst == i) return;
        cand t = h[i];
        h[i] = h[worst];
        h[worst] = t;
        i = worst;
    }
}

an_picker *an_picker_new(const an_pick_opts *o, int n_vocab, char *err, size_t errlen)
{
    const char *bad = !o || n_vocab < 1                           ? "nothing to choose from"
                      : !(o->temp > 0 && o->temp <= 100)          ? "the temperature has to be above 0 and at most 100"
                      : o->top_k < 0                              ? "top-k has to be 0 (all) or more"
                      : !(o->top_p > 0 && o->top_p <= 1)          ? "top-p has to be above 0 and at most 1"
                      : !(o->min_p >= 0 && o->min_p <= 1)         ? "min-p has to be 0 to 1"
                      : !(o->repeat > 0 && o->repeat <= 100)      ? "the repeat rule has to be above 0 and at most 100"
                      : o->last < 0 || o->last > AN_PICK_LAST_MAX ? "the repeat rule looks at 0 to 1024 tokens"
                                                                  : NULL;
    an_picker *p = bad ? NULL : (an_picker *)calloc(1, sizeof(*p));
    if (p) {
        p->o = *o;
        p->n_vocab = n_vocab;
        p->state = o->seed;
        p->c = (cand *)malloc((size_t)n_vocab * sizeof(cand));
        p->seen = (unsigned char *)calloc((size_t)n_vocab, 1);
        if (!p->c || !p->seen) {
            an_picker_free(p);
            p = NULL;
        }
    }
    if (!p && err && errlen) snprintf(err, errlen, "%s", bad ? bad : "out of memory");
    return p;
}

void an_picker_free(an_picker *p)
{
    if (!p) return;
    free(p->c);
    free(p->seen);
    free(p);
}

int an_picker_next(an_picker *p, const float *scores)
{
    cand *c = p ? p->c : NULL;
    int n = 0, k = p ? p->o.top_k : 0;
    if (!p || !scores) return -1;
    if (k < 1 || k > p->n_vocab) k = p->n_vocab;

    for (int i = 0; i < p->n_last; i++) p->seen[p->last[i]] = 1;
    for (int i = 0; i < p->n_vocab; i++) {
        double s = (double)scores[i];
        cand one;
        if (s != s || s < -DBL_MAX) continue;
        if (s > FLT_MAX) s = FLT_MAX;
        if (p->seen[i]) s = s <= 0 ? s * p->o.repeat : s / p->o.repeat;
        one.score = s;
        one.token = i;
        if (n < k) { /* the k first in rank, as a heap with the last of them on top */
            c[n++] = one;
            if (n == k)
                for (int j = n / 2 - 1; j >= 0; j--) sink(c, n, j);
        } else if (before(&one, &c[0])) {
            c[0] = one;
            sink(c, n, 0);
        }
    }
    for (int i = 0; i < p->n_last; i++) p->seen[p->last[i]] = 0;
    if (n < 1) return -1;
    qsort(c, (size_t)n, sizeof(cand), by_rank);

    if (p->o.top_p < 1) { /* the most likely, until they make up the share */
        double total = 0, sum = 0;
        int keep = n;
        for (int i = 0; i < n; i++) total += exp(c[i].score - c[0].score);
        for (int i = 0; i < n; i++) {
            sum += exp(c[i].score - c[0].score) / total;
            if (sum >= p->o.top_p) {
                keep = i + 1;
                break;
            }
        }
        n = keep;
    }
    if (p->o.min_p > 0) { /* those at least this share as likely as the first */
        double least = c[0].score + log(p->o.min_p);
        int keep = 1;
        while (keep < n && c[keep].score >= least) keep++;
        n = keep;
    }

    double total = 0, sum = 0, u = (double)(splitmix(&p->state) >> 11) * (1.0 / 9007199254740992.0);
    int at = n - 1;
    for (int i = 0; i < n; i++) total += exp((c[i].score - c[0].score) / p->o.temp);
    for (int i = 0; i < n; i++) {
        sum += exp((c[i].score - c[0].score) / p->o.temp);
        if (u * total < sum) {
            at = i;
            break;
        }
    }
    int token = c[at].token;
    if (p->o.last > 0) {
        if (p->n_last < p->o.last) p->last[p->n_last++] = token;
        else p->last[p->at] = token, p->at = (p->at + 1) % p->o.last;
    }
    return token;
}
