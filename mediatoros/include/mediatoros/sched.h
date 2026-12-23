/* mediatoros/sched.h - scheduler and its discrete-event simulator.
 *
 * The simulator exists so scheduling policies can be developed and compared
 * before any accelerator backend is written. It models:
 *
 *   - one job per device at a time, preemptible between steps (a prefill
 *     chunk or one decoded token);
 *   - memory domains: devices on the same bus split its bandwidth, so a
 *     background decode on the NPU slows an interactive decode on the GPU;
 *   - model residency: weights are loaded once per domain, pinned while in
 *     use and evicted least-recently-used when space is needed. Each device
 *     also keeps to its own mem_limit; devices of one domain share the
 *     weights, and sharing them counts against both limits.
 *
 * It does not model batching several requests into one step, thermal
 * throttling, or KV-cache migration between domains.
 */
#ifndef MEDIATOROS_SCHED_H
#define MEDIATOROS_SCHED_H

#include "mediatoros/plan.h"

#ifdef __cplusplus
extern "C" {
#endif

#define AN_MAX_MODELS 8
#define AN_MAX_JOBS 200000

typedef enum { AN_CLASS_INTERACTIVE = 0, AN_CLASS_BACKGROUND = 1 } an_class;

typedef struct {
    double t_arrive;
    an_class cls;
    int model; /* index into an_workload.models */
    int n_prompt, n_out;
} an_job;

typedef struct {
    int n_models;
    an_model models[AN_MAX_MODELS];
    int n_jobs;
    an_job *jobs;
} an_workload;

typedef struct {
    const char *name;
    const char *summary;
    int preempt;         /* interactive work runs before background work at every step boundary */
    int split_stages;    /* prefill and decode may use different devices of one domain */
    int late_bind_bg;    /* background jobs pick a device when one falls idle, not on arrival */
    double max_slowdown; /* background may not start a step that would slow a running
                            interactive step by more than this fraction; <= 0 disables */
    double max_energy_ratio; /* backfill only onto a device whose energy for the job is
                                within this factor of the most efficient one, and only
                                if that finishes sooner than waiting; <= 0 disables */
} an_sched_policy;

int an_sched_policy_count(void);
const an_sched_policy *an_sched_policy_at(int i);
const an_sched_policy *an_sched_policy_by_name(const char *name);

typedef struct {
    int n;
    double ttft_mean, ttft_p50, ttft_p95; /* arrival to first token, seconds */
    double done_mean, done_p95;           /* arrival to last token, seconds */
    double tok_s_mean;                    /* decode speed seen by the job */
    double tokens_out;
} an_class_stats;

typedef struct {
    int placed;
    int prefill_dev, decode_dev;
    double t_first, t_done;
} an_job_result;

typedef struct {
    an_class_stats cls[2];
    double makespan_s;
    double energy_j;
    double bg_tokens_per_s;      /* background output tokens over the whole run */
    double util[AN_MAX_DEVICES]; /* fraction of the run each device spent computing */
    int completed, unplaceable;
    int failed;                  /* jobs a backend could not finish; never in a simulation */
    long steps;
} an_sim_result;

typedef struct {
    int prefill_chunk;       /* <= 0 selects AN_PREFILL_CHUNK_DEFAULT */
    an_job_result *per_job;  /* optional, n_jobs entries */
} an_sim_opts;

/* Returns 0 on success. Deterministic: same inputs, same result. */
int an_sim_run(const an_system *s, const an_workload *w, const an_sched_policy *p, const an_sim_opts *opts,
               an_sim_result *out, char *err, size_t errlen);

/* Synthetic workload: two independent Poisson streams. */
typedef struct {
    uint64_t seed;
    double duration_s;
    double i_rate_hz; /* interactive arrivals per second */
    int i_model, i_prompt_min, i_prompt_max, i_out_min, i_out_max;
    double b_rate_hz; /* background arrivals per second */
    int b_model, b_prompt_min, b_prompt_max, b_out_min, b_out_max;
} an_workload_spec;

void an_workload_spec_default(an_workload_spec *spec);
/* Fills w->jobs (w->models must already be set). Free with an_workload_free. */
int an_workload_generate(const an_workload_spec *spec, an_workload *w, char *err, size_t errlen);
/* Model names are looked up as an_model_find does; s may be NULL. */
int an_workload_from_json(const an_json *j, const an_system *s, an_workload *w, char *err, size_t errlen);
void an_workload_free(an_workload *w);

#ifdef __cplusplus
}
#endif
#endif
