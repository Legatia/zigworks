#include "mediatoros/plan.h"
#include "mediatoros/cost.h"

#include <math.h>
#include <stdio.h>
#include <string.h>

/* ---------- models --------------------------------------------------- */

static int mfail(char *err, size_t errlen, const char *msg)
{
    if (err && errlen) an_strlcpy(err, msg, errlen);
    return -1;
}

int an_model_validate(const an_model *m, char *err, size_t errlen)
{
    if (!m) return mfail(err, errlen, "no model");
    if (!(m->params >= 1.0) || m->params > 1e13) return mfail(err, errlen, "model: params out of range");
    if (m->bits != 4 && m->bits != 8 && m->bits != 16 && m->bits != 32)
        return mfail(err, errlen, "model: bits must be 4, 8, 16 or 32");
    if (m->n_layers < 1 || m->n_layers > 1000) return mfail(err, errlen, "model: n_layers out of range");
    if (m->d_model < 1 || m->d_model > 1000000) return mfail(err, errlen, "model: d_model out of range");
    if (m->kv_bits != 8 && m->kv_bits != 16 && m->kv_bits != 32)
        return mfail(err, errlen, "model: kv_bits must be 8, 16 or 32");
    if (m->session_bytes > (1ull << 50)) return mfail(err, errlen, "model: session_bytes out of range");
    return 0;
}

uint64_t an_model_weight_bytes(const an_model *m) { return (uint64_t)(m->params * (double)m->bits / 8.0); }

uint64_t an_model_kv_bytes(const an_model *m, int tokens)
{
    if (tokens < 0) tokens = 0;
    /* one key and one value vector of d_model elements per layer per token */
    return (uint64_t)tokens * 2u * (uint64_t)m->n_layers * (uint64_t)m->d_model * (uint64_t)(m->kv_bits / 8);
}

uint64_t an_model_session_bytes(const an_model *m, int tokens) { return an_model_kv_bytes(m, tokens) + m->session_bytes; }

uint32_t an_model_precision(const an_model *m)
{
    switch (m->bits) {
    case 4: return AN_PREC_INT4;
    case 8: return AN_PREC_INT8;
    case 16: return AN_PREC_FP16;
    default: return AN_PREC_FP32;
    }
}

void an_model_to_json(const an_model *m, an_sb *sb)
{
    an_sb_puts(sb, "{\"name\":");
    an_sb_json_str(sb, m->name);
    an_sb_puts(sb, ",\"params\":");
    an_sb_json_num(sb, m->params);
    an_sb_printf(sb, ",\"bits\":%d,\"n_layers\":%d,\"d_model\":%d,\"kv_bits\":%d,\"static_shapes\":%s", m->bits,
                 m->n_layers, m->d_model, m->kv_bits, m->static_shapes ? "true" : "false");
    an_sb_puts(sb, ",\"weight_bytes\":");
    an_sb_json_num(sb, (double)an_model_weight_bytes(m));
    if (m->session_bytes) {
        an_sb_puts(sb, ",\"session_bytes\":");
        an_sb_json_num(sb, (double)m->session_bytes);
    }
    an_sb_puts(sb, "}");
}

int an_model_from_json(const an_json *j, an_model *out, char *err, size_t errlen)
{
    long long v;
    if (!j || j->type != AN_J_OBJ) return mfail(err, errlen, "model must be an object");
    memset(out, 0, sizeof(*out));
    an_strlcpy(out->name, an_json_str(an_json_get(j, "name"), "model"), sizeof(out->name));
    out->params = an_json_num(an_json_get(j, "params"), 0.0);
    out->bits = an_json_int(an_json_get(j, "bits"), 1, 64, &v) ? (int)v : 0;
    out->n_layers = an_json_int(an_json_get(j, "n_layers"), 1, 1000000, &v) ? (int)v : 0;
    out->d_model = an_json_int(an_json_get(j, "d_model"), 1, 100000000, &v) ? (int)v : 0;
    out->kv_bits = an_json_int(an_json_get(j, "kv_bits"), 1, 64, &v) ? (int)v : 16;
    out->static_shapes = an_json_bool(an_json_get(j, "static_shapes"), 0);
    const an_json *more = an_json_get(j, "session_bytes");
    if (more && !an_json_int(more, 0, 1ll << 50, &v)) return mfail(err, errlen, "model: session_bytes out of range");
    out->session_bytes = more ? (uint64_t)v : 0;
    return an_model_validate(out, err, errlen);
}

/* Synthetic descriptors: sizes typical of small, medium and tiny chat models. */
static const an_model BUILTIN[] = {
    {"chat-8b-q4", 8.0e9, 4, 32, 4096, 16, 0, 0},
    {"small-3b-q4", 3.0e9, 4, 28, 3072, 16, 1, 0},
    {"tiny-1b-q8", 1.0e9, 8, 16, 2048, 16, 1, 0},
};

int an_model_builtin_count(void) { return (int)(sizeof(BUILTIN) / sizeof(BUILTIN[0])); }

const char *an_model_builtin_name(int i)
{
    return (i >= 0 && i < an_model_builtin_count()) ? BUILTIN[i].name : NULL;
}

int an_model_builtin(const char *name, an_model *out)
{
    for (int i = 0; name && i < an_model_builtin_count(); i++)
        if (strcmp(name, BUILTIN[i].name) == 0) {
            *out = BUILTIN[i];
            return 0;
        }
    return -1;
}

/* ---------- cost model ----------------------------------------------- */

an_work an_work_prefill(const an_model *m, int n_tokens, int ctx_before)
{
    an_work w;
    double n = (double)n_tokens, c0 = (double)ctx_before;
    double ld = (double)m->n_layers * (double)m->d_model;
    /* 2 flops per weight per token, plus attention over the growing context:
     * token i of the chunk attends to c0 + i + 1 positions. */
    w.flops = 2.0 * m->params * n + 4.0 * ld * (n * c0 + n * (n + 1.0) / 2.0);
    w.bytes = (double)an_model_weight_bytes(m); /* one pass over the weights per chunk */
    w.alone_s = 0.0;
    return w;
}

an_work an_work_decode(const an_model *m, int ctx)
{
    an_work w;
    double ld = (double)m->n_layers * (double)m->d_model;
    w.flops = 2.0 * m->params + 4.0 * ld * ((double)ctx + 1.0);
    w.bytes = (double)an_model_weight_bytes(m);
    w.alone_s = 0.0;
    return w;
}

double an_work_seconds(an_work w, const an_device *d, double bw_gbs)
{
    if (!(d->compute_gflops > 0) || !(bw_gbs > 0)) return HUGE_VAL;
    double tc = w.alone_s > 0 ? w.alone_s : w.flops / (d->compute_gflops * 1e9);
    double tm = w.bytes / (bw_gbs * 1e9);
    return tc > tm ? tc : tm;
}

double an_work_bw_demand_gbs(an_work w, const an_device *d)
{
    double tc = w.alone_s > 0 ? w.alone_s : w.flops / (d->compute_gflops * 1e9);
    if (!(tc > 0)) return d->bandwidth_gbs;
    double want = w.bytes / tc / 1e9;
    return want < d->bandwidth_gbs ? want : d->bandwidth_gbs;
}

double an_cost_load_s(const an_model *m, const an_system *s)
{
    return (double)an_model_weight_bytes(m) / (s->storage_gbs * 1e9);
}

/* ---------- placement ------------------------------------------------ */

const char *an_fit_name(an_fit f)
{
    switch (f) {
    case AN_FIT_OK: return "ok";
    case AN_FIT_PRECISION: return "precision not supported";
    case AN_FIT_SHAPES: return "needs a fixed-shape export";
    case AN_FIT_MEMORY: return "does not fit in memory";
    }
    return "unknown";
}

an_fit an_device_fits(const an_system *s, int dev, const an_model *m, int total_tokens)
{
    const an_device *d = &s->dev[dev];
    if (!(d->precisions & an_model_precision(m))) return AN_FIT_PRECISION;
    if (!(d->features & AN_FEAT_DYNAMIC_SHAPES) && !m->static_shapes) return AN_FIT_SHAPES;
    if (an_model_weight_bytes(m) + an_model_session_bytes(m, total_tokens) > d->mem_limit) return AN_FIT_MEMORY;
    return AN_FIT_OK;
}

int an_plan_eval(const an_system *s, const an_model *m, int n_prompt, int n_out, int pd, int dd, int chunk,
                 an_placement *out)
{
    if (!s || !m || !out) return -1;
    if (n_prompt < 1 || n_out < 1 || n_prompt > AN_MAX_TOKENS || n_out > AN_MAX_TOKENS) return -1;
    if (pd < 0 || pd >= s->n_devices || dd < 0 || dd >= s->n_devices) return -1;
    if (s->dev[pd].domain != s->dev[dd].domain) return -1; /* the KV cache cannot follow the job */
    int total = n_prompt + n_out;
    if (an_device_fits(s, pd, m, total) != AN_FIT_OK || an_device_fits(s, dd, m, total) != AN_FIT_OK) return -1;
    if (chunk <= 0) chunk = AN_PREFILL_CHUNK_DEFAULT;

    const an_device *p = &s->dev[pd], *d = &s->dev[dd];
    memset(out, 0, sizeof(*out));
    out->prefill_dev = pd;
    out->decode_dev = dd;
    out->load_s = an_cost_load_s(m, s);
    for (int done = 0; done < n_prompt;) {
        int n = n_prompt - done < chunk ? n_prompt - done : chunk;
        out->prefill_s += an_work_seconds(an_step_prefill(s, pd, m, n, done), p, p->bandwidth_gbs);
        done += n;
    }
    /* prefill yields the first token; the remaining n_out - 1 are decode steps */
    for (int k = 1; k < n_out; k++)
        out->decode_s += an_work_seconds(an_step_decode(s, dd, m, n_prompt + k), d, d->bandwidth_gbs);
    out->total_s = out->prefill_s + out->decode_s;
    out->decode_tok_s = (n_out > 1 && out->decode_s > 0) ? (double)(n_out - 1) / out->decode_s : 0.0;
    out->energy_j = p->power_active_w * out->prefill_s + d->power_active_w * out->decode_s;
    out->mem_bytes = an_model_weight_bytes(m) + an_model_session_bytes(m, total);
    out->measured = an_cost_find(s, pd, m) && an_cost_find(s, dd, m);
    return 0;
}

static int better(const an_placement *a, const an_placement *b, an_objective obj)
{
    double a1 = obj == AN_OBJ_ENERGY ? a->energy_j : a->total_s;
    double b1 = obj == AN_OBJ_ENERGY ? b->energy_j : b->total_s;
    double a2 = obj == AN_OBJ_ENERGY ? a->total_s : a->energy_j;
    double b2 = obj == AN_OBJ_ENERGY ? b->total_s : b->energy_j;
    if (a1 != b1) return a1 < b1;
    if (a2 != b2) return a2 < b2;
    if (a->prefill_dev != b->prefill_dev) return a->prefill_dev < b->prefill_dev;
    return a->decode_dev < b->decode_dev;
}

int an_plan(const an_system *s, const an_model *m, int n_prompt, int n_out, const an_plan_opts *opts,
            an_placement *out, int max_out)
{
    an_plan_opts o;
    int n = 0;
    if (!s || !m || !out || max_out < 1) return 0;
    if (opts) o = *opts;
    else {
        o.allow_split = 1;
        o.objective = AN_OBJ_LATENCY;
        o.prefill_chunk = 0;
    }
    for (int pd = 0; pd < s->n_devices; pd++) {
        for (int dd = 0; dd < s->n_devices; dd++) {
            an_placement p;
            if (pd != dd && !o.allow_split) continue;
            if (an_plan_eval(s, m, n_prompt, n_out, pd, dd, o.prefill_chunk, &p) != 0) continue;
            /* insertion sort, dropping the worst entry when full */
            int pos = n;
            while (pos > 0 && better(&p, &out[pos - 1], o.objective)) pos--;
            if (pos >= max_out) continue;
            int last = n < max_out ? n : max_out - 1;
            for (int k = last; k > pos; k--) out[k] = out[k - 1];
            out[pos] = p;
            if (n < max_out) n++;
        }
    }
    return n;
}
