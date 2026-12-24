/* mediatoros/exec.h - runs a workload on real devices.
 *
 * The scheduling is the simulator's, line for line (sched.c); only the clock
 * and the steps are real. Each device has a thread that runs one step at a
 * time, so interactive work gets in between two steps of background work.
 *
 * Predictions still decide where a job goes, so the scheduler is as good as
 * the step costs it is given: measure them first (cost.h).
 */
#ifndef MEDIATOROS_EXEC_H
#define MEDIATOROS_EXEC_H

#include "mediatoros/backend.h"
#include "mediatoros/sched.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Says how to run one model on one device. A device without a binding for a
 * model does not run it. */
typedef struct {
    int dev, model;             /* indices into the system and the workload */
    int ctx; /* most tokens a session can hold, all of which it takes room for. Longer jobs do not run here.
                0 = no limit, and room for what the job needs */
    const an_backend *backend;
    void *(*open)(void *user);  /* loads the model, on the device's thread; NULL if it cannot */
    void (*close)(void *handle, void *user);
    void *user; /* Bindings of a model with the same user share one loaded copy, and a job may move between
                   them after its prompt, if the devices share memory. With different ones, each device has a
                   copy of its own. */
} an_exec_binding;

typedef struct {
    int prefill_chunk;             /* <= 0 selects AN_PREFILL_CHUNK_DEFAULT */
    an_job_result *per_job;        /* optional, n_jobs entries */
    const int32_t *const *prompts; /* n_prompt tokens for each job; NULL = made-up ones */
    int32_t *const *outputs;       /* room for n_out tokens for each job, or NULL */
} an_exec_opts;

/* Returns when every job is done, so it takes at least as long as the
 * arrivals are spread out. Each job generates n_out tokens, end marks or not.
 * A job whose steps fail is counted in out->failed and does not stop the
 * rest. Returns 0, or -1 with a message. */
int an_exec_run(const an_system *s, const an_workload *w, const an_sched_policy *p, const an_exec_binding *b, int n_b,
                const an_exec_opts *opts, an_sim_result *out, char *err, size_t errlen);

#ifdef __cplusplus
}
#endif
#endif
