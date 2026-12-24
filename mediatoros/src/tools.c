/* Tool registry, permission policy and the built-in tools. What differs per
 * platform (paths, opening files) is in files.c. */
#include "mediatoros/tools.h"

#include "mediatoros/cost.h"
#include "mediatoros/plan.h"
#include "files.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static int tfail(char *err, size_t errlen, const char *fmt, const char *a)
{
    if (err && errlen) snprintf(err, errlen, fmt, a ? a : "");
    return -1;
}

/* ---------- policy ---------------------------------------------------- */

const char *an_effect_name(an_effect e)
{
    switch (e) {
    case AN_ALLOW: return "allow";
    case AN_ASK: return "ask";
    case AN_DENY: return "deny";
    }
    return "deny";
}

int an_path_normalize(const char *in, char *out, size_t outlen)
{
#if defined(_WIN32)
    return an_path_normalize_windows(in, out, outlen);
#else
    return an_path_normalize_posix(in, out, outlen);
#endif
}

/* The three forms cap_match understands: "ns.name", "ns.*" and "*". Any other
 * use of '*' would load and then match nothing, so a deny would do nothing. */
static int cap_syntax_ok(const char *c)
{
    if (!c || !*c) return 0;
    if (strcmp(c, "*") == 0) return 1;
    for (const char *p = c; *p; p++) {
        char ch = *p;
        if (ch == '*' && p - c >= 2 && p[-1] == '.' && p[1] == '\0') continue;
        if (!((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '.' || ch == '-')) return 0;
    }
    return 1;
}

/* First key of o that is not in known (NULL-terminated) or appears twice.
 * A policy is refused over one: ignoring a misspelled "scope" would turn a
 * grant for one folder into a grant for every path. */
static const char *bad_key(const an_json *o, const char *const *known)
{
    if (!o || o->type != AN_J_OBJ) return NULL; /* the caller refuses these by what is missing */
    for (size_t i = 0; i < o->u.obj.n; i++) {
        const char *key = o->u.obj.keys[i];
        size_t k = 0;
        while (known[k] && strcmp(known[k], key) != 0) k++;
        if (!known[k]) return key;
        for (size_t m = 0; m < i; m++)
            if (strcmp(o->u.obj.keys[m], key) == 0) return key;
    }
    return NULL;
}

static int load_policy(const an_json *j, an_policy_set *out, char *err, size_t errlen)
{
    static const char *const TOP_KEYS[] = {"agents", NULL};
    static const char *const AGENT_KEYS[] = {"name", "grants", NULL};
    static const char *const GRANT_KEYS[] = {"capability", "scope", "effect", NULL};
    const an_json *agents = an_json_get(j, "agents");
    const char *bad = bad_key(j, TOP_KEYS);
    if (bad) return tfail(err, errlen, "policy: unknown or repeated key: %s", bad);
    if (!agents || agents->type != AN_J_ARR || agents->u.arr.n > AN_MAX_AGENTS)
        return tfail(err, errlen, "policy: \"agents\" must be an array of at most 8 entries%s", NULL);
    for (size_t i = 0; i < agents->u.arr.n; i++) {
        const an_json *a = agents->u.arr.items[i];
        an_agent_policy *ap = &out->agents[out->n_agents];
        const char *name = an_json_str(an_json_get(a, "name"), NULL);
        const an_json *grants = an_json_get(a, "grants");
        if ((bad = bad_key(a, AGENT_KEYS))) return tfail(err, errlen, "policy: unknown or repeated key in an agent: %s", bad);
        if (!name || !*name || an_strlcpy(ap->agent, name, sizeof(ap->agent)))
            return tfail(err, errlen, "policy: agent needs a name of at most 47 characters%s", NULL);
        for (int k = 0; k < out->n_agents; k++)
            if (strcmp(out->agents[k].agent, name) == 0) return tfail(err, errlen, "policy: duplicate agent %s", name);
        if (!grants || grants->type != AN_J_ARR || grants->u.arr.n > AN_MAX_GRANTS)
            return tfail(err, errlen, "policy: agent %s needs a \"grants\" array of at most 32 entries", name);
        for (size_t g = 0; g < grants->u.arr.n; g++) {
            const an_json *go = grants->u.arr.items[g];
            an_grant *gr = &ap->grants[ap->n_grants];
            const char *cap = an_json_str(an_json_get(go, "capability"), NULL);
            const an_json *sj = an_json_get(go, "scope");
            const char *scope = an_json_str(sj, NULL);
            const char *eff = an_json_str(an_json_get(go, "effect"), NULL);
            if ((bad = bad_key(go, GRANT_KEYS)))
                return tfail(err, errlen, "policy: unknown or repeated key in a grant: %s", bad);
            if (!cap_syntax_ok(cap) || an_strlcpy(gr->capability, cap, sizeof(gr->capability)))
                return tfail(err, errlen, "policy: agent %s has a grant with a bad capability", name);
            /* only a grant that does not mention scope at all covers any path */
            if (sj && an_path_normalize(scope, gr->scope, sizeof(gr->scope)) != 0)
                return tfail(err, errlen, "policy: scope must be an absolute path, or left out for any path: %s",
                             scope ? scope : "(not a string)");
            an_strlcpy(gr->real, gr->scope, sizeof(gr->real)); /* until an_policy_resolve */
            if (eff && strcmp(eff, "allow") == 0) gr->effect = AN_ALLOW;
            else if (eff && strcmp(eff, "ask") == 0) gr->effect = AN_ASK;
            else if (eff && strcmp(eff, "deny") == 0) gr->effect = AN_DENY;
            else return tfail(err, errlen, "policy: effect must be allow, ask or deny (agent %s)", name);
            ap->n_grants++;
        }
        out->n_agents++;
    }
    return 0;
}

int an_policy_from_json(const an_json *j, an_policy_set *out, char *err, size_t errlen)
{
    memset(out, 0, sizeof(*out));
    int rc = load_policy(j, out, err, errlen);
    if (rc != 0) memset(out, 0, sizeof(*out)); /* no half-loaded policy: an empty one denies everything */
    return rc;
}

int an_policy_resolve(an_policy_set *set, char *err, size_t errlen)
{
    for (int i = 0; i < set->n_agents; i++)
        for (int k = 0; k < set->agents[i].n_grants; k++) {
            an_grant *g = &set->agents[i].grants[k];
            if (g->scope[0] && an_fs_resolve(g->scope, g->real, sizeof(g->real)) != 0) {
                tfail(err, errlen, "policy: cannot tell where this scope leads: %s", g->scope);
                memset(set, 0, sizeof(*set));
                return -1;
            }
        }
    return 0;
}

/* 2 = exact, 1 = "ns.*", 0 = "*", -1 = no match */
static int cap_match(const char *grant, const char *cap)
{
    size_t gl = strlen(grant);
    if (strcmp(grant, cap) == 0) return 2;
    if (strcmp(grant, "*") == 0) return 0;
    if (gl >= 2 && grant[gl - 1] == '*' && grant[gl - 2] == '.' && strlen(cap) > gl - 1 &&
        strncmp(grant, cap, gl - 1) == 0)
        return 1;
    return -1;
}

/* Length of the matching scope prefix, 0 for an unscoped grant, -1 = no match.
 * A grant covers its scope as written and the place that leads to. Once the
 * links in path have been followed (resolved), an "allow" covers only the
 * latter, so that a link in its scope pointed elsewhere since gives nothing. */
static long scope_match(const an_grant *g, const char *path, int resolved)
{
    if (!g->scope[0]) return 0;
    if (!path || !*path) return -1; /* a path grant never covers a call without a path */
    long written = an_path_within(g->scope, path), real = an_path_within(g->real, path);
    if (resolved && g->effect == AN_ALLOW) return real;
    return written > real ? written : real;
}

static an_effect decide(const an_policy_set *set, const char *agent, const char *capability, const char *path,
                        int resolved)
{
    const an_agent_policy *ap = NULL;
    long best_scope = -1;
    int best_cap = -1;
    an_effect eff = AN_DENY;
    if (!set || !agent || !capability) return AN_DENY;
    for (int i = 0; i < set->n_agents; i++)
        if (strcmp(set->agents[i].agent, agent) == 0) ap = &set->agents[i];
    if (!ap) return AN_DENY;
    for (int i = 0; i < ap->n_grants; i++) {
        const an_grant *g = &ap->grants[i];
        int cm = cap_match(g->capability, capability);
        long sm = cm < 0 ? -1 : scope_match(g, path, resolved);
        if (cm < 0 || sm < 0) continue;
        if (sm > best_scope || (sm == best_scope && cm > best_cap)) {
            best_scope = sm;
            best_cap = cm;
            eff = g->effect;
        } else if (sm == best_scope && cm == best_cap && g->effect > eff) {
            eff = g->effect; /* equally specific: the stricter grant wins */
        }
    }
    return best_scope < 0 ? AN_DENY : eff;
}

an_effect an_policy_decide(const an_policy_set *set, const char *agent, const char *capability, const char *scope)
{
    return decide(set, agent, capability, scope, 0);
}

/* The strictest answer over the other names that path (resolved, with the
 * nodes on its way) has through a "deny" or "ask" grant: one whose folder is
 * among those nodes, though it is called something else there. */
static an_effect decide_other_names(const an_policy_set *set, const char *agent, const char *capability, const char *path,
                                    const an_fs_node *nodes, int n)
{
    an_effect eff = AN_ALLOW;
    for (int a = 0; set && agent && a < set->n_agents; a++) {
        const an_agent_policy *ap = &set->agents[a];
        if (strcmp(ap->agent, agent) != 0) continue;
        for (int i = 0; i < ap->n_grants * 2; i++) { /* where it leads, and as written, which may lead elsewhere by now */
            const an_grant *g = &ap->grants[i / 2];
            const char *name = i % 2 ? g->scope : g->real;
            an_fs_node is;
            if (g->effect == AN_ALLOW || !name[0] || cap_match(g->capability, capability) < 0) continue;
            if (an_fs_identify(name, &is) != 0) continue;
            for (int k = 0; k < n; k++) {
                char other[AN_FS_PATH_MAX + AN_SCOPE_MAX];
                if (nodes[k].dev != is.dev || nodes[k].ino != is.ino) continue;
                const char *rest = path + nodes[k].len;
                while (*rest == '/') rest++;
                snprintf(other, sizeof(other), "%s%s%s", name, *rest && strcmp(name, "/") != 0 ? "/" : "", rest);
                an_effect e = decide(set, agent, capability, other, 1);
                if (e > eff) eff = e;
            }
        }
    }
    return eff;
}

/* ---------- built-in tools -------------------------------------------- */

static int tool_caps_list(an_tool_ctx *ctx, const an_json *args, an_sb *result, char *err, size_t errlen)
{
    (void)args;
    if (!ctx->system) return tfail(err, errlen, "no system description loaded%s", NULL);
    an_system_to_json(ctx->system, result);
    return 0;
}

static int tool_plan_place(an_tool_ctx *ctx, const an_json *args, an_sb *result, char *err, size_t errlen)
{
    const an_system *s = ctx->system;
    an_model m;
    an_placement pl[AN_MAX_DEVICES * AN_MAX_DEVICES];
    an_plan_opts o;
    long long n_prompt = 0, n_out = 0;
    const char *name = an_json_str(an_json_get(args, "model"), "");
    const char *obj = an_json_str(an_json_get(args, "objective"), "latency");
    if (!s) return tfail(err, errlen, "no system description loaded%s", NULL);
    if (an_model_find(s, name, &m) != 0) return tfail(err, errlen, "unknown model %s", name);
    if (!an_json_int(an_json_get(args, "n_prompt"), 1, AN_MAX_TOKENS, &n_prompt) ||
        !an_json_int(an_json_get(args, "n_out"), 1, AN_MAX_TOKENS, &n_out))
        return tfail(err, errlen, "n_prompt and n_out must be between 1 and 1000000%s", NULL);
    if (strcmp(obj, "latency") == 0) o.objective = AN_OBJ_LATENCY;
    else if (strcmp(obj, "energy") == 0) o.objective = AN_OBJ_ENERGY;
    else return tfail(err, errlen, "objective must be latency or energy%s", NULL);
    if (o.objective == AN_OBJ_ENERGY && !an_system_knows_power(s))
        return tfail(err, errlen, "this machine does not say how much power its devices use; ask for latency%s", NULL);
    o.allow_split = an_json_bool(an_json_get(args, "split"), 1);
    o.prefill_chunk = 0;

    int n = an_plan(s, &m, (int)n_prompt, (int)n_out, &o, pl, AN_MAX_DEVICES * AN_MAX_DEVICES);
    an_sb_puts(result, "{\"model\":");
    an_model_to_json(&m, result);
    an_sb_puts(result, ",\"placements\":[");
    for (int i = 0; i < n; i++) {
        if (i) an_sb_puts(result, ",");
        an_sb_puts(result, "{\"prefill_dev\":");
        an_sb_json_str(result, s->dev[pl[i].prefill_dev].id);
        an_sb_puts(result, ",\"decode_dev\":");
        an_sb_json_str(result, s->dev[pl[i].decode_dev].id);
        an_sb_printf(result, ",\"load_s\":%.6g,\"prefill_s\":%.6g,\"decode_tok_s\":%.6g,\"total_s\":%.6g,\"energy_j\":%.6g",
                     pl[i].load_s, pl[i].prefill_s, pl[i].decode_tok_s, pl[i].total_s, pl[i].energy_j);
        an_sb_puts(result, ",\"mem_bytes\":");
        an_sb_json_num(result, (double)pl[i].mem_bytes);
        an_sb_printf(result, ",\"measured\":%s", pl[i].measured ? "true" : "false");
        an_sb_puts(result, "}");
    }
    an_sb_puts(result, "],\"rejected\":[");
    int first = 1;
    for (int d = 0; d < s->n_devices; d++) {
        an_fit f = an_device_fits(s, d, &m, (int)(n_prompt + n_out));
        if (f == AN_FIT_OK) continue;
        if (!first) an_sb_puts(result, ",");
        first = 0;
        an_sb_puts(result, "{\"device\":");
        an_sb_json_str(result, s->dev[d].id);
        an_sb_puts(result, ",\"reason\":");
        an_sb_json_str(result, an_fit_name(f));
        an_sb_puts(result, "}");
    }
    an_sb_puts(result, "]}");
    return 0;
}

static int tool_fs_read_text(an_tool_ctx *ctx, const an_json *args, an_sb *result, char *err, size_t errlen)
{
    long long maxb = 65536;
    const an_json *mb = an_json_get(args, "max_bytes");
    size_t total = 0;
    int more = 0, rc = -1;
    if (mb && !an_json_int(mb, 1, 1048576, &maxb)) return tfail(err, errlen, "max_bytes must be between 1 and 1048576%s", NULL);
    if (!ctx->path) return tfail(err, errlen, "no path%s", NULL);
    char *buf = (char *)malloc((size_t)maxb + 1);
    if (!buf) return tfail(err, errlen, "out of memory%s", NULL);

    if (an_fs_read(ctx->path, ctx->file, buf, (size_t)maxb, &total, &more, err, errlen) == 0) {
        size_t good = an_utf8_valid_len(buf, total);
        if (memchr(buf, '\0', total)) tfail(err, errlen, "file is binary, not text%s", NULL);
        else if (good != total && !(more && total - good <= 3)) tfail(err, errlen, "file is not valid UTF-8 text%s", NULL);
        else {
            buf[good] = '\0'; /* drops a multi-byte character cut by the size limit */
            an_sb_puts(result, "{\"path\":");
            an_sb_json_str(result, ctx->path);
            an_sb_printf(result, ",\"bytes\":%zu,\"truncated\":%s,\"text\":", good, more ? "true" : "false");
            an_sb_json_str(result, buf);
            an_sb_puts(result, "}");
            rc = 0;
        }
    }
    free(buf);
    return rc;
}

static int tool_infer_generate(an_tool_ctx *ctx, const an_json *args, an_sb *result, char *err, size_t errlen)
{
    const an_backend *b = ctx->backend;
    const an_json *toks = an_json_get(args, "tokens");
    const char *prompt = an_json_str(an_json_get(args, "prompt"), NULL);
    long long n_out = 0;
    if (!b || !ctx->model) return tfail(err, errlen, "no model is loaded in this daemon%s", NULL);
    if (!prompt == !toks) return tfail(err, errlen, "give either prompt or tokens%s", NULL);
    if (prompt && !b->tokenize) return tfail(err, errlen, "this model takes tokens, not text%s", NULL);
    if (!an_json_int(an_json_get(args, "n_out"), 1, 256, &n_out)) return tfail(err, errlen, "n_out must be between 1 and 256%s", NULL);
    int longest = b->ctx(ctx->model);

    int32_t *in = (int32_t *)malloc((size_t)longest * sizeof(int32_t));
    int32_t *out = (int32_t *)malloc((size_t)n_out * sizeof(int32_t));
    int rc = -1, n = 0;
    if (!in || !out) {
        tfail(err, errlen, "out of memory%s", NULL);
        goto done;
    }
    if (prompt) {
        n = b->tokenize(ctx->model, prompt, strlen(prompt), in, longest);
        if (n < 0) n = longest; /* too long: caught below */
    } else {
        n = toks->u.arr.n < (size_t)longest ? (int)toks->u.arr.n : longest;
        for (int i = 0; i < n; i++) {
            long long v; /* validated as an int array by the toolbox */
            if (!an_json_int(toks->u.arr.items[i], 0, b->vocab(ctx->model) - 1, &v)) {
                tfail(err, errlen, "token id outside the vocabulary%s", NULL);
                goto done;
            }
            in[i] = (int32_t)v;
        }
    }
    if (n < 1) {
        tfail(err, errlen, "the prompt is empty%s", NULL);
        goto done;
    }
    if (n > longest - (int)n_out) {
        tfail(err, errlen, "prompt plus output exceeds the context window%s", NULL);
        goto done;
    }
    an_gen_timing tm;
    if (ctx->in_use) ctx->in_use(ctx->in_use_user, 1);
    int bad = an_generate(b, ctx->model, in, n, (int)n_out, 0, out, &tm);
    if (ctx->in_use) ctx->in_use(ctx->in_use_user, 0);
    if (bad) {
        tfail(err, errlen, "generation failed%s", NULL);
        goto done;
    }
    an_sb_puts(result, "{\"backend\":");
    an_sb_json_str(result, b->name);
    if (b == &AN_BACKEND_REF) an_sb_puts(result, ",\"note\":\"reference backend with random weights; output is not language\"");
    if (b->piece) {
        an_sb text;
        an_sb_init(&text);
        an_sb_puts(&text, "");
        for (int i = 0; i < tm.n_out; i++) {
            char buf[256];
            int k = b->piece(ctx->model, out[i], buf, sizeof(buf));
            for (int c = 0; c < k; c++)
                if (buf[c]) an_sb_putn(&text, &buf[c], 1); /* a zero byte would end the string early */
        }
        if (text.oom) result->oom = 1;
        an_sb_puts(result, ",\"text\":");
        an_sb_json_str(result, text.buf); /* bytes that are not UTF-8 become U+FFFD */
        an_sb_free(&text);
    }
    an_sb_puts(result, ",\"tokens\":[");
    for (int i = 0; i < tm.n_out; i++) an_sb_printf(result, "%s%d", i ? "," : "", (int)out[i]);
    an_sb_printf(result, "],\"prefill_s\":%.6g,\"decode_s\":%.6g}", tm.prefill_s, tm.decode_s);
    rc = 0;
done:
    free(in);
    free(out);
    return rc;
}

static const an_tool TOOL_CAPS_LIST = {
    "caps.list", "Describe the devices and memory domains of this machine.", "caps.read", NULL, 0, {{0}}, tool_caps_list};

static const an_tool TOOL_PLAN_PLACE = {
    "plan.place",
    "Rank the device placements for a model and request size.",
    "infer.plan",
    NULL,
    5,
    {{"model", AN_T_STRING, 1, "Model name, e.g. chat-8b-q4, or one measured on this machine."},
     {"n_prompt", AN_T_INT, 1, "Prompt length in tokens."},
     {"n_out", AN_T_INT, 1, "Tokens to generate."},
     {"objective", AN_T_STRING, 0, "latency (default) or energy."},
     {"split", AN_T_BOOL, 0, "Allow prefill and decode on different devices (default true)."}},
    tool_plan_place};

static const an_tool TOOL_FS_READ_TEXT = {
    "fs.read_text",
    "Read a UTF-8 text file.",
    "fs.read",
    "path",
    2,
    {{"path", AN_T_STRING, 1, "Absolute path of the file."},
     {"max_bytes", AN_T_INT, 0, "Read at most this many bytes (default 65536, limit 1048576)."}},
    tool_fs_read_text};

static const an_tool TOOL_INFER_GENERATE = {
    "infer.generate",
    "Continue a text with the loaded model, or token ids if it has no text.",
    "infer.run",
    NULL,
    3,
    {{"prompt", AN_T_STRING, 0, "Text to continue. Give this or tokens."},
     {"tokens", AN_T_INT_ARRAY, 0, "Prompt token ids."},
     {"n_out", AN_T_INT, 1, "Tokens to generate (1 to 256)."}},
    tool_infer_generate};

static const an_tool *const BUILTIN_TOOLS[] = {&TOOL_CAPS_LIST, &TOOL_PLAN_PLACE, &TOOL_FS_READ_TEXT,
                                               &TOOL_INFER_GENERATE};

/* ---------- toolbox --------------------------------------------------- */

void an_toolbox_init(an_toolbox *tb, const an_policy_set *policy, const char *agent, const an_system *system)
{
    memset(tb, 0, sizeof(*tb));
    tb->tools = BUILTIN_TOOLS;
    tb->n_tools = (int)(sizeof(BUILTIN_TOOLS) / sizeof(BUILTIN_TOOLS[0]));
    tb->policy = policy;
    tb->agent = agent;
    tb->ctx.system = system;
}

static const char *ptype_name(an_ptype t)
{
    switch (t) {
    case AN_T_STRING: return "string";
    case AN_T_INT: return "integer";
    case AN_T_NUMBER: return "number";
    case AN_T_BOOL: return "boolean";
    case AN_T_INT_ARRAY: return "array";
    }
    return "string";
}

static int type_ok(an_ptype t, const an_json *v)
{
    switch (t) {
    case AN_T_STRING: return v->type == AN_J_STR;
    case AN_T_INT: return an_json_int(v, -9007199254740992ll, 9007199254740992ll, NULL);
    case AN_T_NUMBER: return v->type == AN_J_NUM;
    case AN_T_BOOL: return v->type == AN_J_BOOL;
    case AN_T_INT_ARRAY:
        if (v->type != AN_J_ARR || v->u.arr.n > 65536) return 0;
        for (size_t i = 0; i < v->u.arr.n; i++)
            if (!an_json_int(v->u.arr.items[i], -2147483647ll, 2147483647ll, NULL)) return 0;
        return 1;
    }
    return 0;
}

static int validate_args(const an_tool *t, const an_json *args, char *err, size_t errlen)
{
    if (args && args->type != AN_J_OBJ) return tfail(err, errlen, "arguments must be an object%s", NULL);
    for (size_t i = 0; args && i < args->u.obj.n; i++) {
        int known = 0;
        for (int k = 0; k < t->n_params; k++)
            if (strcmp(args->u.obj.keys[i], t->params[k].name) == 0) known = 1;
        if (!known) return tfail(err, errlen, "unknown argument: %s", args->u.obj.keys[i]);
        for (size_t k = 0; k < i; k++)
            if (strcmp(args->u.obj.keys[i], args->u.obj.keys[k]) == 0)
                return tfail(err, errlen, "duplicate argument: %s", args->u.obj.keys[i]);
    }
    for (int k = 0; k < t->n_params; k++) {
        const an_json *v = an_json_get(args, t->params[k].name);
        if (!v) {
            if (t->params[k].required) return tfail(err, errlen, "missing argument: %s", t->params[k].name);
            continue;
        }
        if (!type_ok(t->params[k].type, v)) return tfail(err, errlen, "argument has the wrong type: %s", t->params[k].name);
    }
    return 0;
}

/* Records a decision. One that cannot be recorded sets audit_lost, and
 * an_toolbox_call then takes back its answer. */
static void audit(an_toolbox *tb, const char *tool, const char *capability, const char *scope, const char *decision,
                  const char *detail)
{
    an_sb sb;
    if (!tb->audit) return;
    an_sb_init(&sb);
    an_sb_printf(&sb, "{\"ts\":%lld,\"agent\":", (long long)time(NULL));
    an_sb_json_str(&sb, tb->agent ? tb->agent : "");
    an_sb_puts(&sb, ",\"tool\":");
    an_sb_json_str(&sb, tool);
    an_sb_puts(&sb, ",\"capability\":");
    an_sb_json_str(&sb, capability ? capability : "");
    an_sb_puts(&sb, ",\"scope\":");
    an_sb_json_str(&sb, scope ? scope : "");
    an_sb_puts(&sb, ",\"decision\":");
    an_sb_json_str(&sb, decision);
    an_sb_puts(&sb, ",\"detail\":");
    an_sb_json_str(&sb, detail ? detail : "");
    an_sb_puts(&sb, "}");
    if (sb.oom || !sb.buf || tb->audit(tb->audit_user, sb.buf) != 0) tb->audit_lost = 1;
    an_sb_free(&sb);
}

enum { MAX_DEPTH = 128 }; /* folders in a path; deeper ones are refused */

static an_call_status call_tool(an_toolbox *tb, const char *name, const an_json *args, an_sb *result, char *err,
                                size_t errlen);

/* What is not in the log was not answered: neither the result nor the reason
 * for a refusal goes out. The tools here change nothing, so taking the answer
 * back undoes the call; one that wrote something would need its record first. */
an_call_status an_toolbox_call(an_toolbox *tb, const char *name, const an_json *args, an_sb *result, char *err,
                               size_t errlen)
{
    an_call_status st = tb->audit_lost ? AN_CALL_FAILED : call_tool(tb, name, args, result, err, errlen);
    if (!tb->audit_lost) return st;
    if (result) an_sb_clear(result);
    tfail(err, errlen, "the audit log cannot be written, so no call is answered%s", NULL);
    return AN_CALL_FAILED;
}

static an_call_status call_tool(an_toolbox *tb, const char *name, const an_json *args, an_sb *result, char *err,
                                size_t errlen)
{
    const an_tool *t = NULL;
    char scope[AN_SCOPE_MAX];
    char resolved[AN_FS_PATH_MAX];
    an_fs_node nodes[MAX_DEPTH], file = {0, 0, 0};
    scope[0] = resolved[0] = '\0';
    if (err && errlen) err[0] = '\0';

    for (int i = 0; name && i < tb->n_tools; i++)
        if (strcmp(tb->tools[i]->name, name) == 0) t = tb->tools[i];
    if (!t) {
        tfail(err, errlen, "unknown tool: %s", name ? name : "(none)");
        audit(tb, name ? name : "", NULL, NULL, "unknown_tool", NULL);
        return AN_CALL_UNKNOWN_TOOL;
    }
    if (validate_args(t, args, err, errlen) != 0) {
        audit(tb, t->name, t->capability, NULL, "bad_args", err);
        return AN_CALL_BAD_ARGS;
    }
    if (t->scope_param) {
        const char *p = an_json_str(an_json_get(args, t->scope_param), NULL);
        if (!p || an_path_normalize(p, scope, sizeof(scope)) != 0) {
            tfail(err, errlen, "%s must be a full path to a file on this machine", t->scope_param);
            audit(tb, t->name, t->capability, NULL, "bad_args", err);
            return AN_CALL_BAD_ARGS;
        }
    }

    an_effect eff = an_policy_decide(tb->policy, tb->agent, t->capability, scope);
    if (eff != AN_DENY && scope[0]) {
        /* The grant has to cover where the path really leads, so a link
         * inside an allowed folder cannot point the tool somewhere else. */
        int n = -1;
        if (an_fs_resolve(scope, resolved, sizeof(resolved)) != 0) resolved[0] = '\0';
        else n = an_fs_chain(resolved, nodes, MAX_DEPTH);
        if (n < 0) eff = AN_DENY;
        else {
            an_effect e2 = decide(tb->policy, tb->agent, t->capability, resolved, 1);
            an_effect e3 = decide_other_names(tb->policy, tb->agent, t->capability, resolved, nodes, n);
            if (e2 > eff) eff = e2;
            if (e3 > eff) eff = e3;
            if (n > 0 && nodes[n - 1].len == strlen(resolved)) file = nodes[n - 1];
            tb->ctx.path = resolved;
            tb->ctx.file = &file;
        }
    }
    if (eff == AN_DENY) {
        if (err && errlen) snprintf(err, errlen, "permission denied: %s%s%s", t->capability, scope[0] ? " on " : "", scope);
        audit(tb, t->name, t->capability, scope, "deny", resolved[0] ? resolved : NULL);
        tb->ctx.path = NULL, tb->ctx.file = NULL;
        return AN_CALL_DENIED;
    }
    const char *decision = "allow";
    if (eff == AN_ASK) {
        an_approval q = {tb->agent, t->name, t->description, t->capability, scope[0] ? scope : NULL, resolved[0] ? resolved : NULL, args};
        an_answer a = tb->approve ? tb->approve(tb->approve_user, &q) : AN_ANSWER_NONE;
        if (a != AN_ANSWER_YES) {
            if (err && errlen)
                snprintf(err, errlen, "%s: %s%s%s", a == AN_ANSWER_NO ? "a person said no" : "approval required", t->capability,
                         scope[0] ? " on " : "", scope);
            audit(tb, t->name, t->capability, scope, a == AN_ANSWER_NO ? "refused" : "ask",
                  a == AN_ANSWER_NO ? NULL : tb->approve ? "no answer" : NULL);
            tb->ctx.path = NULL, tb->ctx.file = NULL;
            return a == AN_ANSWER_NO ? AN_CALL_DENIED : AN_CALL_NEEDS_APPROVAL;
        }
        decision = "approved";
    }

    int rc = t->fn(&tb->ctx, args, result, err, errlen);
    tb->ctx.path = NULL, tb->ctx.file = NULL;
    if (rc != 0 || result->oom) {
        if (rc == 0) tfail(err, errlen, "out of memory%s", NULL);
        audit(tb, t->name, t->capability, scope, decision, err && errlen && err[0] ? err : "tool failed");
        return AN_CALL_FAILED;
    }
    audit(tb, t->name, t->capability, scope, decision, "ok");
    return AN_CALL_OK;
}

int an_toolbox_check_policy(const an_toolbox *tb, char *err, size_t errlen)
{
    for (int i = 0; tb->policy && i < tb->policy->n_agents; i++) {
        const an_agent_policy *ap = &tb->policy->agents[i];
        for (int k = 0; k < ap->n_grants; k++) {
            const an_grant *g = &ap->grants[k];
            int used = 0, takes_path = 0;
            for (int t = 0; t < tb->n_tools; t++) {
                if (cap_match(g->capability, tb->tools[t]->capability) < 0) continue;
                used = 1;
                if (tb->tools[t]->scope_param) takes_path = 1;
            }
            if (!used) return tfail(err, errlen, "policy: no tool uses the capability \"%s\"", g->capability);
            if (g->scope[0] && !takes_path)
                return tfail(err, errlen, "policy: \"%s\" is not about files, so its grant cannot have a scope", g->capability);
        }
    }
    return 0;
}

int an_toolbox_read_paths(const an_toolbox *tb, const char **out)
{
    int n = 0;
    for (int i = 0; tb->policy && i < tb->policy->n_agents; i++) {
        const an_agent_policy *ap = &tb->policy->agents[i];
        if (!tb->agent || strcmp(ap->agent, tb->agent) != 0) continue;
        for (int k = 0; k < ap->n_grants; k++) {
            const an_grant *g = &ap->grants[k];
            int reads = 0;
            for (int t = 0; t < tb->n_tools; t++)
                if (tb->tools[t]->scope_param && cap_match(g->capability, tb->tools[t]->capability) >= 0) reads = 1;
            if (!reads || g->effect == AN_DENY) continue;
            if (!g->scope[0]) return -1;
            if (n < AN_MAX_GRANTS) out[n++] = g->real[0] ? g->real : g->scope;
        }
    }
    return n;
}

void an_toolbox_list_json(const an_toolbox *tb, an_sb *sb)
{
    an_sb_puts(sb, "[");
    for (int i = 0; i < tb->n_tools; i++) {
        const an_tool *t = tb->tools[i];
        if (i) an_sb_puts(sb, ",");
        an_sb_puts(sb, "{\"name\":");
        an_sb_json_str(sb, t->name);
        an_sb_puts(sb, ",\"description\":");
        an_sb_json_str(sb, t->description);
        an_sb_puts(sb, ",\"capability\":");
        an_sb_json_str(sb, t->capability);
        an_sb_puts(sb, ",\"access\":");
        if (t->scope_param) an_sb_json_str(sb, "by path");
        else an_sb_json_str(sb, an_effect_name(an_policy_decide(tb->policy, tb->agent, t->capability, NULL)));
        an_sb_puts(sb, ",\"inputSchema\":{\"type\":\"object\",\"properties\":{");
        for (int k = 0; k < t->n_params; k++) {
            if (k) an_sb_puts(sb, ",");
            an_sb_json_str(sb, t->params[k].name);
            an_sb_puts(sb, ":{\"type\":");
            an_sb_json_str(sb, ptype_name(t->params[k].type));
            if (t->params[k].type == AN_T_INT_ARRAY) an_sb_puts(sb, ",\"items\":{\"type\":\"integer\"}");
            an_sb_puts(sb, ",\"description\":");
            an_sb_json_str(sb, t->params[k].description);
            an_sb_puts(sb, "}");
        }
        an_sb_puts(sb, "},\"required\":[");
        int first = 1;
        for (int k = 0; k < t->n_params; k++) {
            if (!t->params[k].required) continue;
            if (!first) an_sb_puts(sb, ",");
            first = 0;
            an_sb_json_str(sb, t->params[k].name);
        }
        an_sb_puts(sb, "],\"additionalProperties\":false}}");
    }
    an_sb_puts(sb, "]");
}
