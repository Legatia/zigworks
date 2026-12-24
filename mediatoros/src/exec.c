#include "mediatoros/exec.h"

#include "sched_core.h"
#include "threads.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct executor executor;

/* A device's thread and the step it was given. The scheduler's thread writes
 * the step, sets go and leaves it alone until done is set. */
typedef struct {
    executor *x;
    an_thread thread;
    int running; /* the thread exists */
    int go, done, quit;
    int job, kind, n_tok, at; /* at = tokens evaluated before this step */
    int gives_token, last;    /* the step's result is a token; the job's session ends with it */
    int failed;
    double t0, t1;
} worker;

typedef struct {
    void *session;
    int32_t token; /* the latest one generated */
} job_state;

struct executor {
    an_core core;
    const an_exec_binding *bind[AN_MAX_DEVICES][AN_MAX_MODELS];
    void *handle[AN_MAX_DEVICES][AN_MAX_MODELS];
    const an_exec_opts *opts;
    job_state *jobs;
    worker w[AN_MAX_DEVICES];
    an_mutex lock; /* go, done and quit of every worker */
    an_cond to_workers, to_scheduler;
    double t_start;
};

static double since(const executor *x) { return an_now_s() - x->t_start; }

/* Do devices d and e use one loaded copy of the model? */
static int shares(const executor *x, int d, int e, int model)
{
    const an_exec_binding *a = x->bind[d][model], *b = x->bind[e][model];
    return a && b && a->user == b->user && a->backend == b->backend &&
           x->core.s->dev[d].domain == x->core.s->dev[e].domain;
}

/* Where the loaded model for device d is kept: with the first device that
 * shares it. */
static void **handle_of(executor *x, int d, int model)
{
    for (int e = 0; e < d; e++)
        if (shares(x, d, e, model)) return &x->handle[e][model];
    return &x->handle[d][model];
}

/* ---------- on a device's thread ----------------------------------------- */

static int run_step(executor *x, worker *w, int d)
{
    const an_job *jb = &x->core.w->jobs[w->job];
    const an_exec_binding *b = x->bind[d][jb->model];
    void **handle = handle_of(x, d, jb->model);
    job_state *js = &x->jobs[w->job];
    if (w->kind == Q_LOAD) {
        if (!*handle) *handle = b->open(b->user); /* a device that shares it may have it already */
        return *handle ? 0 : -1;
    }
    if (!js->session && !(js->session = b->backend->session_new(*handle))) return -1;
    if (w->kind == Q_PREFILL) {
        const int32_t *mine = x->opts && x->opts->prompts ? x->opts->prompts[w->job] : NULL;
        int32_t *tok = (int32_t *)malloc((size_t)w->n_tok * sizeof(int32_t));
        int vocab = b->backend->vocab(*handle), rc;
        if (!tok) return -1;
        for (int i = 0; i < w->n_tok; i++)
            tok[i] = mine ? mine[w->at + i] : (int32_t)(((int64_t)(w->at + i) * 37 + w->job * 11 + 5) % vocab);
        rc = b->backend->eval(js->session, tok, w->n_tok);
        free(tok);
        if (rc != 0) return -1;
    } else if (b->backend->eval(js->session, &js->token, 1) != 0) return -1;
    /* asked for after every step: with a GPU, this is what waits for it */
    js->token = b->backend->next_token(js->session);
    if (js->token < 0) return -1;
    if (w->gives_token && x->opts && x->opts->outputs) {
        int k = w->kind == Q_PREFILL ? 0 : w->at + 1 - jb->n_prompt;
        x->opts->outputs[w->job][k] = js->token;
    }
    return 0;
}

static void end_session(executor *x, int d, int j)
{
    job_state *js = &x->jobs[j];
    if (js->session) x->bind[d][x->core.w->jobs[j].model]->backend->session_free(js->session);
    js->session = NULL;
}

static void worker_main(void *arg)
{
    worker *w = (worker *)arg;
    executor *x = w->x;
    int d = (int)(w - x->w);
    an_mutex_lock(&x->lock);
    for (;;) {
        while (!w->go && !w->quit) an_cond_wait(&x->to_workers, &x->lock, 1.0);
        if (!w->go) break;
        w->go = 0;
        an_mutex_unlock(&x->lock);
        w->t0 = since(x);
        w->failed = run_step(x, w, d) != 0;
        w->t1 = since(x);
        if (w->last || w->failed) end_session(x, d, w->job);
        an_mutex_lock(&x->lock);
        w->done = 1;
        an_cond_wake_all(&x->to_scheduler);
    }
    an_mutex_unlock(&x->lock);
}

/* ---------- on the scheduler's thread ------------------------------------ */

static int exec_may_run(const an_core *S, int j, int pd, int dd)
{
    const executor *x = (const executor *)S->user;
    const an_job *jb = &S->w->jobs[j];
    const an_model *m = &S->w->models[jb->model];
    int d[2] = {pd, dd}, ctx = S->session_ctx[jb->model];
    if (!shares(x, pd, dd, jb->model)) return 0;
    for (int i = 0; i < 2; i++) {
        const an_exec_binding *b = x->bind[d[i]][jb->model];
        if (b->ctx > 0 && jb->n_prompt + jb->n_out > b->ctx) return 0;
        if (ctx > 0 && an_device_fits(S->s, d[i], m, ctx) != AN_FIT_OK) return 0;
    }
    return 1;
}

static void close_evicted(executor *x)
{
    for (int d = 0; d < x->core.s->n_devices; d++)
        for (int m = 0; m < x->core.w->n_models; m++) {
            int in_use = 0;
            for (int e = 0; e < x->core.s->n_devices; e++) /* any device that shares this copy */
                if (shares(x, d, e, m) && an_core_mapped(&x->core, e, m)) in_use = 1;
            if (in_use || !x->handle[d][m]) continue; /* in that order: one in use may be loading right now */
            x->bind[d][m]->close(x->handle[d][m], x->bind[d][m]->user);
            x->handle[d][m] = NULL;
        }
}

static void exec_start(an_core *S, int j, int d)
{
    executor *x = (executor *)S->user;
    worker *w = &x->w[d];
    const jst *js = &S->js[j];
    const an_job *jb = &S->w->jobs[j];
    close_evicted(x); /* before anything new is loaded into the room they made */
    w->job = j;
    w->kind = S->ds[d].qkind;
    w->n_tok = S->ds[d].qtok;
    w->at = w->kind == Q_DECODE ? jb->n_prompt + js->decoded - 1 : js->prefilled;
    w->gives_token = w->kind == Q_DECODE || (w->kind == Q_PREFILL && js->prefilled + w->n_tok >= jb->n_prompt);
    w->last = w->gives_token && (w->kind == Q_DECODE ? js->decoded + 1 : 1) >= jb->n_out;
    an_mutex_lock(&x->lock);
    w->go = 1;
    an_cond_wake_all(&x->to_workers);
    an_mutex_unlock(&x->lock);
}

/* Waits for a step to end or the next job to arrive, and tells the scheduler
 * about the steps, in the order they ended. */
static void wait_and_collect(executor *x, double t_arrival)
{
    an_core *S = &x->core;
    int ended[AN_MAX_DEVICES], n = 0;
    an_mutex_lock(&x->lock);
    for (;;) {
        for (int d = 0; d < S->s->n_devices; d++)
            if (x->w[d].done) {
                int at = n++;
                x->w[d].done = 0;
                for (; at > 0 && x->w[ended[at - 1]].t1 > x->w[d].t1; at--) ended[at] = ended[at - 1];
                ended[at] = d;
            }
        double left = t_arrival - since(x);
        if (n > 0 || left <= 0) break;
        an_cond_wait(&x->to_scheduler, &x->lock, left);
    }
    an_mutex_unlock(&x->lock);
    for (int i = 0; i < n; i++) {
        worker *w = &x->w[ended[i]];
        if (w->kind != Q_LOAD) S->ds[ended[i]].busy_s += w->t1 - w->t0;
        S->now = w->t1;
        an_core_complete(S, ended[i], w->failed);
    }
}

static int efail(char *err, size_t errlen, const char *msg)
{
    if (err && errlen) an_strlcpy(err, msg, errlen);
    return -1;
}

int an_exec_run(const an_system *s, const an_workload *w, const an_sched_policy *p, const an_exec_binding *b, int n_b,
                const an_exec_opts *opts, an_sim_result *out, char *err, size_t errlen)
{
    int rc = -1;
    if (!out || (n_b > 0 && !b)) return efail(err, errlen, "missing argument");
    memset(out, 0, sizeof(*out));
    executor *x = (executor *)calloc(1, sizeof(*x));
    if (!x) return efail(err, errlen, "out of memory");
    if (an_core_open(&x->core, s, w, p, opts ? opts->prefill_chunk : 0, err, errlen) != 0) {
        free(x);
        return -1;
    }
    an_mutex_init(&x->lock);
    an_cond_init(&x->to_workers);
    an_cond_init(&x->to_scheduler);
    x->opts = opts;
    x->core.user = x;
    x->core.may_run = exec_may_run;
    x->core.on_start = exec_start;
    x->jobs = (job_state *)calloc((size_t)(w->n_jobs > 0 ? w->n_jobs : 1), sizeof(*x->jobs));
    if (!x->jobs) {
        efail(err, errlen, "out of memory");
        goto done;
    }
    for (int i = 0; i < n_b; i++) {
        if (b[i].dev < 0 || b[i].dev >= s->n_devices || b[i].model < 0 || b[i].model >= w->n_models || !b[i].backend ||
            !b[i].open || !b[i].close || x->bind[b[i].dev][b[i].model]) {
            efail(err, errlen, "bad or repeated binding");
            goto done;
        }
        x->bind[b[i].dev][b[i].model] = &b[i];
        if (b[i].ctx > x->core.session_ctx[b[i].model]) x->core.session_ctx[b[i].model] = b[i].ctx;
    }
    for (int m = 0; m < w->n_models; m++)
        for (int d = 0; d < s->n_devices; d++) {
            int first = d;
            for (int e = d; e >= 0; e--)
                if (shares(x, d, e, m)) first = e;
            x->core.copy_of[m][d] = (unsigned char)first;
        }
    for (int d = 0; d < s->n_devices; d++) {
        x->w[d].x = x;
        if (an_thread_start(&x->w[d].thread, worker_main, &x->w[d]) != 0) {
            efail(err, errlen, "could not start a thread");
            goto done;
        }
        x->w[d].running = 1;
    }

    x->t_start = an_now_s();
    for (;;) {
        int busy = 0;
        x->core.now = since(x);
        if (an_core_advance(&x->core, err, errlen) != 0) goto done;
        for (int d = 0; d < s->n_devices; d++)
            if (x->core.ds[d].job >= 0) busy = 1;
        int more = x->core.next_arr < w->n_jobs;
        if (!busy && !more) break;
        wait_and_collect(x, more ? w->jobs[x->core.order[x->core.next_arr]].t_arrive : HUGE_VAL);
        if (x->core.internal_error) {
            efail(err, errlen, "internal error: inconsistent scheduler state");
            goto done;
        }
    }
    if (x->core.n_active > 0) {
        efail(err, errlen, "internal error: scheduler stalled with work queued");
        goto done;
    }
    if (an_core_stats(&x->core, opts ? opts->per_job : NULL, out) != 0) {
        efail(err, errlen, "out of memory");
        goto done;
    }
    rc = 0;
done:
    an_mutex_lock(&x->lock);
    for (int d = 0; d < s->n_devices; d++) x->w[d].quit = 1;
    an_cond_wake_all(&x->to_workers);
    an_mutex_unlock(&x->lock);
    for (int d = 0; d < s->n_devices; d++)
        if (x->w[d].running) an_thread_join(&x->w[d].thread); /* after the step it is on, if any */
    for (int j = 0; x->jobs && j < w->n_jobs; j++)
        if (x->jobs[j].session) end_session(x, x->core.js[j].pd, j);
    for (int d = 0; d < s->n_devices; d++)
        for (int m = 0; m < w->n_models; m++)
            if (x->handle[d][m]) x->bind[d][m]->close(x->handle[d][m], x->bind[d][m]->user);
    an_cond_free(&x->to_scheduler);
    an_cond_free(&x->to_workers);
    an_mutex_free(&x->lock);
    an_core_close(&x->core);
    free(x->jobs);
    free(x);
    return rc;
}
