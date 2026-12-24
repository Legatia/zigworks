#include "../src/threads.h"
#include "mediatoros/cost.h"
#include "mediatoros/exec.h"
#include "t.h"

#include <stdlib.h>

/* ---------- a backend that writes down everything it is asked to do ------ */

typedef struct {
    int copy, n_tok, pos, session, live; /* live = sessions there are at that moment */
} event;

typedef struct { /* what a binding's user points at */
    int id, fail_open, only_once;
    double load_s;
} source;

typedef struct {
    const source *from;
    int open, sessions;
} copy;

typedef struct {
    copy *c;
    int id, pos, sum, busy;
} session;

static an_mutex g_lock;
static event g_ev[20000];
static int g_n, g_open, g_open_max, g_opened, g_sessions, g_live, g_bad, g_fail_session, g_fail_pos;
static int g_running[8]; /* steps going on, per source */
static double g_step_s;

static void spin(double seconds)
{
    double end = an_now_s() + seconds;
    while (an_now_s() < end) {}
}

static void reset(double step_s)
{
    g_n = g_open = g_open_max = g_opened = g_sessions = g_live = g_bad = 0;
    g_fail_session = g_fail_pos = -1;
    g_step_s = step_s;
    memset(g_running, 0, sizeof(g_running));
}

static void *x_open(void *user)
{
    source *s = (source *)user;
    spin(s->load_s);
    if (s->fail_open) {
        if (s->only_once) s->fail_open = 0;
        return NULL;
    }
    copy *c = (copy *)calloc(1, sizeof(copy));
    an_mutex_lock(&g_lock);
    c->from = s;
    c->open = 1;
    g_opened++;
    if (++g_open > g_open_max) g_open_max = g_open;
    an_mutex_unlock(&g_lock);
    return c;
}

static void x_close(void *handle, void *user)
{
    copy *c = (copy *)handle;
    an_mutex_lock(&g_lock);
    if (!c->open || c->sessions != 0 || c->from != user) g_bad++;
    c->open = 0;
    g_open--;
    an_mutex_unlock(&g_lock);
    free(c);
}

static void *x_new(void *model)
{
    session *s = (session *)calloc(1, sizeof(session));
    an_mutex_lock(&g_lock);
    s->c = (copy *)model;
    s->c->sessions++;
    s->id = g_sessions++;
    g_live++;
    an_mutex_unlock(&g_lock);
    return s;
}

static void x_free(void *p)
{
    session *s = (session *)p;
    an_mutex_lock(&g_lock);
    s->c->sessions--;
    g_live--;
    an_mutex_unlock(&g_lock);
    free(s);
}

static int x_eval(void *p, const int32_t *tok, int n)
{
    session *s = (session *)p;
    int rc = 0;
    an_mutex_lock(&g_lock);
    if (s->busy++ || !s->c->open) g_bad++; /* one step at a time, on a loaded model */
    g_running[s->c->from->id]++;
    if (g_n < 20000) {
        event e = {s->c->from->id, n, s->pos, s->id, g_live};
        g_ev[g_n++] = e;
    }
    if (s->id == g_fail_session && s->pos >= g_fail_pos) rc = -1;
    an_mutex_unlock(&g_lock);
    for (int i = 0; i < n; i++) {
        if (tok[i] < 0 || tok[i] >= 1000) rc = -1;
        s->sum = (s->sum * 31 + tok[i]) % 1000003;
    }
    spin(g_step_s);
    an_mutex_lock(&g_lock);
    s->pos += n;
    s->busy--;
    g_running[s->c->from->id]--;
    an_mutex_unlock(&g_lock);
    return rc;
}

static int x_next(void *p) { return ((session *)p)->sum % 1000; }
static int x_vocab(const void *m) { return m ? 1000 : 0; }
static int x_ctx(const void *m) { return m ? 4096 : 0; }
static void x_describe(const void *m, an_model *out)
{
    (void)m;
    memset(out, 0, sizeof(*out));
}
static const an_backend LOGGER = {"logger", x_new, x_free, x_eval, x_next, x_vocab, x_ctx, x_describe, NULL, NULL, NULL};

/* what the logger says to a prompt, token by token */
static void expected(const int32_t *prompt, int n_prompt, int n_out, int32_t *out)
{
    int sum = 0;
    for (int i = 0; i < n_prompt; i++) sum = (sum * 31 + prompt[i]) % 1000003;
    for (int i = 0; i < n_out; i++) {
        out[i] = sum % 1000;
        sum = (sum * 31 + out[i]) % 1000003;
    }
}

/* ---------- machines and work ------------------------------------------- */

static const an_model M1 = {"m1", 1e9, 8, 10, 1000, 16, 1, 0}, M2 = {"m2", 1e9, 8, 10, 1000, 16, 1, 0}; /* 1 GB each */

static void machine(an_system *s, double gib, int n)
{
    char json[1200], err[200];
    int len = snprintf(json, sizeof(json),
                       "{\"name\":\"t\",\"storage_gbs\":100,\"domains\":[{\"id\":\"ram\",\"gib\":%g,\"bandwidth_gbs\":100}],\"devices\":[", gib);
    for (int i = 0; i < n; i++) /* the first is good at prefill, the second at decode */
        len += snprintf(json + len, sizeof(json) - (size_t)len,
                        "%s{\"id\":\"d%d\",\"kind\":\"%s\",\"domain\":\"ram\",\"bandwidth_gbs\":%d,\"compute_gflops\":%d,"
                        "\"precisions\":[\"int8\"],\"features\":[\"dynamic_shapes\"]}", i ? "," : "", i, i ? "npu" : "gpu",
                        i ? 90 : 30, i ? 1000 : 100000);
    snprintf(json + len, sizeof(json) - (size_t)len, "]}");
    an_jdoc *d = an_json_parse(json, strlen(json), err, sizeof(err));
    int ok = d && an_system_from_json(an_jdoc_root(d), s, err, sizeof(err)) == 0;
    if (!ok) fprintf(stderr, "%s\n", err);
    CHECK(ok);
    an_jdoc_free(d);
}

static an_workload work(an_job *jobs, int n)
{
    an_workload w;
    memset(&w, 0, sizeof(w));
    w.n_models = 2;
    w.models[0] = M1;
    w.models[1] = M2;
    w.jobs = jobs;
    w.n_jobs = n;
    return w;
}

enum { MOST = 12, LONGEST = 400 };
static int32_t g_prompt[MOST][LONGEST], g_out[MOST][LONGEST];
static const int32_t *g_prompts[MOST];
static int32_t *g_outs[MOST];
static an_job_result g_res[MOST];

static int run(const an_system *s, const an_workload *w, const char *policy, const an_exec_binding *b, int n_b, an_sim_result *r)
{
    char err[200] = "";
    an_exec_opts o = {16, g_res, g_prompts, g_outs};
    for (int j = 0; j < MOST; j++) {
        g_prompts[j] = g_prompt[j];
        g_outs[j] = g_out[j];
        for (int i = 0; i < LONGEST; i++) {
            g_prompt[j][i] = (j * 131 + i * 17 + 3) % 1000;
            g_out[j][i] = -1;
        }
    }
    int rc = an_exec_run(s, w, an_sched_policy_by_name(policy), b, n_b, &o, r, err, sizeof(err));
    if (rc != 0) fprintf(stderr, "%s: %s\n", policy, err);
    CHECK(rc == 0);
    CHECK(g_bad == 0 && g_live == 0 && g_open == 0); /* nothing left open, whatever happened */
    return rc;
}

/* Every token written is the one the prompt calls for, so every step was run
 * once, in order, on the right session. */
static int outputs_right(const an_workload *w, int j)
{
    int32_t want[LONGEST];
    expected(g_prompt[j], w->jobs[j].n_prompt, w->jobs[j].n_out, want);
    return memcmp(want, g_out[j], (size_t)w->jobs[j].n_out * sizeof(int32_t)) == 0 && g_out[j][w->jobs[j].n_out] == -1;
}

/* ---------- tests -------------------------------------------------------- */

/* for a model that is there already */
static void *ref_open(void *user) { return user; }
static void ref_close(void *handle, void *user)
{
    (void)handle;
    (void)user;
}

static void test_same_as_alone(void)
{
    /* the reference model, interrupted and interleaved, writes what it writes alone */
    an_ref_cfg cfg = {128, 32, 2, 4, 256};
    char err[200];
    an_ref_model *m = an_ref_model_create(&cfg, 5, err, sizeof(err));
    an_job jobs[4] = {{0, AN_CLASS_BACKGROUND, 0, 90, 40}, {0.002, AN_CLASS_INTERACTIVE, 0, 33, 20}, {0.004, AN_CLASS_INTERACTIVE, 0, 1, 1}, {0.004, AN_CLASS_BACKGROUND, 0, 16, 5}};
    an_workload w = work(jobs, 4);
    int32_t prompt[4][90], out[4][40], alone[40];
    const int32_t *ps[4] = {prompt[0], prompt[1], prompt[2], prompt[3]};
    int32_t *os[4] = {out[0], out[1], out[2], out[3]};
    for (int j = 0; j < 4; j++)
        for (int i = 0; i < 90; i++) prompt[j][i] = (j * 7 + i * i) % 128;
    an_system s;
    machine(&s, 8, 1);
    an_exec_binding b = {0, 0, 0, &AN_BACKEND_REF, ref_open, ref_close, m};
    for (int p = 0; p < an_sched_policy_count(); p++) {
        an_exec_opts o = {16, NULL, ps, os};
        an_sim_result r;
        CHECK(an_exec_run(&s, &w, an_sched_policy_at(p), &b, 1, &o, &r, err, sizeof(err)) == 0);
        CHECK(r.completed == 4 && r.failed == 0 && r.unplaceable == 0);
        CHECK(r.steps == 1 + 6 + 39 + 3 + 19 + 1 + 1 + 4);
        for (int j = 0; j < 4; j++) {
            CHECK(an_generate(&AN_BACKEND_REF, m, prompt[j], jobs[j].n_prompt, jobs[j].n_out, 16, alone, NULL) == 0);
            CHECK(memcmp(alone, out[j], (size_t)jobs[j].n_out * sizeof(int32_t)) == 0);
        }
    }
    an_ref_model_free(m);
}
static void test_preempts(void)
{
    an_system s;
    an_sim_result r;
    source src = {0, 0, 0, 0};
    an_exec_binding b = {0, 0, 0, &LOGGER, x_open, x_close, &src};
    an_job jobs[2] = {{0, AN_CLASS_BACKGROUND, 0, 32, 100}, {0.03, AN_CLASS_INTERACTIVE, 0, 40, 10}};
    an_workload w = work(jobs, 2);
    machine(&s, 8, 1);
    /* the interactive job gets in while the other is under way, and is not
     * interrupted itself. On a busy machine the other may start too late for
     * that: then again, slower */
    int first = 0, last = 0, n = 0;
    for (double slower = 1; slower < 100 && !(first > 0 && last < g_n - 1); slower *= 4) {
        jobs[1].t_arrive = 0.03 * slower;
        reset(0.001 * slower);
        run(&s, &w, "slack", &b, 1, &r);
        CHECK(r.completed == 2 && outputs_right(&w, 0) && outputs_right(&w, 1));
        first = last = -1;
        n = 0;
        for (int i = 0; i < g_n; i++)
            if (g_ev[i].session == 1) {
                if (first < 0) first = i;
                last = i;
                n++;
            }
    }
    CHECK(n == 3 + 9 && last - first == n - 1 && first > 0 && last < g_n - 1);
    CHECK(g_ev[first].n_tok == 16 && g_ev[first + 2].n_tok == 8 && g_ev[first + 3].n_tok == 1 && g_ev[first + 3].pos == 40);
    CHECK(g_res[1].t_first >= 0.03 + 0.003 && g_res[1].t_done >= g_res[1].t_first + 0.009 && g_res[1].t_done < g_res[0].t_done);
    CHECK(r.makespan_s >= 0.113 && r.util[0] > 0 && r.util[0] <= 1.0 && r.cls[AN_CLASS_INTERACTIVE].n == 1);
    /* first come, first served lets it wait */
    reset(0.0005);
    run(&s, &w, "fifo", &b, 1, &r);
    for (int i = 1; i < g_n; i++) CHECK(g_ev[i].session >= g_ev[i - 1].session);
    CHECK(g_res[0].t_done < g_res[1].t_first && outputs_right(&w, 0) && outputs_right(&w, 1));
}

static void test_two_devices(void)
{
    an_system s;
    an_sim_result r;
    source src[2] = {{0, 0, 0, 0}, {1, 0, 0, 0}};
    an_job jobs[6];
    for (int j = 0; j < 6; j++) {
        an_job jb = {j * 0.002, j % 3 ? AN_CLASS_BACKGROUND : AN_CLASS_INTERACTIVE, 0, 100 + 20 * j, 30};
        jobs[j] = jb;
    }
    an_workload w = work(jobs, 6);
    machine(&s, 16, 2);
    /* one copy for both: a job may read its prompt on one and write on the other */
    an_exec_binding both[2] = {{0, 0, 0, &LOGGER, x_open, x_close, &src[0]}, {1, 0, 0, &LOGGER, x_open, x_close, &src[0]}};
    int moved = 0, used[2] = {0, 0};
    reset(0.0005);
    run(&s, &w, "slack", both, 2, &r);
    CHECK(r.completed == 6 && g_opened == 1);
    for (int j = 0; j < 6; j++) {
        CHECK(outputs_right(&w, j));
        moved += g_res[j].prefill_dev != g_res[j].decode_dev;
        used[g_res[j].prefill_dev] = used[g_res[j].decode_dev] = 1;
    }
    CHECK(moved > 0 && used[0] && used[1]);
    /* a copy each: no job moves, and each copy has its own */
    both[1].user = &src[1];
    memset(used, 0, sizeof(used));
    reset(0.0005);
    run(&s, &w, "slack", both, 2, &r);
    CHECK(r.completed == 6 && g_opened <= 2);
    for (int j = 0; j < 6; j++) {
        CHECK(outputs_right(&w, j) && g_res[j].prefill_dev == g_res[j].decode_dev);
        used[g_res[j].decode_dev] = 1;
    }
    for (int i = 0; i < g_n; i++) CHECK(g_ev[i].copy == 0 ? used[0] : used[1]);
    /* a device that is not told how to run the model does not */
    reset(0);
    run(&s, &w, "slack", &both[1], 1, &r);
    CHECK(r.completed == 6);
    for (int j = 0; j < 6; j++) CHECK(g_res[j].prefill_dev == 1 && g_res[j].decode_dev == 1);
    for (int i = 0; i < g_n; i++) CHECK(g_ev[i].copy == 1);
}

static void test_memory(void)
{
    an_system s;
    an_sim_result r;
    source src[2] = {{0, 0, 0, 0}, {1, 0, 0, 0}};
    /* room for one of two models: the other has to go first */
    an_job jobs[8];
    for (int j = 0; j < 8; j++) {
        an_job jb = {0, AN_CLASS_BACKGROUND, j % 2, 20, 5};
        jobs[j] = jb;
    }
    an_workload w = work(jobs, 8);
    an_exec_binding b[4] = {{0, 0, 0, &LOGGER, x_open, x_close, &src[0]}, {0, 1, 0, &LOGGER, x_open, x_close, &src[1]}};
    machine(&s, 1.5, 1);
    reset(0);
    run(&s, &w, "fifo", b, 2, &r);
    CHECK(r.completed == 8 && g_open_max == 1 && g_opened >= 2);
    for (int j = 0; j < 8; j++) CHECK(outputs_right(&w, j));
    machine(&s, 4, 1);
    reset(0);
    run(&s, &w, "fifo", b, 2, &r);
    CHECK(r.completed == 8 && g_open_max == 2 && g_opened == 2);

    /* two devices with a copy each, and room for only one copy at a time */
    an_exec_binding own[2] = {{0, 0, 0, &LOGGER, x_open, x_close, &src[0]}, {1, 0, 0, &LOGGER, x_open, x_close, &src[1]}};
    for (int j = 0; j < 8; j++) {
        an_job jb = {j * 0.001, j % 2 ? AN_CLASS_BACKGROUND : AN_CLASS_INTERACTIVE, 0, j % 3 ? 300 : 2, j % 3 ? 2 : 50};
        jobs[j] = jb;
    }
    for (int p = 0; p < an_sched_policy_count(); p++) {
        machine(&s, 1.5, 2);
        reset(0.0002);
        run(&s, &w, an_sched_policy_at(p)->name, own, 2, &r);
        CHECK(r.completed == 8 && g_open_max == 1);
        machine(&s, 4, 2);
        reset(0.0002);
        run(&s, &w, an_sched_policy_at(p)->name, own, 2, &r);
        CHECK(r.completed == 8 && g_opened <= 2);
    }

    /* two devices that share a copy, next to one with its own */
    for (int j = 0; j < 8; j++) {
        an_job jb = {j * 0.001, AN_CLASS_INTERACTIVE, 0, j % 2 ? 300 : 2, j % 2 ? 2 : 50};
        jobs[j] = jb;
    }
    an_exec_binding three[3] = {own[0], own[0], own[1]};
    three[1].dev = 1;
    three[2].dev = 2;
    for (int p = 0; p < an_sched_policy_count(); p++) {
        machine(&s, 16, 3);
        reset(0.0002);
        run(&s, &w, an_sched_policy_at(p)->name, three, 3, &r);
        CHECK(r.completed == 8 && g_opened == 2);
        /* room for one copy: that of the two is one, though both use it */
        machine(&s, 1.2, 3);
        reset(0.0002);
        run(&s, &w, an_sched_policy_at(p)->name, three, 3, &r);
        CHECK(r.completed == 8 && g_open_max == 1);
    }

    /* a session that takes room for 10000 tokens, 400 MB, however short its job: only one fits next to the
     * model, so the interactive job has to wait for it. With room for both, it does not */
    for (int j = 0; j < 8; j++) {
        an_job jb = {j * 0.004, j ? AN_CLASS_INTERACTIVE : AN_CLASS_BACKGROUND, 0, 20, 30};
        jobs[j] = jb;
    }
    for (int pass = 0; pass < 3; pass++) { /* 2: the same 400 MB, taken by every session besides its tokens */
        int most = 0;
        own[0].ctx = pass ? 0 : 10000;
        w.models[0].session_bytes = pass == 2 ? 400000000u : 0;
        machine(&s, 1.45, 1);
        for (double slower = 1; slower < 100 && most <= 1; slower *= 4) { /* as above; without room, one round is enough */
            for (int j = 0; j < 8; j++) jobs[j].t_arrive = j * 0.004 * slower;
            reset(0.0005 * slower);
            run(&s, &w, "slack", own, 1, &r);
            for (int i = 0; i < g_n; i++)
                if (g_ev[i].live > most) most = g_ev[i].live;
            CHECK(r.completed == 8);
            if (pass != 1) break;
        }
        CHECK(pass == 1 ? most > 1 : most == 1);
    }
    w.models[0].session_bytes = 0;
    /* and one that does not fit at all is not tried */
    own[0].ctx = 20000;
    reset(0);
    run(&s, &w, "slack", own, 1, &r);
    CHECK(r.completed == 0 && r.unplaceable == 8 && g_opened == 0);
    /* and one that is longer than a session can be is not tried */
    own[0].ctx = 300;
    jobs[3].n_prompt = 280;
    reset(0);
    run(&s, &w, "slack", own, 1, &r);
    CHECK(r.completed == 7 && r.unplaceable == 1 && r.failed == 0 && !g_res[3].placed);
}

static void test_failures(void)
{
    an_system s;
    an_sim_result r;
    source src = {0, 0, 0, 0};
    an_exec_binding b = {0, 0, 0, &LOGGER, x_open, x_close, &src};
    an_job jobs[3] = {{0, AN_CLASS_BACKGROUND, 0, 32, 10}, {0, AN_CLASS_BACKGROUND, 0, 32, 10}, {0, AN_CLASS_BACKGROUND, 0, 32, 10}};
    an_workload w = work(jobs, 3);
    machine(&s, 8, 1);
    /* while writing, and while reading the prompt: the others are not affected */
    for (int pos = 0; pos < 40; pos += 35) {
        reset(0);
        g_fail_session = 1;
        g_fail_pos = pos;
        run(&s, &w, "priority", &b, 1, &r);
        CHECK(r.completed == 2 && r.failed == 1 && outputs_right(&w, 0) && outputs_right(&w, 2) && !g_res[1].placed);
        CHECK(g_n > 0 && g_ev[g_n - 1].live == 1); /* its session went right away */
    }
    /* and it does not hold on to its model, which has to make room here */
    source other = {1, 0, 0, 0};
    an_exec_binding pair[2] = {b, {0, 1, 0, &LOGGER, x_open, x_close, &other}};
    machine(&s, 1.5, 1);
    jobs[1].model = jobs[2].model = 1;
    jobs[1].t_arrive = 0.001;
    reset(0);
    g_fail_session = g_fail_pos = 0;
    run(&s, &w, "fifo", pair, 2, &r);
    CHECK(r.completed == 2 && r.failed == 1 && g_open_max == 1);
    jobs[1].model = jobs[2].model = 0;
    machine(&s, 8, 1);
    /* a model that does not load */
    src.fail_open = 1;
    reset(0);
    run(&s, &w, "priority", &b, 1, &r);
    CHECK(r.completed == 0 && r.failed == 3 && g_n == 0);
    /* or not the first time */
    src.fail_open = src.only_once = 1;
    reset(0);
    run(&s, &w, "priority", &b, 1, &r);
    CHECK(r.completed == 2 && r.failed == 1 && g_opened == 1);

    char err[200];
    an_exec_binding twice[2] = {b, b}, bad = b;
    const an_sched_policy *p = an_sched_policy_by_name("fifo");
    CHECK(an_exec_run(&s, &w, p, twice, 2, NULL, &r, err, sizeof(err)) != 0 && strstr(err, "binding"));
    bad.dev = 1;
    CHECK(an_exec_run(&s, &w, p, &bad, 1, NULL, &r, err, sizeof(err)) != 0 && strstr(err, "binding"));
    CHECK(an_exec_run(&s, &w, p, NULL, 0, NULL, &r, err, sizeof(err)) == 0 && r.unplaceable == 3 && r.completed == 0);
    CHECK(an_exec_run(&s, NULL, p, NULL, 0, NULL, &r, err, sizeof(err)) != 0);
    /* made-up prompts, and nobody wants the answers */
    src.fail_open = 0;
    CHECK(an_exec_run(&s, &w, p, &b, 1, NULL, &r, err, sizeof(err)) == 0 && r.completed == 3);
}

/* The simulator, given the right step times, says how long it takes. A busy
 * PC can only make the real run longer, so only that side is checked. */
static void test_like_simulated(void)
{
    static an_cost_book book;
    an_system s;
    an_sim_result real, sim;
    char err[200];
    source src = {0, 0, 0, 0.005};
    an_exec_binding b = {0, 0, 0, &LOGGER, x_open, x_close, &src};
    an_job jobs[2] = {{0, AN_CLASS_BACKGROUND, 0, 32, 60}, {0.05, AN_CLASS_INTERACTIVE, 0, 32, 10}};
    an_workload w = work(jobs, 2);
    an_job_result expect[2];
    machine(&s, 8, 1);
    s.storage_gbs = 200; /* loads in 5 ms */
    an_cost c;
    memset(&c, 0, sizeof(c));
    an_strlcpy(c.device, "d0", sizeof(c.device));
    an_strlcpy(c.device_name, s.dev[0].name, sizeof(c.device_name));
    c.model = M1;
    c.prefill[0] = c.decode[0] = 0.001;
    CHECK(an_cost_book_put(&book, &c) == 0 && an_system_use_costs(&s, &book, err, sizeof(err)) == 0);
    an_sim_opts so = {16, expect};
    CHECK(an_sim_run(&s, &w, an_sched_policy_by_name("slack"), &so, &sim, err, sizeof(err)) == 0);
    reset(0.001);
    run(&s, &w, "slack", &b, 1, &real);
    CHECK(real.steps == sim.steps && real.makespan_s >= sim.makespan_s * 0.999 && sim.makespan_s > 0.07);
    CHECK(g_res[1].t_first >= 0.05 + 0.002 && expect[1].t_first < 0.05 + 0.0031 && g_res[0].t_done >= expect[0].t_done * 0.999);
}

int main(void)
{
    an_mutex_init(&g_lock);
    test_same_as_alone();
    test_preempts();
    test_two_devices();
    test_memory();
    test_failures();
    test_like_simulated();
    an_mutex_free(&g_lock);
    return t_report("exec");
}
