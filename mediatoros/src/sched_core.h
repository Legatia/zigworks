/* Internal: the scheduler itself, shared by the simulator (sched.c), where
 * steps take as long as they are predicted to, and the executor (exec.c),
 * where they are run. */
#ifndef MEDIATOROS_SCHED_CORE_H
#define MEDIATOROS_SCHED_CORE_H

#include "mediatoros/sched.h"

typedef struct an_core an_core;

enum { J_FUTURE = 0, J_READY, J_RUNNING, J_DONE, J_UNPLACEABLE, J_FAILED };
enum { Q_LOAD = 0, Q_PREFILL, Q_DECODE };

typedef struct {
    int state, bound, pd, dd;
    int started;   /* memory reserved and model pinned */
    int need_load; /* the next step is loading the weights */
    int prefilled, decoded;
    double t_first, t_done;
    double est_pre, est_dec; /* standalone estimates on the bound devices */
    double rem_pre, rem_dec; /* share of them still counted in the backlog */
    uint64_t kv;
    /* Where a job that is not bound on arrival could run: that depends on the
     * job and the machine only, and is asked for at every step. */
    an_placement *cand;
    int n_cand;
} jst;

typedef struct {
    int job; /* -1 when idle */
    int qkind, qtok;
    an_work work;
    double frac; /* fraction of the current step still to do */
    double dur;  /* duration of the whole step at current bandwidth shares */
    double busy_s;
} dst;

typedef struct {
    int model;
    uint64_t bytes;
    int pins, loading;
    unsigned mapped;           /* bit per device that can reach these weights */
    int dpins[AN_MAX_DEVICES]; /* jobs using them on that device */
    double last_use;
} resident;

typedef struct {
    resident r[AN_MAX_MODELS];
    int n;
    uint64_t kv_reserved;
} domst;

struct an_core {
    const an_system *s;
    const an_workload *w;
    const an_sched_policy *p;
    int chunk;
    jst *js;
    int *order, next_arr; /* job indices sorted by arrival */
    int *active, n_active; /* arrived and unfinished, in arrival order */
    dst ds[AN_MAX_DEVICES];
    domst dom[AN_MAX_DOMAINS];
    uint64_t dev_kv[AN_MAX_DEVICES]; /* KV caches each device has to reach */
    double backlog[AN_MAX_DEVICES][2]; /* seconds of bound work, per class */
    double now;
    long steps;
    int internal_error, no_memory;
    /* The next two are NULL in the simulator.
     * may_run: can this job's stages really run there? The same answer every
     *          time.
     * on_start: a step was just put on device d; make it happen. */
    int (*may_run)(const an_core *S, int j, int prefill_dev, int decode_dev);
    void (*on_start)(an_core *S, int j, int d);
    void *user;
    /* Which loaded copy of a model a device uses, as any number that devices
     * sharing one have in common. All 0 in the simulator: one per domain. */
    unsigned char copy_of[AN_MAX_MODELS][AN_MAX_DEVICES];
    /* Per model: every session takes room for this many tokens, however few
     * the job needs. 0 = only for what it needs. */
    int session_ctx[AN_MAX_MODELS];
};

/* Checks the workload and sets up. Returns 0, or -1 with a message. */
int an_core_open(an_core *S, const an_system *s, const an_workload *w, const an_sched_policy *p, int chunk, char *err,
                 size_t errlen);
void an_core_close(an_core *S);
/* Takes in what has arrived by S->now and starts whatever can start. Returns
 * -1 with a message if the state no longer adds up. */
int an_core_advance(an_core *S, char *err, size_t errlen);
/* The step on device d ended at S->now. A failed step ends its job. */
void an_core_complete(an_core *S, int d, int failed);
int an_core_stats(const an_core *S, an_job_result *per_job, an_sim_result *out);
/* Is model resident for device d (its weights mapped there)? */
int an_core_mapped(const an_core *S, int d, int model);

#endif
