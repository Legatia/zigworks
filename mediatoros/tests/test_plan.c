/* Placement checked against numbers worked out by hand.
 *
 * Machine: one 16 GiB memory domain at 100 GB/s with three devices
 *   A: 200 GFLOPS, 20 GB/s, 10 W   (balanced)
 *   B:  10 GFLOPS, 100 GB/s, 1 W   (bandwidth-rich, compute-poor)
 *   C: 2000 GFLOPS,  5 GB/s, 2 W   (compute-rich, bandwidth-poor)
 * Model: 1e9 weights at 8 bits (1e9 bytes), 10 layers, width 1000.
 */
#include "mediatoros/plan.h"
#include "t.h"

static const char *SYS =
    "{\"name\":\"t\",\"domains\":[{\"id\":\"ram\",\"gib\":16,\"bandwidth_gbs\":100}],\"devices\":["
    "{\"id\":\"A\",\"kind\":\"gpu\",\"domain\":\"ram\",\"bandwidth_gbs\":20,\"compute_gflops\":200,"
    "\"precisions\":[\"fp32\",\"int8\"],\"features\":[\"dynamic_shapes\"],\"power_active_w\":10},"
    "{\"id\":\"B\",\"kind\":\"cpu\",\"domain\":\"ram\",\"bandwidth_gbs\":100,\"compute_gflops\":10,"
    "\"precisions\":[\"fp32\",\"int8\"],\"features\":[\"dynamic_shapes\"],\"power_active_w\":1},"
    "{\"id\":\"C\",\"kind\":\"npu\",\"domain\":\"ram\",\"mem_limit_gib\":2,\"bandwidth_gbs\":5,\"compute_gflops\":2000,"
    "\"precisions\":[\"int8\"],\"features\":[],\"power_active_w\":2}]}";

enum { A = 0, B = 1, C = 2 };

int main(void)
{
    char err[200];
    an_system s;
    an_jdoc *d = an_json_parse(SYS, strlen(SYS), err, sizeof(err));
    CHECK(d && an_system_from_json(an_jdoc_root(d), &s, err, sizeof(err)) == 0);
    an_jdoc_free(d);

    an_model m = {"m", 1e9, 8, 10, 1000, 16, 1, 0};
    CHECK(an_model_validate(&m, err, sizeof(err)) == 0);
    CHECK(an_model_weight_bytes(&m) == 1000000000u);
    CHECK(an_model_kv_bytes(&m, 139) == 139u * 40000u); /* 2 * 10 layers * 1000 wide * 2 bytes */
    CHECK(an_model_precision(&m) == AN_PREC_INT8);

    /* work and the roofline */
    an_work wd = an_work_decode(&m, 128);
    CHECK_NEAR(wd.flops, 2e9 + 4e4 * 129.0, 1e-12);
    CHECK_NEAR(wd.bytes, 1e9, 1e-12);
    an_work wp = an_work_prefill(&m, 64, 0);
    CHECK_NEAR(wp.flops, 1.28e11 + 4e4 * 2080.0, 1e-12);
    CHECK_NEAR(an_work_seconds(wd, &s.dev[A], 20.0), 0.05, 1e-9);                       /* memory-bound */
    CHECK_NEAR(an_work_seconds(wd, &s.dev[B], 100.0), (2e9 + 4e4 * 129.0) / 1e10, 1e-9); /* compute-bound */
    CHECK_NEAR(an_work_seconds(wd, &s.dev[A], 10.0), 0.1, 1e-9);                         /* half the bandwidth */
    CHECK_NEAR(an_work_bw_demand_gbs(wd, &s.dev[A]), 20.0, 1e-9);                        /* wants all it can draw */
    CHECK(an_work_bw_demand_gbs(wd, &s.dev[B]) < 6.0);                                   /* compute-bound: ~5 GB/s */
    CHECK_NEAR(an_cost_load_s(&m, &s), 1.0, 1e-9);

    /* one placement, by hand: prefill on C, decode on A */
    an_placement p;
    CHECK(an_plan_eval(&s, &m, 128, 11, C, A, 64, &p) == 0);
    CHECK_NEAR(p.prefill_s, 0.4, 1e-9);       /* two chunks, each held at the 0.2 s memory floor */
    CHECK_NEAR(p.decode_s, 0.5, 1e-9);        /* ten tokens at 0.05 s */
    CHECK_NEAR(p.total_s, 0.9, 1e-9);
    CHECK_NEAR(p.decode_tok_s, 20.0, 1e-9);
    CHECK_NEAR(p.energy_j, 2.0 * 0.4 + 10.0 * 0.5, 1e-9);
    CHECK(p.mem_bytes == 1000000000u + 139u * 40000u);
    CHECK(an_plan_eval(&s, &m, 128, 11, A, A, 64, &p) == 0);
    CHECK_NEAR(p.prefill_s, 0.640416 + 0.6412352, 1e-9);
    CHECK_NEAR(p.total_s, 1.7816512, 1e-9);
    /* a single output token needs no decode steps */
    CHECK(an_plan_eval(&s, &m, 64, 1, A, A, 64, &p) == 0);
    CHECK(p.decode_s == 0.0 && p.decode_tok_s == 0.0);
    CHECK_NEAR(p.prefill_s, 0.640416, 1e-9);

    /* ranking */
    an_placement out[16];
    an_plan_opts o = {1, AN_OBJ_LATENCY, 64};
    int n = an_plan(&s, &m, 128, 11, &o, out, 16);
    CHECK(n == 9); /* three devices, one domain, all feasible */
    CHECK(out[0].prefill_dev == C && out[0].decode_dev == A);
    for (int i = 1; i < n; i++) CHECK(out[i - 1].total_s <= out[i].total_s);
    o.allow_split = 0;
    n = an_plan(&s, &m, 128, 11, &o, out, 16);
    CHECK(n == 3 && out[0].prefill_dev == A && out[0].decode_dev == A);
    o.allow_split = 1;
    o.objective = AN_OBJ_ENERGY;
    n = an_plan(&s, &m, 128, 11, &o, out, 16);
    /* cheapest: prefill on C (2 W for 0.4 s), decode on B (1 W for ten compute-bound tokens) */
    CHECK(n == 9 && out[0].prefill_dev == C && out[0].decode_dev == B);
    CHECK_NEAR(out[0].energy_j, 0.8 + 2.00538, 1e-9);
    CHECK(an_plan_eval(&s, &m, 128, 11, C, C, 64, &p) == 0);
    CHECK_NEAR(p.energy_j, 4.8, 1e-9); /* 2 W for 2.4 s */
    for (int i = 1; i < n; i++) CHECK(out[i - 1].energy_j <= out[i].energy_j);
    /* a short output buffer keeps the best entries */
    an_placement two[2];
    CHECK(an_plan(&s, &m, 128, 11, &o, two, 2) == 2);
    CHECK(two[0].prefill_dev == out[0].prefill_dev && two[0].decode_dev == out[0].decode_dev);
    CHECK(two[1].prefill_dev == out[1].prefill_dev && two[1].decode_dev == out[1].decode_dev);

    /* feasibility */
    an_model fp32 = m;
    fp32.bits = 32;
    CHECK(an_device_fits(&s, C, &fp32, 100) == AN_FIT_PRECISION);
    CHECK(an_device_fits(&s, A, &fp32, 100) == AN_FIT_OK);
    an_model dyn = m;
    dyn.static_shapes = 0;
    CHECK(an_device_fits(&s, C, &dyn, 100) == AN_FIT_SHAPES); /* C has no dynamic shapes */
    CHECK(an_device_fits(&s, A, &dyn, 100) == AN_FIT_OK);
    an_model big = m;
    big.params = 3e9; /* 3 GB > C's 2 GiB limit */
    CHECK(an_device_fits(&s, C, &big, 100) == AN_FIT_MEMORY);
    CHECK(an_device_fits(&s, A, &big, 100) == AN_FIT_OK);
    CHECK(an_device_fits(&s, C, &m, 30000) == AN_FIT_MEMORY); /* KV cache alone pushes past the limit */
    /* so does what a session takes besides, which survives being written down */
    an_model ms = m, back;
    an_sb text;
    ms.session_bytes = 1100000000u;
    CHECK(an_device_fits(&s, C, &m, 1200) == AN_FIT_OK && an_device_fits(&s, C, &ms, 1200) == AN_FIT_MEMORY);
    CHECK(an_plan_eval(&s, &ms, 128, 11, A, A, 64, &p) == 0 && p.mem_bytes == 2100000000u + 139u * 40000u);
    an_sb_init(&text);
    an_model_to_json(&ms, &text);
    d = an_json_parse(text.buf, text.len, err, sizeof(err));
    CHECK(d && an_model_from_json(an_jdoc_root(d), &back, err, sizeof(err)) == 0 && back.session_bytes == ms.session_bytes);
    an_jdoc_free(d);
    an_sb_free(&text);
    static const char BAD[] = "{\"name\":\"m\",\"params\":1e9,\"bits\":8,\"n_layers\":1,\"d_model\":1,\"session_bytes\":-1}";
    d = an_json_parse(BAD, sizeof(BAD) - 1, err, sizeof(err));
    CHECK(d && an_model_from_json(an_jdoc_root(d), &back, err, sizeof(err)) != 0 && strstr(err, "session_bytes"));
    an_jdoc_free(d);
    CHECK(an_plan_eval(&s, &big, 128, 11, C, A, 64, &p) != 0);
    CHECK(an_plan_eval(&s, &m, 0, 11, A, A, 64, &p) != 0);
    CHECK(an_plan_eval(&s, &m, 128, 0, A, A, 64, &p) != 0);
    CHECK(an_plan_eval(&s, &m, 128, 11, 7, A, 64, &p) != 0);

    /* stages cannot be split across memory domains */
    an_system desk;
    an_model chat;
    CHECK(an_profile_get("desktop-dgpu", &desk, err, sizeof(err)) == 0);
    CHECK(an_model_builtin("chat-8b-q4", &chat) == 0);
    CHECK(an_plan_eval(&desk, &chat, 500, 100, 0, 1, 0, &p) != 0);
    CHECK(an_plan_eval(&desk, &chat, 500, 100, 1, 1, 0, &p) == 0);
    o.objective = AN_OBJ_LATENCY;
    CHECK(an_plan(&desk, &chat, 500, 100, &o, out, 16) == 2);
    CHECK(out[0].prefill_dev == 1 && out[0].decode_dev == 1); /* the discrete GPU */

    /* model descriptors */
    CHECK(an_model_builtin("nope", &chat) != 0);
    an_model bad = m;
    bad.bits = 7;
    CHECK(an_model_validate(&bad, err, sizeof(err)) != 0);
    bad = m;
    bad.params = 0;
    CHECK(an_model_validate(&bad, err, sizeof(err)) != 0);
    return t_report("plan");
}
