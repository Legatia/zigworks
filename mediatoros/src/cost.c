#include "mediatoros/cost.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int cfail(char *err, size_t errlen, const char *fmt, const char *a, const char *b)
{
    if (err && errlen) snprintf(err, errlen, fmt, a ? a : "", b ? b : "");
    return -1;
}

static double predict(const an_cost *c, const an_cost_sample *s)
{
    double n = s->n_tokens, ctx = s->n_ctx;
    return s->decode ? c->decode[0] + c->decode[1] * ctx : c->prefill[0] + c->prefill[1] * n + c->prefill[2] * n * ctx;
}

/* ---------- fitting ---------------------------------------------------- */

/* Solves the k by k system a*x = b in place, for the symmetric a that least
 * squares gives, which need no reordering. Returns -1 if it has no clear answer. */
static int solve(double a[3][3], double b[3], int k, double *x)
{
    for (int c = 0; c < k; c++) {
        if (a[c][c] < 1e-9) return -1; /* the columns were scaled to about 1 */
        for (int r = c + 1; r < k; r++) {
            double f = a[r][c] / a[c][c];
            for (int i = c; i < k; i++) a[r][i] -= f * a[c][i];
            b[r] -= f * b[c];
        }
    }
    for (int c = k - 1; c >= 0; c--) {
        x[c] = b[c];
        for (int i = c + 1; i < k; i++) x[c] -= a[c][i] * x[i];
        x[c] /= a[c][c];
    }
    return 0;
}

/* Least squares of the relative error over the samples of one kind, for up to
 * three terms with no negative factor. Few enough terms to try every subset. */
static int fit_kind(const an_cost_sample *s, int n, int decode, double *out)
{
    int terms = decode ? 2 : 3, found = 0, count = 0;
    double scale[3] = {0, 0, 0}, best = HUGE_VAL;
#define TERM(i, k) ((k) == 0 ? 1.0 : decode ? (double)s[i].n_ctx : (k) == 1 ? (double)s[i].n_tokens : (double)s[i].n_tokens * s[i].n_ctx)
    for (int i = 0; i < n; i++) {
        if (s[i].decode != decode) continue;
        if (!(s[i].seconds > 0) || !isfinite(s[i].seconds)) return -1;
        count++;
        for (int k = 0; k < terms; k++)
            if (TERM(i, k) / s[i].seconds > scale[k]) scale[k] = TERM(i, k) / s[i].seconds;
    }
    if (count < terms) return -1;
    for (int set = 1; set < 1 << terms; set++) {
        int idx[3], k = 0, ok = 1;
        double a[3][3] = {{0}}, b[3] = {0}, x[3], sse = 0.0;
        for (int t = 0; t < terms; t++)
            if (set & (1 << t)) {
                if (!(scale[t] > 0)) ok = 0;
                idx[k++] = t;
            }
        if (!ok) continue;
        for (int i = 0; i < n; i++) {
            if (s[i].decode != decode) continue;
            double row[3];
            for (int r = 0; r < k; r++) row[r] = TERM(i, idx[r]) / s[i].seconds / scale[idx[r]];
            for (int r = 0; r < k; r++) {
                for (int c = 0; c < k; c++) a[r][c] += row[r] * row[c] / count;
                b[r] += row[r] / count;
            }
        }
        if (solve(a, b, k, x) != 0) continue;
        for (int r = 0; r < k; r++)
            if (!(x[r] >= 0) || !isfinite(x[r])) ok = 0;
        if (!ok) continue;
        for (int i = 0; i < n; i++) {
            if (s[i].decode != decode) continue;
            double e = -1.0;
            for (int r = 0; r < k; r++) e += x[r] * TERM(i, idx[r]) / s[i].seconds / scale[idx[r]];
            sse += e * e;
        }
        if (sse < best * (1.0 - 1e-6) - 1e-15) { /* on a tie, the first and simpler one stays */
            best = sse;
            found = 1;
            for (int t = 0; t < terms; t++) out[t] = 0.0;
            for (int r = 0; r < k; r++) out[idx[r]] = x[r] / scale[idx[r]];
        }
    }
#undef TERM
    return found ? 0 : -1;
}

static int cmp_double(const void *a, const void *b)
{
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

int an_cost_fit(const an_cost_sample *s, int n, an_cost *out)
{
    if (!s || !out || n < 1) return -1;
    if (fit_kind(s, n, 0, out->prefill) != 0 || fit_kind(s, n, 1, out->decode) != 0) return -1;
    double *e = (double *)malloc((size_t)n * sizeof(double));
    if (!e) return -1;
    for (int i = 0; i < n; i++) e[i] = fabs(predict(out, &s[i]) / s[i].seconds - 1.0);
    qsort(e, (size_t)n, sizeof(double), cmp_double);
    out->error = e[n / 2];
    free(e);
    return 0;
}

/* ---------- measuring --------------------------------------------------- */

enum { MAX_ROUNDS = 9 };

/* One timed step. The next token is asked for too: on a GPU, that is where the
 * wait for the result is. */
static int timed_step(const an_backend *b, void *session, const int32_t *tok, int n, double (*now)(void), double *t)
{
    double t0 = now();
    if (b->eval(session, tok, n) != 0 || b->next_token(session) < 0) return -1;
    *t = now() - t0;
    return 0;
}

int an_cost_measure(const an_backend *b, void *model, const an_cost_opts *o, an_cost *out, char *err, size_t errlen)
{
    int chunk = o && o->prefill_chunk > 0 ? o->prefill_chunk : AN_PREFILL_CHUNK_DEFAULT;
    int top = o && o->max_ctx > 0 ? o->max_ctx : 512, vocab, rounds = 0, ns = 0, rc = -1;
    double budget = o && o->seconds > 0 ? o->seconds : 5.0;
    double (*now)(void) = o && o->now ? o->now : an_now_s;
    if (!b || !model || !out) return cfail(err, errlen, "missing argument", NULL, NULL);
    if (top > b->ctx(model)) top = b->ctx(model);
    vocab = b->vocab(model);
    if (chunk > top / 4) chunk = top / 4;
    if (chunk < 4 || vocab < 1) return cfail(err, errlen, "this model holds too few tokens to be measured", NULL, NULL);

    /* the same steps in every round: at each of four lengths, prefill steps
     * of three sizes and a few single tokens, then on to the next length */
    int most = top / chunk + 4 * 7; /* full steps, a shorter one before each stop, and 6 at it */
    an_cost_sample *plan = (an_cost_sample *)calloc((size_t)most, sizeof(*plan));
    double *t = (double *)calloc((size_t)most * MAX_ROUNDS, sizeof(double));
    int32_t *tok = (int32_t *)malloc((size_t)chunk * sizeof(int32_t));
    if (!plan || !t || !tok) {
        cfail(err, errlen, "out of memory", NULL, NULL);
        goto done;
    }
    for (int i = 0; i < chunk; i++) tok[i] = (int32_t)(((int64_t)i * 37 + 11) % vocab);
    for (int stop = 0, c = 0; stop < 4; stop++) {
        int goal = (int)((int64_t)top * stop / 4);
        while (c < goal && ns < most) {
            int n = goal - c < chunk ? goal - c : chunk;
            plan[ns].n_tokens = n;
            plan[ns++].n_ctx = c;
            c += n;
        }
        for (int k = 0; k < 6 && ns < most; k++) {
            int n = k == 0 ? chunk / 4 : k == 1 ? chunk / 2 : 1;
            if (c + n >= (stop == 3 ? top : (int)((int64_t)top * (stop + 1) / 4))) break;
            plan[ns].decode = k >= 2;
            plan[ns].n_tokens = n;
            plan[ns++].n_ctx = c;
            c += n;
        }
    }

    double t0 = now();
    for (int r = -1; r < MAX_ROUNDS; r++) { /* the first is a short one to warm up, and does not count */
        void *s = b->session_new(model);
        if (!s) {
            cfail(err, errlen, "the backend could not start a session", NULL, NULL);
            goto done;
        }
        int bad = 0;
        for (int i = 0; i < ns && !bad && (r >= 0 || i < 4); i++) {
            double sec;
            bad = timed_step(b, s, tok, plan[i].n_tokens, now, &sec) != 0;
            if (!bad && r >= 0) t[i * MAX_ROUNDS + r] = sec;
        }
        b->session_free(s);
        if (bad) {
            cfail(err, errlen, "a step failed while measuring", NULL, NULL);
            goto done;
        }
        if (r >= 0) rounds++;
        /* an odd number of rounds has a middle one */
        if (rounds % 2 == 1 && (now() - t0) * (rounds + 2) / (rounds + 1) > budget) break;
    }
    for (int i = 0; i < ns; i++) {
        qsort(&t[i * MAX_ROUNDS], (size_t)rounds, sizeof(double), cmp_double);
        plan[i].seconds = t[i * MAX_ROUNDS + rounds / 2]; /* the usual time, not the luckiest */
    }
    b->describe(model, &out->model);
    an_strlcpy(out->backend, b->name, sizeof(out->backend));
    if (an_model_validate(&out->model, err, errlen) != 0) goto done;
    if (an_cost_fit(plan, ns, out) != 0) {
        cfail(err, errlen, "the measured times make no sense", NULL, NULL);
        goto done;
    }
    rc = 0;
done:
    free(plan);
    free(t);
    free(tok);
    return rc;
}

/* ---------- the book ---------------------------------------------------- */

/* Files are told apart by name and size, so a different quantisation of the
 * same model does not get the wrong times. */
static int same_model(const an_model *a, const an_model *b)
{
    return strcmp(a->name, b->name) == 0 && an_model_weight_bytes(a) == an_model_weight_bytes(b);
}

int an_cost_book_put(an_cost_book *b, const an_cost *c)
{
    int i = 0;
    while (i < b->n && !(strcmp(b->e[i].device, c->device) == 0 && same_model(&b->e[i].model, &c->model))) i++;
    if (i == AN_MAX_COSTS) return -1;
    b->e[i] = *c;
    if (i == b->n) b->n++;
    return 0;
}

static void put_nums(an_sb *sb, const char *key, const double *v, int n)
{
    an_sb_printf(sb, ",\"%s\":[", key);
    for (int i = 0; i < n; i++) {
        if (i) an_sb_puts(sb, ",");
        an_sb_json_num(sb, v[i]);
    }
    an_sb_puts(sb, "]");
}

void an_cost_book_to_json(const an_cost_book *b, an_sb *sb)
{
    an_sb_puts(sb, "{\"costs\":[");
    for (int i = 0; i < b->n; i++) {
        const an_cost *c = &b->e[i];
        an_sb_puts(sb, i ? ",\n{\"device\":" : "\n{\"device\":");
        an_sb_json_str(sb, c->device);
        an_sb_puts(sb, ",\"device_name\":");
        an_sb_json_str(sb, c->device_name);
        an_sb_puts(sb, ",\"backend\":");
        an_sb_json_str(sb, c->backend);
        an_sb_puts(sb, ",\"model\":");
        an_model_to_json(&c->model, sb);
        put_nums(sb, "prefill_s", c->prefill, 3);
        put_nums(sb, "decode_s", c->decode, 2);
        an_sb_puts(sb, ",\"error\":");
        an_sb_json_num(sb, c->error);
        an_sb_puts(sb, "}");
    }
    an_sb_puts(sb, "\n]}");
}

static int get_nums(const an_json *j, double *v, int n)
{
    double sum = 0.0;
    if (!j || j->type != AN_J_ARR || j->u.arr.n != (size_t)n) return -1;
    for (int i = 0; i < n; i++) {
        v[i] = an_json_num(j->u.arr.items[i], -1.0);
        if (!(v[i] >= 0) || !isfinite(v[i])) return -1;
        sum += v[i];
    }
    return sum > 0 ? 0 : -1; /* a step that takes no time */
}

int an_cost_book_from_json(const an_json *j, an_cost_book *out, char *err, size_t errlen)
{
    const an_json *list = an_json_get(j, "costs");
    out->n = 0;
    if (!list || list->type != AN_J_ARR) return cfail(err, errlen, "costs: a \"costs\" list is needed", NULL, NULL);
    if (list->u.arr.n > AN_MAX_COSTS) return cfail(err, errlen, "costs: too many entries", NULL, NULL);
    for (size_t i = 0; i < list->u.arr.n; i++) {
        const an_json *e = list->u.arr.items[i];
        an_cost c;
        memset(&c, 0, sizeof(c));
        const char *dev = an_json_str(an_json_get(e, "device"), NULL);
        if (!dev || an_strlcpy(c.device, dev, sizeof(c.device)) != 0) {
            out->n = 0;
            return cfail(err, errlen, "costs: every entry needs a device", NULL, NULL);
        }
        an_strlcpy(c.device_name, an_json_str(an_json_get(e, "device_name"), ""), sizeof(c.device_name));
        an_strlcpy(c.backend, an_json_str(an_json_get(e, "backend"), ""), sizeof(c.backend));
        c.error = an_json_num(an_json_get(e, "error"), 0.0);
        if (an_model_from_json(an_json_get(e, "model"), &c.model, err, errlen) != 0) {
            out->n = 0;
            return -1;
        }
        if (get_nums(an_json_get(e, "prefill_s"), c.prefill, 3) != 0 || get_nums(an_json_get(e, "decode_s"), c.decode, 2) != 0) {
            out->n = 0;
            return cfail(err, errlen, "costs: bad times for %s on %s", c.model.name, c.device);
        }
        an_cost_book_put(out, &c);
    }
    return 0;
}

int an_system_use_costs(an_system *s, const an_cost_book *b, char *err, size_t errlen)
{
    for (int i = 0; i < b->n; i++) {
        int d = an_system_find_device(s, b->e[i].device);
        if (d < 0) return cfail(err, errlen, "costs: this machine has no %s%s", b->e[i].device, NULL);
        if (strcmp(s->dev[d].name, b->e[i].device_name) != 0)
            return cfail(err, errlen, "costs: %s was a different device when they were measured: %s", b->e[i].device, b->e[i].device_name);
    }
    s->costs = b;
    return 0;
}

const an_cost *an_cost_find(const an_system *s, int dev, const an_model *m)
{
    for (int i = 0; s->costs && i < s->costs->n; i++) {
        const an_cost *c = &s->costs->e[i];
        if (strcmp(c->device, s->dev[dev].id) == 0 && same_model(&c->model, m)) return c;
    }
    return NULL;
}

int an_model_find(const an_system *s, const char *name, an_model *out)
{
    if (!name) return -1;
    for (int i = 0; s && s->costs && i < s->costs->n; i++)
        if (strcmp(s->costs->e[i].model.name, name) == 0) {
            *out = s->costs->e[i].model;
            return 0;
        }
    return an_model_builtin(name, out);
}

/* ---------- steps ------------------------------------------------------- */

static an_work with_time(an_work w, const an_device *d, double seconds)
{
    w.alone_s = seconds;
    /* a step cannot have read more than the device's bandwidth lets through */
    if (w.bytes > seconds * d->bandwidth_gbs * 1e9) w.bytes = seconds * d->bandwidth_gbs * 1e9;
    return w;
}

an_work an_step_prefill(const an_system *s, int dev, const an_model *m, int n_tokens, int ctx_before)
{
    an_work w = an_work_prefill(m, n_tokens, ctx_before);
    const an_cost *c = an_cost_find(s, dev, m);
    an_cost_sample x = {0, n_tokens, ctx_before, 0.0};
    return c ? with_time(w, &s->dev[dev], predict(c, &x)) : w;
}

an_work an_step_decode(const an_system *s, int dev, const an_model *m, int ctx)
{
    an_work w = an_work_decode(m, ctx);
    const an_cost *c = an_cost_find(s, dev, m);
    an_cost_sample x = {1, 1, ctx, 0.0};
    return c ? with_time(w, &s->dev[dev], predict(c, &x)) : w;
}
