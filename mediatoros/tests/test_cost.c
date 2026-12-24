#include "mediatoros/cost.h"
#include "mediatoros/sched.h"
#include "t.h"

#include <math.h>

static int near(double a, double b, double tol) { return fabs(a - b) <= tol * fabs(b) + 1e-15; }

static double wobble(int i) { return 1.0 + 0.04 * (((i * 7919) % 101) / 50.0 - 1.0); } /* within 4%, no pattern */

/* ---------- a runtime whose steps take exactly known times --------------- */

static double g_clock, g_wait, g_p[3], g_d[2], g_noise;
static int g_ctx = 600, g_steps, g_sessions, g_open, g_fail_at;
static double fake_now(void) { return g_clock; }

typedef struct {
    int pos;
} fake_session;
static fake_session g_s[4];

static void *f_new(void *model)
{
    (void)model;
    g_open++;
    g_sessions++;
    fake_session *s = &g_s[g_sessions % 4];
    s->pos = 0;
    return s;
}
static void f_free(void *s)
{
    (void)s;
    g_open--;
}
static int f_eval(void *session, const int32_t *tok, int n)
{
    fake_session *s = (fake_session *)session;
    for (int i = 0; i < n; i++)
        if (tok[i] < 0 || tok[i] >= 50) return -1;
    if (s->pos + n > g_ctx || ++g_steps == g_fail_at) return -1;
    double t = n > 1 ? g_p[0] + g_p[1] * n + g_p[2] * n * s->pos : g_d[0] + g_d[1] * s->pos;
    if (g_sessions == 1) t *= 50; /* a cold start */
    if (g_noise > 0) t *= wobble(g_steps) * (g_steps % 13 == 0 ? 3.0 : 1.0); /* and now and then a hiccup */
    g_clock += t * 0.6;
    g_wait = t * 0.3;
    s->pos += n;
    return 0;
}
static int f_next(void *session)
{
    (void)session;
    g_clock += g_wait; /* as on a GPU, where asking for the result is what takes time */
    g_wait = 0;
    return 1;
}
static int f_vocab(const void *m) { return m ? 50 : 0; }
static int f_ctx(const void *m) { return m ? g_ctx : 0; }
static void f_describe(const void *m, an_model *out)
{
    (void)m;
    an_model d = {"toy", 1e9, 4, 10, 1000, 16, 0, 0};
    *out = d;
}
static const an_backend FAKE = {"fake", f_new, f_free, f_eval, f_next, f_vocab, f_ctx, f_describe, NULL, NULL, NULL};

static void setup(double noise)
{
    g_clock = 100;
    g_p[0] = 2e-3, g_p[1] = 5e-4, g_p[2] = 1e-6;
    g_d[0] = 8e-3, g_d[1] = 2e-6;
    g_noise = noise;
    g_steps = g_sessions = g_open = g_fail_at = 0;
}

static void test_fit(void)
{
    an_cost_sample s[60];
    an_cost c;
    int n = 0;
    /* exact times give the exact line */
    for (int i = 0; i < 40; i++) {
        s[n].decode = i % 2;
        s[n].n_tokens = i % 2 ? 1 : 8 << (i / 2 % 4);
        s[n].n_ctx = i * 13;
        s[n].seconds = i % 2 ? 0.01 + 3e-5 * s[n].n_ctx : 0.002 + 1e-3 * s[n].n_tokens + 2e-6 * s[n].n_tokens * s[n].n_ctx;
        n++;
    }
    memset(&c, 0, sizeof(c));
    CHECK(an_cost_fit(s, n, &c) == 0);
    CHECK(near(c.prefill[0], 0.002, 1e-6) && near(c.prefill[1], 1e-3, 1e-6) && near(c.prefill[2], 2e-6, 1e-6));
    CHECK(near(c.decode[0], 0.01, 1e-6) && near(c.decode[1], 3e-5, 1e-6) && c.error < 1e-9);
    /* small and large steps count alike, so noise does not ruin the small ones */
    for (int i = 0; i < n; i++) s[i].seconds *= wobble(i);
    CHECK(an_cost_fit(s, n, &c) == 0 && c.error > 0.002 && c.error < 0.04);
    for (int i = 0; i < n; i++) {
        double p = s[i].decode ? c.decode[0] + c.decode[1] * s[i].n_ctx
                               : c.prefill[0] + c.prefill[1] * s[i].n_tokens + c.prefill[2] * s[i].n_tokens * s[i].n_ctx;
        CHECK(near(p, s[i].seconds, 0.09));
    }
    /* times that fall with length would give a negative factor: held at zero */
    for (int i = 0; i < n; i++) s[i].seconds = s[i].decode ? 0.02 - 1e-5 * s[i].n_ctx : 0.05 - 1e-4 * s[i].n_tokens;
    CHECK(an_cost_fit(s, n, &c) == 0);
    CHECK(c.decode[1] == 0 && c.decode[0] > 0.01 && c.decode[0] < 0.02);
    CHECK(c.prefill[0] >= 0 && c.prefill[1] >= 0 && c.prefill[2] >= 0);
    /* not enough to go on */
    CHECK(an_cost_fit(s, 1, &c) != 0 && an_cost_fit(s, 0, &c) != 0);
    for (int i = 0; i < n; i++) s[i].decode = 0;
    CHECK(an_cost_fit(s, n, &c) != 0);
    s[3].seconds = 0;
    CHECK(an_cost_fit(s, n, &c) != 0);
}

static void test_measure(void)
{
    an_cost c;
    an_cost_opts o = {32, 0, 60.0, fake_now};
    char err[200];
    int model = 1;
    setup(0);
    CHECK(an_cost_measure(&FAKE, &model, &o, &c, err, sizeof(err)) == 0);
    CHECK(near(c.prefill[0], 0.9 * 2e-3, 1e-5) && near(c.prefill[1], 0.9 * 5e-4, 1e-5) && near(c.prefill[2], 0.9e-6, 1e-4));
    CHECK(near(c.decode[0], 0.9 * 8e-3, 1e-5) && near(c.decode[1], 0.9 * 2e-6, 1e-4));
    CHECK(strcmp(c.backend, "fake") == 0 && strcmp(c.model.name, "toy") == 0 && g_open == 0);
    /* hiccups in single steps do not count, being different ones each round */
    setup(1);
    CHECK(an_cost_measure(&FAKE, &model, &o, &c, err, sizeof(err)) == 0);
    CHECK(near(c.prefill[1], 0.9 * 5e-4, 0.05) && near(c.decode[0], 0.9 * 8e-3, 0.05) && c.error < 0.05);
    /* it stops in time: with little of it, one round and no more */
    setup(0);
    int full;
    o.seconds = 1e-6;
    CHECK(an_cost_measure(&FAKE, &model, &o, &c, err, sizeof(err)) == 0 && g_sessions == 2);
    full = g_steps;
    setup(0);
    o.seconds = 1e9;
    CHECK(an_cost_measure(&FAKE, &model, &o, &c, err, sizeof(err)) == 0 && g_sessions > 6 && g_steps > 6 * (full - 4));
    /* a step that fails ends it, with nothing left open */
    setup(0);
    g_fail_at = 20;
    CHECK(an_cost_measure(&FAKE, &model, &o, &c, err, sizeof(err)) != 0 && strstr(err, "failed") && g_open == 0);
    o.max_ctx = 10;
    CHECK(an_cost_measure(&FAKE, &model, &o, &c, err, sizeof(err)) != 0 && strstr(err, "too few"));
    /* a very long context is measured along its whole length */
    setup(1);
    g_ctx = 200000;
    o.max_ctx = 200000;
    o.seconds = 1e-6;
    CHECK(an_cost_measure(&FAKE, &model, &o, &c, err, sizeof(err)) == 0);
    CHECK(near(c.decode[0] + c.decode[1] * 150000, 0.9 * (8e-3 + 2e-6 * 150000), 0.1) && near(c.prefill[2], 0.9e-6, 0.1));
    g_ctx = 600;
    /* and a real one, on the real clock */
    an_ref_cfg cfg = {128, 64, 2, 4, 256};
    an_ref_model *m = an_ref_model_create(&cfg, 9, err, sizeof(err));
    an_cost_opts quick = {0, 0, 0.3, NULL};
    CHECK(m && an_cost_measure(&AN_BACKEND_REF, m, &quick, &c, err, sizeof(err)) == 0);
    CHECK(c.decode[0] + 128 * c.decode[1] > 1e-7 && c.decode[0] + 128 * c.decode[1] < 1.0);
    an_ref_model_free(m);
}

static an_cost toy_cost(const char *dev, const char *name)
{
    an_cost c;
    memset(&c, 0, sizeof(c));
    an_strlcpy(c.device, dev, sizeof(c.device));
    an_strlcpy(c.device_name, name, sizeof(c.device_name));
    an_strlcpy(c.backend, "fake", sizeof(c.backend));
    f_describe(NULL, &c.model);
    c.prefill[0] = 0.1, c.prefill[1] = 0.01, c.prefill[2] = 1e-5;
    c.decode[0] = 0.05, c.decode[1] = 1e-4;
    c.error = 0.03;
    return c;
}

static int load(const char *json, an_cost_book *b)
{
    char err[200];
    an_jdoc *d = an_json_parse(json, strlen(json), err, sizeof(err));
    int rc = d ? an_cost_book_from_json(an_jdoc_root(d), b, err, sizeof(err)) : -2;
    an_jdoc_free(d);
    return rc;
}

static void test_book(void)
{
    static an_cost_book b, back;
    an_system s;
    char err[200];
    CHECK(an_profile_get("laptop-unified", &s, err, sizeof(err)) == 0);
    an_cost cpu = toy_cost("cpu0", s.dev[0].name), gpu = toy_cost("gpu0", s.dev[1].name);
    CHECK(an_cost_book_put(&b, &cpu) == 0 && an_cost_book_put(&b, &gpu) == 0 && b.n == 2);
    cpu.decode[0] = 0.06;
    CHECK(an_cost_book_put(&b, &cpu) == 0 && b.n == 2 && b.e[0].decode[0] == 0.06); /* replaced */
    /* the same name with other weights is another model */
    an_cost other = cpu;
    other.model.bits = 8;
    CHECK(an_cost_book_put(&b, &other) == 0 && b.n == 3);

    an_sb sb;
    an_sb_init(&sb);
    an_cost_book_to_json(&b, &sb);
    CHECK(sb.buf && load(sb.buf, &back) == 0 && back.n == 3);
    for (int i = 0; i < 3 && i < back.n; i++) CHECK(memcmp(&b.e[i].prefill, &back.e[i].prefill, sizeof(b.e[i].prefill)) == 0 &&
        memcmp(&b.e[i].decode, &back.e[i].decode, sizeof(b.e[i].decode)) == 0 && strcmp(b.e[i].device_name, back.e[i].device_name) == 0 &&
        b.e[i].model.bits == back.e[i].model.bits && back.e[i].error == 0.03);
    an_sb_free(&sb);
#define ENTRY(dev, pre, dec) "{\"costs\":[{" dev "\"model\":{\"name\":\"m\",\"params\":1e9,\"bits\":4,\"n_layers\":1,\"d_model\":8},\"prefill_s\":" pre ",\"decode_s\":" dec "}]}"
    CHECK(load(ENTRY("\"device\":\"cpu0\",", "[0,1,0]", "[1,0]"), &back) == 0 && back.n == 1);
    CHECK(load(ENTRY("", "[0,1,0]", "[1,0]"), &back) == -1 && back.n == 0);
    CHECK(load(ENTRY("\"device\":\"cpu0\",", "[0,1]", "[1,0]"), &back) == -1);
    CHECK(load(ENTRY("\"device\":\"cpu0\",", "[0,-1,2]", "[1,0]"), &back) == -1);
    CHECK(load(ENTRY("\"device\":\"cpu0\",", "[0,1,0]", "[0,0]"), &back) == -1);
    CHECK(load("{\"costs\":3}", &back) == -1 && load("[]", &back) == -1);

    /* only for the machine they were measured on */
    CHECK(an_system_use_costs(&s, &b, err, sizeof(err)) == 0 && s.costs == &b);
    an_system wrong;
    CHECK(an_profile_get("desktop-dgpu", &wrong, err, sizeof(err)) == 0);
    CHECK(an_system_use_costs(&wrong, &b, err, sizeof(err)) != 0 && strstr(err, "different device") && !wrong.costs);
    CHECK(an_profile_get("sbc-npu", &wrong, err, sizeof(err)) == 0);
    an_cost_book only_gpu = {1, {gpu}};
    CHECK(an_system_use_costs(&wrong, &only_gpu, err, sizeof(err)) != 0 && strstr(err, "no gpu0"));

    an_model m;
    CHECK(an_model_find(&s, "toy", &m) == 0 && m.n_layers == 10 && an_model_find(&s, "chat-8b-q4", &m) == 0);
    CHECK(an_model_find(&s, "nothing", &m) != 0 && an_model_find(NULL, "chat-8b-q4", &m) == 0 && an_model_find(&s, NULL, &m) != 0);
}

/* What the planner and the simulator make of them. */
static void test_use(void)
{
    static an_cost_book b;
    an_system s;
    char err[200];
    an_model toy, eight;
    an_placement p;
    CHECK(an_profile_get("laptop-unified", &s, err, sizeof(err)) == 0);
    an_cost cpu = toy_cost("cpu0", s.dev[0].name);
    toy = eight = cpu.model;
    eight.bits = 8;
    CHECK(an_cost_book_put(&b, &cpu) == 0 && an_system_use_costs(&s, &b, err, sizeof(err)) == 0);
    /* 100 tokens in chunks of 64 and 36, then 4 more steps */
    double pre = (0.1 + 0.64) + (0.1 + 0.36 + 1e-5 * 36 * 64), dec = 4 * 0.05 + 1e-4 * (101 + 102 + 103 + 104);
    CHECK(an_plan_eval(&s, &toy, 100, 5, 0, 0, 64, &p) == 0 && p.measured == 1);
    CHECK(near(p.prefill_s, pre, 1e-9) && near(p.decode_s, dec, 1e-9));
    CHECK(an_plan_eval(&s, &toy, 100, 5, 0, 1, 64, &p) == 0 && p.measured == 0 && near(p.prefill_s, pre, 1e-9) && p.decode_s < dec);
    CHECK(an_plan_eval(&s, &eight, 100, 5, 0, 0, 64, &p) == 0 && p.measured == 0 && p.prefill_s < pre * 0.9); /* the formula */

    /* the simulator takes as long */
    an_job job[2] = {{0, AN_CLASS_INTERACTIVE, 0, 100, 5}, {0, AN_CLASS_BACKGROUND, 0, 100, 5}};
    an_workload w;
    memset(&w, 0, sizeof(w));
    w.n_models = 1;
    w.models[0] = toy;
    w.n_jobs = 1;
    w.jobs = job;
    an_job_result res[2];
    an_sim_opts so = {64, res};
    an_sim_result r;
    s.n_devices = 1;
    CHECK(an_sim_run(&s, &w, an_sched_policy_by_name("fifo"), &so, &r, err, sizeof(err)) == 0);
    double load_s = an_cost_load_s(&toy, &s);
    CHECK(near(res[0].t_first, load_s + pre, 1e-9) && near(res[0].t_done, load_s + pre + dec, 1e-9));

    /* sharing the bus: a step that reads 0.5 GB in 50 ms needs 10 GB/s, so
     * with 15 to share, two of them take a third longer */
    an_device d = s.dev[0];
    an_work k = an_step_decode(&s, 0, &toy, 0);
    CHECK(near(an_work_bw_demand_gbs(k, &d), 10.0, 1e-9) && near(an_work_seconds(k, &d, 10.0), 0.05, 1e-9));
    CHECK(near(an_work_seconds(k, &d, 7.5), 0.05 * 10 / 7.5, 1e-9) && near(an_work_seconds(k, &d, 60), 0.05, 1e-9));
    /* measured faster than the bandwidth seems to allow: the clock is right */
    b.e[0].decode[0] = 0.001;
    k = an_step_decode(&s, 0, &toy, 0);
    CHECK(near(an_work_bw_demand_gbs(k, &d), d.bandwidth_gbs, 1e-9) && near(an_work_seconds(k, &d, d.bandwidth_gbs), 0.001, 1e-9));
}

int main(void)
{
    test_fit();
    test_measure();
    test_book();
    test_use();
    return t_report("cost");
}
