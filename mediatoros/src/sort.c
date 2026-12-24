/* Sorting rows of numbers by kind: one layer that gives every kind a score,
 * trained on rows whose kind is known. See mediatoros/sort.h.
 *
 * The score of a kind is a weight for every number of the row, times those
 * numbers, plus one number more. The layer is as surprised by a row's kind as
 * the share it gave that kind is small; training moves the weights against
 * the slope of that surprise over all rows at once. That has one lowest
 * point and no others, so it needs no luck and no rate to choose: the step is
 * the largest that cannot overshoot, worked out from the rows. */
#include "mediatoros/sort.h"

#include "files.h"
#include "gguf.h"
#include "mediatoros/json.h"

#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define KIND_NOTE "mediatoros.sorter.kind.%d"
enum { PATIENCE = 30 }; /* rounds that may pass without the rows kept aside being told better */

struct an_sorter {
    int width, kinds;
    double *w;           /* [kinds][width + 1]: a kind's weights, then what is added */
    float *mean, *scale; /* [width]: a row is evened out to (x - mean) * scale before the weights see it */
    char names[AN_SORT_MOST][AN_SORT_NAME];
    char rows_from[200];
};

static void *sfail(char *err, size_t errlen, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    if (err && errlen) vsnprintf(err, errlen, fmt, ap);
    va_end(ap);
    return NULL;
}

void an_sort_free(an_sorter *s)
{
    if (!s) return;
    free(s->w), free(s->mean), free(s->scale);
    free(s);
}

an_sorter *an_sort_blank(int width, int kinds)
{
    if (width < 1 || width > AN_SORT_WIDEST || kinds < 2 || kinds > AN_SORT_MOST) return NULL;
    an_sorter *s = (an_sorter *)calloc(1, sizeof(*s));
    if (!s) return NULL;
    s->width = width, s->kinds = kinds;
    s->w = (double *)calloc((size_t)kinds * ((size_t)width + 1), sizeof(double));
    s->mean = (float *)calloc((size_t)width, sizeof(float));
    s->scale = (float *)malloc((size_t)width * sizeof(float));
    if (!s->w || !s->mean || !s->scale) {
        an_sort_free(s);
        return NULL;
    }
    for (int c = 0; c < width; c++) s->scale[c] = 1.0f;
    return s;
}

int an_sort_kinds(const an_sorter *s) { return s->kinds; }
int an_sort_width(const an_sorter *s) { return s->width; }
const char *an_sort_name(const an_sorter *s, int kind) { return kind >= 0 && kind < s->kinds ? s->names[kind] : ""; }
const char *an_sort_rows_from(const an_sorter *s) { return s->rows_from; }

double *an_sort_numbers(an_sorter *s, size_t *n)
{
    *n = (size_t)s->kinds * ((size_t)s->width + 1);
    return s->w;
}

/* Turns scores into shares of 1, and returns how surprising `kind` is. */
static double shares(double *z, int kinds, int kind)
{
    double top = z[0], sum = 0;
    for (int k = 1; k < kinds; k++)
        if (z[k] > top) top = z[k];
    double at = z[kind];
    for (int k = 0; k < kinds; k++) z[k] = exp(z[k] - top), sum += z[k];
    for (int k = 0; k < kinds; k++) z[k] /= sum;
    return log(sum) + top - at;
}

/* The scores of a row that is evened out already. */
static void scores(const an_sorter *s, const double *w, const float *x, double *z)
{
    size_t per = (size_t)s->width + 1;
    for (int k = 0; k < s->kinds; k++) {
        const double *wk = w + (size_t)k * per;
        double sum = wk[s->width];
        for (int c = 0; c < s->width; c++) sum += wk[c] * x[c];
        z[k] = sum;
    }
}

/* The surprise at these rows on average. With slope, what each of the numbers
 * w adds to it is added there; with right, how many rows it would get right. */
static double surprise(const an_sorter *s, const double *w, const float *rows, int n, const int *kind, double *slope, int *right)
{
    double z[AN_SORT_MOST], total = 0;
    size_t per = (size_t)s->width + 1;
    if (right) *right = 0;
    for (int i = 0; i < n; i++) {
        const float *x = rows + (size_t)i * s->width;
        int best = 0;
        scores(s, w, x, z);
        for (int k = 1; k < s->kinds; k++)
            if (z[k] > z[best]) best = k;
        if (right) *right += best == kind[i];
        total += shares(z, s->kinds, kind[i]);
        if (!slope) continue;
        for (int k = 0; k < s->kinds; k++) {
            double g = (z[k] - (k == kind[i])) / n, *to = slope + (size_t)k * per;
            for (int c = 0; c < s->width; c++) to[c] += g * x[c];
            to[s->width] += g;
        }
    }
    return total / n;
}

double an_sort_loss(const an_sorter *s, const float *rows, int n, const int *kind) { return surprise(s, s->w, rows, n, kind, NULL, NULL); }

int an_sort_slope(const an_sorter *s, const float *rows, int n, const int *kind, double pull, double *slope)
{
    size_t per = (size_t)s->width + 1;
    memset(slope, 0, (size_t)s->kinds * per * sizeof(double));
    surprise(s, s->w, rows, n, kind, slope, NULL);
    for (int k = 0; k < s->kinds; k++)
        for (int c = 0; c < s->width; c++) slope[(size_t)k * per + c] += pull * s->w[(size_t)k * per + c];
    return 0;
}

int an_sort_tell(const an_sorter *s, const float *row, double *sure)
{
    double z[AN_SORT_MOST];
    size_t per = (size_t)s->width + 1;
    int best = 0;
    for (int c = 0; c < s->width; c++)
        if (!isfinite(row[c])) return -1;
    for (int k = 0; k < s->kinds; k++) {
        const double *wk = s->w + (size_t)k * per;
        double sum = wk[s->width];
        for (int c = 0; c < s->width; c++) sum += wk[c] * (((double)row[c] - s->mean[c]) * s->scale[c]);
        z[k] = sum;
    }
    for (int k = 1; k < s->kinds; k++)
        if (z[k] > z[best]) best = k;
    shares(z, s->kinds, best);
    for (int k = 0; sure && k < s->kinds; k++) sure[k] = z[k];
    return best;
}

/* A name that can be shown and kept: some text in UTF-8 without anything that
 * moves the cursor. */
static int name_ok(const char *name)
{
    size_t len = name ? strlen(name) : 0;
    if (len == 0 || len >= AN_SORT_NAME || an_utf8_valid_len(name, len) != len) return 0;
    for (size_t i = 0; i < len; i++)
        if ((unsigned char)name[i] < 0x20 || name[i] == 0x7f) return 0;
    return 1;
}

static uint64_t next(uint64_t *seed)
{
    *seed ^= *seed << 13, *seed ^= *seed >> 7, *seed ^= *seed << 17;
    return *seed;
}

an_sorter *an_sort_train(const float *rows, int n, int width, const int *kind, const char *const *names, int kinds, const an_sort_opts *o,
                         an_sort_result *r, char *err, size_t errlen)
{
    int count[AN_SORT_MOST] = {0}, aside[AN_SORT_MOST], seen[AN_SORT_MOST] = {0}, most = 0;
    if (r) memset(r, 0, sizeof(*r));
    if (!rows || !kind || !names || !o || !r) return sfail(err, errlen, "nothing to learn from was given");
    if (kinds < 2 || kinds > AN_SORT_MOST) return sfail(err, errlen, "%d kinds, where 2 to %d can be told apart", kinds, AN_SORT_MOST);
    if (width < 1 || width > AN_SORT_WIDEST) return sfail(err, errlen, "rows of %d numbers, where 1 to %d can be taken", width, AN_SORT_WIDEST);
    if (n < 1 || o->rounds < 0 || o->rounds > 100000) return sfail(err, errlen, "no rows, or rounds that are not 0 to 100000");
    if (o->rows_from && strlen(o->rows_from) >= sizeof(((an_sorter *)0)->rows_from)) return sfail(err, errlen, "what made the rows has too long a name");
    for (int k = 0; k < kinds; k++) {
        if (!name_ok(names[k])) return sfail(err, errlen, "kind %d has no name that can be kept: 1 to %d bytes of plain text", k + 1, AN_SORT_NAME - 1);
        for (int j = 0; j < k; j++)
            if (strcmp(names[j], names[k]) == 0) return sfail(err, errlen, "two kinds are called \"%s\"", names[k]);
    }
    for (int i = 0; i < n; i++) {
        if (kind[i] < 0 || kind[i] >= kinds) return sfail(err, errlen, "row %d is of kind %d, and there are %d kinds", i + 1, kind[i], kinds);
        count[kind[i]]++;
        for (int c = 0; c < width; c++)
            if (!isfinite(rows[(size_t)i * width + c])) return sfail(err, errlen, "row %d has something in it that is not a number", i + 1);
    }
    for (int k = 0; k < kinds; k++)
        if (count[k] < AN_SORT_LEAST)
            return sfail(err, errlen, "%d of the kind \"%s\" are too few to learn from and check with: at least %d are needed", count[k], names[k],
                         AN_SORT_LEAST);

    /* a fifth of every kind is kept aside, by chance */
    int n_check = 0, n_train, rounds = o->rounds ? o->rounds : 400;
    double pull = o->pull < 0 ? 0 : o->pull > 0 ? o->pull : 0.001;
    uint64_t seed = o->seed * 0x9E3779B97F4A7C15ull + 0x2545F4914F6CDD1Dull;
    for (int k = 0; k < kinds; k++) aside[k] = count[k] / 5 > 0 ? count[k] / 5 : 1, n_check += aside[k];
    n_train = n - n_check;
    an_sorter *s = an_sort_blank(width, kinds);
    size_t per = (size_t)width + 1, all = (size_t)kinds * per;
    int *order = (int *)malloc((size_t)n * sizeof(int)), *kt = (int *)malloc((size_t)n * sizeof(int));
    float *even = (float *)malloc((size_t)n * (size_t)width * sizeof(float)); /* the rows to learn from, then those kept aside */
    double *work = (double *)calloc(all * 4 + (size_t)width * 2, sizeof(double));
    if (!s || !order || !kt || !even || !work) {
        an_sort_free(s), free(order), free(kt), free(even), free(work);
        return sfail(err, errlen, "not enough memory for %d rows of %d numbers", n, width);
    }
    double *best = work, *ahead = work + all, *before = work + all * 2, *slope = work + all * 3, *sum = work + all * 4, *sq = sum + width;
    for (int i = 0; i < n; i++) order[i] = i;
    for (int i = n - 1; i > 0; i--) {
        int j = (int)(next(&seed) % (uint64_t)(i + 1)), t = order[i];
        order[i] = order[j], order[j] = t;
    }
    /* in that order the first of each kind go aside: they are put at the end */
    int at_train = 0, at_check = n_train;
    for (int i = 0; i < n; i++) {
        int k = kind[order[i]], to = seen[k]++ < aside[k] ? at_check++ : at_train++;
        kt[to] = k;
        memcpy(even + (size_t)to * width, rows + (size_t)order[i] * width, (size_t)width * sizeof(float));
    }
    /* evened out by what the rows to learn from are like: each number around 0 and about 1 wide. One that is
     * the same in all of them tells nothing, and is left out */
    for (int i = 0; i < n_train; i++)
        for (int c = 0; c < width; c++) sum[c] += even[(size_t)i * width + c];
    for (int c = 0; c < width; c++) sum[c] /= n_train;
    for (int i = 0; i < n_train; i++)
        for (int c = 0; c < width; c++) {
            double d = even[(size_t)i * width + c] - sum[c];
            sq[c] += d * d;
        }
    double longest = 0;
    for (int c = 0; c < width; c++) {
        double wide = sqrt(sq[c] / n_train);
        s->mean[c] = (float)sum[c];
        s->scale[c] = wide > 1e-12 * (fabs(sum[c]) + 1e-12) && isfinite(1.0 / wide) ? (float)(1.0 / wide) : 0.0f;
        if (!isfinite(s->scale[c])) s->scale[c] = 0.0f;
    }
    for (int i = 0; i < n; i++) {
        double len = 0;
        for (int c = 0; c < width; c++) {
            float *x = &even[(size_t)i * width + c];
            *x = (float)(((double)*x - s->mean[c]) * s->scale[c]);
            len += (double)*x * *x;
        }
        if (i < n_train) longest += len / n_train;
    }
    for (int k = 0; k < kinds; k++) an_strlcpy(s->names[k], names[k], AN_SORT_NAME);
    an_strlcpy(s->rows_from, o->rows_from ? o->rows_from : "", sizeof(s->rows_from));

    /* before anything is learned: only how common each kind is */
    for (int k = 0; k < kinds; k++) {
        s->w[(size_t)k * per + width] = log((double)(count[k] - aside[k]) / n_train);
        if (count[k] - aside[k] > count[most] - aside[most]) most = k;
    }
    const float *check = even + (size_t)n_train * width;
    const int *check_kind = kt + n_train;
    double best_loss = surprise(s, s->w, check, n_check, check_kind, NULL, NULL);
    r->loss_guess = best_loss;
    for (int i = 0; i < n_check; i++) r->guess_right += check_kind[i] == most;
    memcpy(best, s->w, all * sizeof(double));
    memcpy(before, s->w, all * sizeof(double));

    /* The surprise bends at most half as much as the rows are long, squared, on average: a step of one over that
     * cannot go past the lowest point. Each round looks a little ahead of where the last one moved to, which
     * gets there in far fewer rounds than going straight down. */
    double step = 1.0 / (0.5 * longest + pull + 1e-12);
    int since = 0;
    for (int round = 1; round <= rounds && since < PATIENCE; round++) {
        double push = (double)(round - 1) / (round + 2);
        for (size_t i = 0; i < all; i++) ahead[i] = s->w[i] + push * (s->w[i] - before[i]);
        memset(slope, 0, all * sizeof(double));
        surprise(s, ahead, even, n_train, kt, slope, NULL);
        for (int k = 0; k < kinds; k++)
            for (int c = 0; c < width; c++) slope[(size_t)k * per + c] += pull * ahead[(size_t)k * per + c];
        memcpy(before, s->w, all * sizeof(double));
        for (size_t i = 0; i < all; i++) s->w[i] = ahead[i] - step * slope[i];
        double now = surprise(s, s->w, check, n_check, check_kind, NULL, NULL);
        r->rounds = round;
        since++;
        if (now < best_loss - 1e-9) {
            best_loss = now, r->best_round = round, since = 0;
            memcpy(best, s->w, all * sizeof(double));
        }
    }
    /* what is kept is what a file holds: four bytes a number */
    for (size_t i = 0; i < all; i++) s->w[i] = (double)(float)best[i];
    r->n_train = n_train, r->n_check = n_check;
    r->loss = surprise(s, s->w, check, n_check, check_kind, NULL, &r->right);
    for (int i = 0; i < n_check; i++) {
        double z[AN_SORT_MOST];
        int said = 0;
        scores(s, s->w, check + (size_t)i * width, z);
        for (int k = 1; k < kinds; k++)
            if (z[k] > z[said]) said = k;
        r->checked[check_kind[i]]++;
        r->right_of[check_kind[i]] += said == check_kind[i];
    }
    free(order), free(kt), free(even), free(work);
    return s;
}

/* ---------- the file ---------------------------------------------------- */

#define SORTER_TYPE "mediatoros.sorter"

int an_sort_save(const an_sorter *s, const char *path, char *err, size_t errlen)
{
    enum { FIXED = 6 };
    char part[1100], keys[AN_SORT_MOST][48];
    an_gguf_note notes[FIXED + AN_SORT_MOST] = {
        {"general.architecture", "mediatoros-sorter", 0, 0},   {"general.type", SORTER_TYPE, 0, 0},
        {"mediatoros.sorter.version", NULL, 1, 1},             {"mediatoros.sorter.kinds", NULL, s->kinds, 1},
        {"mediatoros.sorter.width", NULL, s->width, 1},        {"mediatoros.sorter.rows_from", s->rows_from, 0, 0},
    };
    size_t per = (size_t)s->width + 1;
    float *weight = (float *)malloc((size_t)s->kinds * per * sizeof(float));
    if (!weight || snprintf(part, sizeof(part), "%s.part", path) >= (int)sizeof(part)) {
        free(weight);
        sfail(err, errlen, "cannot write %s", path);
        return -1;
    }
    float *bias = weight + (size_t)s->kinds * s->width;
    for (int k = 0; k < s->kinds; k++) {
        for (int c = 0; c < s->width; c++) weight[(size_t)k * s->width + c] = (float)s->w[(size_t)k * per + c];
        bias[k] = (float)s->w[(size_t)k * per + s->width];
        snprintf(keys[k], sizeof(keys[k]), KIND_NOTE, k);
        notes[FIXED + k].key = keys[k], notes[FIXED + k].text = s->names[k], notes[FIXED + k].number = 0, notes[FIXED + k].whole = 0;
    }
    const an_gguf_out t[4] = {
        {"sorter.weight", {(uint64_t)s->width, (uint64_t)s->kinds}, weight},
        {"sorter.bias", {(uint64_t)s->kinds, 1}, bias},
        {"sorter.mean", {(uint64_t)s->width, 1}, s->mean},
        {"sorter.scale", {(uint64_t)s->width, 1}, s->scale},
    };
    int bad = an_gguf_write(part, notes, FIXED + s->kinds, t, 4, err, errlen);
    free(weight);
    if (!bad && an_replace(part, path) != 0) bad = -1, sfail(err, errlen, "cannot put %s in its place", path);
    if (bad) an_remove(part);
    return bad ? -1 : 0;
}

/* The numbers of a matrix that must be there with just these sizes, as plain floats. */
static const unsigned char *plain(const an_gguf *g, const char *name, uint64_t d0, uint64_t d1)
{
    const an_gguf_tensor *t = an_gguf_find(g, name);
    if (!t || t->type != AN_GGUF_F32 || !t->data || t->n_dims < 1 || t->n_dims > 2 || t->dim[0] != d0 || (t->n_dims == 2 ? t->dim[1] : 1) != d1 ||
        t->bytes != d0 * d1 * 4)
        return NULL;
    return t->data;
}

static int whole(const an_gguf *g, const char *key, int low, int high, int *out)
{
    double v;
    if (an_gguf_number(g, key, &v) != 0 || !(v >= low && v <= high) || v != floor(v)) return -1;
    *out = (int)v;
    return 0;
}

an_sorter *an_sort_load(const char *path, char *err, size_t errlen)
{
    char type[64] = "", key[48];
    int version = 0, kinds = 0, width = 0, bad = 0;
    an_gguf *g = an_gguf_open(path, err, errlen);
    an_sorter *s = NULL;
    if (!g) return NULL;
    if (an_gguf_text(g, "general.type", type, sizeof(type)) != 0 || strcmp(type, SORTER_TYPE) != 0) {
        sfail(err, errlen, "%s is not a layer that sorts: this program did not write it", path);
        goto out;
    }
    if (whole(g, "mediatoros.sorter.version", 1, 1000000, &version) != 0 || version != 1) {
        sfail(err, errlen, "%s was written by a newer version of this program", path);
        goto out;
    }
    if (whole(g, "mediatoros.sorter.kinds", 2, AN_SORT_MOST, &kinds) != 0 || whole(g, "mediatoros.sorter.width", 1, AN_SORT_WIDEST, &width) != 0 ||
        (s = an_sort_blank(width, kinds)) == NULL) {
        sfail(err, errlen, "%s is damaged: its sizes are not ones a layer can have", path);
        goto out;
    }
    const unsigned char *weight = plain(g, "sorter.weight", (uint64_t)width, (uint64_t)kinds), *bias = plain(g, "sorter.bias", (uint64_t)kinds, 1);
    const unsigned char *mean = plain(g, "sorter.mean", (uint64_t)width, 1), *scale = plain(g, "sorter.scale", (uint64_t)width, 1);
    if (!weight || !bias || !mean || !scale || an_gguf_text(g, "mediatoros.sorter.rows_from", s->rows_from, sizeof(s->rows_from)) != 0) bad = 1;
    for (int k = 0; !bad && k < kinds; k++) {
        size_t per = (size_t)width + 1;
        float v;
        snprintf(key, sizeof(key), KIND_NOTE, k);
        if (an_gguf_text(g, key, s->names[k], AN_SORT_NAME) != 0 || !name_ok(s->names[k])) bad = 1;
        for (int j = 0; !bad && j < k; j++) bad = strcmp(s->names[j], s->names[k]) == 0;
        for (int c = 0; !bad && c < width; c++) {
            memcpy(&v, weight + ((size_t)k * width + c) * 4, 4);
            s->w[(size_t)k * per + c] = v;
            bad = !isfinite(v);
        }
        memcpy(&v, bias + (size_t)k * 4, 4);
        s->w[(size_t)k * per + width] = v;
        if (!isfinite(v)) bad = 1;
    }
    for (int c = 0; !bad && c < width; c++) {
        memcpy(&s->mean[c], mean + (size_t)c * 4, 4);
        memcpy(&s->scale[c], scale + (size_t)c * 4, 4);
        bad = !isfinite(s->mean[c]) || !isfinite(s->scale[c]) || s->scale[c] < 0;
    }
    if (bad) {
        sfail(err, errlen, "%s is damaged: part of the layer is missing or is not numbers", path);
        an_sort_free(s);
        s = NULL;
    }
out:
    an_gguf_close(g);
    return s;
}
