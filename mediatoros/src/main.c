/* MediatorOS - command line front end and stdio daemon. */
#include "mediatoros/approve.h"
#include "mediatoros/backend.h"
#include "mediatoros/caps.h"
#include "mediatoros/cost.h"
#include "mediatoros/exec.h"
#include "mediatoros/plan.h"
#include "mediatoros/sched.h"
#include "mediatoros/tools.h"
#include "mediatoros/train.h"
#include "mediatoros/tune.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "files.h"
#include "giveway.h"
#include "pairs.h"
#include "probe.h"
#include "sandbox.h"
#include "threads.h"
#include "tkernel.h"

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <fcntl.h>
#include <io.h>
#endif

#define LINE_MAX_BYTES (1024 * 1024)

/* What each command takes: how many plain words, then its options, those
 * with a value ending in "=". Anything else on the command line is an error:
 * a misspelled option that is ignored looks as if it had worked. */
#define O_MACHINE " --profile= --system= --host --bench --storage="
#define O_MODEL " --llama= --gguf= --adapter= --device= --threads="
#define O_WORK " --policy= --trace= --seed= --duration= --irate= --brate= --imodel= --bmodel= --json"
static const struct {
    const char *cmd;
    int words;
    const char *opts;
} COMMANDS[] = {
    {"probe", 0, " --bench --storage="},
    {"profiles", 1, ""},
    {"profile", 1, ""},
    {"models", 0, ""},
    {"plan", 0, O_MACHINE " --costs= --model= --prompt= --out= --objective= --no-split"},
    {"sim", 0, O_MACHINE O_WORK " --costs="},
    {"calibrate", 0, " --small"},
    {"measure", 0, O_MACHINE O_MODEL " --ctx= --on= --seconds= --max-ctx= --out="},
    {"run", 0, O_MACHINE O_MODEL O_WORK " --costs= --on= --no-cpu"},
    {"serve", 0, O_MACHINE O_MODEL " --costs= --ctx= --agent= --policy= --audit= --no-model --approvals= --approval-timeout= --sandbox="},
    {"approvals", 1, " --watch --full"},
    {"approve", 2, " --full"},
    {"deny", 2, " --full"},
    {"generate", 0, O_MODEL " --ctx= --prompt= --question= --system= --n-out="},
    {"finetune", 0, " --llama= --gguf= --threads= --ctx= --data= --pairs= --out= --rounds= --rate= --rank= --blocks= --engine="},
};
static const char *g_opts = ""; /* of the command being run */

/* 1 if arg is an option with a value, 0 without, -1 if it is not one here. */
static int kind_of(const char *arg)
{
    size_t n = strlen(arg);
    if (n < 3 || arg[0] != '-' || arg[1] != '-' || strpbrk(arg, " =")) return -1;
    for (const char *p = g_opts; (p = strstr(p, arg)) != NULL; p++)
        if (p[-1] == ' ' && (p[n] == '=' || p[n] == ' ' || !p[n])) return p[n] == '=';
    return -1;
}

static int check_args(int argc, char **argv, int words)
{
    for (int i = 2; i < argc; i++) {
        int k = kind_of(argv[i]);
        if (k < 0 && argv[i][0] != '-' && words-- > 0) continue;
        if (k < 0) {
            fprintf(stderr, "mediatoros: \"%s\" is not something \"mediatoros %s\" takes; run mediatoros without anything for the list\n", argv[i], argv[1]);
            return -1;
        }
        if (k && i + 1 >= argc) {
            fprintf(stderr, "mediatoros: %s needs a value\n", argv[i]);
            return -1;
        }
        for (int j = 2; j < i; j += kind_of(argv[j]) == 1 ? 2 : 1)
            if (strcmp(argv[j], argv[i]) == 0) {
                fprintf(stderr, "mediatoros: %s is given twice\n", argv[i]);
                return -1;
            }
        i += k;
    }
    return 0;
}

/* Where option key is, or 0. A value is never taken for an option. */
static int find_opt(int argc, char **argv, const char *key)
{
    for (int i = 2; i < argc; i += kind_of(argv[i]) == 1 ? 2 : 1)
        if (strcmp(argv[i], key) == 0) return i;
    return 0;
}

static const char *opt(int argc, char **argv, const char *key, const char *dflt)
{
    int i = find_opt(argc, argv, key);
    return i && i + 1 < argc ? argv[i + 1] : dflt;
}

/* The nth plain word after the command, from 0, or NULL. */
static const char *word(int argc, char **argv, int n)
{
    for (int i = 2; i < argc; i += kind_of(argv[i]) == 1 ? 2 : 1)
        if (kind_of(argv[i]) < 0 && n-- == 0) return argv[i];
    return NULL;
}

static int flag(int argc, char **argv, const char *key) { return find_opt(argc, argv, key) != 0; }

static char *read_file(const char *path, size_t *len)
{
    FILE *f = an_fopen(path, "rb");
    if (!f) return NULL;
    char *buf = (char *)malloc(AN_JSON_MAX_BYTES + 1);
    if (!buf) {
        fclose(f);
        return NULL;
    }
    *len = fread(buf, 1, AN_JSON_MAX_BYTES + 1, f);
    fclose(f);
    if (*len > AN_JSON_MAX_BYTES) {
        free(buf);
        return NULL;
    }
    return buf;
}

static an_jdoc *parse_file(const char *path, char *err, size_t errlen)
{
    size_t len = 0;
    char *text = read_file(path, &len);
    if (!text) {
        snprintf(err, errlen, "cannot read %s (missing, or larger than 4 MB)", path);
        return NULL;
    }
    an_jdoc *doc = an_json_parse(text, len, err, errlen);
    free(text);
    return doc;
}

/* This machine, measured as far as [--bench] [--storage DIR] ask for. */
static int probe_host(int argc, char **argv, an_system *s)
{
    char err[1200] = "";
    const char *dir = opt(argc, argv, "--storage", NULL);
    int rc = an_probe_host(s, flag(argc, argv, "--bench"), err, sizeof(err));
    if (rc == 0 && dir) {
        double gbs = an_bench_storage_gbs(dir, err, sizeof(err));
        if (gbs > 0) s->storage_gbs = gbs;
        else rc = -1;
    }
    if (rc != 0) fprintf(stderr, "mediatoros: %s\n", err);
    return rc;
}

static int load_costs(const char *path, an_cost_book *b)
{
    char err[300];
    an_jdoc *doc = parse_file(path, err, sizeof(err));
    int rc = doc ? an_cost_book_from_json(an_jdoc_root(doc), b, err, sizeof(err)) : -1;
    an_jdoc_free(doc);
    if (rc != 0) fprintf(stderr, "mediatoros: %s\n", err);
    return rc;
}

static int load_machine(int argc, char **argv, an_system *s, const char *dflt_profile);

/* A machine, and measured step times for it if there is a --costs FILE. */
static int load_system(int argc, char **argv, an_system *s, const char *dflt_profile)
{
    static an_cost_book book; /* the system points at it from here on */
    char err[300];
    const char *costs = opt(argc, argv, "--costs", NULL);
    if (load_machine(argc, argv, s, dflt_profile) != 0) return -1;
    if (!costs) return 0;
    if (load_costs(costs, &book) != 0) return -1;
    if (an_system_use_costs(s, &book, err, sizeof(err)) != 0) {
        fprintf(stderr, "mediatoros: %s\n", err);
        return -1;
    }
    return 0;
}

/* --profile NAME | --system FILE | --host [--bench] [--storage DIR] */
static int load_machine(int argc, char **argv, an_system *s, const char *dflt_profile)
{
    char err[200];
    const char *file = opt(argc, argv, "--system", NULL);
    const char *profile = opt(argc, argv, "--profile", NULL);
    if (file) {
        an_jdoc *doc = parse_file(file, err, sizeof(err));
        int rc = doc ? an_system_from_json(an_jdoc_root(doc), s, err, sizeof(err)) : -1;
        an_jdoc_free(doc);
        if (rc != 0) fprintf(stderr, "mediatoros: %s\n", err);
        return rc;
    }
    int host = dflt_profile && strcmp(dflt_profile, "host") == 0; /* for commands that really use the machine */
    if (host && profile) {
        fprintf(stderr, "mediatoros: %s runs on this machine, which --profile does not describe\n", argv[1]);
        return -1;
    }
    if (host || flag(argc, argv, "--host")) return probe_host(argc, argv, s);
    if (!profile) profile = dflt_profile;
    if (!profile) {
        fprintf(stderr, "mediatoros: choose a machine with --profile NAME, --system FILE or --host\n");
        return -1;
    }
    if (an_profile_get(profile, s, err, sizeof(err)) != 0) {
        fprintf(stderr, "mediatoros: %s\n", err);
        return -1;
    }
    return 0;
}

static void print_sb(an_sb *sb)
{
    if (sb->buf && !sb->oom) puts(sb->buf);
    an_sb_free(sb);
}

/* A whole number of at least 0 given as an option. -1 and a message if it is not one. */
static int count_opt(int argc, char **argv, const char *key, int dflt)
{
    const char *s = opt(argc, argv, key, NULL);
    char *end = NULL;
    long v = s ? strtol(s, &end, 10) : dflt;
    if (s && (end == s || *end || v < 0 || v > 100000000)) {
        fprintf(stderr, "mediatoros: %s needs a whole number, not \"%s\"\n", key, s);
        return -1;
    }
    return (int)v;
}

/* The options that only mean something for a model given with --llama and --gguf. */
static int check_llama_opts(int argc, char **argv)
{
    if (!opt(argc, argv, "--llama", NULL) && !opt(argc, argv, "--gguf", NULL) &&
        (opt(argc, argv, "--adapter", NULL) || opt(argc, argv, "--device", NULL) || opt(argc, argv, "--ctx", NULL) ||
         opt(argc, argv, "--threads", NULL))) {
        fprintf(stderr, "mediatoros: --adapter, --device, --ctx and --threads are for a model given with --llama and --gguf\n");
        return -1;
    }
    return 0;
}

/* --llama LIBRARY --gguf FILE [--adapter FILE] [--device NAME] [--ctx N] [--threads N]
 * Returns 1 if a model was opened, 0 if none was asked for, -1 on error. */
static int load_llama(int argc, char **argv, an_llama_model **out)
{
    an_llama_opts o;
    char err[1200];
    memset(&o, 0, sizeof(o));
    *out = NULL;
    o.library = opt(argc, argv, "--llama", NULL);
    o.gguf = opt(argc, argv, "--gguf", NULL);
    o.adapter = opt(argc, argv, "--adapter", NULL);
    o.device = opt(argc, argv, "--device", NULL);
    o.ctx = count_opt(argc, argv, "--ctx", 0);
    o.threads = count_opt(argc, argv, "--threads", 0);
    if (o.ctx < 0 || o.threads < 0) return -1;
    if (check_llama_opts(argc, argv) != 0) return -1;
    if (!o.library && !o.gguf) return 0;
    if (!o.library || !o.gguf) {
        fprintf(stderr, "mediatoros: --llama LIBRARY and --gguf FILE go together\n");
        return -1;
    }
    *out = an_llama_open(&o, err, sizeof(err));
    if (!*out) fprintf(stderr, "mediatoros: %s\n", err);
    return *out ? 1 : -1;
}

/* ---------- probe / profiles / models --------------------------------- */

static int cmd_probe(int argc, char **argv)
{
    an_system s;
    an_sb sb;
    if (probe_host(argc, argv, &s) != 0) return 1;
    an_sb_init(&sb);
    an_system_to_json(&s, &sb);
    print_sb(&sb);
    return 0;
}

static int cmd_profiles(int argc, char **argv)
{
    const char *name = word(argc, argv, 0);
    if (!name) {
        for (int i = 0; i < an_profile_count(); i++) puts(an_profile_name(i));
        return 0;
    }
    an_system s;
    char err[200];
    an_sb sb;
    if (an_profile_get(name, &s, err, sizeof(err)) != 0) {
        fprintf(stderr, "mediatoros: %s\n", err);
        return 1;
    }
    an_sb_init(&sb);
    an_system_to_json(&s, &sb);
    print_sb(&sb);
    return 0;
}

static int cmd_models(void)
{
    for (int i = 0; i < an_model_builtin_count(); i++) {
        an_model m;
        an_sb sb;
        an_model_builtin(an_model_builtin_name(i), &m);
        an_sb_init(&sb);
        an_model_to_json(&m, &sb);
        print_sb(&sb);
    }
    return 0;
}

/* ---------- plan ------------------------------------------------------- */

static int cmd_plan(int argc, char **argv)
{
    an_system s;
    an_model m;
    an_placement pl[AN_MAX_DEVICES * AN_MAX_DEVICES];
    an_plan_opts o;
    const char *mname = opt(argc, argv, "--model", "chat-8b-q4");
    const char *obj = opt(argc, argv, "--objective", "latency");
    int n_prompt = atoi(opt(argc, argv, "--prompt", "1000"));
    int n_out = atoi(opt(argc, argv, "--out", "200"));

    if (load_system(argc, argv, &s, "laptop-unified") != 0) return 1;
    if (an_model_find(&s, mname, &m) != 0) {
        fprintf(stderr, "mediatoros: unknown model %s (see: mediatoros models)\n", mname);
        return 1;
    }
    if (n_prompt < 1 || n_out < 1 || n_prompt > AN_MAX_TOKENS || n_out > AN_MAX_TOKENS) {
        fprintf(stderr, "mediatoros: --prompt and --out must be between 1 and %d\n", AN_MAX_TOKENS);
        return 1;
    }
    o.allow_split = !flag(argc, argv, "--no-split");
    o.objective = strcmp(obj, "energy") == 0 ? AN_OBJ_ENERGY : AN_OBJ_LATENCY;
    o.prefill_chunk = 0;
    int power = an_system_knows_power(&s);
    if (o.objective == AN_OBJ_ENERGY && !power) {
        fprintf(stderr, "mediatoros: %s does not say how much power its devices use, so energy cannot be compared\n", s.name);
        return 1;
    }
    int n = an_plan(&s, &m, n_prompt, n_out, &o, pl, AN_MAX_DEVICES * AN_MAX_DEVICES);

    printf("machine  %s\n", s.name);
    printf("model    %s: %.2f GB of weights\n", m.name, (double)an_model_weight_bytes(&m) / 1e9);
    printf("request  %d prompt tokens, %d output tokens, best %s first\n\n", n_prompt, n_out,
           o.objective == AN_OBJ_ENERGY ? "energy" : "latency");
    if (n == 0) printf("no device can run this request\n");
    else printf("  %-8s %-8s %12s %13s %10s %10s %10s  %s\n", "prefill", "decode", "first token", "decode speed", "total",
                "energy", "memory", "times from");
    for (int i = 0; i < n; i++) {
        char energy[32] = "unknown";
        if (power) snprintf(energy, sizeof(energy), "%.0f J", pl[i].energy_j);
        printf("  %-8s %-8s %10.2f s %7.1f tok/s %8.2f s %10s %7.2f GB  %s\n", s.dev[pl[i].prefill_dev].id,
               s.dev[pl[i].decode_dev].id, pl[i].prefill_s, pl[i].decode_tok_s, pl[i].total_s, energy,
               (double)pl[i].mem_bytes / 1e9, pl[i].measured ? "measuring" : "formula");
    }
    for (int d = 0; d < s.n_devices; d++) {
        an_fit f = an_device_fits(&s, d, &m, n_prompt + n_out);
        if (f != AN_FIT_OK) printf("\n  %s cannot run it: %s", s.dev[d].id, an_fit_name(f));
    }
    printf("\n");
    return 0;
}

/* ---------- sim -------------------------------------------------------- */

/* --trace FILE, or made-up requests. Free with an_workload_free. */
static int load_workload(int argc, char **argv, const an_system *s, double duration, an_workload *w)
{
    an_workload_spec spec;
    char err[300];
    const char *trace = opt(argc, argv, "--trace", NULL);
    memset(w, 0, sizeof(*w));
    if (trace) {
        an_jdoc *doc = parse_file(trace, err, sizeof(err));
        int rc = doc ? an_workload_from_json(an_jdoc_root(doc), s, w, err, sizeof(err)) : -1;
        an_jdoc_free(doc);
        if (rc != 0) fprintf(stderr, "mediatoros: %s\n", err);
        return rc;
    }
    an_workload_spec_default(&spec);
    if (duration > 0) spec.duration_s = duration;
    w->n_models = 2;
    if (an_model_find(s, opt(argc, argv, "--imodel", "chat-8b-q4"), &w->models[0]) != 0 ||
        an_model_find(s, opt(argc, argv, "--bmodel", "small-3b-q4"), &w->models[1]) != 0) {
        fprintf(stderr, "mediatoros: unknown model (see: mediatoros models)\n");
        return -1;
    }
    spec.seed = strtoull(opt(argc, argv, "--seed", "1"), NULL, 10);
    if (opt(argc, argv, "--duration", NULL)) spec.duration_s = atof(opt(argc, argv, "--duration", "0"));
    if (opt(argc, argv, "--irate", NULL)) spec.i_rate_hz = atof(opt(argc, argv, "--irate", "0"));
    if (opt(argc, argv, "--brate", NULL)) spec.b_rate_hz = atof(opt(argc, argv, "--brate", "0"));
    if (an_workload_generate(&spec, w, err, sizeof(err)) != 0) {
        fprintf(stderr, "mediatoros: %s\n", err);
        return -1;
    }
    return 0;
}

static void print_result_head(const an_system *s, const an_workload *w)
{
    int n[2] = {0, 0};
    for (int i = 0; i < w->n_jobs; i++) n[w->jobs[i].cls]++;
    printf("machine   %s\n", s->name);
    printf("workload  %d interactive + %d background requests\n\n", n[AN_CLASS_INTERACTIVE], n[AN_CLASS_BACKGROUND]);
}

static void print_result_columns(int width)
{
    printf("  %-*s | %-25s | %-21s | %s\n", width, "", "interactive", "background", "whole run");
    printf("  %-*s | %8s %8s %7s | %10s %10s | %9s %8s\n", width, "policy", "TTFT p50", "TTFT p95", "tok/s", "done mean",
           "done p95", "energy", "unplaced");
}

static void print_result(int width, const char *label, const an_sim_result *r, int power)
{
    const an_class_stats *a = &r->cls[AN_CLASS_INTERACTIVE], *b = &r->cls[AN_CLASS_BACKGROUND];
    char energy[32] = "unknown";
    if (power) snprintf(energy, sizeof(energy), "%.1f kJ", r->energy_j / 1000.0);
    printf("  %-*s | %6.2f s %6.2f s %7.1f | %8.1f s %8.1f s | %9s %8d\n", width, label, a->ttft_p50, a->ttft_p95,
           a->tok_s_mean, b->done_mean, b->done_p95, energy, r->unplaceable);
}

/* When each request came, got its first token and was done, in seconds from the start. */
static void print_requests_json(const an_workload *w, const an_job_result *job)
{
    printf("\"requests\":[");
    for (int i = 0; i < w->n_jobs; i++) {
        printf("%s{\"class\":\"%s\",\"arrives\":%.6g", i ? "," : "",
               w->jobs[i].cls == AN_CLASS_INTERACTIVE ? "interactive" : "background", w->jobs[i].t_arrive);
        if (job[i].placed) printf(",\"first\":%.6g,\"done\":%.6g", job[i].t_first, job[i].t_done);
        printf("}");
    }
    printf("],");
}

static void print_result_json(const char *policy, const char *extra, const an_sim_result *r, int power, const an_workload *w,
                              const an_job_result *job)
{
    char energy[32] = "null";
    if (power) snprintf(energy, sizeof(energy), "%.6g", r->energy_j);
    const an_class_stats *a = &r->cls[AN_CLASS_INTERACTIVE], *b = &r->cls[AN_CLASS_BACKGROUND];
    printf("{\"policy\":\"%s\",%s", policy, extra);
    if (job) print_requests_json(w, job);
    printf("\"interactive\":{\"n\":%d,\"ttft_mean\":%.6g,\"ttft_p50\":%.6g,\"ttft_p95\":%.6g,"
           "\"done_mean\":%.6g,\"done_p95\":%.6g,\"tok_s_mean\":%.6g},"
           "\"background\":{\"n\":%d,\"ttft_mean\":%.6g,\"done_mean\":%.6g,\"done_p95\":%.6g,\"tok_s_mean\":%.6g},"
           "\"makespan_s\":%.6g,\"energy_j\":%s,\"bg_tokens_per_s\":%.6g,\"unplaceable\":%d,\"steps\":%ld}",
           a->n, a->ttft_mean, a->ttft_p50, a->ttft_p95, a->done_mean, a->done_p95, a->tok_s_mean, b->n,
           b->ttft_mean, b->done_mean, b->done_p95, b->tok_s_mean, r->makespan_s, energy, r->bg_tokens_per_s,
           r->unplaceable, r->steps);
}

static int cmd_sim(int argc, char **argv)
{
    an_system s;
    an_workload w;
    char err[200];
    const char *pname = opt(argc, argv, "--policy", "all");
    int json = flag(argc, argv, "--json"), status = 0, printed = 0;

    if (load_system(argc, argv, &s, "laptop-unified") != 0) return 1;
    if (load_workload(argc, argv, &s, 0, &w) != 0) return 1;
    if (json) printf("[");
    else {
        print_result_head(&s, &w);
        print_result_columns(9);
    }
    for (int i = 0; i < an_sched_policy_count(); i++) {
        const an_sched_policy *p = an_sched_policy_at(i);
        an_sim_result r;
        if (strcmp(pname, "all") != 0 && strcmp(pname, p->name) != 0) continue;
        if (an_sim_run(&s, &w, p, NULL, &r, err, sizeof(err)) != 0) {
            fprintf(stderr, "mediatoros: %s: %s\n", p->name, err);
            status = 1;
            continue;
        }
        if (json && printed) printf(",");
        if (json) print_result_json(p->name, "", &r, an_system_knows_power(&s), NULL, NULL);
        else print_result(9, p->name, &r, an_system_knows_power(&s));
        printed++;
    }
    if (json) printf("]\n");
    else if (printed == 0) fprintf(stderr, "mediatoros: unknown policy %s (fifo, priority, slack or all)\n", pname);
    an_workload_free(&w);
    return printed == 0 ? 1 : status;
}

/* ---------- calibrate --------------------------------------------------- */

static int cmd_calibrate(int argc, char **argv)
{
    an_ref_cfg cfg;
    char err[200];
    int small = flag(argc, argv, "--small");
    cfg.vocab = 4096;
    cfg.d_model = small ? 256 : 1024;
    cfg.n_layers = small ? 4 : 8;
    cfg.n_heads = 8;
    cfg.ctx = 512;
    int n_prompt = 256, n_out = 33;

    printf("measuring this CPU with one thread...\n");
    double bw = an_bench_read_bandwidth_gbs((size_t)256 * 1024 * 1024, 1);
    double gf = an_bench_kernel_gflops(1);
    printf("  read bandwidth   %.1f GB/s\n  kernel compute   %.1f GFLOPS\n\n", bw, gf);

    an_ref_model *m = an_ref_model_create(&cfg, 42, err, sizeof(err));
    if (!m) {
        fprintf(stderr, "mediatoros: %s\n", err);
        return 1;
    }
    an_model desc;
    an_ref_model_describe(m, &desc);
    printf("reference model: %d layers, width %d, %.0f M weights, %.0f MB\n", cfg.n_layers, cfg.d_model,
           desc.params / 1e6, (double)an_model_weight_bytes(&desc) / 1e6);

    int32_t *prompt = (int32_t *)malloc((size_t)n_prompt * sizeof(int32_t));
    int32_t *out = (int32_t *)malloc((size_t)n_out * sizeof(int32_t));
    if (!prompt || !out) {
        fprintf(stderr, "mediatoros: out of memory\n");
        return 1;
    }
    for (int i = 0; i < n_prompt; i++) prompt[i] = (i * 37 + 11) % cfg.vocab;
    an_gen_timing tm;
    if (an_generate(&AN_BACKEND_REF, m, prompt, n_prompt, n_out, AN_PREFILL_CHUNK_DEFAULT, out, &tm) != 0) {
        fprintf(stderr, "mediatoros: generation failed\n");
        return 1;
    }

    /* the same request through the cost model, on a one-device system built
     * from the measurements above */
    an_system s;
    memset(&s, 0, sizeof(s));
    an_strlcpy(s.name, "this-cpu-1-thread", sizeof(s.name));
    s.storage_gbs = 1.0;
    s.n_domains = 1;
    an_strlcpy(s.domain[0].id, "ram", sizeof(s.domain[0].id));
    s.domain[0].bytes = (uint64_t)64 << 30;
    s.domain[0].bandwidth_gbs = bw;
    s.n_devices = 1;
    an_strlcpy(s.dev[0].id, "cpu0", sizeof(s.dev[0].id));
    s.dev[0].kind = AN_DEV_CPU;
    s.dev[0].mem_limit = s.domain[0].bytes;
    s.dev[0].bandwidth_gbs = bw;
    s.dev[0].compute_gflops = gf;
    s.dev[0].precisions = AN_PREC_FP32;
    s.dev[0].features = AN_FEAT_DYNAMIC_SHAPES;
    an_placement pl;
    if (an_plan_eval(&s, &desc, n_prompt, n_out, 0, 0, AN_PREFILL_CHUNK_DEFAULT, &pl) != 0) {
        fprintf(stderr, "mediatoros: cost model rejected the request\n");
        return 1;
    }
    double meas_dec = tm.decode_s / (n_out - 1), pred_dec = pl.decode_s / (n_out - 1);
    printf("request: %d prompt tokens, %d output tokens\n\n", n_prompt, n_out);
    printf("  %-18s %12s %12s %10s\n", "", "predicted", "measured", "ratio");
    printf("  %-18s %10.3f s %10.3f s %9.2fx\n", "prefill", pl.prefill_s, tm.prefill_s, tm.prefill_s / pl.prefill_s);
    printf("  %-18s %9.2f ms %9.2f ms %9.2fx\n", "decode, per token", pred_dec * 1e3, meas_dec * 1e3, meas_dec / pred_dec);
    printf("\nratio = measured / predicted; above 1 means the real run was slower than the model.\n");
    free(prompt);
    free(out);
    an_ref_model_free(m);
    return 0;
}

/* ---------- serve ------------------------------------------------------- */

/* One decision a line. When a line cannot be written, as on a full disk, the
 * toolbox is told, and it answers nothing from then on: a log with gaps would
 * look like one without. */
static int audit_to_file(void *user, const char *line)
{
    FILE *f = (FILE *)user;
    if (fputs(line, f) >= 0 && fputc('\n', f) != EOF && fflush(f) == 0) return 0;
    fprintf(stderr, "mediatoros: the audit log cannot be written (%s), so no call is answered from here on\n", strerror(errno));
    return -1;
}

/* Reads one line of raw bytes, without its newline. Any byte may appear in it,
 * NUL included, so *len is the only length there is. Returns 1 for a line,
 * 0 at the end of the input, -1 for a line over cap bytes (skipped whole). */
static int read_line(FILE *f, char *buf, size_t cap, size_t *len)
{
    size_t n = 0;
    int c;
    while ((c = getc(f)) != EOF && c != '\n') {
        if (n < cap) buf[n] = (char)c;
        n++;
    }
    if (c == EOF && n == 0) return 0;
    *len = n < cap ? n : cap;
    return n > cap ? -1 : 1;
}

/* ---------- measure ---------------------------------------------------- */

static void compare_step(const char *what, an_work formula, an_work real, const an_device *d)
{
    double a = an_work_seconds(formula, d, d->bandwidth_gbs), b = an_work_seconds(real, d, d->bandwidth_gbs);
    printf("  %-34s %9.2f ms %9.2f ms %9.2fx\n", what, a * 1e3, b * 1e3, b / a);
}

static int cmd_measure(int argc, char **argv)
{
    static an_cost_book book;
    an_system s;
    an_cost c;
    an_cost_opts o;
    char err[300];
    const char *file = opt(argc, argv, "--out", NULL);
    const char *on = opt(argc, argv, "--on", NULL);
    const an_backend *b = &AN_BACKEND_REF;
    an_llama_model *llama = NULL;
    an_ref_model *ref = NULL;
    if (check_llama_opts(argc, argv) != 0) return 1; /* before a GPU is looked for, which may not be there */
    if (load_machine(argc, argv, &s, "host") != 0) return 1;
    if (!on) on = opt(argc, argv, "--device", NULL) && strcmp(opt(argc, argv, "--device", ""), "cpu") != 0 ? "gpu0" : "cpu0";
    int dev = an_system_find_device(&s, on);
    if (dev < 0) {
        fprintf(stderr, "mediatoros: this machine has no device %s\n", on);
        return 1;
    }
    /* read the file first, so a mistake in its name shows before the wait */
    FILE *old = file ? an_fopen(file, "rb") : NULL;
    if (old) {
        fclose(old);
        if (load_costs(file, &book) != 0) return 1;
    }
    memset(&o, 0, sizeof(o));
    memset(&c, 0, sizeof(c));
    int sec = count_opt(argc, argv, "--seconds", 0);
    o.max_ctx = count_opt(argc, argv, "--max-ctx", 0);
    o.seconds = sec;
    if (sec < 0 || o.max_ctx < 0) return 1;
    int real = load_llama(argc, argv, &llama);
    if (real < 0) return 1;
    if (real) b = &AN_BACKEND_LLAMA;
    else {
        an_ref_cfg cfg = {4096, 256, 4, 8, 512};
        ref = an_ref_model_create(&cfg, 42, err, sizeof(err));
        if (!ref) {
            fprintf(stderr, "mediatoros: %s\n", err);
            return 1;
        }
    }
    int rc = an_cost_measure(b, real ? (void *)llama : (void *)ref, &o, &c, err, sizeof(err));
    an_strlcpy(c.device, s.dev[dev].id, sizeof(c.device));
    an_strlcpy(c.device_name, s.dev[dev].name, sizeof(c.device_name));
    if (rc == 0 && an_cost_book_put(&book, &c) != 0) {
        snprintf(err, sizeof(err), "%s already holds %d measurements, which is the most", file ? file : "the list", AN_MAX_COSTS);
        rc = -1;
    }
    if (rc != 0) fprintf(stderr, "mediatoros: %s\n", err);
    else {
        an_system with = s;
        an_sb sb;
        an_system_use_costs(&with, &book, err, sizeof(err));
        int chunk = AN_PREFILL_CHUNK_DEFAULT;
        printf("%s on %s (%s), by %s\n\n", c.model.name, c.device, c.device_name, c.backend);
        printf("  %-34s %12s %12s %10s\n", "", "formula", "measured", "ratio");
        compare_step("reading 64 tokens, at the start", an_work_prefill(&c.model, chunk, 0), an_step_prefill(&with, dev, &c.model, chunk, 0), &s.dev[dev]);
        compare_step("reading 64 tokens, after 448", an_work_prefill(&c.model, chunk, 448), an_step_prefill(&with, dev, &c.model, chunk, 448), &s.dev[dev]);
        compare_step("writing a token, after 1", an_work_decode(&c.model, 1), an_step_decode(&with, dev, &c.model, 1), &s.dev[dev]);
        compare_step("writing a token, after 448", an_work_decode(&c.model, 448), an_step_decode(&with, dev, &c.model, 448), &s.dev[dev]);
        printf("\nthe measured steps are typically %.0f%% away from the line drawn through them\n", c.error * 100);
        an_sb_init(&sb);
        an_cost_book_to_json(&book, &sb);
        an_sb_puts(&sb, "\n");
        /* an error on the way leaves the older measurements */
        if (file && (sb.oom || !sb.buf || an_write_whole(file, sb.buf, sb.len) != 0)) {
            fprintf(stderr, "mediatoros: cannot write %s; it is as it was\n", file);
            rc = -1;
        }
        an_sb_free(&sb);
    }
    an_llama_close(llama);
    an_ref_model_free(ref);
    return rc == 0 ? 0 : 1;
}

/* ---------- run -------------------------------------------------------- */

/* A model file, or the reference model, and the device to run it on. */
typedef struct {
    an_llama_opts llama; /* no library = the reference model */
    int ref_ctx;
    char err[1200]; /* why it did not open */
} run_model;

static void *run_open(void *user)
{
    run_model *r = (run_model *)user;
    if (r->llama.library) return an_llama_open(&r->llama, r->err, sizeof(r->err));
    an_ref_cfg cfg = {4096, 256, 4, 8, r->ref_ctx};
    return an_ref_model_create(&cfg, 42, r->err, sizeof(r->err));
}

static void run_close(void *model, void *user)
{
    if (((run_model *)user)->llama.library) an_llama_close((an_llama_model *)model);
    else an_ref_model_free((an_ref_model *)model);
}

/* Opens the model for one device, and times its steps unless --costs had
 * them. The first device says what the model is: they all run the same one. */
static int run_prepare(an_system *s, an_cost_book *book, an_exec_binding *b, int first, an_model *m, int json)
{
    run_model *r = (run_model *)b->user;
    void *h = run_open(r);
    int rc = -1;
    if (!h) {
        fprintf(stderr, "mediatoros: %s\n", r->err);
        return -1;
    }
    b->ctx = b->backend->ctx(h);
    if (first) b->backend->describe(h, m);
    if (an_cost_find(s, b->dev, m)) rc = 0;
    else {
        an_cost c;
        an_cost_opts o = {0, 0, 3.0, NULL};
        char err[300];
        if (!json) printf("measuring %s on %s first\n", m->name, s->dev[b->dev].id), fflush(stdout);
        memset(&c, 0, sizeof(c));
        an_strlcpy(c.device, s->dev[b->dev].id, sizeof(c.device));
        an_strlcpy(c.device_name, s->dev[b->dev].name, sizeof(c.device_name));
        rc = an_cost_measure(b->backend, h, &o, &c, err, sizeof(err));
        c.model = *m;
        if (rc == 0 && an_cost_book_put(book, &c) != 0) {
            snprintf(err, sizeof(err), "--costs already holds %d measurements, which is the most", AN_MAX_COSTS);
            rc = -1;
        }
        if (rc == 0) rc = an_system_use_costs(s, book, err, sizeof(err));
        if (rc != 0) fprintf(stderr, "mediatoros: %s\n", err);
    }
    run_close(h, r);
    return rc;
}

static int cmd_run(int argc, char **argv)
{
    static an_cost_book book;
    static run_model models[2];
    an_exec_binding bind[2];
    an_system s;
    an_workload w;
    char err[300];
    const char *pname = opt(argc, argv, "--policy", "slack");
    const char *gpu = opt(argc, argv, "--device", NULL);
    int json = flag(argc, argv, "--json"), n_bind = 0, printed = 0, status = 0, longest = 0;
    int threads = count_opt(argc, argv, "--threads", 0);
    const char *lib = opt(argc, argv, "--llama", NULL), *gguf = opt(argc, argv, "--gguf", NULL);
    const char *adapter = opt(argc, argv, "--adapter", NULL);

    if (threads < 0) return 1;
    if (gpu && strcmp(gpu, "cpu") == 0) gpu = NULL;
    if (!lib != !gguf || ((gpu || threads || adapter) && !lib)) {
        fprintf(stderr, "mediatoros: --llama LIBRARY and --gguf FILE go together, and --adapter, --device and --threads need them\n");
        return 1;
    }
    if (!gpu && (opt(argc, argv, "--on", NULL) || flag(argc, argv, "--no-cpu"))) {
        fprintf(stderr, "mediatoros: --on and --no-cpu need a GPU, given with --device\n");
        return 1;
    }
    if (strcmp(pname, "all") != 0 && !an_sched_policy_by_name(pname)) {
        fprintf(stderr, "mediatoros: unknown policy %s (fifo, priority, slack or all)\n", pname);
        return 1;
    }
    if (load_system(argc, argv, &s, "host") != 0) return 1;
    if (s.costs) book = *s.costs;
    if (load_workload(argc, argv, &s, 60.0, &w) != 0) return 1;

    memset(bind, 0, sizeof(bind));
    for (int i = 0; i < 2; i++) { /* the CPU, and the GPU if one is named */
        const char *id = i == 0 ? "cpu0" : opt(argc, argv, "--on", "gpu0");
        if (i == 0 ? gpu && flag(argc, argv, "--no-cpu") : !gpu) continue;
        bind[n_bind].dev = an_system_find_device(&s, id);
        if (bind[n_bind].dev < 0 || (i == 1 && s.dev[bind[n_bind].dev].kind == AN_DEV_CPU)) {
            fprintf(stderr, "mediatoros: this machine has no %s %s\n", i == 0 ? "device" : "GPU called", id);
            an_workload_free(&w);
            return 1;
        }
        models[i].llama.device = i == 0 ? NULL : gpu;
        bind[n_bind].user = &models[i];
        bind[n_bind].backend = lib ? &AN_BACKEND_LLAMA : &AN_BACKEND_REF;
        bind[n_bind].open = run_open;
        bind[n_bind++].close = run_close;
    }
    /* every request runs on the one model there is, whatever the trace says */
    for (int i = 0; i < w.n_jobs; i++) {
        w.jobs[i].model = 0;
        if (w.jobs[i].n_prompt + w.jobs[i].n_out > longest) longest = w.jobs[i].n_prompt + w.jobs[i].n_out;
    }
    w.n_models = 1;
    if (longest < 512) longest = 512; /* enough to measure with */
    for (int i = 0; i < 2; i++) {
        models[i].llama.library = lib;
        models[i].llama.gguf = gguf;
        models[i].llama.adapter = adapter;
        models[i].llama.threads = threads;
        models[i].llama.ctx = models[i].ref_ctx = longest;
    }
    for (int i = 0; i < n_bind; i++)
        if (run_prepare(&s, &book, &bind[i], i == 0, &w.models[0], json) != 0) {
            an_workload_free(&w);
            return 1;
        }

    an_exec_opts want = {0, NULL, NULL, NULL};
    if (json && !(want.per_job = (an_job_result *)calloc((size_t)w.n_jobs + 1, sizeof(*want.per_job)))) {
        fprintf(stderr, "mediatoros: out of memory\n");
        an_workload_free(&w);
        return 1;
    }
    if (json) printf("[");
    else {
        print_result_head(&s, &w);
        printf("model     %s, for all of them, on made-up text\n\n", w.models[0].name);
        print_result_columns(19);
    }
    for (int i = 0; i < an_sched_policy_count(); i++) {
        const an_sched_policy *p = an_sched_policy_at(i);
        an_sim_result real, sim;
        char label[64];
        if (strcmp(pname, "all") != 0 && strcmp(pname, p->name) != 0) continue;
        for (int k = 0; k < 2; k++) models[k].err[0] = 0;
        /* the simulator knows nothing of bindings: give it a machine with only these devices */
        an_system only = s;
        only.n_devices = 0;
        for (int d = 0; d < s.n_devices; d++)
            for (int k = 0; k < n_bind; k++)
                if (bind[k].dev == d) only.dev[only.n_devices++] = s.dev[d];
        if (an_sim_run(&only, &w, p, NULL, &sim, err, sizeof(err)) != 0 ||
            an_exec_run(&s, &w, p, bind, n_bind, &want, &real, err, sizeof(err)) != 0) {
            fprintf(stderr, "mediatoros: %s: %s\n", p->name, err);
            status = 1;
            continue;
        }
        if (json) {
            snprintf(label, sizeof(label), "\"real\":true,\"failed\":%d,", real.failed);
            printf("%s", printed ? "," : "");
            print_result_json(p->name, label, &real, an_system_knows_power(&s), &w, want.per_job);
            printf(",");
            print_result_json(p->name, "\"real\":false,", &sim, an_system_knows_power(&s), NULL, NULL);
        } else {
            snprintf(label, sizeof(label), "%s, real", p->name);
            print_result(19, label, &real, an_system_knows_power(&s));
            snprintf(label, sizeof(label), "%s, simulated", p->name);
            print_result(19, label, &sim, an_system_knows_power(&s));
        }
        if (real.failed > 0) {
            fprintf(stderr, "mediatoros: %d of %d requests failed%s%s\n", real.failed, w.n_jobs, models[0].err[0] || models[1].err[0] ? ": " : "",
                    models[0].err[0] ? models[0].err : models[1].err);
            status = 1;
        }
        fflush(stdout);
        printed++;
    }
    if (json) printf("]\n");
    free(want.per_job);
    an_workload_free(&w);
    return status;
}

/* ---------- generate -------------------------------------------------- */

/* Runs the model on what is in tokens and writes the text it makes: to f, or
 * into buf if there is no f. Returns 0 or -1. */
static int make_text(an_llama_model *m, const int32_t *in, int n, int n_out, FILE *f, char *buf, size_t max, an_gen_timing *tm)
{
    const an_backend *b = &AN_BACKEND_LLAMA;
    int32_t *out = (int32_t *)malloc((size_t)n_out * sizeof(int32_t));
    size_t used = 0;
    int rc = out ? an_generate(b, m, in, n, n_out, 512, out, tm) : -1; /* in large pieces: nothing else waits here */
    for (int i = 0; rc == 0 && i < tm->n_out; i++) {
        char piece[256];
        int k = b->piece(m, out[i], piece, sizeof(piece));
        if (k <= 0) continue;
        if (f) fwrite(piece, 1, (size_t)k, f);
        else if (used + (size_t)k >= max) break;
        else memcpy(buf + used, piece, (size_t)k), used += (size_t)k;
    }
    if (max) buf[used] = '\0';
    free(out);
    return rc;
}

static int cmd_generate(int argc, char **argv)
{
    const char *prompt = opt(argc, argv, "--prompt", NULL), *question = opt(argc, argv, "--question", NULL);
    const char *system = opt(argc, argv, "--system", NULL), *start = question ? question : prompt;
    int n_out = count_opt(argc, argv, "--n-out", question ? 256 : 64);
    an_llama_model *m = NULL;
    char err[300] = "";
    if (n_out < 0) return 1;
    if (!start || !start[0] || (prompt && question) || n_out < 1 || !opt(argc, argv, "--llama", NULL)) {
        fprintf(stderr, "mediatoros: generate needs --llama LIBRARY --gguf FILE and either --prompt TEXT or --question TEXT\n");
        return 1;
    }
    if (system && (!question || !system[0])) {
        fprintf(stderr, "mediatoros: --system goes with a --question\n");
        return 1;
    }
    if (load_llama(argc, argv, &m) != 1) return 1;
    int longest = AN_BACKEND_LLAMA.ctx(m), rc = 1, n = -1;
    int32_t *in = (int32_t *)malloc((size_t)longest * sizeof(int32_t));
    an_gen_timing tm;
    if (in && question) {
        an_turn turns[2] = {{"system", system}, {"user", question}};
        n = an_llama_chat(m, system ? turns : turns + 1, system ? 2 : 1, in, NULL, longest, err, sizeof(err));
    } else if (in) n = AN_BACKEND_LLAMA.tokenize(m, prompt, strlen(prompt), in, longest);
    if (!in) fprintf(stderr, "mediatoros: out of memory\n");
    else if (err[0]) fprintf(stderr, "mediatoros: %s\n", err);
    else if (n < 1 || n_out > longest - n) fprintf(stderr, "mediatoros: the %s and the output do not fit in %d tokens\n", question ? "question" : "prompt", longest);
    else if (make_text(m, in, n, n_out, stdout, NULL, 0, &tm) != 0) fprintf(stderr, "mediatoros: generation failed\n");
    else {
        putchar('\n');
        fprintf(stderr, "%d prompt tokens in %.3f s; %d tokens, %.1f per second after the first\n", n, tm.prefill_s, tm.n_out,
                tm.decode_s > 0 ? (tm.n_out - 1) / tm.decode_s : 0.0);
        rc = 0;
    }
    free(in);
    an_llama_close(m);
    return rc;
}

/* ---------- finetune --------------------------------------------------- */

/* Training gives way to all of these; see giveway.h. */
static an_busy *g_busy;
static void model_in_use(void *user, int yes)
{
    if (yes) an_busy_begin((an_busy *)user);
    else an_busy_end((an_busy *)user);
}

/* About nothing in particular, to see what a model forgets. */
static const char OTHER_TEXT[] =
    "Water boils at a lower temperature on a high mountain, because the air there presses less on its surface. A cook who "
    "lives in such a place has to boil rice and beans for longer, since the water never gets as hot as it would by the sea. "
    "In the seventeenth century, people carried barometers up hills to show that the weight of the air falls with height. "
    "The capital of France is Paris, and the river that runs through it is called the Seine. Bread rises because yeast eats "
    "sugar and gives off a gas that is caught in the dough. When it is baked, the gas grows with the heat, and the walls "
    "between the bubbles set. She closed the door behind her, looked at the clock and decided that there was still time for a "
    "cup of coffee before the train left. If a train travels at sixty kilometres an hour for two hours and a half, it covers "
    "one hundred and fifty kilometres.";

static void show_time(double s)
{
    if (s < 90) printf("%.0f s", s);
    else if (s < 5400) printf("%.0f min", s / 60);
    else printf("%.1f hours", s / 3600);
}

typedef struct {
    double last_line;
    const char *what; /* "pieces" or "pairs" */
} tune_view;

static void show_tuning(void *user, const an_tune_progress *p)
{
    tune_view *v = (tune_view *)user;
    if (p->check > 0 && p->round == 0) {
        printf("%d %s to train on, %d kept aside to check with\n\n"
               "                      %15s   other text   (how surprised the model is: lower is better)\n"
               "  before              %15.3f %12.3f\n", p->n_train, v->what, p->n_check,
               strcmp(v->what, "pairs") == 0 ? "answers aside" : "text kept aside", p->check, p->other);
    } else if (p->check > 0) {
        printf("  after round %-7d %15.3f %12.3f   %s\n", p->round, p->check, p->other, p->saved ? "kept" : "not better, so not kept");
    } else {
        /* a line per step would be too much for short ones */
        if (p->step > 1 && an_now_s() - v->last_line < 30) return;
        printf("  round %d of %d, step %d of %d, up to about ", p->round, p->rounds, p->step, p->steps);
        show_time(p->seconds_left);
        printf(" left\n");
        v->last_line = an_now_s();
    }
    fflush(stdout);
}

static void show_pause(int paused)
{
    fprintf(stderr, paused ? "  (paused: a model is in use)\n" : "  (going on)\n");
}

/* One line of a text, however long it is and whatever is in it. */
static void show_line(const char *label, const char *text)
{
    int shown = 0;
    printf("    %-13s", label);
    for (const char *p = text; *p; p++) {
        unsigned char c = (unsigned char)*p;
        if (shown >= 200 && (c & 0xC0) != 0x80) { /* not in the middle of a letter */
            printf(" ...");
            break;
        }
        putchar(c < 32 || c == 127 ? ' ' : c);
        shown++;
    }
    printf("\n");
}

/* What the model says to a few of the questions kept aside, before and after. */
static void show_answers(const an_llama_opts *o, const char *adapter, const char *text, const an_pairs *pairs, const an_tune_result *r)
{
    char said[2][3][400], err[300];
    memset(said, 0, sizeof(said));
    for (int with = 0; with < 2; with++) {
        an_llama_opts mine = *o;
        mine.adapter = with ? adapter : NULL;
        mine.ctx = 1024 + o->ctx;
        an_llama_model *m = an_llama_open(&mine, err, sizeof(err));
        for (int i = 0; i < r->n_aside; i++) {
            an_turn turns[AN_PAIR_TURNS];
            an_jdoc *doc = NULL;
            an_gen_timing tm;
            static int32_t in[8192];
            int k = m ? an_pairs_line(text + pairs->line[r->aside[i]], (size_t)pairs->len[r->aside[i]], turns, &doc, err, sizeof(err)) : -1;
            int n = k > 1 ? an_llama_chat(m, turns, k - 1, in, NULL, 8192, err, sizeof(err)) : -1;
            if (n < 1 || n + 64 > AN_BACKEND_LLAMA.ctx(m) || make_text(m, in, n, 64, NULL, said[with][i], 400, &tm) != 0)
                an_strlcpy(said[with][i], "(could not be asked)", 400);
            an_jdoc_free(doc);
        }
        an_llama_close(m);
    }
    printf("\nQuestions it was not trained on:\n");
    for (int i = 0; i < r->n_aside; i++) {
        an_turn turns[AN_PAIR_TURNS];
        an_jdoc *doc = NULL;
        int k = an_pairs_line(text + pairs->line[r->aside[i]], (size_t)pairs->len[r->aside[i]], turns, &doc, err, sizeof(err));
        if (k < 2) continue;
        printf("  line %d\n", pairs->number[r->aside[i]]);
        show_line("question", turns[k - 2].text);
        show_line("your answer", turns[k - 1].text);
        show_line("before", said[0][i]);
        show_line("now", said[1][i]);
        an_jdoc_free(doc);
    }
}

typedef struct {
    const char *data, *out; /* the files */
    int pairs;              /* data is pairs, not a text */
    int rounds, rank, blocks;
    double rate;
    int own; /* the engine of this program does the arithmetic, not the library */
} tune_args;

/* The work itself, in the background copy. */
static int finetune(int argc, char **argv, const tune_args *a)
{
    an_llama_opts o;
    an_llama_tune_opts to = {a->rank, a->pairs, a->blocks, 1, a->out};
    an_tune_opts how;
    an_tune_result r;
    an_tune_data d;
    an_trainer trainer;
    an_pairs pairs;
    tune_view view = {0, NULL};
    char err[1500] = "";
    size_t len = 0;
    int rc = 1, n = -1;
    memset(&o, 0, sizeof(o));
    memset(&how, 0, sizeof(how));
    memset(&r, 0, sizeof(r));
    memset(&d, 0, sizeof(d));
    memset(&pairs, 0, sizeof(pairs));
    o.library = opt(argc, argv, "--llama", NULL);
    o.gguf = opt(argc, argv, "--gguf", NULL);
    o.ctx = count_opt(argc, argv, "--ctx", 0);
    o.threads = count_opt(argc, argv, "--threads", 0);
    if (o.ctx < 0 || o.threads < 0) return 1;
    char *text = read_file(a->data, &len);
    if (!text) {
        fprintf(stderr, "mediatoros: cannot read %s (missing, or larger than 4 MB)\n", a->data);
        return 1;
    }
    if (len == 0 || memchr(text, 0, len) || an_utf8_valid_len(text, len) != len) {
        fprintf(stderr, "mediatoros: %s is not a text in UTF-8\n", a->data);
        free(text);
        return 1;
    }
    /* Either way the library turns the text into tokens. With the engine of
     * this program it does no more than that, and loads no weights. */
    an_llama_tuner *t = NULL;
    an_train *own = NULL;
    an_llama_model *words = NULL;
    const an_backend *b = &AN_BACKEND_LLAMA;
    if (a->own) {
        an_train_opts mine = {o.gguf, a->out, o.ctx, o.threads, a->rank, a->blocks, 1};
        words = an_llama_open_words(&o, err, sizeof(err));
        own = words ? an_train_open(&mine, &trainer, err, sizeof(err)) : NULL;
        if (own && an_train_vocab(own) != b->vocab(words)) {
            snprintf(err, sizeof(err), "the library finds %d tokens in the model and the engine %d", b->vocab(words), an_train_vocab(own));
            an_train_close(own);
            own = NULL;
        }
        if (!own) {
            an_llama_close(words);
            fprintf(stderr, "mediatoros: %s\n", err);
            if (strstr(err, AN_TRAIN_NOT_THIS_ENGINE))
                fprintf(stderr, "mediatoros: with --engine library the training is left to the library, if it is one that can train\n");
            free(text);
            return 1;
        }
    } else {
        t = an_llama_tune_open(&o, &to, &trainer, err, sizeof(err));
        if (!t) {
            fprintf(stderr, "mediatoros: %s\n", err);
            free(text);
            return 1;
        }
        words = (an_llama_model *)an_llama_tune_model(t);
    }
    void *engine = own ? (void *)own : (void *)t;
    size_t most = len + 16; /* a token is at least a byte, and there may be a mark at the start */
    int32_t *tokens = NULL, other[1024];
    if (a->pairs) {
        if (an_pairs_read(text, len, trainer.piece, an_llama_chat, words, &pairs, err, sizeof(err)) == 0) {
            d.tokens = pairs.tokens;
            d.learn = pairs.learn;
            d.start = pairs.start;
            d.n_pairs = pairs.n;
            d.n = n = pairs.start[pairs.n];
        }
    } else {
        tokens = (int32_t *)malloc(most * sizeof(int32_t));
        if (tokens) n = b->tokenize(words, text, len, tokens, (int)most);
        if (n < 0) an_strlcpy(err, "cannot turn it into tokens", sizeof(err));
        d.tokens = tokens;
        d.n = n;
    }
    how.n_other = b->tokenize(words, OTHER_TEXT, strlen(OTHER_TEXT), other, 1024);
    if (how.n_other > trainer.piece) how.n_other = trainer.piece;
    how.other = other;
    how.rounds = a->rounds;
    how.rate = a->rate;
    how.seed = 1;
    how.progress = show_tuning;
    how.user = &view;
    view.what = a->pairs ? "pairs" : "pieces";
    if (n < 0) fprintf(stderr, "mediatoros: %s: %s\n", a->data, err);
    else {
        if (own) printf("Training with this program's own engine (code for %s).\n", an_tk_name());
        printf("%s: %d tokens, ", a->data, n);
        int bad = an_tune(&trainer, engine, &d, &how, &r, err, sizeof(err));
        if (bad) {
            printf("\n");
            fflush(stdout);
            fprintf(stderr, "mediatoros: %s\n", err);
        }
        if (r.steps > 0) printf("\n%d steps, usually %.1f s each\n", r.steps, r.step_s);
        if (r.best_round > 0) {
            printf("\n%s holds what was learned up to round %d; use it with --adapter%s\n", a->out, r.best_round,
                   a->pairs ? " and --question" : "");
            if (r.other_after > r.other_before * 1.1)
                printf("but the model got worse at other text; a lower --rate or fewer --rounds would harm it less\n");
            rc = bad ? 1 : 0;
        } else if (!bad) printf("\nTraining did not make the model better at %s it had not seen, so nothing was kept.\n"
                                "A different --rate, or more %s, may help.\n", a->pairs ? "questions" : "text", a->pairs ? "pairs" : "text");
    }
    if (own) an_train_close(own), an_llama_close(words);
    else an_llama_tune_close(t);
    if (rc == 0 && a->pairs) {
        fflush(stdout);
        o.ctx = trainer.piece;
        show_answers(&o, a->out, text, &pairs, &r);
    }
    an_pairs_free(&pairs);
    free(tokens);
    free(text);
    return rc;
}

static int cmd_finetune(int argc, char **argv)
{
    char err[300], part[1100];
    const char *data = opt(argc, argv, "--data", NULL), *pairs = opt(argc, argv, "--pairs", NULL);
    const char *out = opt(argc, argv, "--out", NULL);
    const char *given = opt(argc, argv, "--rate", "0.0002");
    char *end = NULL;
    double rate = strtod(given, &end);
    int rounds = count_opt(argc, argv, "--rounds", 3), rank = count_opt(argc, argv, "--rank", 8);
    int blocks = count_opt(argc, argv, "--blocks", 0), code = -1;
    const char *engine = opt(argc, argv, "--engine", "own");
    int own = strcmp(engine, "own") == 0;
    if (rounds < 0 || rank < 0 || blocks < 0) return 1;
    if (!own && strcmp(engine, "library") != 0) {
        fprintf(stderr, "mediatoros: --engine is own or library, not \"%s\"\n", engine);
        return 1;
    }
    if (!data == !pairs || !out || !opt(argc, argv, "--llama", NULL) || !opt(argc, argv, "--gguf", NULL)) {
        fprintf(stderr, "mediatoros: finetune needs --llama LIBRARY --gguf FILE --out ADAPTER and either --data TEXTFILE or --pairs FILE\n");
        return 1;
    }
    if (end == given || *end || !(rate > 0 && rate <= 1)) {
        fprintf(stderr, "mediatoros: --rate needs a number above 0 and up to 1, such as 0.0002, not \"%s\"\n", given);
        return 1;
    }
    if (an_background_child()) {
        tune_args a = {pairs ? pairs : data, out, pairs != NULL, rounds, rank, blocks, rate, own};
        return finetune(argc, argv, &a);
    }

    /* what can go wrong should do so now, not after hours */
    int fits = snprintf(part, sizeof(part), "%s.part", out) < (int)sizeof(part);
    const char *const mine[] = {out, part}; /* it is written under the second name first */
    FILE *f;
    for (int i = 0; fits && i < 2; i++)
        if ((f = an_fopen(mine[i], "rb")) != NULL) {
            fclose(f);
            fprintf(stderr, "mediatoros: %s exists already; choose another name or remove it\n", mine[i]);
            return 1;
        }
    f = fits ? an_fopen(part, "ab") : NULL;
    if (!f) {
        fprintf(stderr, "mediatoros: cannot write %s\n", out);
        return 1;
    }
    fclose(f);
    an_remove(part);
    if (an_background_run(argv, g_busy, show_pause, &code, err, sizeof(err)) != 0) {
        fprintf(stderr, "mediatoros: %s\n", err);
        return 1;
    }
    if (code >= 0) return code;
    double free_gb = (double)an_ram_available() / 1e9; /* 0 where the system does not say, as on macOS */
    fprintf(stderr, "mediatoros: the training stopped the program, often for lack of memory");
    if (free_gb > 0) fprintf(stderr, " (%.1f GB are free now)", free_gb);
    fprintf(stderr, "\n");
    f = an_fopen(out, "rb");
    if (f) {
        fclose(f);
        fprintf(stderr, "mediatoros: %s is complete, and holds the best round until then\n", out);
    }
    return 1;
}

/* ---------- approvals --------------------------------------------------- */

enum { SHOW_ARGS = 1500 };

static void show_field(const char *label, const an_json *v, size_t most)
{
    an_sb json, plain;
    if (!v) return;
    an_sb_init(&json);
    an_sb_init(&plain);
    an_sb_json_value(&json, v); /* in quotes, so it is clear where it starts and ends */
    if (json.buf) an_sb_plain(&plain, json.buf, json.len);
    if (plain.buf && !plain.oom && !json.oom) {
        printf("  %-12s %.*s\n", label, plain.len > most ? (int)most : (int)plain.len, plain.buf);
        if (plain.len > most) printf("  %-12s ... and %zu more characters; --full shows them\n", "", plain.len - most);
    }
    an_sb_free(&json);
    an_sb_free(&plain);
}

typedef struct {
    const char *only; /* this one, or NULL for all */
    int full;
} show_opts;

static void show_question(void *user, const an_json *q)
{
    show_opts *o = (show_opts *)user;
    const char *id = an_json_str(an_json_get(q, "id"), "");
    size_t most = o->full ? 100000000 : SHOW_ARGS;
    if (o->only && strcmp(id, o->only) != 0) return;
    long long left = (long long)an_json_num(an_json_get(q, "expires"), 0) - (long long)time(NULL);
    printf("%s, %lld seconds left\n", id, left > 0 ? left : 0);
    show_field("agent", an_json_get(q, "agent"), most);
    show_field("wants", an_json_get(q, "tool"), most);
    show_field("which does", an_json_get(q, "does"), most);
    show_field("on", an_json_get(q, "scope"), most);
    show_field("which is", an_json_get(q, "path"), most);
    show_field("arguments", an_json_get(q, "arguments"), most);
}

static int answer(const char *dir, const char *id, int yes)
{
    char err[300];
    if (an_approvals_answer(dir, id, yes, err, sizeof(err)) != 0) {
        fprintf(stderr, "mediatoros: %s\n", err);
        return 1;
    }
    printf("%s\n", yes ? "approved, for this one call" : "denied");
    return 0;
}

/* Remembers the first question it is shown. */
static void take_first(void *user, const an_json *q)
{
    char *id = (char *)user;
    if (!id[0]) an_strlcpy(id, an_json_str(an_json_get(q, "id"), ""), 32);
}

static int cmd_approvals(int argc, char **argv)
{
    char err[300], asked[32] = "", line[64];
    const char *dir = word(argc, argv, 0);
    show_opts o = {NULL, flag(argc, argv, "--full")};
    if (!dir) {
        fprintf(stderr, "mediatoros: which folder? mediatoros approvals DIR [--full] [--watch]\n");
        return 1;
    }
    if (!flag(argc, argv, "--watch")) {
        int n = an_approvals_pending(dir, show_question, &o, err, sizeof(err));
        if (n < 0) fprintf(stderr, "mediatoros: %s\n", err);
        else if (n == 0) printf("nothing is waiting\n");
        else printf("\nmediatoros approve \"%s\" NUMBER, or mediatoros deny\n", dir);
        return n < 0 ? 1 : 0;
    }
    printf("waiting for requests in %s; end with Ctrl-C\n", dir);
    fflush(stdout);
    for (;;) {
        char id[32] = "";
        int n = an_approvals_pending(dir, take_first, id, err, sizeof(err));
        if (n < 0) {
            fprintf(stderr, "mediatoros: %s\n", err);
            return 1;
        }
        if (n == 0 || strcmp(id, asked) == 0) {
            an_sleep_s(0.5);
            continue;
        }
        an_strlcpy(asked, id, sizeof(asked));
        o.only = id;
        printf("\n");
        an_approvals_pending(dir, show_question, &o, err, sizeof(err));
        /* not "yes": that could have been typed ahead, or by habit */
        printf("type %.4s to allow it, this once, or press Enter to deny it: ", id);
        fflush(stdout);
        if (!fgets(line, sizeof(line), stdin)) return 0;
        line[strcspn(line, "\r\n")] = 0;
        answer(dir, id, strlen(line) == 4 && strncmp(line, id, 4) == 0);
        fflush(stdout);
    }
}

static int cmd_approve(int argc, char **argv, int yes)
{
    char err[300];
    const char *dir = word(argc, argv, 0), *id = word(argc, argv, 1);
    show_opts o = {id, flag(argc, argv, "--full")};
    if (!dir || !id) {
        fprintf(stderr, "mediatoros: mediatoros %s DIR NUMBER; mediatoros approvals DIR shows them\n", yes ? "approve" : "deny");
        return 1;
    }
    if (an_approvals_pending(dir, show_question, &o, err, sizeof(err)) < 0) {
        fprintf(stderr, "mediatoros: %s\n", err);
        return 1;
    }
    return answer(dir, id, yes);
}

/* ---------- serve ------------------------------------------------------- */

/* Gives up what the policy can never need. Returns -1 if that has to work and
 * does not. */
static int enter_sandbox(const an_toolbox *tb, const char *mode)
{
    static const char *const WHAT[] = {"reading other files", "writing files", "starting programs", "using the network"};
    const char *paths[AN_MAX_GRANTS];
    an_sandbox_state st;
    if (strcmp(mode, "off") == 0) return 0;
    an_sandbox_enter(paths, an_toolbox_read_paths(tb, paths), &st);
    int held[4] = {st.reads, st.writes, st.programs, st.network}, all = 1;
    for (int pass = 1; pass >= 0; pass--) {
        int n = 0;
        for (int i = 0; i < 4; i++) {
            if (held[i] != pass) continue;
            if (n++ == 0) fprintf(stderr, pass ? "mediatoros: the system now keeps this process from " : "mediatoros: the system does NOT keep this process from ");
            else fprintf(stderr, ", ");
            fprintf(stderr, "%s", WHAT[i]);
            if (!pass) all = 0;
        }
        if (n) fprintf(stderr, "\n");
    }
    if (st.note[0]) fprintf(stderr, "mediatoros: (%s)\n", st.note);
    if (all || strcmp(mode, "require") != 0) return 0;
    fprintf(stderr, "mediatoros: --sandbox require asks for all of it, so this stops here\n");
    return -1;
}

static int cmd_serve(int argc, char **argv)
{
    static an_policy_set policy; /* large; keep it off the stack */
    an_system s;
    an_toolbox tb;
    an_rpc rpc;
    char err[200];
    const char *agent = opt(argc, argv, "--agent", NULL);
    const char *pfile = opt(argc, argv, "--policy", NULL);
    const char *afile = opt(argc, argv, "--audit", NULL);
    const char *adir = opt(argc, argv, "--approvals", NULL);
    const char *sandbox = opt(argc, argv, "--sandbox", "on");
    int wait_s = count_opt(argc, argv, "--approval-timeout", 120);
    an_approvals *approvals = NULL;
    FILE *audit = stderr;

    if (!agent || !pfile) {
        fprintf(stderr, "mediatoros: serve needs --agent NAME and --policy FILE\n");
        return 1;
    }
    if (strcmp(sandbox, "on") != 0 && strcmp(sandbox, "off") != 0 && strcmp(sandbox, "require") != 0) {
        fprintf(stderr, "mediatoros: --sandbox is on, off or require\n");
        return 1;
    }
    if (wait_s < 0) return 1;
    if (load_system(argc, argv, &s, NULL) != 0) return 1;
    an_jdoc *doc = parse_file(pfile, err, sizeof(err));
    int rc = doc ? an_policy_from_json(an_jdoc_root(doc), &policy, err, sizeof(err)) : -1;
    an_jdoc_free(doc);
    an_toolbox_init(&tb, &policy, agent, &s);
    if (rc == 0) rc = an_toolbox_check_policy(&tb, err, sizeof(err));
    if (rc == 0) rc = an_policy_resolve(&policy, err, sizeof(err));
    if (rc != 0) {
        fprintf(stderr, "mediatoros: %s\n", err);
        return 1;
    }
    if (afile && !(audit = an_fopen_log(afile))) {
        fprintf(stderr, "mediatoros: cannot open audit log %s\n", afile);
        return 1;
    }

    tb.audit = audit_to_file;
    tb.audit_user = audit;
    an_ref_model *model = NULL;
    an_llama_model *llama = NULL;
    an_busy_begin(g_busy);
    int real = load_llama(argc, argv, &llama);
    an_busy_end(g_busy);
    if (real < 0) return 1;
    tb.ctx.in_use = model_in_use;
    tb.ctx.in_use_user = g_busy;
    if (real) {
        tb.ctx.backend = &AN_BACKEND_LLAMA;
        tb.ctx.model = llama;
    } else if (!flag(argc, argv, "--no-model")) {
        an_ref_cfg cfg = {1024, 128, 2, 4, 512};
        model = an_ref_model_create(&cfg, 7, err, sizeof(err));
        tb.ctx.backend = &AN_BACKEND_REF;
        tb.ctx.model = model;
    }
    rpc.tb = &tb;
    if (adir) {
        approvals = an_approvals_open(adir, wait_s, err, sizeof(err));
        if (!approvals) {
            fprintf(stderr, "mediatoros: %s\n", err);
            return 1;
        }
        tb.approve = an_approvals_ask;
        tb.approve_user = approvals;
    }
    /* last, when everything this process will ever open is open */
    if (enter_sandbox(&tb, sandbox) != 0) return 1;

    char *line = (char *)malloc(LINE_MAX_BYTES);
    if (!line) return 1;
#if defined(_WIN32)
    _setmode(_fileno(stdin), _O_BINARY); /* in text mode a 0x1A byte reads as the end of the input */
#endif
    an_sb out;
    an_sb_init(&out);
    size_t len;
    int got;
    while ((got = read_line(stdin, line, LINE_MAX_BYTES, &len)) != 0) {
        if (got < 0) {
            puts("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"request too large\"}}");
            fflush(stdout);
            continue;
        }
        while (len > 0 && line[len - 1] == '\r') len--;
        if (len == 0) continue;
        an_sb_clear(&out);
        an_rpc_handle(&rpc, line, len, &out);
        if (out.oom) {
            puts("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32000,\"message\":\"out of memory\"}}");
            fflush(stdout);
        } else if (out.len > 0) {
            fputs(out.buf, stdout);
            fputc('\n', stdout);
            fflush(stdout);
        }
    }
    an_sb_free(&out);
    free(line);
    an_ref_model_free(model);
    an_llama_close(llama);
    an_approvals_close(approvals);
    if (audit != stderr) fclose(audit);
    return tb.audit_lost ? 1 : 0;
}

static int usage(void)
{
    puts("MediatorOS - run and fine-tune AI models on the hardware you have\n"
         "\n"
         "  mediatoros probe [--bench] [--storage DIR]  describe this machine as JSON\n"
         "                                        --storage writes a 256 MB file in DIR, reads it, removes it\n"
         "  mediatoros profiles [NAME]                 list synthetic machines, or print one\n"
         "  mediatoros models                          list built-in model descriptors\n"
         "  mediatoros plan  [machine] --model M --prompt N --out K [--objective latency|energy] [--no-split]\n"
         "  mediatoros sim   [machine] [--policy fifo|priority|slack|all] [--seed S] [--duration SEC]\n"
         "              [--irate HZ] [--brate HZ] [--imodel M] [--bmodel M] [--trace FILE] [--json]\n"
         "  mediatoros calibrate [--small]             run the reference backend and check the cost model\n"
         "  mediatoros measure [machine] [MODEL] [--on DEVICE] [--seconds S] [--max-ctx N] [--out FILE]\n"
         "                                        time a model's steps and add them to FILE, for --costs\n"
         "  mediatoros run [machine] [--trace FILE] [--policy P] [--llama LIB --gguf FILE [--device NAME [--on DEVICE] [--no-cpu]]] [--json]\n"
         "                                        run requests for real, next to what the simulator expects\n"
         "  mediatoros serve [machine] --agent NAME --policy FILE [--audit FILE] [--no-model | MODEL]\n"
         "              [--approvals DIR [--approval-timeout S]] [--sandbox on|off|require]\n"
         "                                        tools for an agent, on standard input and output\n"
         "  mediatoros approvals DIR [--watch] [--full]   calls that wait for your answer\n"
         "  mediatoros approve DIR NUMBER, mediatoros deny DIR NUMBER\n"
         "  mediatoros generate MODEL --prompt TEXT [--n-out N]  continue a text\n"
         "  mediatoros generate MODEL --question TEXT [--system TEXT] [--n-out N]  ask a model made for chat\n"
         "  mediatoros finetune --llama LIB --gguf FILE --data TEXTFILE --out ADAPTER [--rounds N] [--rate R]\n"
         "  mediatoros finetune ... --pairs FILE ...   or from lines of {\"question\": \"...\", \"answer\": \"...\"}\n"
         "              [--rank N] [--blocks N] [--ctx N] [--threads N] [--engine own|library]\n"
         "                                        teach a model from a text or from pairs, on the CPU, while nobody is waiting for a model\n"
         "\n"
         "  machine is one of: --profile NAME, --system FILE, --host [--bench] [--storage DIR]\n"
         "     and --costs FILE makes it use the step times that mediatoros measure wrote\n"
         "  MODEL is: --llama LIBRARY --gguf FILE [--adapter FILE] [--device NAME] [--ctx N] [--threads N]\n"
         "     LIBRARY is llama.dll, libllama.so or libllama.dylib from a llama.cpp release you trust;\n"
         "     finetune does the arithmetic itself (models of the kinds qwen3, qwen2, llama, smollm3 and gemma3)\n"
         "     and needs the library only for the words;\n"
         "     with --engine library it leaves the training to one that can train adapters, such as QVAC Fabric");
    return 2;
}

#if defined(_WIN32)
/* main gets its arguments in the old local character set, losing whatever is
 * not in it. Everything here takes UTF-8, so they are fetched again. */
static char **utf8_args(int *argc)
{
    typedef LPWSTR *(WINAPI * split_fn)(LPCWSTR, int *);
    split_fn split = (split_fn)an_windows_fn("shell32.dll", "CommandLineToArgvW");
    int n = 0;
    LPWSTR *w = split ? split(GetCommandLineW(), &n) : NULL;
    char **out = w ? (char **)calloc((size_t)n + 1, sizeof(char *)) : NULL;
    for (int i = 0; out && i < n; i++) {
        int len = WideCharToMultiByte(CP_UTF8, 0, w[i], -1, NULL, 0, NULL, NULL);
        out[i] = len > 0 ? (char *)malloc((size_t)len) : NULL;
        if (!out[i]) return NULL;
        WideCharToMultiByte(CP_UTF8, 0, w[i], -1, out[i], len, NULL, NULL);
    }
    if (out) *argc = n;
    return out;
}
#endif

int main(int argc, char **argv)
{
#if defined(_WIN32)
    char **again = utf8_args(&argc);
    if (again) argv = again;
#endif
    if (argc < 2) return usage();
    const char *cmd = argv[1];
    for (size_t i = 0; i < sizeof(COMMANDS) / sizeof(COMMANDS[0]); i++)
        if (strcmp(cmd, COMMANDS[i].cmd) == 0) {
            g_opts = COMMANDS[i].opts;
            if (check_args(argc, argv, COMMANDS[i].words) != 0) return 2;
        }
    /* these use a model, or measure what this machine can do, from start to end */
    static const char *const FOREGROUND[] = {"generate", "measure", "run", "calibrate"};
    const char *mark = getenv("MEDIATOROS_BUSY_NAME");
    g_busy = an_busy_open(mark && mark[0] && !strpbrk(mark, "/\\") ? mark : AN_BUSY_NAME);
    for (int i = 0; i < 4; i++)
        if (strcmp(cmd, FOREGROUND[i]) == 0) an_busy_begin(g_busy);
    if (flag(argc, argv, "--bench")) an_busy_begin(g_busy);
    if (strcmp(cmd, "finetune") == 0) return cmd_finetune(argc, argv);
    if (strcmp(cmd, "probe") == 0) return cmd_probe(argc, argv);
    if (strcmp(cmd, "profiles") == 0 || strcmp(cmd, "profile") == 0) return cmd_profiles(argc, argv);
    if (strcmp(cmd, "models") == 0) return cmd_models();
    if (strcmp(cmd, "plan") == 0) return cmd_plan(argc, argv);
    if (strcmp(cmd, "sim") == 0) return cmd_sim(argc, argv);
    if (strcmp(cmd, "calibrate") == 0) return cmd_calibrate(argc, argv);
    if (strcmp(cmd, "run") == 0) return cmd_run(argc, argv);
    if (strcmp(cmd, "approvals") == 0) return cmd_approvals(argc, argv);
    if (strcmp(cmd, "approve") == 0) return cmd_approve(argc, argv, 1);
    if (strcmp(cmd, "deny") == 0) return cmd_approve(argc, argv, 0);
    if (strcmp(cmd, "measure") == 0) return cmd_measure(argc, argv);
    if (strcmp(cmd, "generate") == 0) return cmd_generate(argc, argv);
    if (strcmp(cmd, "serve") == 0) return cmd_serve(argc, argv);
    return usage();
}
