/* mediatoros/plan.h - model descriptors, cost model and placement.
 *
 * Cost model: a roofline. A step needs some arithmetic (flops) and has to
 * pull some bytes of weights through memory. The step takes as long as the
 * slower of the two on the chosen device:
 *
 *     seconds = max(flops / compute, bytes / bandwidth)
 *
 * Decoding one token touches every weight once, so on most devices it is
 * limited by bandwidth. Prefill batches many tokens over one pass through
 * the weights, so it is limited by compute. That asymmetry is why it can
 * pay to run the two stages on different devices.
 *
 * The model is a first-order lower bound: it ignores launch overheads, cache
 * effects and precision-specific speedups. Where a system has measured times
 * for a model on a device (cost.h, `mediatoros measure`), those are used instead.
 */
#ifndef MEDIATOROS_PLAN_H
#define MEDIATOROS_PLAN_H

#include "mediatoros/caps.h"

#ifdef __cplusplus
extern "C" {
#endif

#define AN_PREFILL_CHUNK_DEFAULT 64
#define AN_MAX_TOKENS 1000000

typedef struct {
    char name[48];
    double params;     /* weights multiplied per generated token */
    int bits;          /* bits per weight: 4, 8, 16 or 32 */
    int n_layers;
    int d_model;
    int kv_bits;       /* bits per cached key/value element */
    int static_shapes; /* 1 if a fixed-shape export exists (needed by devices without dynamic shapes) */
    uint64_t session_bytes; /* what a session takes on top of its cache, however short; 0 if not known */
} an_model;

int an_model_validate(const an_model *m, char *err, size_t errlen);
uint64_t an_model_weight_bytes(const an_model *m);
uint64_t an_model_kv_bytes(const an_model *m, int tokens);
uint64_t an_model_session_bytes(const an_model *m, int tokens); /* the cache and what comes on top */
uint32_t an_model_precision(const an_model *m);
void an_model_to_json(const an_model *m, an_sb *sb);
int an_model_from_json(const an_json *j, an_model *out, char *err, size_t errlen);

int an_model_builtin_count(void);
const char *an_model_builtin_name(int i);
int an_model_builtin(const char *name, an_model *out);

/* One schedulable unit of work. */
typedef struct {
    double flops;
    double bytes; /* weight bytes that must cross the memory bus */
    double alone_s; /* measured time with nothing else running; 0 = use the formula */
} an_work;

an_work an_work_prefill(const an_model *m, int n_tokens, int ctx_before);
an_work an_work_decode(const an_model *m, int ctx);
/* The same steps as device dev of s would run them, with measured times if
 * there are any (cost.c). */
an_work an_step_prefill(const an_system *s, int dev, const an_model *m, int n_tokens, int ctx_before);
an_work an_step_decode(const an_system *s, int dev, const an_model *m, int ctx);
/* Time for w on device d when d is granted bw_gbs of bandwidth. */
double an_work_seconds(an_work w, const an_device *d, double bw_gbs);
/* Bandwidth w would draw on d if nothing else were using the memory bus. */
double an_work_bw_demand_gbs(an_work w, const an_device *d);
double an_cost_load_s(const an_model *m, const an_system *s);

/* Why a device can or cannot run a model. */
typedef enum { AN_FIT_OK = 0, AN_FIT_PRECISION, AN_FIT_SHAPES, AN_FIT_MEMORY } an_fit;
const char *an_fit_name(an_fit f);
an_fit an_device_fits(const an_system *s, int dev, const an_model *m, int total_tokens);

typedef enum { AN_OBJ_LATENCY = 0, AN_OBJ_ENERGY = 1 } an_objective;

typedef struct {
    int allow_split;   /* prefill and decode may use different devices of one domain */
    an_objective objective;
    int prefill_chunk; /* tokens per prefill step; <= 0 selects the default */
} an_plan_opts;

/* A placement and its cost on an otherwise idle system. */
typedef struct {
    int prefill_dev, decode_dev;
    double load_s;       /* cold start: reading the weights from storage */
    double prefill_s;    /* time to first token once the model is resident */
    double decode_s;     /* time for the remaining n_out - 1 tokens */
    double total_s;      /* prefill_s + decode_s */
    double decode_tok_s; /* tokens per second while decoding */
    double energy_j;     /* 0 when the devices do not report power */
    uint64_t mem_bytes;  /* weights + KV cache */
    int measured;        /* 1 if both devices have measured times for this model */
} an_placement;

/* Evaluates one specific placement. Returns 0, or -1 if it is not feasible. */
int an_plan_eval(const an_system *s, const an_model *m, int n_prompt, int n_out, int prefill_dev, int decode_dev,
                 int prefill_chunk, an_placement *out);

/* Fills out[] with every feasible placement, best first. Returns the count. */
int an_plan(const an_system *s, const an_model *m, int n_prompt, int n_out, const an_plan_opts *opts,
            an_placement *out, int max_out);

#ifdef __cplusplus
}
#endif
#endif
