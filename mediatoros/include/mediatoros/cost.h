/* mediatoros/cost.h - measured step costs.
 *
 * The formula in plan.h needs to know only two numbers about a device, and is
 * off by up to about two times for real runtimes. This replaces it, for a
 * given model on a given device, with times measured by running that model:
 *
 *     prefill step of n tokens after c:  p0 + p1*n + p2*n*c
 *     decode step after c tokens:        d0 + d1*c
 *
 * in seconds. The shape is the formula's; the numbers are the runtime's.
 *
 * What is measured is a device working alone. How steps slow each other down
 * on a shared memory bus is still estimated, from the bytes they read.
 */
#ifndef MEDIATOROS_COST_H
#define MEDIATOROS_COST_H

#include "mediatoros/backend.h"

#ifdef __cplusplus
extern "C" {
#endif

#define AN_MAX_COSTS 32

typedef struct {
    char device[16];      /* an_device.id and .name it was measured on */
    char device_name[64];
    char backend[32];
    an_model model;
    double prefill[3];    /* p0, p1, p2 */
    double decode[2];     /* d0, d1 */
    double error;         /* typical distance of a measured step from the fit, as a fraction */
} an_cost;

typedef struct an_cost_book {
    int n;
    an_cost e[AN_MAX_COSTS];
} an_cost_book;

/* One step that was timed. n_ctx tokens were there before it. */
typedef struct {
    int decode; /* 0 = a prefill step of n_tokens, 1 = a decode step */
    int n_tokens, n_ctx;
    double seconds;
} an_cost_sample;

/* Fits prefill, decode and error to the samples, with no coefficient below
 * zero. Returns 0, or -1 if there are too few different ones of either kind. */
int an_cost_fit(const an_cost_sample *s, int n, an_cost *out);

typedef struct {
    int prefill_chunk;     /* the largest step to measure; <= 0 selects AN_PREFILL_CHUNK_DEFAULT */
    int max_ctx;           /* go up to this many tokens; <= 0 selects 512, or what the model can hold */
    double seconds;        /* stop repeating after this long; <= 0 selects 5 */
    double (*now)(void);   /* NULL = an_now_s; tests pass a clock of their own */
} an_cost_opts;

/* Runs the model with made-up tokens and fills backend, model and the fit.
 * device and device_name are the caller's to set. */
int an_cost_measure(const an_backend *b, void *model, const an_cost_opts *o, an_cost *out, char *err, size_t errlen);

/* Adds c, replacing what was there for the same device and model. */
int an_cost_book_put(an_cost_book *b, const an_cost *c);
void an_cost_book_to_json(const an_cost_book *b, an_sb *sb);
int an_cost_book_from_json(const an_json *j, an_cost_book *out, char *err, size_t errlen);
/* Makes s use the book, which has to stay where it is as long as s is used.
 * Fails if the book was measured on devices that s does not have. */
int an_system_use_costs(an_system *s, const an_cost_book *b, char *err, size_t errlen);

/* The entry for this device and model, or NULL. */
const an_cost *an_cost_find(const an_system *s, int dev, const an_model *m);
/* A model by name: a built-in one, or one the system has measured costs for. */
int an_model_find(const an_system *s, const char *name, an_model *out);

#ifdef __cplusplus
}
#endif
#endif
