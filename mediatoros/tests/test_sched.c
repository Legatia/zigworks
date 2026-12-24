#include "mediatoros/sched.h"
#include "t.h"

#include <stdlib.h>

static void load_sys(const char *json, an_system *s)
{
    char err[200];
    an_jdoc *d = an_json_parse(json, strlen(json), err, sizeof(err));
    int ok = d && an_system_from_json(an_jdoc_root(d), s, err, sizeof(err)) == 0;
    if (!ok) fprintf(stderr, "bad test system: %s\n", err);
    CHECK(ok);
    an_jdoc_free(d);
}

/* 1e9 weights at 8 bits = 1 GB; load takes 1 s at 1 GB/s */
static const an_model M1 = {"m1", 1e9, 8, 10, 1000, 16, 1, 0};

/* one device: step times are easy to reason about */
static const char *ONE =
    "{\"name\":\"one\",\"storage_gbs\":1,\"domains\":[{\"id\":\"ram\",\"gib\":16,\"bandwidth_gbs\":100}],\"devices\":["
    "{\"id\":\"gpu0\",\"kind\":\"gpu\",\"domain\":\"ram\",\"bandwidth_gbs\":50,\"compute_gflops\":1000,"
    "\"precisions\":[\"int8\"],\"features\":[\"dynamic_shapes\"],\"power_active_w\":10,\"power_idle_w\":1}]}";

/* two devices on one bus that cannot feed both at full speed (50 + 50 > BUS) */
#define TWO(BUS)                                                                                              \
    "{\"name\":\"two\",\"storage_gbs\":1,\"domains\":[{\"id\":\"ram\",\"gib\":16,\"bandwidth_gbs\":" BUS "}],"   \
    "\"devices\":["                                                                                           \
    "{\"id\":\"x\",\"kind\":\"gpu\",\"domain\":\"ram\",\"bandwidth_gbs\":50,\"compute_gflops\":1000000,"       \
    "\"precisions\":[\"int8\"],\"features\":[\"dynamic_shapes\"]},"                                          \
    "{\"id\":\"y\",\"kind\":\"npu\",\"domain\":\"ram\",\"bandwidth_gbs\":50,\"compute_gflops\":1000000,"       \
    "\"precisions\":[\"int8\"],\"features\":[\"dynamic_shapes\"]}]}"

static int run(const an_system *s, an_workload *w, const char *policy, an_sim_result *r, an_job_result *per_job)
{
    char err[200];
    an_sim_opts o = {0, per_job};
    int rc = an_sim_run(s, w, an_sched_policy_by_name(policy), &o, r, err, sizeof(err));
    if (rc != 0) fprintf(stderr, "sim failed (%s): %s\n", policy, err);
    return rc;
}

static void test_single_job_matches_plan(void)
{
    /* On an idle machine the simulator must reproduce the planner exactly:
     * same steps, same cost model, plus the cold-start load. */
    for (int pi = 0; pi < an_profile_count(); pi++) {
        an_system s;
        char err[200];
        CHECK(an_profile_get(an_profile_name(pi), &s, err, sizeof(err)) == 0);
        for (int po = 0; po < an_sched_policy_count(); po++) {
            const an_sched_policy *p = an_sched_policy_at(po);
            for (int cls = 0; cls < 2; cls++) {
                an_workload w;
                an_job jb = {0.0, (an_class)cls, 0, 700, 60};
                an_job_result jr;
                an_sim_result r;
                an_placement best;
                an_plan_opts o;
                memset(&w, 0, sizeof(w));
                w.n_models = 1;
                CHECK(an_model_builtin("tiny-1b-q8", &w.models[0]) == 0); /* runs on every profile */
                w.n_jobs = 1;
                w.jobs = &jb;
                o.allow_split = p->split_stages;
                o.prefill_chunk = 0;
                /* backfilled background work is placed for energy, everything else for speed */
                o.objective = (p->late_bind_bg && cls == AN_CLASS_BACKGROUND) ? AN_OBJ_ENERGY : AN_OBJ_LATENCY;
                CHECK(an_plan(&s, &w.models[0], jb.n_prompt, jb.n_out, &o, &best, 1) == 1);
                CHECK(run(&s, &w, p->name, &r, &jr) == 0);
                CHECK(r.completed == 1 && r.unplaceable == 0 && jr.placed);
                CHECK(jr.prefill_dev == best.prefill_dev && jr.decode_dev == best.decode_dev);
                CHECK_NEAR(jr.t_first, best.load_s + best.prefill_s, 1e-9);
                CHECK_NEAR(jr.t_done, best.load_s + best.total_s, 1e-9);
                CHECK_NEAR(r.makespan_s, jr.t_done, 1e-12);
            }
        }
    }
}

static void test_invariants(void)
{
    for (int pi = 0; pi < an_profile_count(); pi++) {
        an_system s;
        char err[200];
        CHECK(an_profile_get(an_profile_name(pi), &s, err, sizeof(err)) == 0);
        for (uint64_t seed = 1; seed <= 3; seed++) {
            an_workload w;
            an_workload_spec spec;
            memset(&w, 0, sizeof(w));
            w.n_models = 2;
            /* small models, so every profile (including the single-board one) can place every job */
            CHECK(an_model_builtin("small-3b-q4", &w.models[0]) == 0);
            CHECK(an_model_builtin("tiny-1b-q8", &w.models[1]) == 0);
            an_workload_spec_default(&spec);
            spec.seed = seed;
            spec.duration_s = 300.0;
            spec.i_rate_hz = 1.0 / 20.0;
            spec.b_rate_hz = 1.0 / 15.0;
            spec.i_prompt_max = 600;
            spec.b_prompt_min = 300;
            spec.b_prompt_max = 900;
            CHECK(an_workload_generate(&spec, &w, err, sizeof(err)) == 0);
            CHECK(w.n_jobs > 5);
            an_job_result *jr = (an_job_result *)calloc((size_t)w.n_jobs, sizeof(an_job_result));
            CHECK(jr != NULL);
            for (int po = 0; jr && po < an_sched_policy_count(); po++) {
                const an_sched_policy *p = an_sched_policy_at(po);
                an_sim_result r, r2;
                CHECK(run(&s, &w, p->name, &r, jr) == 0);
                CHECK(r.completed + r.unplaceable == w.n_jobs);
                CHECK(r.unplaceable == 0);
                double last = 0.0;
                for (int i = 0; i < w.n_jobs; i++) {
                    const an_job *jb = &w.jobs[i];
                    an_placement fastest;
                    an_plan_opts o = {1, AN_OBJ_LATENCY, 0};
                    CHECK(jr[i].placed);
                    CHECK(jr[i].prefill_dev >= 0 && jr[i].prefill_dev < s.n_devices);
                    CHECK(jr[i].decode_dev >= 0 && jr[i].decode_dev < s.n_devices);
                    CHECK(s.dev[jr[i].prefill_dev].domain == s.dev[jr[i].decode_dev].domain);
                    CHECK(jr[i].t_first > jb->t_arrive && jr[i].t_done >= jr[i].t_first);
                    /* nothing finishes sooner than it would alone on an idle, warm machine */
                    CHECK(an_plan(&s, &w.models[jb->model], jb->n_prompt, jb->n_out, &o, &fastest, 1) == 1);
                    CHECK(jr[i].t_done - jb->t_arrive >= fastest.total_s * (1.0 - 1e-9));
                    if (jr[i].t_done > last) last = jr[i].t_done;
                }
                CHECK_NEAR(r.makespan_s, last, 1e-12);
                for (int d = 0; d < s.n_devices; d++) CHECK(r.util[d] >= 0.0 && r.util[d] <= 1.0 + 1e-9);
                CHECK(r.energy_j > 0.0 && r.steps > 0);
                CHECK(r.cls[0].ttft_p50 <= r.cls[0].ttft_p95 && r.cls[0].ttft_mean > 0.0);
                /* deterministic: a second run gives bit-identical numbers */
                CHECK(run(&s, &w, p->name, &r2, NULL) == 0);
                CHECK(r.makespan_s == r2.makespan_s && r.energy_j == r2.energy_j && r.steps == r2.steps);
                CHECK(r.cls[0].ttft_p95 == r2.cls[0].ttft_p95 && r.cls[1].done_mean == r2.cls[1].done_mean);
            }
            free(jr);
            an_workload_free(&w);
        }
    }
}

static void test_preemption(void)
{
    an_system s;
    load_sys(ONE, &s);
    an_job jobs[2] = {{0.0, AN_CLASS_BACKGROUND, 0, 6400, 200}, {5.0, AN_CLASS_INTERACTIVE, 0, 64, 10}};
    an_workload w;
    memset(&w, 0, sizeof(w));
    w.n_models = 1;
    w.models[0] = M1;
    w.n_jobs = 2;
    w.jobs = jobs;

    an_sim_result rf, rp;
    an_job_result jf[2], jp[2];
    CHECK(run(&s, &w, "fifo", &rf, jf) == 0);
    CHECK(run(&s, &w, "priority", &rp, jp) == 0);

    an_placement solo;
    CHECK(an_plan_eval(&s, &M1, 64, 10, 0, 0, 0, &solo) == 0);
    /* fifo: the chat request sits behind the whole background job */
    CHECK(jf[1].t_first > jf[0].t_done);
    CHECK(jf[1].t_first - 5.0 > 10.0);
    /* priority: it waits for at most one background step, then runs alone */
    double longest_step = an_work_seconds(an_work_prefill(&M1, 64, 6336), &s.dev[0], 50.0);
    CHECK(jp[1].t_first - 5.0 <= solo.prefill_s + longest_step + 1e-9);
    CHECK(jp[1].t_first - 5.0 >= solo.prefill_s - 1e-9);
    CHECK_NEAR(jp[1].t_done - jp[1].t_first, solo.decode_s, 1e-9);
    /* preempting moves work around but does not create or lose any */
    CHECK_NEAR(jp[0].t_done, jf[0].t_done + solo.total_s, 1e-9);
    CHECK_NEAR(rp.makespan_s, rf.makespan_s, 1e-9);
    CHECK_NEAR(rp.util[0], rf.util[0], 1e-9);
    CHECK_NEAR(rp.energy_j, rf.energy_j, 1e-9);
}

static void test_bandwidth_contention(void)
{
    an_system tight, wide;
    load_sys(TWO("60"), &tight);
    load_sys(TWO("100"), &wide);
    an_job jobs[2] = {{0.0, AN_CLASS_INTERACTIVE, 0, 1, 101}, {0.0, AN_CLASS_INTERACTIVE, 0, 1, 101}};
    an_workload w;
    memset(&w, 0, sizeof(w));
    w.n_models = 1;
    w.models[0] = M1;
    w.n_jobs = 2;
    w.jobs = jobs;
    an_sim_result r;
    an_job_result jr[2];

    /* bus can feed both: each decodes at its own 50 GB/s -> 50 tok/s on a 1 GB model */
    CHECK(run(&wide, &w, "priority", &r, jr) == 0);
    CHECK(jr[0].decode_dev != jr[1].decode_dev);
    CHECK_NEAR(r.cls[0].tok_s_mean, 50.0, 1e-6);
    /* 60 GB/s shared by two devices that each want 50: 30 each -> 30 tok/s */
    CHECK(run(&tight, &w, "priority", &r, jr) == 0);
    CHECK(jr[0].decode_dev != jr[1].decode_dev);
    CHECK_NEAR(r.cls[0].tok_s_mean, 30.0, 1e-6);
    /* a lone job is not slowed by the shared bus */
    w.n_jobs = 1;
    CHECK(run(&tight, &w, "priority", &r, jr) == 0);
    CHECK_NEAR(r.cls[0].tok_s_mean, 50.0, 1e-6);
}

static void test_contention_gate(void)
{
    an_system s;
    load_sys(TWO("60"), &s);
    an_job jobs[2] = {{0.0, AN_CLASS_INTERACTIVE, 0, 1, 101}, {0.5, AN_CLASS_BACKGROUND, 0, 1, 51}};
    an_workload w;
    memset(&w, 0, sizeof(w));
    w.n_models = 1;
    w.models[0] = M1;
    w.n_jobs = 2;
    w.jobs = jobs;
    an_sim_result rp, rs;
    an_job_result jp[2], js[2];

    /* priority: background runs beside the chat on the other device and
     * takes bandwidth from it for 50 of its 100 decode steps:
     * 50 steps at 1/30 s + 50 steps at 1/50 s = 2.667 s -> 37.5 tok/s */
    CHECK(run(&s, &w, "priority", &rp, jp) == 0);
    CHECK(jp[0].decode_dev != jp[1].decode_dev);
    CHECK_NEAR(rp.cls[0].tok_s_mean, 37.5, 1e-6);
    /* slack: the gate holds the background job back, the chat keeps 50 tok/s */
    CHECK(run(&s, &w, "slack", &rs, js) == 0);
    CHECK_NEAR(rs.cls[0].tok_s_mean, 50.0, 1e-6);
    CHECK(js[1].t_first >= js[0].t_done - 1e-9); /* background started only after the chat finished */
    CHECK(js[0].t_done < jp[0].t_done);          /* chat finishes sooner ... */
    CHECK(js[1].t_done > jp[1].t_done);          /* ... and background pays for it */
}

static void test_backfill_choice(void)
{
    /* Two equal devices on a bus wide enough for both; only their power
     * differs. A background job goes to the efficient one (x). A second job
     * arriving while x is busy may use y only if y is not much less
     * efficient; otherwise it waits for x. */
#define PAIR(YPOWER)                                                                                          \
    "{\"storage_gbs\":1,\"domains\":[{\"id\":\"ram\",\"gib\":16,\"bandwidth_gbs\":100}],\"devices\":["         \
    "{\"id\":\"x\",\"kind\":\"npu\",\"domain\":\"ram\",\"bandwidth_gbs\":50,\"compute_gflops\":1000,"         \
    "\"precisions\":[\"int8\"],\"features\":[\"dynamic_shapes\"],\"power_active_w\":10},"                       \
    "{\"id\":\"y\",\"kind\":\"gpu\",\"domain\":\"ram\",\"bandwidth_gbs\":50,\"compute_gflops\":1000,"         \
    "\"precisions\":[\"int8\"],\"features\":[\"dynamic_shapes\"],\"power_active_w\":" YPOWER "}]}"
    an_system near, far;
    load_sys(PAIR("12"), &near); /* 1.2x the energy: acceptable */
    load_sys(PAIR("50"), &far);  /* 5x the energy: not acceptable */
#undef PAIR
    an_job jobs[2] = {{0.0, AN_CLASS_BACKGROUND, 0, 640, 50}, {0.5, AN_CLASS_BACKGROUND, 0, 640, 50}};
    an_workload w;
    memset(&w, 0, sizeof(w));
    w.n_models = 1;
    w.models[0] = M1;
    w.n_jobs = 2;
    w.jobs = jobs;
    an_sim_result r;
    an_job_result jr[2];

    CHECK(run(&near, &w, "slack", &r, jr) == 0);
    CHECK(jr[0].prefill_dev == 0 && jr[0].decode_dev == 0);
    CHECK(jr[1].prefill_dev == 1);         /* started on y, beside the first job ... */
    CHECK(jr[1].t_first < jr[0].t_done);
    CHECK(jr[1].decode_dev == 0);          /* ... and decodes on x: the cheapest placement that starts now */

    CHECK(run(&far, &w, "slack", &r, jr) == 0);
    CHECK(jr[0].prefill_dev == 0 && jr[1].prefill_dev == 0 && jr[1].decode_dev == 0); /* waited for x */
    CHECK(jr[1].t_first > jr[0].t_done);

    /* On a desktop the CPU is far slower than the GPU: queued background
     * jobs wait for the GPU instead of spilling onto the CPU. */
    an_system desk;
    char err[200];
    CHECK(an_profile_get("desktop-dgpu", &desk, err, sizeof(err)) == 0);
    an_job burst[4];
    for (int i = 0; i < 4; i++) {
        burst[i].t_arrive = 0.01 * i;
        burst[i].cls = AN_CLASS_BACKGROUND;
        burst[i].model = 0;
        burst[i].n_prompt = 2000;
        burst[i].n_out = 100;
    }
    an_job_result br[4];
    CHECK(an_model_builtin("small-3b-q4", &w.models[0]) == 0);
    w.n_jobs = 4;
    w.jobs = burst;
    CHECK(run(&desk, &w, "slack", &r, br) == 0);
    int gpu = an_system_find_device(&desk, "gpu0");
    for (int i = 0; i < 4; i++) CHECK(br[i].prefill_dev == gpu && br[i].decode_dev == gpu);
}

static void test_model_residency(void)
{
    /* Two 2 GB models. With 3 GiB only one fits, so A, B, A needs three
     * loads; with 8 GiB both stay resident and it needs two. */
    static const char *SMALL =
        "{\"storage_gbs\":1,\"domains\":[{\"id\":\"ram\",\"gib\":3,\"bandwidth_gbs\":100}],\"devices\":["
        "{\"id\":\"g\",\"kind\":\"gpu\",\"domain\":\"ram\",\"bandwidth_gbs\":50,\"compute_gflops\":1000,"
        "\"precisions\":[\"int8\"],\"features\":[\"dynamic_shapes\"]}]}";
    static const char *BIG =
        "{\"storage_gbs\":1,\"domains\":[{\"id\":\"ram\",\"gib\":8,\"bandwidth_gbs\":100}],\"devices\":["
        "{\"id\":\"g\",\"kind\":\"gpu\",\"domain\":\"ram\",\"bandwidth_gbs\":50,\"compute_gflops\":1000,"
        "\"precisions\":[\"int8\"],\"features\":[\"dynamic_shapes\"]}]}";
    an_system small, big;
    load_sys(SMALL, &small);
    load_sys(BIG, &big);
    an_job jobs[3] = {{0.0, AN_CLASS_INTERACTIVE, 0, 32, 5},
                      {0.1, AN_CLASS_INTERACTIVE, 1, 32, 5},
                      {0.2, AN_CLASS_INTERACTIVE, 0, 32, 5}};
    an_workload w;
    memset(&w, 0, sizeof(w));
    w.n_models = 2;
    w.models[0] = M1;
    w.models[0].params = 2e9;
    w.models[1] = w.models[0];
    w.n_jobs = 3;
    w.jobs = jobs;
    an_sim_result rs, rb;
    for (int po = 0; po < an_sched_policy_count(); po++) {
        const char *name = an_sched_policy_at(po)->name;
        CHECK(run(&small, &w, name, &rs, NULL) == 0);
        CHECK(run(&big, &w, name, &rb, NULL) == 0);
        CHECK(rs.completed == 3 && rb.completed == 3);
        CHECK(rs.makespan_s > 3 * 2.0);                           /* three 2 s loads */
        CHECK_NEAR(rs.makespan_s - rb.makespan_s, 2.0, 1e-6);     /* exactly one load more */
    }
}

/* Which model makes room for a new one? Three 2 GB models in memory for two.
 * Jobs are 10 s apart, so each is done before the next arrives, and the last
 * one shows by its waiting time whether its model was still there. */
static void test_eviction_order(void)
{
    static const struct {
        int n, model[5];
        int reload; /* is the last job's model gone by then? */
    } CASES[] = {
        {5, {0, 1, 0, 2, 0}, 0}, /* 1 was used longest ago: 0 stays */
        {5, {0, 1, 0, 2, 1}, 1}, /* ... and 1 went */
        {4, {0, 1, 2, 1}, 0},    /* now 0 was used longest ago: 1 stays */
        {4, {0, 1, 2, 0}, 1},    /* ... and 0 went */
    };
    an_system s;
    load_sys("{\"storage_gbs\":1,\"domains\":[{\"id\":\"ram\",\"gib\":5,\"bandwidth_gbs\":100}],\"devices\":["
             "{\"id\":\"g\",\"kind\":\"gpu\",\"domain\":\"ram\",\"bandwidth_gbs\":50,\"compute_gflops\":1000,"
             "\"precisions\":[\"int8\"],\"features\":[\"dynamic_shapes\"]}]}", &s);
    an_workload w;
    memset(&w, 0, sizeof(w));
    w.n_models = 3;
    for (int m = 0; m < 3; m++) {
        w.models[m] = M1;
        w.models[m].params = 2e9;
    }
    for (int po = 0; po < an_sched_policy_count(); po++)
        for (size_t c = 0; c < sizeof(CASES) / sizeof(CASES[0]); c++) {
            an_job jobs[5];
            an_job_result jr[5];
            an_sim_result r;
            int n = CASES[c].n;
            for (int i = 0; i < n; i++) {
                an_job jb = {10.0 * i, AN_CLASS_INTERACTIVE, CASES[c].model[i], 32, 5};
                jobs[i] = jb;
            }
            w.n_jobs = n;
            w.jobs = jobs;
            CHECK(run(&s, &w, an_sched_policy_at(po)->name, &r, jr) == 0);
            CHECK(r.completed == n);
            CHECK(jr[n - 1].t_done < 10.0 * n); /* the jobs really do not overlap */
            double first = jr[0].t_first - jobs[0].t_arrive, last = jr[n - 1].t_first - jobs[n - 1].t_arrive;
            CHECK_NEAR(first - last, CASES[c].reload ? 0.0 : 2.0, CASES[c].reload ? 1.0 : 1e-6);
            CHECK(CASES[c].reload ? last > 2.0 : last < 2.0); /* loading 2 GB takes 2 s */
        }
}

/* A device's own limit binds even when the domain has plenty of room. */
static void test_device_memory_limit(void)
{
#define GPU(GIB, LIMIT)                                                                                  \
    "{\"storage_gbs\":1,\"domains\":[{\"id\":\"ram\",\"gib\":" GIB ",\"bandwidth_gbs\":100}],\"devices\":[" \
    "{\"id\":\"g\",\"kind\":\"gpu\",\"domain\":\"ram\",\"mem_limit_gib\":" LIMIT ",\"bandwidth_gbs\":50,"  \
    "\"compute_gflops\":1000,\"precisions\":[\"int8\"],\"features\":[\"dynamic_shapes\"]}]}"
    an_system full, limited, roomy;
    load_sys(GPU("3", "3"), &full);
    load_sys(GPU("32", "3"), &limited);
    load_sys(GPU("32", "8"), &roomy);
#undef GPU
    an_job jobs[4] = {{0.0, AN_CLASS_INTERACTIVE, 0, 32, 5},
                      {0.1, AN_CLASS_INTERACTIVE, 1, 32, 5},
                      {0.2, AN_CLASS_BACKGROUND, 0, 32, 5},
                      {0.3, AN_CLASS_INTERACTIVE, 1, 32, 5}};
    an_workload w;
    memset(&w, 0, sizeof(w));
    w.n_models = 2;
    w.models[0] = M1;
    w.models[0].params = 2e9;
    w.models[1] = w.models[0];
    w.n_jobs = 4;
    w.jobs = jobs;
    for (int po = 0; po < an_sched_policy_count(); po++) {
        const char *name = an_sched_policy_at(po)->name;
        an_sim_result a, b, c;
        CHECK(run(&full, &w, name, &a, NULL) == 0 && a.completed == 4);
        CHECK(run(&limited, &w, name, &b, NULL) == 0 && b.completed == 4);
        CHECK(run(&roomy, &w, name, &c, NULL) == 0 && c.completed == 4);
        CHECK(a.makespan_s == b.makespan_s);        /* 3 GiB is 3 GiB, whoever sets the limit */
        CHECK(b.makespan_s > c.makespan_s + 1.999); /* and 8 GiB saves at least one 2 s load */
    }

    /* Two equal devices, each allowed one 1 GB model. Both use model 0 at
     * once: one load serves both. Then model 1 pushes model 0 off x, but y
     * still has it, so going back to model 0 takes no load. */
    an_system two;
    load_sys("{\"storage_gbs\":1,\"domains\":[{\"id\":\"ram\",\"gib\":16,\"bandwidth_gbs\":100}],\"devices\":["
             "{\"id\":\"x\",\"kind\":\"gpu\",\"domain\":\"ram\",\"mem_limit_gib\":1.5,\"bandwidth_gbs\":50,"
             "\"compute_gflops\":1000,\"precisions\":[\"int8\"],\"features\":[\"dynamic_shapes\"]},"
             "{\"id\":\"y\",\"kind\":\"npu\",\"domain\":\"ram\",\"mem_limit_gib\":1.5,\"bandwidth_gbs\":50,"
             "\"compute_gflops\":1000,\"precisions\":[\"int8\"],\"features\":[\"dynamic_shapes\"]}]}", &two);
    an_job seq[4] = {{0.0, AN_CLASS_INTERACTIVE, 0, 32, 50},
                     {0.0, AN_CLASS_INTERACTIVE, 0, 32, 50},
                     {20.0, AN_CLASS_INTERACTIVE, 1, 32, 5},
                     {40.0, AN_CLASS_INTERACTIVE, 0, 32, 5}};
    an_job_result jr[4];
    an_sim_result r;
    w.models[0] = w.models[1] = M1;
    w.jobs = seq;
    CHECK(run(&two, &w, "fifo", &r, jr) == 0 && r.completed == 4);
    CHECK(jr[0].prefill_dev != jr[1].prefill_dev);
    CHECK(jr[0].t_first < 1.5 && jr[1].t_first < 1.5); /* loading takes 1 s, and only once */
    CHECK(jr[2].prefill_dev == 0 && jr[2].t_first - 20.0 > 1.0);
    CHECK(jr[3].prefill_dev == 0 && jr[3].t_first - 40.0 < 0.5);

    /* Tight limits on a shared bus with more models than fit: everything
     * still finishes, and no limit is ever exceeded (the run would fail). */
    for (uint64_t seed = 1; seed <= 8; seed++) {
        an_job many[60];
        uint64_t x = seed * 7919;
        for (int i = 0; i < 60; i++) {
            x = x * 6364136223846793005ull + 1442695040888963407ull;
            an_job jb = {0.05 * i, (an_class)((x >> 40) & 1), (int)((x >> 33) % 4), 1 + (int)((x >> 20) % 300),
                         1 + (int)((x >> 50) % 40)};
            many[i] = jb;
        }
        an_workload mix;
        memset(&mix, 0, sizeof(mix));
        mix.n_models = 4;
        for (int m = 0; m < 4; m++) {
            mix.models[m] = M1;
            mix.models[m].params = 1e9 + 1e8 * m;
        }
        mix.n_jobs = 60;
        mix.jobs = many;
        for (int po = 0; po < an_sched_policy_count(); po++) {
            CHECK(run(&two, &mix, an_sched_policy_at(po)->name, &r, NULL) == 0);
            CHECK(r.completed == 60);
        }
    }
}

/* A percentile is the smallest measured value that enough of the sample does
 * not exceed. Checked against the jobs themselves, by counting. */
static void test_percentiles(void)
{
    enum { N = 20 };
    an_system s;
    load_sys(ONE, &s);
    an_job jobs[N];
    an_job_result jr[N];
    an_workload w;
    an_sim_result r;
    memset(&w, 0, sizeof(w));
    w.n_models = 1;
    w.models[0] = M1;
    w.jobs = jobs;
    for (int n = 1; n <= N; n++) {
        for (int i = 0; i < n; i++) { /* spaced out; lengths all differ and are not in order */
            an_job jb = {10.0 * i, AN_CLASS_INTERACTIVE, 0, 20 + 10 * ((i * 7) % N), 5 + 3 * ((i * 3) % N)};
            jobs[i] = jb;
        }
        w.n_jobs = n;
        CHECK(run(&s, &w, "fifo", &r, jr) == 0 && r.completed == n);
        const an_class_stats *st = &r.cls[AN_CLASS_INTERACTIVE];
        const double got[3] = {st->ttft_p50, st->ttft_p95, st->done_p95};
        const int pct[3] = {50, 95, 95};
        for (int k = 0; k < 3; k++) {
            int below = 0, upto = 0;
            for (int i = 0; i < n; i++) {
                double v = (k < 2 ? jr[i].t_first : jr[i].t_done) - jobs[i].t_arrive;
                below += v < got[k];
                upto += v <= got[k];
            }
            CHECK(upto == below + 1);        /* it is one of the measured values */
            CHECK(100 * upto >= pct[k] * n); /* enough jobs are at or under it, */
            CHECK(100 * below < pct[k] * n); /* and any smaller value has too few */
        }
    }
}

static void test_unplaceable_and_bad_input(void)
{
    an_system s;
    char err[200];
    load_sys(ONE, &s);
    an_job jobs[2] = {{0.0, AN_CLASS_INTERACTIVE, 0, 64, 10}, {1.0, AN_CLASS_BACKGROUND, 1, 64, 10}};
    an_workload w;
    memset(&w, 0, sizeof(w));
    w.n_models = 2;
    w.models[0] = M1;
    w.models[1] = M1;
    w.models[1].params = 4e10; /* 40 GB: fits nowhere */
    w.n_jobs = 2;
    w.jobs = jobs;
    an_sim_result r;
    for (int po = 0; po < an_sched_policy_count(); po++) {
        CHECK(run(&s, &w, an_sched_policy_at(po)->name, &r, NULL) == 0);
        CHECK(r.completed == 1 && r.unplaceable == 1);
    }
    /* invalid workloads are refused, not simulated */
    jobs[0].model = 5;
    CHECK(an_sim_run(&s, &w, an_sched_policy_by_name("fifo"), NULL, &r, err, sizeof(err)) != 0);
    jobs[0].model = 0;
    jobs[0].n_prompt = 0;
    CHECK(an_sim_run(&s, &w, an_sched_policy_by_name("fifo"), NULL, &r, err, sizeof(err)) != 0);
    jobs[0].n_prompt = 64;
    jobs[0].t_arrive = -1.0;
    CHECK(an_sim_run(&s, &w, an_sched_policy_by_name("fifo"), NULL, &r, err, sizeof(err)) != 0);
    jobs[0].t_arrive = 0.0;
    /* an empty workload is fine */
    w.n_jobs = 0;
    CHECK(an_sim_run(&s, &w, an_sched_policy_by_name("slack"), NULL, &r, err, sizeof(err)) == 0);
    CHECK(r.completed == 0 && r.makespan_s == 0.0);
    CHECK(an_sched_policy_by_name("nope") == NULL);
}

static void test_overload_does_not_stall(void)
{
    /* far more work than the machine can do in the arrival window */
    an_system s;
    char err[200];
    CHECK(an_profile_get("laptop-unified", &s, err, sizeof(err)) == 0);
    an_workload w;
    an_workload_spec spec;
    memset(&w, 0, sizeof(w));
    w.n_models = 2;
    CHECK(an_model_builtin("chat-8b-q4", &w.models[0]) == 0);
    CHECK(an_model_builtin("small-3b-q4", &w.models[1]) == 0);
    an_workload_spec_default(&spec);
    spec.seed = 9;
    spec.duration_s = 120.0;
    spec.i_rate_hz = 0.5;
    spec.b_rate_hz = 0.5;
    CHECK(an_workload_generate(&spec, &w, err, sizeof(err)) == 0);
    for (int po = 0; po < an_sched_policy_count(); po++) {
        an_sim_result r;
        CHECK(run(&s, &w, an_sched_policy_at(po)->name, &r, NULL) == 0);
        CHECK(r.completed == w.n_jobs);
        CHECK(r.makespan_s > spec.duration_s);
    }
    an_workload_free(&w);
}

static void test_workloads(void)
{
    char err[200];
    an_workload a, b, c;
    an_workload_spec spec;
    memset(&a, 0, sizeof(a));
    a.n_models = 2;
    an_model_builtin("chat-8b-q4", &a.models[0]);
    an_model_builtin("small-3b-q4", &a.models[1]);
    b = a;
    c = a;
    an_workload_spec_default(&spec);
    spec.duration_s = 2000.0;
    CHECK(an_workload_generate(&spec, &a, err, sizeof(err)) == 0);
    CHECK(an_workload_generate(&spec, &b, err, sizeof(err)) == 0);
    spec.seed = 2;
    CHECK(an_workload_generate(&spec, &c, err, sizeof(err)) == 0);
    CHECK(a.n_jobs == b.n_jobs && memcmp(a.jobs, b.jobs, (size_t)a.n_jobs * sizeof(an_job)) == 0);
    CHECK(a.n_jobs != c.n_jobs || memcmp(a.jobs, c.jobs, (size_t)a.n_jobs * sizeof(an_job)) != 0);
    /* 2000 s at 1/40 + 1/30 per second is about 117 arrivals */
    CHECK(a.n_jobs > 75 && a.n_jobs < 165);
    for (int i = 0; i < a.n_jobs; i++) {
        const an_job *j = &a.jobs[i];
        CHECK(j->t_arrive >= 0.0 && j->t_arrive < 2000.0);
        if (i) CHECK(a.jobs[i - 1].t_arrive <= j->t_arrive);
        if (j->cls == AN_CLASS_INTERACTIVE) CHECK(j->model == 0 && j->n_prompt >= 200 && j->n_prompt <= 2000 && j->n_out >= 100 && j->n_out <= 400);
        else CHECK(j->model == 1 && j->n_prompt >= 1000 && j->n_prompt <= 4000 && j->n_out >= 50 && j->n_out <= 200);
    }
    an_workload_free(&a);
    an_workload_free(&b);
    an_workload_free(&c);
    spec.duration_s = -1;
    CHECK(an_workload_generate(&spec, &a, err, sizeof(err)) != 0);
    spec.duration_s = 10;
    spec.b_model = 7;
    CHECK(an_workload_generate(&spec, &a, err, sizeof(err)) != 0);

    /* trace files */
    const char *good = "{\"models\":[\"tiny-1b-q8\",{\"name\":\"mine\",\"params\":2e9,\"bits\":8,\"n_layers\":12,\"d_model\":1024}],"
                       "\"jobs\":[{\"t\":0,\"class\":\"interactive\",\"model\":\"mine\",\"prompt\":100,\"out\":20},"
                       "{\"t\":1.5,\"class\":\"background\",\"model\":0,\"prompt\":300,\"out\":5}]}";
    an_jdoc *d = an_json_parse(good, strlen(good), err, sizeof(err));
    CHECK(d && an_workload_from_json(an_jdoc_root(d), NULL, &a, err, sizeof(err)) == 0);
    CHECK(a.n_models == 2 && a.n_jobs == 2 && a.jobs[0].model == 1 && a.jobs[1].model == 0);
    CHECK(a.jobs[1].cls == AN_CLASS_BACKGROUND && a.jobs[1].t_arrive == 1.5 && a.models[1].kv_bits == 16);
    an_workload_free(&a);
    an_jdoc_free(d);
    const char *bad[] = {"{\"models\":[],\"jobs\":[]}",
                         "{\"models\":[\"nope\"],\"jobs\":[]}",
                         "{\"models\":[\"tiny-1b-q8\"],\"jobs\":[{\"t\":0,\"class\":\"urgent\",\"model\":0,\"prompt\":1,\"out\":1}]}",
                         "{\"models\":[\"tiny-1b-q8\"],\"jobs\":[{\"t\":0,\"class\":\"interactive\",\"model\":3,\"prompt\":1,\"out\":1}]}",
                         "{\"models\":[\"tiny-1b-q8\"],\"jobs\":[{\"t\":0,\"class\":\"interactive\",\"model\":0,\"prompt\":0,\"out\":1}]}",
                         "{\"models\":[\"tiny-1b-q8\"],\"jobs\":[{\"class\":\"interactive\",\"model\":0,\"prompt\":1,\"out\":1}]}"};
    for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
        d = an_json_parse(bad[i], strlen(bad[i]), err, sizeof(err));
        CHECK(d != NULL);
        CHECK(an_workload_from_json(an_jdoc_root(d), NULL, &a, err, sizeof(err)) != 0);
        an_jdoc_free(d);
    }
}

int main(void)
{
    test_single_job_matches_plan();
    test_invariants();
    test_preemption();
    test_bandwidth_contention();
    test_contention_gate();
    test_backfill_choice();
    test_model_residency();
    test_eviction_order();
    test_device_memory_limit();
    test_percentiles();
    test_unplaceable_and_bad_input();
    test_overload_does_not_stall();
    test_workloads();
    return t_report("sched");
}
