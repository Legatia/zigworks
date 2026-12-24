/* Mutation fuzzing of everything that parses untrusted text.
 *
 * Deterministic (fixed seed), so a failure reproduces. Most useful when the
 * build has MEDIATOROS_SANITIZE=ON: the properties below catch logic errors, the
 * sanitizers catch memory errors.
 */
#include "mediatoros/backend.h"
#include "mediatoros/cost.h"
#include "mediatoros/sched.h"
#include "mediatoros/tools.h"
#include "t.h"

#include <stdlib.h>

static uint64_t g_state = 0x1234567812345678ull;

static uint64_t rnd(void)
{
    uint64_t z = (g_state += 0x9E3779B97F4A7C15ull);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    return z ^ (z >> 31);
}

static size_t rnd_below(size_t n) { return n ? (size_t)(rnd() % n) : 0; }

static const char INTERESTING[] = "{}[]\",:\\\\u0000-+.eE0123456789 \t\ntruefalsenull/\x01\x7f\x80\xff";

/* Applies 1 to 4 random edits to buf (capacity cap). Returns the new length. */
static size_t mutate(char *buf, size_t len, size_t cap)
{
    int edits = 1 + (int)rnd_below(4);
    while (edits--) {
        switch (rnd_below(6)) {
        case 0: /* flip a byte */
            if (len) buf[rnd_below(len)] = (char)rnd();
            break;
        case 1: /* overwrite with a structural character */
            if (len) buf[rnd_below(len)] = INTERESTING[rnd_below(sizeof(INTERESTING) - 1)];
            break;
        case 2: /* insert a structural character */
            if (len + 1 < cap) {
                size_t at = rnd_below(len + 1);
                memmove(buf + at + 1, buf + at, len - at);
                buf[at] = INTERESTING[rnd_below(sizeof(INTERESTING) - 1)];
                len++;
            }
            break;
        case 3: /* delete a run */
            if (len > 1) {
                size_t at = rnd_below(len), n = 1 + rnd_below(8);
                if (n > len - at) n = len - at;
                memmove(buf + at, buf + at + n, len - at - n);
                len -= n;
            }
            break;
        case 4: /* truncate */
            if (len > 1) len = 1 + rnd_below(len);
            break;
        default: /* duplicate a run */
            if (len > 2) {
                size_t at = rnd_below(len), n = 1 + rnd_below(16);
                if (n > len - at) n = len - at;
                if (len + n < cap) {
                    memmove(buf + at + n, buf + at, len - at);
                    len += n;
                }
            }
            break;
        }
    }
    return len;
}

static const char *const JSON_SEEDS[] = {
    "{\"a\":1,\"b\":[true,false,null,-2.5e3],\"c\":{\"d\":\"x\\n\\u00e9\\ud83d\\ude00\"},\"e\":0.125}",
    "[[[[[[1,2],[3]],{}],\"\"],[]],{\"k\":{\"k\":{\"k\":[null]}}}]",
    "\"plain \\\"string\\\" with \\\\ escapes \\/ and \\t tabs\"",
    "-0.0e-10",
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"plan.place\",\"arguments\":{\"model\":\"chat-8b-q4\",\"n_prompt\":800,\"n_out\":200}}}",
};

static const char *const RPC_SEEDS[] = {
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"}",
    "{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"method\":\"tools/list\"}",
    "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"caps.list\",\"arguments\":{}}}",
    "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"plan.place\",\"arguments\":{\"model\":\"small-3b-q4\",\"n_prompt\":80,\"n_out\":20,\"objective\":\"energy\",\"split\":false}}}",
    "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"fs.read_text\",\"arguments\":{\"path\":\"" ROOT "/etc/../etc/hostname\",\"max_bytes\":10}}}",
    "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"infer.generate\",\"arguments\":{\"tokens\":[1,2,3,4],\"n_out\":3}}}",
    "{\"jsonrpc\":\"2.0\",\"method\":\"ping\"}",
};

static const char *const POLICY_SEED =
    "{\"agents\":[{\"name\":\"a\",\"grants\":[{\"capability\":\"fs.read\",\"scope\":\"" ROOT "/x/y/../z\",\"effect\":\"allow\"},"
    "{\"capability\":\"infer.*\",\"effect\":\"ask\"},{\"capability\":\"*\",\"effect\":\"deny\"}]},{\"name\":\"b\",\"grants\":[]}]}";

static const char *const COST_SEED =
    "{\"costs\":[{\"device\":\"cpu0\",\"device_name\":\"x\",\"backend\":\"b\",\"model\":{\"name\":\"m\",\"params\":1e9,\"bits\":4,"
    "\"n_layers\":10,\"d_model\":100,\"kv_bits\":16},\"prefill_s\":[0.1,1e-3,0],\"decode_s\":[0.05,1e-5],\"error\":0.02}]}";
static const char *const WORKLOAD_SEED =
    "{\"models\":[\"tiny-1b-q8\",{\"name\":\"mine\",\"params\":2e9,\"bits\":8,\"n_layers\":12,\"d_model\":1024}],"
    "\"jobs\":[{\"t\":0,\"class\":\"interactive\",\"model\":\"mine\",\"prompt\":100,\"out\":20},"
    "{\"t\":1.5,\"class\":\"background\",\"model\":0,\"prompt\":300,\"out\":5}]}";

#define CAP 2048

int main(void)
{
    static char buf[CAP];
    static an_policy_set policy, scratch_policy;
    char err[200];
    long parsed = 0, answered = 0, loaded = 0;

    /* 1. the JSON parser: never crashes, and whatever it accepts it can
     *    write back and read again to the same text */
    for (int it = 0; it < 40000; it++) {
        const char *seed = JSON_SEEDS[rnd_below(sizeof(JSON_SEEDS) / sizeof(JSON_SEEDS[0]))];
        size_t len = strlen(seed);
        memcpy(buf, seed, len);
        if (it % 10 == 0) { /* sometimes: pure noise */
            len = rnd_below(64);
            for (size_t i = 0; i < len; i++) buf[i] = (char)rnd();
        } else {
            len = mutate(buf, len, CAP);
        }
        an_jdoc *d = an_json_parse(buf, len, err, sizeof(err));
        if (!d) {
            if (err[0] == '\0') FAIL("rejection without a message");
            continue;
        }
        parsed++;
        an_sb a, b;
        an_sb_init(&a);
        an_sb_init(&b);
        an_sb_json_value(&a, an_jdoc_root(d));
        an_jdoc *d2 = a.buf ? an_json_parse(a.buf, a.len, err, sizeof(err)) : NULL;
        if (!d2) FAIL("parser rejected its own output");
        else {
            an_sb_json_value(&b, an_jdoc_root(d2));
            if (!b.buf || strcmp(a.buf, b.buf) != 0) FAIL("write/read/write is not a fixed point");
        }
        an_jdoc_free(d2);
        an_jdoc_free(d);
        an_sb_free(&a);
        an_sb_free(&b);
    }
    CHECK(parsed > 1000); /* the mutator is not just producing garbage */

    /* 2. the RPC entry point with every tool reachable: each reply is one
     *    line of valid JSON-RPC, or nothing */
    an_system sys;
    CHECK(an_profile_get("laptop-unified", &sys, err, sizeof(err)) == 0);
    {
        const char *pj = "{\"agents\":[{\"name\":\"fuzz\",\"grants\":[{\"capability\":\"*\",\"effect\":\"allow\"},"
                         "{\"capability\":\"fs.read\",\"scope\":\"" ROOT "/\",\"effect\":\"deny\"}]}]}";
        an_jdoc *d = an_json_parse(pj, strlen(pj), err, sizeof(err));
        CHECK(d && an_policy_from_json(an_jdoc_root(d), &policy, err, sizeof(err)) == 0);
        an_jdoc_free(d);
    }
    an_toolbox tb;
    an_toolbox_init(&tb, &policy, "fuzz", &sys);
    an_ref_cfg cfg = {32, 16, 1, 2, 300};
    an_ref_model *model = an_ref_model_create(&cfg, 3, err, sizeof(err));
    CHECK(model != NULL);
    tb.ctx.backend = &AN_BACKEND_REF;
    tb.ctx.model = model;
    an_rpc r;
    r.tb = &tb;
    an_sb out;
    an_sb_init(&out);
    for (int it = 0; it < 20000; it++) {
        const char *seed = RPC_SEEDS[rnd_below(sizeof(RPC_SEEDS) / sizeof(RPC_SEEDS[0]))];
        size_t len = strlen(seed);
        memcpy(buf, seed, len);
        if (it % 4) len = mutate(buf, len, CAP); /* every fourth request goes through untouched */
        /* did this request ask for fs.read_text? (same first-key-wins lookup the server uses) */
        int asks_fs = 0;
        an_jdoc *rq = an_json_parse(buf, len, NULL, 0);
        if (rq) {
            const an_json *q = an_jdoc_root(rq);
            asks_fs = strcmp(an_json_str(an_json_get(q, "method"), ""), "tools/call") == 0 &&
                      strcmp(an_json_str(an_json_get(an_json_get(q, "params"), "name"), ""), "fs.read_text") == 0;
            an_jdoc_free(rq);
        }
        an_sb_clear(&out);
        an_rpc_handle(&r, buf, len, &out);
        if (out.len == 0) continue;
        answered++;
        an_jdoc *d = an_json_parse(out.buf, out.len, err, sizeof(err));
        if (!d) {
            FAIL("reply is not valid JSON");
            continue;
        }
        const an_json *root = an_jdoc_root(d);
        int has_result = an_json_get(root, "result") != NULL, has_error = an_json_get(root, "error") != NULL;
        if (strcmp(an_json_str(an_json_get(root, "jsonrpc"), ""), "2.0") != 0) FAIL("reply without jsonrpc 2.0");
        if (has_result == has_error) FAIL("reply needs exactly one of result and error");
        if (memchr(out.buf, '\n', out.len)) FAIL("reply spans several lines");
        /* the deny on "/" must hold however the path is spelled */
        if (asks_fs && has_result) FAIL("fs.read_text succeeded under a deny-all grant");
        an_jdoc_free(d);
    }
    CHECK(answered > 5000);
    an_sb_free(&out);
    an_ref_model_free(model);

    /* 3. the loaders: whatever they accept must be internally consistent */
    for (int it = 0; it < 20000; it++) {
        int which = (int)rnd_below(4);
        const char *seed = which == 0 ? an_profile_json((int)rnd_below((size_t)an_profile_count()))
                                      : which == 1 ? POLICY_SEED : which == 2 ? WORKLOAD_SEED : COST_SEED;
        size_t len = strlen(seed);
        if (len >= CAP) continue;
        memcpy(buf, seed, len);
        len = mutate(buf, len, CAP);
        an_jdoc *d = an_json_parse(buf, len, NULL, 0);
        if (!d) continue;
        if (which == 0) {
            an_system s;
            if (an_system_from_json(an_jdoc_root(d), &s, err, sizeof(err)) == 0) {
                an_sb sb;
                loaded++;
                if (an_system_validate(&s, err, sizeof(err)) != 0) FAIL("loader accepted an invalid system");
                an_sb_init(&sb);
                an_system_to_json(&s, &sb);
                an_jdoc *back = sb.buf ? an_json_parse(sb.buf, sb.len, NULL, 0) : NULL;
                if (!back) FAIL("system does not serialise to valid JSON");
                an_jdoc_free(back);
                an_sb_free(&sb);
            }
        } else if (which == 1) {
            if (an_policy_from_json(an_jdoc_root(d), &scratch_policy, err, sizeof(err)) == 0) {
                loaded++;
                for (int a = 0; a < scratch_policy.n_agents; a++)
                    for (int g = 0; g < scratch_policy.agents[a].n_grants; g++) {
                        const char *sc = scratch_policy.agents[a].grants[g].scope;
                        if (sc[0] && strncmp(sc + (sizeof(ROOT) - 1), "/", 1) != 0) FAIL("policy scope is not absolute");
                        if (strstr(sc, "/../") || strstr(sc, "//")) FAIL("policy scope is not normalised");
                        /* whatever the slip, "any path" only comes from a grant that says nothing else */
                        const an_json *ja = an_json_get(an_jdoc_root(d), "agents")->u.arr.items[a];
                        const an_json *jg = an_json_get(ja, "grants")->u.arr.items[g];
                        if (!sc[0] && jg->u.obj.n != 2) FAIL("a grant lost its scope");
                        const char *star = strchr(scratch_policy.agents[a].grants[g].capability, '*');
                        if (star && star[1]) FAIL("policy wildcard that can never match");
                    }
                (void)an_policy_decide(&scratch_policy, "a", "fs.read", ROOT "/x/z/file");
            }
        } else if (which == 3) {
            static an_cost_book book;
            if (an_cost_book_from_json(an_jdoc_root(d), &book, err, sizeof(err)) == 0) {
                loaded++;
                for (int i = 0; i < book.n; i++) {
                    const an_cost *c = &book.e[i];
                    if (an_model_validate(&c->model, err, sizeof(err)) != 0 || !c->device[0]) FAIL("cost of nothing in particular");
                    for (int k = 0; k < 3; k++)
                        if (!(c->prefill[k] >= 0) || !(c->decode[k % 2] >= 0)) FAIL("negative step time");
                    if (!(c->prefill[0] + c->prefill[1] + c->prefill[2] > 0) || !(c->decode[0] + c->decode[1] > 0))
                        FAIL("a step that takes no time");
                }
            } else if (book.n != 0) FAIL("a refused cost file left something behind");
        } else {
            an_workload w;
            if (an_workload_from_json(an_jdoc_root(d), NULL, &w, err, sizeof(err)) == 0) {
                loaded++;
                for (int i = 0; i < w.n_jobs; i++)
                    if (w.jobs[i].model < 0 || w.jobs[i].model >= w.n_models || w.jobs[i].n_prompt < 1 ||
                        w.jobs[i].n_out < 1 || !(w.jobs[i].t_arrive >= 0))
                        FAIL("loader accepted an invalid job");
                an_workload_free(&w);
            }
        }
        an_jdoc_free(d);
    }
    CHECK(loaded > 500);
    printf("fuzz: %ld documents parsed, %ld rpc replies checked, %ld mutated configs loaded\n", parsed, answered, loaded);
    return t_report("fuzz");
}
