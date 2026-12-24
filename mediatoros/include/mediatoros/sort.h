/* mediatoros/sort.h - sorting pictures, or anything else that another model
 * has turned into a row of numbers: learns from rows whose kind is known to
 * tell the kind of a row it has not seen.
 *
 * The model that looks at the pictures is left as it is. What is trained is
 * one small layer on top of its numbers, which takes seconds where training
 * a model takes hours, and needs a handful of pictures of each kind.
 *
 * Part of the rows is kept aside and never learned from: how many of those it
 * gets right says how good it is, held against always saying the kind there
 * is most of. */
#ifndef MEDIATOROS_SORT_H
#define MEDIATOROS_SORT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define AN_SORT_MOST 100    /* kinds */
#define AN_SORT_LEAST 5     /* rows of each kind: four to learn from and one to check with */
#define AN_SORT_NAME 100    /* bytes of a kind's name, with the 0 */
#define AN_SORT_WIDEST 65536 /* numbers in a row */

typedef struct an_sorter an_sorter;

typedef struct {
    int rounds;            /* times over all rows, at most; 0 = 400 */
    double pull;           /* how hard every weight is pulled toward nothing, so that few rows are not learned by heart; 0 = 0.001, below 0 = not at all */
    uint64_t seed;         /* of which rows are kept aside */
    const char *rows_from; /* what made the rows; kept with the layer, so that it is not asked about rows of another make. NULL = "" */
} an_sort_opts;

typedef struct {
    int n_train, n_check;
    int rounds, best_round;         /* gone through, and the one that is kept */
    double loss_guess, loss;        /* on the rows kept aside: knowing only how common each kind is, and with the layer. Lower is better */
    int right, guess_right;         /* of n_check: what the layer gets right, and always saying the kind there is most of */
    int checked[AN_SORT_MOST];      /* of each kind: rows kept aside, */
    int right_of[AN_SORT_MOST];     /* and how many of them it got right */
} an_sort_result;

/* rows[i * width .. ) is row i and kind[i], from 0 to kinds - 1, what it is;
 * names[k] is what kind k is called. Returns the layer, to be freed with
 * an_sort_free, or NULL with a message in err. It refuses a number that is
 * not one, and a kind with fewer than AN_SORT_LEAST rows. */
an_sorter *an_sort_train(const float *rows, int n, int width, const int *kind, const char *const *names, int kinds, const an_sort_opts *o,
                         an_sort_result *r, char *err, size_t errlen);
void an_sort_free(an_sorter *s);

int an_sort_kinds(const an_sorter *s);
int an_sort_width(const an_sorter *s);
const char *an_sort_name(const an_sorter *s, int kind); /* "" for a kind there is not */
const char *an_sort_rows_from(const an_sorter *s);

/* The kind of a row of an_sort_width() numbers, and in sure[], if it is not
 * NULL, how sure it is of each kind: an_sort_kinds() shares of 1. Returns -1
 * for a row with a number in it that is not one. */
int an_sort_tell(const an_sorter *s, const float *row, double *sure);

/* Keeps the layer in a file, in place of one that was there; and reads one,
 * believing nothing in it unchecked. Return 0 and the layer, or -1 and NULL
 * with a message in err. */
int an_sort_save(const an_sorter *s, const char *path, char *err, size_t errlen);
an_sorter *an_sort_load(const char *path, char *err, size_t errlen);

/* For tests. How surprised the layer is by the kinds of these rows, on
 * average; its numbers in one row, kinds times width + 1 of them; and for
 * the same row how much that surprise, plus pull times half the sum of the
 * squares of its weights, grows when each of them does. The rows here are
 * taken as they are, not evened out as those given to train and tell. */
double an_sort_loss(const an_sorter *s, const float *rows, int n, const int *kind);
double *an_sort_numbers(an_sorter *s, size_t *n);
int an_sort_slope(const an_sorter *s, const float *rows, int n, const int *kind, double pull, double *slope);
an_sorter *an_sort_blank(int width, int kinds); /* all weights 0, rows taken as they are */

#ifdef __cplusplus
}
#endif

#endif
