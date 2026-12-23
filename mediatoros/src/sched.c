#include "mediatoros/sched.h"
#include "mediatoros/cost.h"
#include "sched_core.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ---------- policies -------------------------------------------------- */

static const an_sched_policy POLICIES[] = {
    {"fifo", "first come, first served; no preemption; one device per job", 0, 0, 0, 0.0, 0.0},
    {"priority", "interactive work preempts background work at step boundaries", 1, 0, 0, 0.0, 0.0},
    {"slack", "priority + split stages + background backfill + contention gate", 1, 1, 1, 0.10, 2.0},
};

int an_sched_policy_count(void) { return (int)(sizeof(POLICIES) / sizeof(POLICIES[0])); }

const an_sched_policy *an_sched_policy_at(int i)
{
    return (i >= 0 && i < an_sched_policy_count()) ? &POLICIES[i] : NULL;
}

const an_sched_policy *an_sched_policy_by_name(const char *name)
{
    for (int i = 0; name && i < an_sched_policy_count(); i++)
        if (strcmp(name, POLICIES[i].name) == 0) return &POLICIES[i];
    return NULL;
}

/* ---------- state ------------------------------------------------------ */

static const an_model *job_model(const an_core *S, int j) { return &S->w->models[S->w->jobs[j].model]; }

static resident *find_res(domst *dm, int model)
{
    for (int i = 0; i < dm->n; i++)
        if (dm->r[i].model == model) return &dm->r[i];
    return NULL;
}

static int next_dev(const an_core *S, int j)
{
    const jst *x = &S->js[j];
    return (x->need_load || x->prefilled < S->w->jobs[j].n_prompt) ? x->pd : x->dd;
}

/* The devices among those in mask that use the same loaded copy as d. */
static unsigned same_copy(const an_core *S, int model, unsigned mask, int d)
{
    unsigned out = 0;
    for (int e = 0; e < S->s->n_devices; e++)
        if ((mask & (1u << e)) && S->copy_of[model][e] == S->copy_of[model][d]) out |= 1u << e;
    return out;
}

/* Does job j have to load its model, going to the devices it is bound to? */
static int must_load(const an_core *S, int j, const resident *r)
{
    return !r || !same_copy(S, r->model, r->mapped, S->js[j].pd);
}

/* The step job j would run next. For a job that has not started yet, the
 * step is a load if its model is not resident in the target domain. */
static void peek_step(an_core *S, int j, int *kind, int *tok, an_work *work)
{
    const an_job *jb = &S->w->jobs[j];
    const jst *x = &S->js[j];
    const an_model *m = job_model(S, j);
    int load = x->need_load;
    if (!x->started) load = must_load(S, j, find_res(&S->dom[S->s->dev[x->pd].domain], jb->model));
    work->flops = 0.0;
    work->bytes = 0.0;
    work->alone_s = 0.0;
    if (load) {
        *kind = Q_LOAD;
        *tok = 0;
    } else if (x->prefilled < jb->n_prompt) {
        int n = jb->n_prompt - x->prefilled;
        if (n > S->chunk) n = S->chunk;
        *kind = Q_PREFILL;
        *tok = n;
        *work = an_step_prefill(S->s, x->pd, m, n, x->prefilled);
    } else {
        *kind = Q_DECODE;
        *tok = 1;
        *work = an_step_decode(S->s, x->dd, m, jb->n_prompt + x->decoded);
    }
}

/* Durations of every compute step running in domain D. Devices on one
 * memory bus share its bandwidth in proportion to what each would draw
 * alone. extra_dev/extra_work add one hypothetical step (or -1/NULL). */
static void domain_durations(const an_core *S, int D, int extra_dev, const an_work *extra_work, double *dur)
{
    double demand[AN_MAX_DEVICES];
    const an_work *wk[AN_MAX_DEVICES];
    double total = 0.0;
    for (int d = 0; d < S->s->n_devices; d++) {
        wk[d] = NULL;
        demand[d] = 0.0;
        dur[d] = -1.0;
        if (S->s->dev[d].domain != D) continue;
        if (d == extra_dev) wk[d] = extra_work;
        else if (S->ds[d].job >= 0 && S->ds[d].qkind != Q_LOAD) wk[d] = &S->ds[d].work;
        if (!wk[d]) continue;
        demand[d] = an_work_bw_demand_gbs(*wk[d], &S->s->dev[d]);
        total += demand[d];
    }
    double cap = S->s->domain[D].bandwidth_gbs;
    double scale = total > cap ? cap / total : 1.0;
    for (int d = 0; d < S->s->n_devices; d++)
        if (wk[d]) dur[d] = an_work_seconds(*wk[d], &S->s->dev[d], demand[d] * scale);
}

static void recompute(an_core *S)
{
    double dur[AN_MAX_DEVICES];
    for (int D = 0; D < S->s->n_domains; D++) {
        domain_durations(S, D, -1, NULL, dur);
        for (int d = 0; d < S->s->n_devices; d++)
            if (S->s->dev[d].domain == D && S->ds[d].job >= 0 && S->ds[d].qkind != Q_LOAD) S->ds[d].dur = dur[d];
    }
}

/* Would starting `work` on device d slow a running interactive step in the
 * same memory domain by more than the policy allows? */
static int gate_blocks(const an_core *S, int d, const an_work *work)
{
    double dur[AN_MAX_DEVICES];
    int D = S->s->dev[d].domain, any = 0;
    if (!(S->p->max_slowdown > 0)) return 0;
    for (int e = 0; e < S->s->n_devices; e++) {
        const dst *x = &S->ds[e];
        if (e != d && S->s->dev[e].domain == D && x->job >= 0 && x->qkind != Q_LOAD &&
            S->w->jobs[x->job].cls == AN_CLASS_INTERACTIVE)
            any = 1;
    }
    if (!any) return 0;
    domain_durations(S, D, d, work, dur);
    for (int e = 0; e < S->s->n_devices; e++) {
        const dst *x = &S->ds[e];
        if (e != d && S->s->dev[e].domain == D && x->job >= 0 && x->qkind != Q_LOAD &&
            S->w->jobs[x->job].cls == AN_CLASS_INTERACTIVE &&
            dur[e] > x->dur * (1.0 + S->p->max_slowdown) * (1.0 + 1e-9))
            return 1;
    }
    return 0;
}

static uint64_t job_kv(const an_core *S, int j)
{
    const an_job *jb = &S->w->jobs[j];
    int n = jb->n_prompt + jb->n_out;
    return an_model_session_bytes(job_model(S, j), n > S->session_ctx[jb->model] ? n : S->session_ctx[jb->model]);
}

/* What a resident model takes up in its domain: once per copy. */
static uint64_t resident_bytes(const an_core *S, const resident *r)
{
    uint64_t sum = 0;
    for (unsigned left = r->mapped; left; sum += r->bytes) {
        int d = 0;
        while (!(left & (1u << d))) d++;
        left &= ~same_copy(S, r->model, left, d);
    }
    return sum;
}

static uint64_t domain_used(const an_core *S, const domst *dm)
{
    uint64_t used = dm->kv_reserved;
    for (int i = 0; i < dm->n; i++) used += resident_bytes(S, &dm->r[i]);
    return used;
}

/* The devices of one copy of r that nobody uses, other than d's, among those
 * in mask. 0 if there is none. */
static unsigned idle_copy(const an_core *S, const resident *r, unsigned mask, int d)
{
    if (!r || r->loading) return 0;
    mask &= ~same_copy(S, r->model, mask, d);
    for (int e = 0; e < S->s->n_devices; e++) {
        unsigned c = mask & (1u << e) ? same_copy(S, r->model, r->mapped, e) : 0;
        for (int f = 0; f < S->s->n_devices; f++)
            if ((c & (1u << f)) && r->dpins[f] > 0) c = 0;
        if (c) return c;
    }
    return 0;
}

/* What device d has mapped, which its mem_limit bounds. Weights two devices of
 * a domain both use exist once, and count against each device's limit. */
static uint64_t device_used(const an_core *S, int d)
{
    const domst *dm = &S->dom[S->s->dev[d].domain];
    uint64_t used = S->dev_kv[d];
    for (int i = 0; i < dm->n; i++)
        if (dm->r[i].mapped & (1u << d)) used += dm->r[i].bytes;
    return used;
}

/* The idle model device d used least recently, or -1. */
static int idle_on_device(const domst *dm, int d, int keep_model)
{
    int lru = -1;
    for (int i = 0; i < dm->n; i++)
        if ((dm->r[i].mapped & (1u << d)) && dm->r[i].dpins[d] == 0 && !dm->r[i].loading &&
            dm->r[i].model != keep_model && (lru < 0 || dm->r[i].last_use < dm->r[lru].last_use))
            lru = i;
    return lru;
}

/* Can device d take job j's KV cache and, unless it has them, the weights?
 * With commit, unmaps idle models to make room; one that no device maps any
 * more is dropped from memory. */
static int admit_device(an_core *S, int j, int d, int commit)
{
    const an_job *jb = &S->w->jobs[j];
    domst *dm = &S->dom[S->s->dev[d].domain];
    const resident *r = find_res(dm, jb->model);
    uint64_t need = S->js[j].kv + (r && (r->mapped & (1u << d)) ? 0 : an_model_weight_bytes(job_model(S, j)));
    uint64_t cap = S->s->dev[d].mem_limit, used = device_used(S, d);
    uint64_t avail = cap > used ? cap - used : 0;
    if (avail >= need) return 1;
    if (!commit) {
        for (int i = 0; i < dm->n; i++)
            if ((dm->r[i].mapped & (1u << d)) && dm->r[i].dpins[d] == 0 && !dm->r[i].loading &&
                dm->r[i].model != jb->model)
                avail += dm->r[i].bytes;
        return avail >= need;
    }
    while (avail < need) {
        int i = idle_on_device(dm, d, jb->model);
        if (i < 0) return 0;
        avail += dm->r[i].bytes;
        dm->r[i].mapped &= ~(1u << d);
        if (!dm->r[i].mapped) dm->r[i] = dm->r[--dm->n];
    }
    return 1;
}

/* Can job j (bound, not started) get its memory now? With commit, takes it:
 * evicts idle models least-recently-used first, pins the model, reserves KV. */
static int admit(an_core *S, int j, int commit)
{
    jst *x = &S->js[j];
    const an_job *jb = &S->w->jobs[j];
    int D = S->s->dev[x->pd].domain;
    domst *dm = &S->dom[D];
    uint64_t W = an_model_weight_bytes(job_model(S, j));
    resident *r = find_res(dm, jb->model);
    if (r && r->loading) return 0; /* another job is loading it; wait */

    if (!admit_device(S, j, x->pd, 0) || !admit_device(S, j, x->dd, 0)) return 0;
    if (commit) {
        if (!admit(S, j, 0)) return 0; /* the domain has to have room too before anything is evicted */
        if (!admit_device(S, j, x->pd, 1) || !admit_device(S, j, x->dd, 1)) {
            S->internal_error = 1;
            return 0;
        }
        r = find_res(dm, jb->model); /* eviction may have moved entries */
    }

    uint64_t cap = S->s->domain[D].bytes, used = domain_used(S, dm);
    uint64_t need = x->kv + (must_load(S, j, r) ? W : 0);
    uint64_t avail = cap > used ? cap - used : 0;
    if (avail < need) {
        uint64_t evictable = 0;
        for (int i = 0; i < dm->n; i++)
            if (dm->r[i].pins == 0 && !dm->r[i].loading && dm->r[i].model != jb->model)
                evictable += resident_bytes(S, &dm->r[i]);
        for (unsigned left = r ? r->mapped : 0, c; (c = idle_copy(S, r, left, x->pd)) != 0; left &= ~c) evictable += r->bytes;
        if (avail + evictable < need) return 0;
        while (commit && avail < need) {
            int lru = -1;
            for (int i = 0; i < dm->n; i++)
                if (dm->r[i].pins == 0 && !dm->r[i].loading && dm->r[i].model != jb->model &&
                    (lru < 0 || dm->r[i].last_use < dm->r[lru].last_use))
                    lru = i;
            if (lru < 0) { /* nothing else left: the copies other devices have of this model */
                r = find_res(dm, jb->model);
                unsigned c = r ? idle_copy(S, r, r->mapped, x->pd) : 0;
                if (!c) {
                    S->internal_error = 1;
                    return 0;
                }
                avail += r->bytes;
                r->mapped &= ~c;
                if (!r->mapped) *r = dm->r[--dm->n];
                continue;
            }
            avail += resident_bytes(S, &dm->r[lru]);
            dm->r[lru] = dm->r[--dm->n];
        }
    }
    if (commit) {
        r = find_res(dm, jb->model); /* eviction may have moved entries */
        x->need_load = must_load(S, j, r);
        if (!r) {
            if (dm->n >= AN_MAX_MODELS) {
                S->internal_error = 1;
                return 0;
            }
            r = &dm->r[dm->n++];
            memset(r, 0, sizeof(*r));
            r->model = jb->model;
            r->bytes = W;
        }
        r->pins++;
        if (x->need_load) {
            r->loading = 1;
            r->last_use = S->now;
        }
        dm->kv_reserved += x->kv;
        r->mapped |= (1u << x->pd) | (1u << x->dd);
        r->dpins[x->pd]++;
        S->dev_kv[x->pd] += x->kv;
        if (x->dd != x->pd) {
            r->dpins[x->dd]++;
            S->dev_kv[x->dd] += x->kv;
        }
        x->started = 1;
    }
    return 1;
}

static void start(an_core *S, int j, int d)
{
    jst *x = &S->js[j];
    dst *q = &S->ds[d];
    if (!x->started && !admit(S, j, 1)) {
        S->internal_error = 1;
        return;
    }
    peek_step(S, j, &q->qkind, &q->qtok, &q->work);
    q->job = j;
    q->frac = 1.0;
    q->dur = q->qkind == Q_LOAD ? an_cost_load_s(job_model(S, j), S->s) : 0.0;
    x->state = J_RUNNING;
    recompute(S);
    if (S->on_start) S->on_start(S, j, d);
}

static double backlog_for(const an_core *S, int dev, an_class cls)
{
    if (S->p->preempt && cls == AN_CLASS_INTERACTIVE) return S->backlog[dev][0];
    return S->backlog[dev][0] + S->backlog[dev][1];
}

static void set_binding(an_core *S, int j, const an_placement *pl)
{
    jst *x = &S->js[j];
    const an_job *jb = &S->w->jobs[j];
    x->bound = 1;
    x->pd = pl->prefill_dev;
    x->dd = pl->decode_dev;
    x->est_pre = x->rem_pre = pl->prefill_s;
    x->est_dec = x->rem_dec = pl->decode_s;
    x->kv = job_kv(S, j);
    S->backlog[x->pd][jb->cls] += x->rem_pre;
    S->backlog[x->dd][jb->cls] += x->rem_dec;
}

static void update_backlog(an_core *S, int j, int done)
{
    jst *x = &S->js[j];
    const an_job *jb = &S->w->jobs[j];
    double pre = 0.0, dec = 0.0;
    if (!done) {
        int out_done = x->decoded > 1 ? x->decoded - 1 : 0;
        pre = x->est_pre * (1.0 - (double)x->prefilled / (double)jb->n_prompt);
        dec = jb->n_out > 1 ? x->est_dec * (1.0 - (double)out_done / (double)(jb->n_out - 1)) : 0.0;
    }
    S->backlog[x->pd][jb->cls] += pre - x->rem_pre;
    S->backlog[x->dd][jb->cls] += dec - x->rem_dec;
    if (S->backlog[x->pd][jb->cls] < 0) S->backlog[x->pd][jb->cls] = 0;
    if (S->backlog[x->dd][jb->cls] < 0) S->backlog[x->dd][jb->cls] = 0;
    x->rem_pre = pre;
    x->rem_dec = dec;
}

static int may_run(const an_core *S, int j, int pd, int dd) { return !S->may_run || S->may_run(S, j, pd, dd); }

/* Where job j could run on an idle machine, most energy-efficient first. */
static int placements(const an_core *S, int j, an_placement *out)
{
    const an_job *jb = &S->w->jobs[j];
    an_plan_opts o;
    o.allow_split = S->p->split_stages;
    o.objective = AN_OBJ_ENERGY;
    o.prefill_chunk = S->chunk;
    int n = an_plan(S->s, job_model(S, j), jb->n_prompt, jb->n_out, &o, out, AN_MAX_DEVICES * AN_MAX_DEVICES), kept = 0;
    for (int i = 0; i < n; i++)
        if (may_run(S, j, out[i].prefill_dev, out[i].decode_dev)) out[kept++] = out[i];
    return kept;
}

/* Bind on arrival: the placement with the earliest expected completion,
 * counting the work already queued ahead of this job on each device. */
static int bind_job(an_core *S, int j)
{
    const an_job *jb = &S->w->jobs[j];
    const an_model *m = job_model(S, j);
    an_placement best;
    double best_cost = HUGE_VAL;
    int found = 0;
    for (int pd = 0; pd < S->s->n_devices; pd++) {
        for (int dd = 0; dd < S->s->n_devices; dd++) {
            an_placement pl;
            if ((pd != dd && !S->p->split_stages) || !may_run(S, j, pd, dd)) continue;
            if (an_plan_eval(S->s, m, jb->n_prompt, jb->n_out, pd, dd, S->chunk, &pl) != 0) continue;
            double load = find_res(&S->dom[S->s->dev[pd].domain], jb->model) ? 0.0 : pl.load_s;
            double a = backlog_for(S, pd, jb->cls) + load + pl.prefill_s;
            double b = backlog_for(S, dd, jb->cls);
            double cost = (a > b ? a : b) + pl.decode_s;
            if (cost < best_cost) {
                best_cost = cost;
                best = pl;
                found = 1;
            }
        }
    }
    if (found) set_binding(S, j, &best);
    return found;
}

/* Expected seconds until a job would finish on placement pl, given the work
 * already queued on its devices (all classes: background yields to both). */
static double finish_estimate(an_core *S, int j, const an_placement *pl)
{
    const an_job *jb = &S->w->jobs[j];
    double load = find_res(&S->dom[S->s->dev[pl->prefill_dev].domain], jb->model) ? 0.0 : pl->load_s;
    double a = S->backlog[pl->prefill_dev][0] + S->backlog[pl->prefill_dev][1] + load + pl->prefill_s;
    double b = S->backlog[pl->decode_dev][0] + S->backlog[pl->decode_dev][1];
    return (a > b ? a : b) + pl->decode_s;
}

/* Backfill: bind an unbound background job to a device that is idle right
 * now. The most energy-efficient placement is preferred. A less efficient
 * idle device is used only if it stays within the policy's energy ratio and
 * finishes the job sooner than waiting for the efficient one would. */
static int try_late_bind(an_core *S, int j)
{
    jst *x = &S->js[j];
    const an_placement *cand = x->cand;
    int n = x->n_cand;
    double wait_for_best = n > 0 ? finish_estimate(S, j, &cand[0]) : 0.0;
    for (int i = 0; i < n; i++) {
        int kind, tok;
        an_work work;
        int pd = cand[i].prefill_dev;
        if (S->ds[pd].job >= 0) continue;
        if (i > 0 && S->p->max_energy_ratio > 0) {
            if (cand[0].energy_j > 0 && cand[i].energy_j > S->p->max_energy_ratio * cand[0].energy_j) continue;
            if (finish_estimate(S, j, &cand[i]) > wait_for_best) continue;
        }
        x->pd = pd;
        x->dd = cand[i].decode_dev;
        x->kv = job_kv(S, j);
        if (!admit(S, j, 0)) continue;
        peek_step(S, j, &kind, &tok, &work);
        if (kind != Q_LOAD && gate_blocks(S, pd, &work)) continue;
        set_binding(S, j, &cand[i]);
        start(S, j, pd);
        free(x->cand);
        x->cand = NULL;
        return 1;
    }
    x->pd = x->dd = -1;
    return 0;
}

static void arrive(an_core *S, int j)
{
    const an_job *jb = &S->w->jobs[j];
    jst *x = &S->js[j];
    int ok;
    if (S->p->late_bind_bg && jb->cls == AN_CLASS_BACKGROUND) {
        an_placement tmp[AN_MAX_DEVICES * AN_MAX_DEVICES];
        x->n_cand = placements(S, j, tmp);
        ok = x->n_cand > 0;
        if (ok) {
            x->cand = (an_placement *)malloc((size_t)x->n_cand * sizeof(tmp[0]));
            if (!x->cand) {
                S->no_memory = 1;
                return;
            }
            memcpy(x->cand, tmp, (size_t)x->n_cand * sizeof(tmp[0]));
        }
    } else {
        ok = bind_job(S, j);
    }
    if (!ok) {
        x->state = J_UNPLACEABLE;
        return;
    }
    x->state = J_READY;
    S->active[S->n_active++] = j;
}

/* First ready, bound job (in arrival order) whose next step runs on d.
 * cls < 0 accepts either class; started_only restricts to jobs that have
 * already begun, which is what keeps the fifo policy non-preemptive. */
static int pick_bound(an_core *S, int d, int cls, int started_only)
{
    for (int a = 0; a < S->n_active; a++) {
        int j = S->active[a], kind, tok;
        an_work work;
        jst *x = &S->js[j];
        const an_job *jb = &S->w->jobs[j];
        if (x->state != J_READY || !x->bound) continue;
        if (cls >= 0 && (int)jb->cls != cls) continue;
        if (started_only && !x->started) continue;
        if (next_dev(S, j) != d) continue;
        if (!x->started && !admit(S, j, 0)) continue;
        peek_step(S, j, &kind, &tok, &work);
        if (jb->cls == AN_CLASS_BACKGROUND && kind != Q_LOAD && gate_blocks(S, d, &work)) continue;
        return j;
    }
    return -1;
}

static void dispatch(an_core *S)
{
    int progress = 1;
    recompute(S);
    while (progress && !S->internal_error) {
        progress = 0;
        for (int pass = 0; pass < 2; pass++) {
            /* preemptive: interactive first, then background.
             * non-preemptive: jobs already running first, then new ones. */
            int cls = S->p->preempt ? pass : -1;
            int started_only = S->p->preempt ? 0 : (pass == 0);
            for (int d = 0; d < S->s->n_devices; d++) {
                if (S->ds[d].job >= 0) continue;
                int j = pick_bound(S, d, cls, started_only);
                if (j >= 0) {
                    start(S, j, d);
                    progress = 1;
                }
            }
        }
        if (S->p->late_bind_bg) {
            for (int a = 0; a < S->n_active; a++) {
                int j = S->active[a];
                if (S->js[j].state == J_READY && !S->js[j].bound && S->w->jobs[j].cls == AN_CLASS_BACKGROUND &&
                    try_late_bind(S, j))
                    progress = 1;
            }
        }
    }
}

void an_core_complete(an_core *S, int d, int failed)
{
    dst *q = &S->ds[d];
    int j = q->job;
    jst *x = &S->js[j];
    const an_job *jb = &S->w->jobs[j];
    domst *dm = &S->dom[S->s->dev[x->pd].domain];
    resident *r = find_res(dm, jb->model);
    if (!r) {
        S->internal_error = 1;
        return;
    }
    if (q->qkind == Q_LOAD) r->loading = 0;
    if (!failed) switch (q->qkind) {
    case Q_LOAD:
        x->need_load = 0;
        break;
    case Q_PREFILL:
        x->prefilled += q->qtok;
        if (x->prefilled >= jb->n_prompt) {
            x->t_first = S->now; /* the last prefill step yields the first token */
            x->decoded = 1;
        }
        break;
    default:
        x->decoded++;
        break;
    }
    q->job = -1;
    S->steps++;
    if (failed || (x->prefilled >= jb->n_prompt && x->decoded >= jb->n_out)) {
        x->state = failed ? J_FAILED : J_DONE;
        x->t_done = S->now;
        r->pins--;
        r->last_use = S->now;
        dm->kv_reserved -= x->kv;
        r->dpins[x->pd]--;
        S->dev_kv[x->pd] -= x->kv;
        if (x->dd != x->pd) {
            r->dpins[x->dd]--;
            S->dev_kv[x->dd] -= x->kv;
        }
        if (failed && q->qkind == Q_LOAD) { /* there are no weights after all; whoever waited for them loads again */
            r->mapped &= ~((1u << x->pd) | (1u << x->dd));
            if (!r->mapped) *r = dm->r[--dm->n];
        }
        update_backlog(S, j, 1);
        for (int a = 0; a < S->n_active; a++)
            if (S->active[a] == j) {
                memmove(&S->active[a], &S->active[a + 1], (size_t)(S->n_active - a - 1) * sizeof(int));
                S->n_active--;
                break;
            }
    } else {
        x->state = J_READY;
        update_backlog(S, j, 0);
    }
}

/* ---------- statistics ------------------------------------------------ */

static int cmp_double(const void *a, const void *b)
{
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

static double percentile(const double *sorted, int n, double p)
{
    if (n <= 0) return 0.0;
    int idx = (int)ceil(p * (double)n) - 1;
    if (idx < 0) idx = 0;
    if (idx >= n) idx = n - 1;
    return sorted[idx];
}

typedef struct {
    double t;
    int idx;
} arrival;

static int cmp_arrival(const void *a, const void *b)
{
    const arrival *x = (const arrival *)a, *y = (const arrival *)b;
    if (x->t != y->t) return (x->t > y->t) - (x->t < y->t);
    return (x->idx > y->idx) - (x->idx < y->idx);
}

static int sfail(char *err, size_t errlen, const char *msg)
{
    if (err && errlen) an_strlcpy(err, msg, errlen);
    return -1;
}

int an_core_open(an_core *S, const an_system *s, const an_workload *w, const an_sched_policy *p, int chunk, char *err,
                 size_t errlen)
{
    memset(S, 0, sizeof(*S));
    if (!s || !w || !p) return sfail(err, errlen, "missing argument");
    if (an_system_validate(s, err, errlen) != 0) return -1;
    if (w->n_models < 1 || w->n_models > AN_MAX_MODELS) return sfail(err, errlen, "workload: bad model count");
    if (w->n_jobs < 0 || w->n_jobs > AN_MAX_JOBS || (w->n_jobs > 0 && !w->jobs))
        return sfail(err, errlen, "workload: bad job count");
    for (int i = 0; i < w->n_models; i++)
        if (an_model_validate(&w->models[i], err, errlen) != 0) return -1;
    for (int i = 0; i < w->n_jobs; i++) {
        const an_job *jb = &w->jobs[i];
        if (jb->model < 0 || jb->model >= w->n_models) return sfail(err, errlen, "workload: job with bad model index");
        if (jb->n_prompt < 1 || jb->n_out < 1 || jb->n_prompt > AN_MAX_TOKENS || jb->n_out > AN_MAX_TOKENS)
            return sfail(err, errlen, "workload: job token counts out of range");
        if (!(jb->t_arrive >= 0) || !isfinite(jb->t_arrive))
            return sfail(err, errlen, "workload: job with bad arrival time");
        if (jb->cls != AN_CLASS_INTERACTIVE && jb->cls != AN_CLASS_BACKGROUND)
            return sfail(err, errlen, "workload: job with bad class");
    }

    S->s = s;
    S->w = w;
    S->p = p;
    S->chunk = chunk > 0 ? chunk : AN_PREFILL_CHUNK_DEFAULT;
    for (int d = 0; d < AN_MAX_DEVICES; d++) S->ds[d].job = -1;

    size_t nj = (size_t)(w->n_jobs > 0 ? w->n_jobs : 1);
    arrival *arr = (arrival *)calloc(nj, sizeof(arrival));
    S->js = (jst *)calloc(nj, sizeof(jst));
    S->order = (int *)calloc(nj, sizeof(int));
    S->active = (int *)calloc(nj, sizeof(int));
    if (!S->js || !S->order || !S->active || !arr) {
        free(arr);
        an_core_close(S);
        return sfail(err, errlen, "out of memory");
    }
    for (int i = 0; i < w->n_jobs; i++) {
        arr[i].t = w->jobs[i].t_arrive;
        arr[i].idx = i;
        S->js[i].pd = S->js[i].dd = -1;
    }
    qsort(arr, (size_t)w->n_jobs, sizeof(arrival), cmp_arrival);
    for (int i = 0; i < w->n_jobs; i++) S->order[i] = arr[i].idx;
    free(arr);
    return 0;
}

void an_core_close(an_core *S)
{
    for (int i = 0; S->js && i < S->w->n_jobs; i++) free(S->js[i].cand);
    free(S->js);
    free(S->order);
    free(S->active);
    S->js = NULL;
    S->order = S->active = NULL;
}

int an_core_mapped(const an_core *S, int d, int model)
{
    const domst *dm = &S->dom[S->s->dev[d].domain];
    for (int i = 0; i < dm->n; i++)
        if (dm->r[i].model == model) return (dm->r[i].mapped & (1u << d)) != 0;
    return 0;
}

int an_core_advance(an_core *S, char *err, size_t errlen)
{
    const an_system *s = S->s;
    const an_workload *w = S->w;
    while (S->next_arr < w->n_jobs && w->jobs[S->order[S->next_arr]].t_arrive <= S->now) arrive(S, S->order[S->next_arr++]);
    if (S->no_memory) return sfail(err, errlen, "out of memory");
    if (!S->internal_error) dispatch(S);
    if (S->internal_error) return sfail(err, errlen, "internal error: inconsistent scheduler state");
    for (int D = 0; D < s->n_domains; D++)
        if (domain_used(S, &S->dom[D]) > s->domain[D].bytes) return sfail(err, errlen, "internal error: memory domain over-committed");
    for (int d = 0; d < s->n_devices; d++)
        if (device_used(S, d) > s->dev[d].mem_limit) return sfail(err, errlen, "internal error: device memory limit exceeded");
    return 0;
}

int an_core_stats(const an_core *S, an_job_result *per_job, an_sim_result *out)
{
    const an_system *s = S->s;
    const an_workload *w = S->w;
    size_t nj = (size_t)(w->n_jobs > 0 ? w->n_jobs : 1);
    double *ttft = (double *)calloc(nj, sizeof(double)), *done = (double *)calloc(nj, sizeof(double));
    if (!ttft || !done) {
        free(ttft);
        free(done);
        return -1;
    }
    out->makespan_s = S->now;
    out->steps = S->steps;
    for (int d = 0; d < s->n_devices; d++) {
        double busy = S->ds[d].busy_s;
        double idle = S->now > busy ? S->now - busy : 0.0;
        out->energy_j += s->dev[d].power_active_w * busy + s->dev[d].power_idle_w * idle;
        out->util[d] = S->now > 0 ? busy / S->now : 0.0;
    }
    for (int c = 0; c < 2; c++) {
        an_class_stats *st = &out->cls[c];
        int n = 0, n_speed = 0;
        double speed_sum = 0.0;
        for (int i = 0; i < w->n_jobs; i++) {
            const an_job *jb = &w->jobs[i];
            const jst *x = &S->js[i];
            if ((int)jb->cls != c || x->state != J_DONE) continue;
            ttft[n] = x->t_first - jb->t_arrive;
            done[n] = x->t_done - jb->t_arrive;
            st->ttft_mean += ttft[n];
            st->done_mean += done[n];
            st->tokens_out += (double)jb->n_out;
            if (jb->n_out > 1 && x->t_done > x->t_first) {
                speed_sum += (double)(jb->n_out - 1) / (x->t_done - x->t_first);
                n_speed++;
            }
            n++;
        }
        st->n = n;
        if (n > 0) {
            st->ttft_mean /= n;
            st->done_mean /= n;
            qsort(ttft, (size_t)n, sizeof(double), cmp_double);
            qsort(done, (size_t)n, sizeof(double), cmp_double);
            st->ttft_p50 = percentile(ttft, n, 0.50);
            st->ttft_p95 = percentile(ttft, n, 0.95);
            st->done_p95 = percentile(done, n, 0.95);
        }
        st->tok_s_mean = n_speed ? speed_sum / n_speed : 0.0;
        out->completed += n;
    }
    for (int i = 0; i < w->n_jobs; i++) {
        const jst *x = &S->js[i];
        if (x->state == J_UNPLACEABLE) out->unplaceable++;
        if (x->state == J_FAILED) out->failed++;
        if (per_job) {
            an_job_result *r = &per_job[i];
            r->placed = x->state == J_DONE;
            r->prefill_dev = x->pd;
            r->decode_dev = x->dd;
            r->t_first = x->t_first;
            r->t_done = x->t_done;
        }
    }
    out->bg_tokens_per_s = S->now > 0 ? out->cls[AN_CLASS_BACKGROUND].tokens_out / S->now : 0.0;
    free(ttft);
    free(done);
    return 0;
}

int an_sim_run(const an_system *s, const an_workload *w, const an_sched_policy *p, const an_sim_opts *opts,
               an_sim_result *out, char *err, size_t errlen)
{
    an_core S;
    int rc = -1;
    if (!out) return sfail(err, errlen, "missing argument");
    memset(out, 0, sizeof(*out));
    if (an_core_open(&S, s, w, p, opts ? opts->prefill_chunk : 0, err, errlen) != 0) return -1;
    for (;;) {
        if (an_core_advance(&S, err, errlen) != 0) goto out;

        double t_next = HUGE_VAL;
        double fin[AN_MAX_DEVICES];
        for (int d = 0; d < s->n_devices; d++) {
            fin[d] = HUGE_VAL;
            if (S.ds[d].job < 0) continue;
            fin[d] = S.now + S.ds[d].frac * S.ds[d].dur;
            if (fin[d] < t_next) t_next = fin[d];
        }
        if (S.next_arr < w->n_jobs && w->jobs[S.order[S.next_arr]].t_arrive < t_next)
            t_next = w->jobs[S.order[S.next_arr]].t_arrive;
        if (t_next == HUGE_VAL) break; /* nothing running, nothing left to arrive */

        double dt = t_next - S.now;
        if (dt < 0) dt = 0;
        int finishing[AN_MAX_DEVICES];
        for (int d = 0; d < s->n_devices; d++) {
            dst *q = &S.ds[d];
            finishing[d] = 0;
            if (q->job < 0) continue;
            finishing[d] = fin[d] <= t_next * (1.0 + 1e-12) + 1e-15;
            if (q->qkind != Q_LOAD) q->busy_s += dt;
            if (q->dur > 0) q->frac -= dt / q->dur;
            if (q->frac < 0) q->frac = 0;
        }
        S.now = t_next;
        for (int d = 0; d < s->n_devices; d++)
            if (finishing[d]) an_core_complete(&S, d, 0);
        if (S.internal_error) {
            sfail(err, errlen, "internal error: inconsistent scheduler state");
            goto out;
        }
    }
    if (S.n_active > 0) {
        sfail(err, errlen, "internal error: scheduler stalled with work queued");
        goto out;
    }

    if (an_core_stats(&S, opts ? opts->per_job : NULL, out) != 0) {
        sfail(err, errlen, "out of memory");
        goto out;
    }
    rc = 0;
out:
    an_core_close(&S);
    return rc;
}

/* ---------- workloads ------------------------------------------------- */

static uint64_t splitmix(uint64_t *state)
{
    uint64_t z = (*state += 0x9E3779B97F4A7C15ull);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    return z ^ (z >> 31);
}

static double rnd01(uint64_t *state) { return (double)(splitmix(state) >> 11) * (1.0 / 9007199254740992.0); }

static int rnd_range(uint64_t *state, int lo, int hi)
{
    if (hi <= lo) return lo;
    return lo + (int)(rnd01(state) * (double)(hi - lo + 1));
}

void an_workload_spec_default(an_workload_spec *spec)
{
    memset(spec, 0, sizeof(*spec));
    spec->seed = 1;
    spec->duration_s = 1800.0;
    spec->i_rate_hz = 1.0 / 40.0; /* a chat turn every 40 s on average */
    spec->i_model = 0;
    spec->i_prompt_min = 200;
    spec->i_prompt_max = 2000;
    spec->i_out_min = 100;
    spec->i_out_max = 400;
    spec->b_rate_hz = 1.0 / 30.0; /* summarise / index jobs */
    spec->b_model = 1;
    spec->b_prompt_min = 1000;
    spec->b_prompt_max = 4000;
    spec->b_out_min = 50;
    spec->b_out_max = 200;
}

void an_workload_free(an_workload *w)
{
    if (!w) return;
    free(w->jobs);
    w->jobs = NULL;
    w->n_jobs = 0;
}

static int push_job(an_workload *w, int *cap, an_job jb)
{
    if (w->n_jobs >= AN_MAX_JOBS) return 0;
    if (w->n_jobs == *cap) {
        int ncap = *cap ? *cap * 2 : 64;
        an_job *nj = (an_job *)realloc(w->jobs, (size_t)ncap * sizeof(an_job));
        if (!nj) return 0;
        w->jobs = nj;
        *cap = ncap;
    }
    w->jobs[w->n_jobs++] = jb;
    return 1;
}

static int cmp_job(const void *a, const void *b)
{
    const an_job *x = (const an_job *)a, *y = (const an_job *)b;
    if (x->t_arrive != y->t_arrive) return (x->t_arrive > y->t_arrive) - (x->t_arrive < y->t_arrive);
    return ((int)x->cls > (int)y->cls) - ((int)x->cls < (int)y->cls);
}

int an_workload_generate(const an_workload_spec *spec, an_workload *w, char *err, size_t errlen)
{
    int cap = 0;
    if (!spec || !w) return sfail(err, errlen, "missing argument");
    if (!(spec->duration_s > 0) || !isfinite(spec->duration_s)) return sfail(err, errlen, "duration must be positive");
    if (spec->i_rate_hz < 0 || spec->b_rate_hz < 0 || spec->i_rate_hz > 1e4 || spec->b_rate_hz > 1e4)
        return sfail(err, errlen, "arrival rates out of range");
    if (spec->i_model < 0 || spec->i_model >= w->n_models || spec->b_model < 0 || spec->b_model >= w->n_models)
        return sfail(err, errlen, "workload spec refers to a model that is not loaded");
    if (spec->i_prompt_min < 1 || spec->i_out_min < 1 || spec->b_prompt_min < 1 || spec->b_out_min < 1)
        return sfail(err, errlen, "token ranges must start at 1 or more");
    w->jobs = NULL;
    w->n_jobs = 0;
    for (int c = 0; c < 2; c++) {
        /* separate streams, so changing one class leaves the other untouched */
        uint64_t st = spec->seed * 0x100000001B3ull + (uint64_t)(c + 1) * 0x9E3779B97F4A7C15ull;
        double rate = c == 0 ? spec->i_rate_hz : spec->b_rate_hz;
        double t = 0.0;
        if (!(rate > 0)) continue;
        for (;;) {
            an_job jb;
            t += -log(1.0 - rnd01(&st)) / rate;
            if (t >= spec->duration_s) break;
            jb.t_arrive = t;
            jb.cls = c == 0 ? AN_CLASS_INTERACTIVE : AN_CLASS_BACKGROUND;
            jb.model = c == 0 ? spec->i_model : spec->b_model;
            jb.n_prompt = c == 0 ? rnd_range(&st, spec->i_prompt_min, spec->i_prompt_max)
                                 : rnd_range(&st, spec->b_prompt_min, spec->b_prompt_max);
            jb.n_out = c == 0 ? rnd_range(&st, spec->i_out_min, spec->i_out_max)
                              : rnd_range(&st, spec->b_out_min, spec->b_out_max);
            if (!push_job(w, &cap, jb)) {
                an_workload_free(w);
                return sfail(err, errlen, "too many jobs");
            }
        }
    }
    if (w->n_jobs > 1) qsort(w->jobs, (size_t)w->n_jobs, sizeof(an_job), cmp_job);
    return 0;
}

int an_workload_from_json(const an_json *j, const an_system *s, an_workload *w, char *err, size_t errlen)
{
    int cap = 0;
    const an_json *models = an_json_get(j, "models"), *jobs = an_json_get(j, "jobs");
    memset(w, 0, sizeof(*w));
    if (!models || models->type != AN_J_ARR || models->u.arr.n < 1 || models->u.arr.n > AN_MAX_MODELS)
        return sfail(err, errlen, "workload: \"models\" must list 1 to 8 models");
    if (!jobs || jobs->type != AN_J_ARR) return sfail(err, errlen, "workload: \"jobs\" must be an array");
    w->n_models = (int)models->u.arr.n;
    for (int i = 0; i < w->n_models; i++) {
        const an_json *m = models->u.arr.items[i];
        if (m->type == AN_J_STR) {
            if (an_model_find(s, m->u.str.s, &w->models[i]) != 0) return sfail(err, errlen, "workload: unknown model name");
        } else if (an_model_from_json(m, &w->models[i], err, errlen) != 0) {
            return -1;
        }
    }
    for (size_t i = 0; i < jobs->u.arr.n; i++) {
        const an_json *o = jobs->u.arr.items[i];
        an_job jb;
        long long v;
        const char *cls = an_json_str(an_json_get(o, "class"), "interactive");
        const an_json *mref = an_json_get(o, "model");
        if (!o || o->type != AN_J_OBJ) goto bad;
        jb.t_arrive = an_json_num(an_json_get(o, "t"), -1.0);
        if (strcmp(cls, "interactive") == 0) jb.cls = AN_CLASS_INTERACTIVE;
        else if (strcmp(cls, "background") == 0) jb.cls = AN_CLASS_BACKGROUND;
        else goto bad;
        jb.model = -1;
        if (mref && mref->type == AN_J_STR) {
            for (int k = 0; k < w->n_models; k++)
                if (strcmp(w->models[k].name, mref->u.str.s) == 0) jb.model = k;
        } else if (an_json_int(mref, 0, AN_MAX_MODELS - 1, &v)) {
            jb.model = (int)v;
        }
        if (jb.model < 0 || jb.model >= w->n_models) goto bad;
        if (!an_json_int(an_json_get(o, "prompt"), 1, AN_MAX_TOKENS, &v)) goto bad;
        jb.n_prompt = (int)v;
        if (!an_json_int(an_json_get(o, "out"), 1, AN_MAX_TOKENS, &v)) goto bad;
        jb.n_out = (int)v;
        if (!(jb.t_arrive >= 0) || !isfinite(jb.t_arrive)) goto bad;
        if (!push_job(w, &cap, jb)) {
            an_workload_free(w);
            return sfail(err, errlen, "workload: too many jobs");
        }
    }
    return 0;
bad:
    an_workload_free(w);
    return sfail(err, errlen, "workload: bad job entry (needs t, class, model, prompt, out)");
}
