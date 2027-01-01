/* MediatorOS - command line front end and stdio daemon. */
#include "mediatoros/approve.h"
#include "mediatoros/backend.h"
#include "mediatoros/caps.h"
#include "mediatoros/cost.h"
#include "mediatoros/exec.h"
#include "mediatoros/plan.h"
#include "mediatoros/sched.h"
#include "mediatoros/sort.h"
#include "mediatoros/tools.h"
#include "mediatoros/train.h"
#include "mediatoros/tune.h"

#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "files.h"
#include "giveway.h"
#include "pairs.h"
#include "pictures.h"
#include "voice.h"
#include "dac.h"
#include "sound.h"
#include "probe.h"
#include "sandbox.h"
#include "threads.h"
#include "tkernel.h"
#include "wanlearn.h"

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
    {"generate", 0, O_MODEL " --ctx= --prompt= --question= --given= --system= --n-out= --picture= --eyes= --temp= --top-k= --top-p= --min-p= --repeat= --repeat-last= --seed="},
    {"finetune", 0, " --llama= --gguf= --threads= --ctx= --data= --pairs= --out= --rounds= --rate= --rank= --blocks= --engine= --eyes="
                    " --wan= --clips= --texts= --steps= --held= --from= --seed="},
    {"sort", 0, " --llama= --gguf= --eyes= --threads= --folder= --list= --out= --rounds= --seed="},
    {"tell", 0, " --llama= --gguf= --eyes= --threads= --sorter= --picture= --folder= --list="},
    {"voice", 0, " --llama= --gguf= --threads= --folder= --out= --recordings= --codec= --profiles="},
    {"speak", 0, O_MODEL " --ctx= --codec= --text= --texts= --written= --voice= --out= --folder= --seed="},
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

/* A whole file of up to 4 MB. NULL with the reason in err, which names the
 * file: it cannot be read, it is empty, or it is larger. A file that opens
 * and whose reading then fails cannot be read either: on Linux and macOS a
 * folder opens like a file, and what was read of it until then, nothing, is
 * not what it holds. */
static char *read_file(const char *path, size_t *len, char *err, size_t errlen)
{
    return (char *)an_read_whole(path, AN_JSON_MAX_BYTES, len, err, errlen);
}

static an_jdoc *parse_file(const char *path, char *err, size_t errlen)
{
    size_t len = 0;
    char *text = read_file(path, &len, err, errlen);
    if (!text) return NULL;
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
    /* read the file first, so a mistake in its name shows before the wait; one
     * that is there and cannot be read is not taken for none, or what it holds
     * would be gone when this writes */
    if (file && an_name_free(file) != 1 && load_costs(file, &book) != 0) return 1;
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
static int generate_seen(an_llama_model *m, const int32_t *in, int n, const float *rows, int n_rows, int width, int n_out, int32_t *out,
                         an_gen_timing *tm);

/* The same where some of the tokens stand for rows, as those of a picture do:
 * n_rows rows of width numbers. With marks, the marks of the model that it
 * writes are written out too. */
static int make_text(an_llama_model *m, const int32_t *in, int n, const float *rows, int n_rows, int width, int n_out, FILE *f, char *buf,
                     size_t max, an_gen_timing *tm, int marks)
{
    const an_backend *b = &AN_BACKEND_LLAMA;
    int32_t *out = (int32_t *)malloc((size_t)n_out * sizeof(int32_t));
    size_t used = 0;
    int rc = !out ? -1 : n_rows ? generate_seen(m, in, n, rows, n_rows, width, n_out, out, tm)
                                : an_generate(b, m, in, n, n_out, 512, out, tm); /* in large pieces: nothing else waits here */
    for (int i = 0; rc == 0 && i < tm->n_out; i++) {
        char piece[256];
        int k = marks ? an_llama_piece_marks(m, out[i], piece, sizeof(piece)) : b->piece(m, out[i], piece, sizeof(piece));
        if (k <= 0) continue;
        if (f) fwrite(piece, 1, (size_t)k, f);
        else if (used + (size_t)k >= max) break;
        else memcpy(buf + used, piece, (size_t)k), used += (size_t)k;
    }
    if (max) buf[used] = '\0';
    free(out);
    return rc;
}

/* As an_generate, for a prompt in which some tokens stand for rows. */
static int generate_seen(an_llama_model *m, const int32_t *in, int n, const float *rows, int n_rows, int width, int n_out, int32_t *out,
                         an_gen_timing *tm)
{
    const an_backend *b = &AN_BACKEND_LLAMA;
    void *s = b->session_new(m);
    double t0 = an_now_s(), t1 = t0;
    int made = 0, rc = -1;
    if (!s) return -1;
    if (an_llama_eval_seen(s, in, n, rows, n_rows, width) == 0) {
        int tok = b->next_token(s);
        t1 = an_now_s();
        while (tok >= 0) {
            int32_t one = tok;
            out[made++] = tok;
            if (made == n_out || b->is_end(m, tok)) {
                rc = 0;
                break;
            }
            tok = b->eval(s, &one, 1) == 0 ? b->next_token(s) : -1;
        }
    }
    tm->prefill_s = t1 - t0;
    tm->decode_s = an_now_s() - t1;
    tm->n_out = made;
    b->session_free(s);
    return rc;
}

/* A number given as an option. -1 and a message if it is not one. */
static int real_opt(int argc, char **argv, const char *key, double *out)
{
    const char *s = opt(argc, argv, key, NULL);
    char *end = NULL;
    double v = s ? strtod(s, &end) : *out;
    if (s && (end == s || *end || !(v == v) || v > 1e9 || v < -1e9)) {
        fprintf(stderr, "mediatoros: %s needs a number, not \"%s\"\n", key, s);
        return -1;
    }
    *out = v;
    return 0;
}

/* How generate chooses each token: 0 if nothing was said about it (the most
 * likely every time), 1 if with chance, -1 and a message if it was said wrongly. */
static int pick_opts(int argc, char **argv, an_pick_opts *p)
{
    static const char *const MORE[] = {"--top-k", "--top-p", "--min-p", "--repeat", "--repeat-last", "--seed"};
    char err[200];
    int top_k = count_opt(argc, argv, "--top-k", 0), last = count_opt(argc, argv, "--repeat-last", 64);
    int seed = count_opt(argc, argv, "--seed", 1);
    an_picker *tried;
    p->temp = 1, p->top_p = 1, p->min_p = 0, p->repeat = 1;
    if (!opt(argc, argv, "--temp", NULL)) {
        for (size_t i = 0; i < sizeof(MORE) / sizeof(MORE[0]); i++)
            if (opt(argc, argv, MORE[i], NULL)) {
                fprintf(stderr, "mediatoros: %s goes with --temp T: without it, the most likely token is taken every time\n", MORE[i]);
                return -1;
            }
        return 0;
    }
    if (top_k < 0 || last < 0 || seed < 0 || real_opt(argc, argv, "--temp", &p->temp) != 0 || real_opt(argc, argv, "--top-p", &p->top_p) != 0 ||
        real_opt(argc, argv, "--min-p", &p->min_p) != 0 || real_opt(argc, argv, "--repeat", &p->repeat) != 0)
        return -1;
    p->top_k = top_k, p->last = last, p->seed = (uint64_t)seed;
    tried = an_picker_new(p, 1, err, sizeof(err)); /* before a model is loaded for nothing */
    if (!tried) {
        fprintf(stderr, "mediatoros: %s\n", err);
        return -1;
    }
    an_picker_free(tried);
    return 1;
}

static int cmd_generate(int argc, char **argv)
{
    const char *prompt = opt(argc, argv, "--prompt", NULL), *question = opt(argc, argv, "--question", NULL);
    const char *given = opt(argc, argv, "--given", NULL);
    const char *system = opt(argc, argv, "--system", NULL), *start = question ? question : given ? given : prompt;
    const char *picture = opt(argc, argv, "--picture", NULL), *eyes_file = opt(argc, argv, "--eyes", NULL);
    int n_out = count_opt(argc, argv, "--n-out", question ? 256 : 64);
    an_llama_model *m = NULL;
    an_llama_eyes *eyes = NULL;
    an_album *album = NULL;
    an_pick_opts pick;
    char err[1500] = "";
    if (n_out < 0) return 1;
    if (!start || !start[0] || (prompt != NULL) + (question != NULL) + (given != NULL) != 1 || n_out < 1 || !opt(argc, argv, "--llama", NULL)) {
        fprintf(stderr, "mediatoros: generate needs --llama LIBRARY --gguf FILE and one of --prompt TEXT, --question TEXT and --given TEXT\n");
        return 1;
    }
    if (system && (!question || !system[0])) {
        fprintf(stderr, "mediatoros: --system goes with a --question\n");
        return 1;
    }
    if (!picture != !eyes_file || (picture && !question)) {
        fprintf(stderr, "mediatoros: a --picture goes with a --question, and with --eyes FILE: the part of the model that looks at pictures\n");
        return 1;
    }
    int chance = pick_opts(argc, argv, &pick);
    if (chance < 0) return 1;
    if (load_llama(argc, argv, &m) != 1) return 1;
    if (chance && an_llama_pick(m, &pick, err, sizeof(err)) != 0) {
        fprintf(stderr, "mediatoros: %s\n", err);
        an_llama_close(m);
        return 1;
    }
    int longest = AN_BACKEND_LLAMA.ctx(m), rc = 1, n = -1, n_rows = 0;
    int32_t *in = (int32_t *)malloc((size_t)longest * sizeof(int32_t));
    double looked_s = an_now_s();
    an_gen_timing tm;
    if (in && picture) {
        eyes = an_llama_eyes_open(m, eyes_file, 0, err, sizeof(err));
        album = eyes ? an_album_new(m, eyes, "", NULL, NULL) : NULL;
        if (eyes && !album) an_strlcpy(err, "out of memory", sizeof(err));
    }
    if (in && question && !err[0]) {
        an_turn turns[2] = {{"system", system}, {"user", question}};
        n = album ? an_album_tokens(album, m, system ? turns : turns + 1, system ? 2 : 1, picture, in, NULL, longest, err, sizeof(err))
                  : an_llama_chat(m, system ? turns : turns + 1, system ? 2 : 1, in, NULL, longest, err, sizeof(err));
    } else if (in && given && !err[0]) { /* a text as it stands, its marks read as marks */
        an_turn turns[1] = {{AN_ROLE_GIVEN, given}};
        n = an_llama_chat(m, turns, 1, in, NULL, longest, err, sizeof(err));
    } else if (in && !err[0]) n = AN_BACKEND_LLAMA.tokenize(m, prompt, strlen(prompt), in, longest);
    const float *rows = an_album_rows(album, &n_rows);
    looked_s = an_now_s() - looked_s;
    if (!in) fprintf(stderr, "mediatoros: out of memory\n");
    else if (err[0]) fprintf(stderr, "mediatoros: %s\n", err);
    else if (n < 1 || n_out > longest - n) fprintf(stderr, "mediatoros: the %s and the output do not fit in %d tokens\n", question ? "question" : "prompt", longest);
    else if (make_text(m, in, n, rows, n_rows, an_album_width(album), n_out, stdout, NULL, 0, &tm, given != NULL) != 0)
        fprintf(stderr, "mediatoros: generation failed\n");
    else {
        putchar('\n');
        if (picture) fprintf(stderr, "the picture: %d rows, looked at in %.1f s\n", n_rows, looked_s);
        fprintf(stderr, "%d prompt tokens in %.3f s; %d tokens, %.1f per second after the first\n", n, tm.prefill_s, tm.n_out,
                tm.decode_s > 0 ? (tm.n_out - 1) / tm.decode_s : 0.0);
        rc = 0;
    }
    free(in);
    an_album_free(album);
    an_llama_eyes_close(eyes);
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
static void show_answers(const an_llama_opts *o, const char *adapter, const char *text, const an_pairs *pairs, const an_tune_result *r,
                         an_album *album)
{
    char said[2][3][400], err[300];
    int n_rows = 0;
    const float *rows = an_album_rows(album, &n_rows);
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
            int n = k > 1 ? an_album_tokens(album, m, turns, k - 1, an_pairs_picture(doc), in, NULL, 8192, err, sizeof(err)) : -1;
            int plain = k > 1 && strcmp(turns[0].role, AN_ROLE_GIVEN) == 0;
            if (n < 1 || n + 64 > AN_BACKEND_LLAMA.ctx(m) ||
                make_text(m, in, n, rows, n_rows, an_album_width(album), 64, NULL, said[with][i], 400, &tm, plain) != 0)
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
        if (an_pairs_picture(doc)) show_line("picture", an_pairs_picture(doc));
        int plain = strcmp(turns[0].role, AN_ROLE_GIVEN) == 0;
        show_line(plain ? "given" : "question", turns[k - 2].text);
        show_line(plain ? "wanted" : "your answer", turns[k - 1].text);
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
    int own;          /* the engine of this program does the arithmetic, not the library */
    const char *eyes; /* the part of the model that looks at pictures, or NULL */
} tune_args;

static void show_looked(void *user, int pictures)
{
    tune_view *v = (tune_view *)user;
    if (an_now_s() - v->last_line < 10) return;
    printf("  looked at %d pictures so far\n", pictures);
    fflush(stdout);
    v->last_line = an_now_s();
}

/* The work itself, in the background copy. */
static int finetune(int argc, char **argv, const tune_args *a)
{
    int plain_lines = 0; /* the pairs are texts as they stand */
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
    char unread[1200] = "";
    char *text = read_file(a->data, &len, unread, sizeof(unread));
    if (!text) {
        fprintf(stderr, "mediatoros: %s\n", unread);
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
    an_llama_eyes *eyes = NULL;
    an_album *album = NULL;
    const an_backend *b = &AN_BACKEND_LLAMA;
    if (a->own) {
        an_train_opts mine = {o.gguf, a->out, o.ctx, o.threads, a->rank, a->blocks, 1};
        /* with pictures the library has to load the model in full, to say how wide its rows are */
        words = a->eyes ? an_llama_open_sizes(&o, err, sizeof(err)) : an_llama_open_words(&o, err, sizeof(err));
        own = words ? an_train_open(&mine, &trainer, err, sizeof(err)) : NULL;
        if (own && an_train_vocab(own) != b->vocab(words)) {
            snprintf(err, sizeof(err), "the library finds %d tokens in the model and the engine %d", b->vocab(words), an_train_vocab(own));
            an_train_close(own);
            own = NULL;
        }
        if (own && a->eyes) {
            eyes = an_llama_eyes_open(words, a->eyes, o.threads, err, sizeof(err));
            if (eyes && an_llama_eyes_width(eyes) != an_train_width(own)) {
                snprintf(err, sizeof(err), "the model takes rows of %d numbers, and %s makes rows of %d: it is not this model's", an_train_width(own),
                         a->eyes, an_llama_eyes_width(eyes));
                an_llama_eyes_close(eyes);
                eyes = NULL;
            }
            if (!eyes) {
                an_train_close(own);
                own = NULL;
            }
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
        view.last_line = an_now_s();
        album = an_album_new(words, eyes, a->data, show_looked, &view);
        if (!album) an_strlcpy(err, "out of memory", sizeof(err));
        else if (an_pairs_read(text, len, trainer.piece, an_album_chat, album, &pairs, err, sizeof(err)) == 0) {
            int n_rows = 0;
            const float *rows = an_album_rows(album, &n_rows);
            d.tokens = pairs.tokens;
            d.learn = pairs.learn;
            d.start = pairs.start;
            d.n_pairs = pairs.n;
            an_turn turns[AN_PAIR_TURNS]; /* what the first line is says how to use what is learned */
            an_jdoc *doc = NULL;
            char why[200];
            plain_lines = an_pairs_line(text + pairs.line[0], (size_t)pairs.len[0], turns, &doc, why, sizeof(why)) > 0 &&
                          strcmp(turns[0].role, AN_ROLE_GIVEN) == 0;
            an_jdoc_free(doc);
            d.n = n = pairs.start[pairs.n];
            if (own) an_train_rows(own, rows, n_rows);
            if (n_rows)
                printf("%d picture%s looked at: %d rows of %d numbers, which stand where tokens do\n", an_album_pictures(album),
                       an_album_pictures(album) == 1 ? "" : "s", n_rows, an_album_width(album));
        }
        view.last_line = 0;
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
            printf("\n%s holds what was learned up to round %d; use it with --adapter%s%s\n", a->out, r.best_round,
                   !a->pairs ? "" : plain_lines ? " and --given" : " and --question", an_album_pictures(album) ? ", --picture and --eyes" : "");
            if (r.other_after > r.other_before * 1.1)
                printf("but the model got worse at other text; a lower --rate or fewer --rounds would harm it less\n");
            rc = bad ? 1 : 0;
        } else if (!bad) printf("\nTraining did not make the model better at %s it had not seen, so nothing was kept.\n"
                                "A different --rate, or more %s, may help.\n", a->pairs ? "questions" : "text", a->pairs ? "pairs" : "text");
    }
    an_album_done_looking(album); /* its eyes go with the model they are of */
    an_llama_eyes_close(eyes);
    if (own) an_train_close(own), an_llama_close(words);
    else an_llama_tune_close(t);
    if (rc == 0 && a->pairs) {
        fflush(stdout);
        o.ctx = trainer.piece;
        show_answers(&o, a->out, text, &pairs, &r, album);
    }
    an_album_free(album);
    an_pairs_free(&pairs);
    free(tokens);
    free(text);
    return rc;
}

/* The place for a file this is to write is looked at before the work
 * (an_place_free): what can go wrong with it should do so then, not after
 * hours, and nothing is written over a file that is there. Said at once:
 * 0, or 1 after the message. */
static int no_place(const char *out)
{
    char why[1400];
    if (an_place_free(out, 0, why, sizeof(why)) == 0) return 0;
    fprintf(stderr, "mediatoros: %s\n", why);
    return 1;
}

/* The files a run has written. Nothing is written over a file that is
 * there, so what a run that failed left behind would stop the next one: it
 * takes them back. */
typedef struct {
    char **name;
    int n, max;
} made_files;

/* Before a file is written: its name is kept. 0, or -1 for want of memory. */
static int made_add(made_files *m, const char *name)
{
    size_t len = strlen(name) + 1;
    if (m->n == m->max) {
        int max = m->max ? m->max * 2 : 16;
        char **more = (char **)realloc(m->name, (size_t)max * sizeof(char *));
        if (!more) return -1;
        m->name = more, m->max = max;
    }
    if (!(m->name[m->n] = (char *)malloc(len))) return -1;
    memcpy(m->name[m->n++], name, len);
    return 0;
}

/* The file kept last was not written after all. */
static void made_not(made_files *m)
{
    if (m->n > 0) free(m->name[--m->n]);
}

/* The end of a run. One that failed removes what it wrote, and says so. */
static void made_end(made_files *m, int failed)
{
    int gone = 0;
    for (int i = m->n - 1; i >= 0; i--) {
        if (failed && an_remove(m->name[i]) == 0) gone++;
        free(m->name[i]);
    }
    if (gone) fprintf(stderr, "mediatoros: the %d file%s this had written %s removed again, so that nothing is in the way of the next run\n", gone, gone == 1 ? "" : "s", gone == 1 ? "is" : "are");
    free(m->name);
    memset(m, 0, sizeof(*m));
}

/* A model that makes video: clips and their texts come made ready in files
 * (wanlearn.h), and what is learned is an adapter that the programs which
 * run such models read. */
static int cmd_finetune_wan(int argc, char **argv, double rate)
{
    static const char *const OF_TEXT[] = {"--llama", "--gguf", "--data", "--pairs", "--rounds", "--ctx", "--engine", "--eyes"};
    char err[300], beside[1100], why[1400] = "";
    const char *clips = opt(argc, argv, "--clips", NULL), *texts = opt(argc, argv, "--texts", NULL), *out = opt(argc, argv, "--out", NULL);
    int steps = count_opt(argc, argv, "--steps", 200), held = count_opt(argc, argv, "--held", 0), code = -1;
    int seed = count_opt(argc, argv, "--seed", 1);
    an_wan_opts o;
    memset(&o, 0, sizeof(o));
    o.weights = opt(argc, argv, "--wan", NULL), o.out = out, o.from = opt(argc, argv, "--from", NULL);
    o.rank = count_opt(argc, argv, "--rank", 32), o.blocks = count_opt(argc, argv, "--blocks", 0), o.threads = count_opt(argc, argv, "--threads", 0);
    if (steps < 0 || held < 0 || seed < 0 || o.rank < 0 || o.blocks < 0 || o.threads < 0) return 1;
    for (size_t i = 0; i < sizeof(OF_TEXT) / sizeof(OF_TEXT[0]); i++)
        if (flag(argc, argv, OF_TEXT[i])) {
            fprintf(stderr, "mediatoros: %s goes with a model that writes text, not with --wan\n", OF_TEXT[i]);
            return 1;
        }
    if (!clips || !texts || !out) {
        fprintf(stderr, "mediatoros: finetune --wan MODEL needs --clips FILE --texts FILE --out ADAPTER: the clips as the model's picture coder gives them and "
                        "their texts as its text reader does, in files as NumPy writes them\n");
        return 1;
    }
    if (steps < 1 || o.rank < 1 || o.rank > 256 || strlen(out) > 1000) {
        fprintf(stderr, "mediatoros: --steps needs to be 1 at least, --rank 1 to 256, and the name for --out no longer than 1000\n");
        return 1;
    }
    if (an_background_child()) {
        an_wl_lesson l = {clips, texts, steps, held, seed, -1, rate};
        double before[2], after[2];
        printf("Training with this program's own engine for models that make video (code for %s).\n", an_tk_name());
        fflush(stdout);
        if (an_wl_learn(&o, &l, before, after, why, sizeof(why)) != 0) {
            fflush(stdout);
            fprintf(stderr, "mediatoros: %s\n", why);
            if (an_name_free(out) == 0) fprintf(stderr, "mediatoros: %s is complete, and holds what was learned up to its last fiftieth step; --from goes on from it\n", out);
            return 1;
        }
        printf("\n%s is an adapter (LoRA) under the names that stable-diffusion.cpp, ComfyUI and diffusers read.\n"
               "With --from %s and another --out, a later run goes on where this one stopped.\n", out, out);
        return 0;
    }

    /* what can go wrong should do so now, not after hours */
    snprintf(beside, sizeof(beside), "%s.optimizer", out);
    if (no_place(out) || no_place(beside)) return 1;
    if (an_background_run(argv, g_busy, show_pause, &code, err, sizeof(err)) != 0) {
        fprintf(stderr, "mediatoros: %s\n", err);
        return 1;
    }
    if (code >= 0) return code;
    double free_gb = (double)an_ram_available() / 1e9; /* 0 where the system does not say, as on macOS */
    fprintf(stderr, "mediatoros: the training stopped the program, often for lack of memory");
    if (free_gb > 0) fprintf(stderr, " (%.1f GB are free now)", free_gb);
    fprintf(stderr, "\n");
    if (an_name_free(out) == 0) fprintf(stderr, "mediatoros: %s is complete, and holds what was learned up to its last fiftieth step; --from goes on from it\n", out);
    return 1;
}

static int cmd_finetune(int argc, char **argv)
{
    char err[300];
    const char *data = opt(argc, argv, "--data", NULL), *pairs = opt(argc, argv, "--pairs", NULL);
    const char *out = opt(argc, argv, "--out", NULL);
    const char *given = opt(argc, argv, "--rate", "0.0002");
    char *end = NULL;
    double rate = strtod(given, &end);
    int rounds = count_opt(argc, argv, "--rounds", 3), rank = count_opt(argc, argv, "--rank", 8);
    int blocks = count_opt(argc, argv, "--blocks", 0), code = -1;
    const char *engine = opt(argc, argv, "--engine", "own"), *eyes = opt(argc, argv, "--eyes", NULL);
    int own = strcmp(engine, "own") == 0, wan = flag(argc, argv, "--wan");
    static const char *const OF_VIDEO[] = {"--clips", "--texts", "--steps", "--held", "--from", "--seed"};
    if (rounds < 0 || rank < 0 || blocks < 0) return 1;
    for (size_t i = 0; !wan && i < sizeof(OF_VIDEO) / sizeof(OF_VIDEO[0]); i++)
        if (flag(argc, argv, OF_VIDEO[i])) {
            fprintf(stderr, "mediatoros: %s goes with --wan MODEL, a model that makes video\n", OF_VIDEO[i]);
            return 1;
        }
    if (wan) {
        if (end == given || *end || !(rate > 0 && rate <= 1)) {
            fprintf(stderr, "mediatoros: --rate needs a number above 0 and up to 1, such as 0.0002, not \"%s\"\n", given);
            return 1;
        }
        return cmd_finetune_wan(argc, argv, rate);
    }
    if (!own && strcmp(engine, "library") != 0) {
        fprintf(stderr, "mediatoros: --engine is own or library, not \"%s\"\n", engine);
        return 1;
    }
    if (!data == !pairs || !out || !opt(argc, argv, "--llama", NULL) || !opt(argc, argv, "--gguf", NULL)) {
        fprintf(stderr, "mediatoros: finetune needs --llama LIBRARY --gguf FILE --out ADAPTER and either --data TEXTFILE or --pairs FILE\n");
        return 1;
    }
    if (eyes && (!pairs || !own)) {
        fprintf(stderr, "mediatoros: --eyes goes with --pairs whose lines name a \"picture\", and with this program's own engine\n");
        return 1;
    }
    if (end == given || *end || !(rate > 0 && rate <= 1)) {
        fprintf(stderr, "mediatoros: --rate needs a number above 0 and up to 1, such as 0.0002, not \"%s\"\n", given);
        return 1;
    }
    if (an_background_child()) {
        tune_args a = {pairs ? pairs : data, out, pairs != NULL, rounds, rank, blocks, rate, own, eyes};
        return finetune(argc, argv, &a);
    }

    /* what can go wrong should do so now, not after hours */
    if (no_place(out)) return 1;
    if (an_background_run(argv, g_busy, show_pause, &code, err, sizeof(err)) != 0) {
        fprintf(stderr, "mediatoros: %s\n", err);
        return 1;
    }
    if (code >= 0) return code;
    double free_gb = (double)an_ram_available() / 1e9; /* 0 where the system does not say, as on macOS */
    fprintf(stderr, "mediatoros: the training stopped the program, often for lack of memory");
    if (free_gb > 0) fprintf(stderr, " (%.1f GB are free now)", free_gb);
    fprintf(stderr, "\n");
    if (an_name_free(out) == 0) fprintf(stderr, "mediatoros: %s is complete, and holds the best round until then\n", out);
    return 1;
}

/* ---------- sort / tell ------------------------------------------------- */

/* A model's words and the part of it that looks at pictures, for the
 * commands that only look: the weights of the rest are not loaded. */
typedef struct {
    an_llama_model *words;
    an_llama_eyes *eyes;
    char from[200]; /* which file the eyes are: its mark, and after a space its name */
} lookers;

static int open_lookers(int argc, char **argv, lookers *l)
{
    an_llama_opts o;
    char err[1500] = "", mark[64];
    const char *file = opt(argc, argv, "--eyes", NULL);
    memset(&o, 0, sizeof(o));
    memset(l, 0, sizeof(*l));
    o.library = opt(argc, argv, "--llama", NULL);
    o.gguf = opt(argc, argv, "--gguf", NULL);
    o.threads = count_opt(argc, argv, "--threads", 0);
    if (o.threads < 0) return -1;
    if (!o.library || !o.gguf || !file) {
        fprintf(stderr, "mediatoros: %s needs --llama LIBRARY --gguf FILE --eyes FILE: a model that reads pictures, and the part of it that looks at them\n",
                argv[1]);
        return -1;
    }
    if (an_file_mark(file, mark, sizeof(mark), err, sizeof(err)) == 0) {
        const char *name = file;
        for (const char *p = file; *p; p++)
            if (*p == '/' || *p == '\\') name = p + 1;
        snprintf(l->from, sizeof(l->from), "%s %.*s", mark, (int)an_utf8_valid_len(name, strlen(name) < 120 ? strlen(name) : 120), name);
        l->words = an_llama_open_sizes(&o, err, sizeof(err));
        l->eyes = l->words ? an_llama_eyes_open(l->words, file, o.threads, err, sizeof(err)) : NULL;
    }
    if (l->eyes) return 0;
    fprintf(stderr, "mediatoros: %s\n", err);
    an_llama_close(l->words);
    return -1;
}

static void close_lookers(lookers *l)
{
    an_llama_eyes_close(l->eyes);
    an_llama_close(l->words);
}

/* The pictures a command was given: in a folder or in a list. */
static int read_pictures(const char *folder, const char *list_file, int kinds_needed, an_picture_list *list)
{
    char err[1500] = "";
    int rc = folder ? an_picture_list_folder(folder, kinds_needed, list, err, sizeof(err)) : an_picture_list_read(list_file, kinds_needed, list, err, sizeof(err));
    if (rc != 0) fprintf(stderr, "mediatoros: %s\n", err);
    else if (list->left_out) printf("left out: %d file%s that do%s not end in " AN_PICTURE_ENDINGS "\n", list->left_out, list->left_out == 1 ? "" : "s", list->left_out == 1 ? "es" : "");
    return rc;
}

static int cmd_sort(int argc, char **argv)
{
    const char *list_file = opt(argc, argv, "--list", NULL), *folder = opt(argc, argv, "--folder", NULL), *out = opt(argc, argv, "--out", NULL);
    int rounds = count_opt(argc, argv, "--rounds", 0), seed = count_opt(argc, argv, "--seed", 1), rc = 1;
    char err[1500] = "";
    an_picture_list list;
    lookers l;
    if (rounds < 0 || seed < 0) return 1;
    if (!list_file == !folder || !out) {
        fprintf(stderr, "mediatoros: sort needs --out FILE for the layer, and the pictures: --folder DIR, with a folder for each kind in it, or --list FILE\n");
        return 1;
    }
    /* what can go wrong should do so before the pictures are looked at */
    if (no_place(out)) return 1;
    if (read_pictures(folder, list_file, 1, &list) != 0) return 1;
    if (open_lookers(argc, argv, &l) != 0) {
        an_picture_list_free(&list);
        return 1;
    }
    printf("%d pictures of %d kinds\n", list.n, list.kinds);
    fflush(stdout);
    int width = an_llama_eyes_width(l.eyes), n = 0;
    float *rows = (float *)malloc((size_t)list.n * (size_t)width * sizeof(float));
    int *kind = (int *)malloc((size_t)list.n * sizeof(int));
    double t0 = an_now_s(), last = t0;
    for (int i = 0; rows && kind && i < list.n; i++) {
        if (an_picture_row(l.eyes, list.file[i], rows + (size_t)n * (size_t)width, err, sizeof(err)) == 0) kind[n++] = list.kind[i];
        else {
            fflush(stdout);
            fprintf(stderr, "mediatoros: left out: %s\n", err);
        }
        if (an_now_s() - last >= 10 && i + 1 < list.n) {
            printf("  looked at %d of %d, about ", i + 1, list.n);
            show_time((an_now_s() - t0) / (i + 1) * (list.n - i - 1));
            printf(" left\n");
            fflush(stdout);
            last = an_now_s();
        }
    }
    double looked_s = an_now_s() - t0;
    close_lookers(&l);
    const char *names[AN_SORT_MOST];
    for (int k = 0; k < list.kinds; k++) names[k] = list.names[k];
    an_sort_opts how = {rounds, 0, (uint64_t)seed, l.from};
    an_sort_result r;
    an_sorter *s = rows && kind ? an_sort_train(rows, n, width, kind, names, list.kinds, &how, &r, err, sizeof(err)) : NULL;
    if (!s) fprintf(stderr, "mediatoros: %s\n", rows && kind ? err : "out of memory");
    else {
        printf("looked at %d pictures in ", n);
        show_time(looked_s);
        printf("; %d to learn from, %d kept aside to check with\n\n", r.n_train, r.n_check);
        printf("Of the %d kept aside it tells %d right; always saying the kind there is most of would get %d right.\n", r.n_check, r.right, r.guess_right);
        for (int k = 0; k < list.kinds; k++) printf("  %-24s %d of %d\n", list.names[k], r.right_of[k], r.checked[k]);
        if (r.n_check < 10) printf("With so few kept aside that says little: more pictures make it a firmer number.\n");
        if (r.right <= r.guess_right)
            printf("\nThat is no better than not looking at all, so nothing was kept. More pictures of each kind may help.\n");
        else if (an_sort_save(s, out, err, sizeof(err)) != 0) fprintf(stderr, "mediatoros: %s\n", err);
        else {
            printf("\n%s holds the layer; use it with: mediatoros tell --sorter %s --picture FILE, and the same model\n", out, out);
            rc = 0;
        }
    }
    an_sort_free(s);
    free(rows);
    free(kind);
    an_picture_list_free(&list);
    return rc;
}

/* ---------- voice ------------------------------------------------------ */

static int one_mark(void *model, const char *mark) { return an_llama_mark(model, mark); }

/* The speaker profile of one recording: NAME.wav, with the NAME.txt beside
 * it that says what is said and when. Its line to train on is added to
 * lines, and the profile is written into the folder keep as NAME.json, if
 * that is given. Returns 0, or -1 with a message that names the file. */
static int profile_of(const char *dir, const char *name, an_dac *codec, const char *keep, made_files *made, an_sb *lines, an_voice_stats *st, double *seconds, char *err,
                      size_t errlen)
{
    char why[1200] = "";
    long rate = an_dac_rate(codec);
    size_t samples = 0, file_len = 0, stem = strlen(name) - 4;
    an_sb wav, txt, text, profile;
    an_voice_word *words = NULL;
    unsigned char *file = NULL;
    int n_words = 0, steps = 0, *codes = NULL, rc = -1;
    const char *about;
    an_sb_init(&wav), an_sb_init(&txt), an_sb_init(&text), an_sb_init(&profile);
    an_sb_printf(&wav, "%s/%s", dir, name);
    an_sb_printf(&txt, "%s/%.*s.txt", dir, (int)stem, name);
    about = NULL; /* the reader names the file itself */
    float *sound = wav.buf && txt.buf ? an_wav_read_at(wav.buf, rate, &samples, why, sizeof(why)) : NULL; /* the codec works at one rate */
    if (!sound) {
        if (!why[0]) snprintf(why, sizeof(why), "out of memory");
        goto done;
    }
    about = txt.buf;
    if (!(file = an_read_whole(txt.buf, 1 << 20, &file_len, why, sizeof(why)))) {
        size_t at = strlen(why);
        snprintf(why + at, sizeof(why) - at, " (beside each recording, a text file of its name says what is said, and when each word is)");
        about = NULL;
        goto done;
    }
    if (an_voice_words((const char *)file, file_len, sound, samples, rate, &text, &words, &n_words, why, sizeof(why)) != 0) goto done;
    about = wav.buf;
    if (!(codes = an_dac_encode(codec, sound, samples, 1, &steps, why, sizeof(why)))) goto done;
    about = txt.buf;
    if (an_voice_profile(text.buf, words, n_words, codes, steps, (double)rate / an_dac_hop(codec), sound, samples, rate, &profile, why, sizeof(why)) != 0) goto done;
    if (an_voice_line(profile.buf, profile.len, lines, st, why, sizeof(why)) != 0) goto done;
    if (keep) {
        txt.len = 0;
        an_sb_printf(&txt, "%s/%.*s.json", keep, (int)stem, name);
        if (!txt.buf || txt.oom || made_add(made, txt.buf) != 0) {
            snprintf(why, sizeof(why), "out of memory");
            goto done;
        }
        if (an_write_whole(txt.buf, profile.buf, profile.len) != 0) {
            made_not(made);
            snprintf(why, sizeof(why), "its profile could not be written to %.300s", keep);
            goto done;
        }
    }
    printf("%s: %d word%s in %.1f s of sound\n", name, n_words, n_words == 1 ? "" : "s", (double)samples / (double)rate);
    fflush(stdout);
    *seconds += (double)samples / (double)rate;
    rc = 0;
done:
    if (rc != 0 && err && errlen) snprintf(err, errlen, "%s%s%s", about ? about : "", about ? ": " : "", why);
    free(sound), free(file), free(words), free(codes);
    an_sb_free(&wav), an_sb_free(&txt), an_sb_free(&text), an_sb_free(&profile);
    return rc;
}

static int is_wav(const char *name)
{
    size_t l = strlen(name);
    const char *e = name + (l > 4 ? l - 4 : 0);
    return l > 4 && e[0] == '.' && (e[1] | 32) == 'w' && (e[2] | 32) == 'a' && (e[3] | 32) == 'v';
}

/* The places for what voice writes, looked at before a recording is read:
 * the lines, and with keep a profile for each of the n names that is a
 * recording. 0, or -1 with the reason in err. */
static int voice_places(const char *out, const char *keep, char **names, int n, char *err, size_t errlen)
{
    char held[AN_FS_PATH_MAX] = "";
    int rc = 0;
    if (keep && an_name_free(keep) == 1) {
        snprintf(err, errlen, "%.1000s has to be a folder that is there: the profiles go in it", keep);
        return -1;
    }
    if (out) {
        if (an_place_free(out, 1, err, errlen) != 0) return -1;
        snprintf(held, sizeof(held), "%s.part", out); /* which fits, or there had been no place */
    }
    for (int i = 0; keep && i < n && rc == 0; i++) {
        an_sb name;
        if (!is_wav(names[i])) continue;
        an_sb_init(&name);
        an_sb_printf(&name, "%s/%.*s.json", keep, (int)(strlen(names[i]) - 4), names[i]);
        if (!name.buf || name.oom) snprintf(err, errlen, "out of memory"), rc = -1;
        else if (an_place_free(name.buf, 0, err, errlen) != 0) {
            char again[1200];
            rc = -1;
            /* what holds the place of the lines may be what is in the way: then a profile and the lines are one file */
            if (held[0] && an_remove(held) == 0) {
                held[0] = '\0';
                if (an_place_free(name.buf, 0, again, sizeof(again)) == 0)
                    snprintf(err, errlen, "%.500s is where the profile of %.300s goes, so the lines cannot go there as well: choose another name for them", out, names[i]);
            }
        }
        an_sb_free(&name);
    }
    if (held[0]) an_remove(held);
    return rc;
}

/* A profile for every .wav of a folder's n names, in the order of the alphabet. */
static int profiles_of(const char *dir, char **names, int n, an_dac *codec, const char *keep, made_files *made, an_sb *lines, an_voice_stats *st, double *seconds, char *err, size_t errlen)
{
    int rc = 0;
    for (int i = 0; i < n && rc == 0; i++)
        if (is_wav(names[i])) rc = profile_of(dir, names[i], codec, keep, made, lines, st, seconds, err, errlen);
    return rc;
}

/* Makes the lines to train a speech model on out of the speaker profiles in
 * a folder, or out of recordings, of which it makes the profiles first; and
 * looks whether a model could be trained on them. */
static int cmd_voice(int argc, char **argv)
{
    const char *folder = opt(argc, argv, "--folder", NULL), *out = opt(argc, argv, "--out", NULL);
    const char *library = opt(argc, argv, "--llama", NULL), *gguf = opt(argc, argv, "--gguf", NULL);
    const char *recordings = opt(argc, argv, "--recordings", NULL), *codec_file = opt(argc, argv, "--codec", NULL), *keep = opt(argc, argv, "--profiles", NULL);
    static an_voice_stats st;
    char err[1500] = "";
    an_llama_model *m = NULL;
    an_album *album = NULL;
    an_dac *codec = NULL;
    an_pairs pairs;
    an_sb lines;
    made_files made;
    char **names = NULL;
    double t0 = an_now_s(), seconds = 0;
    int rc = 1, longest = 0, n_names = 0, threads = count_opt(argc, argv, "--threads", 0);
    if (threads < 0) return 1;
    if (!folder == !recordings || !library != !gguf || (folder ? !out || codec_file || keep : !codec_file || (!out && !keep))) {
        fprintf(stderr, "mediatoros: voice needs --folder DIR, with the speaker profiles of one voice, and --out FILE for the lines to train on;\n"
                        "            or --recordings DIR --codec FILE, to make the profiles of recordings first, with --out FILE or\n"
                        "            --profiles DIR for the profiles themselves, or both. A recording is NAME.wav with a NAME.txt:\n"
                        "            what is said in its first line, and then a line for each word, as START WORD in seconds.\n"
                        "            With --llama LIBRARY --gguf FILE it also looks whether that model can learn the lines\n");
        return 1;
    }
    memset(&st, 0, sizeof(st));
    memset(&pairs, 0, sizeof(pairs));
    memset(&made, 0, sizeof(made));
    an_sb_init(&lines);
    /* what can go wrong with the files this writes should do so before a recording is read */
    if (recordings) {
        int recs = 0;
        if ((n_names = an_folder_list(recordings, 0, &names, err, sizeof(err))) < 0) {
            n_names = 0;
            fprintf(stderr, "mediatoros: %s\n", err);
            goto done;
        }
        for (int i = 0; i < n_names; i++) recs += is_wav(names[i]);
        if (!recs) {
            fprintf(stderr, "mediatoros: %s holds no recording: a recording is a .wav file, with a .txt file of its name beside it\n", recordings);
            goto done;
        }
    }
    if (voice_places(out, keep, names, n_names, err, sizeof(err)) != 0) {
        fprintf(stderr, "mediatoros: %s\n", err);
        goto done;
    }
    if (recordings && !(codec = an_dac_open(codec_file, threads, err, sizeof(err)))) {
        fprintf(stderr, "mediatoros: %s\n", err);
        goto done;
    }
    if (codec && an_dac_books(codec) != 2) {
        fprintf(stderr, "mediatoros: %s takes %d tokens for a step of sound, and a speaker profile has two: it is the codec of another model\n", codec_file,
                an_dac_books(codec));
        goto done;
    }
    if ((recordings ? profiles_of(recordings, names, n_names, codec, keep, &made, &lines, &st, &seconds, err, sizeof(err)) : an_voice_lines(folder, &lines, &st, err, sizeof(err))) != 0 ||
        lines.oom || !lines.buf) {
        fprintf(stderr, "mediatoros: %s\n", err[0] ? err : "out of memory");
        goto done;
    }
    if (gguf) {
        an_llama_opts o;
        memset(&o, 0, sizeof(o));
        o.library = library, o.gguf = gguf, o.threads = threads;
        m = an_llama_open_words(&o, err, sizeof(err));
        album = m ? an_album_new(m, NULL, "", NULL, NULL) : NULL;
        if (m && !album) an_strlcpy(err, "out of memory", sizeof(err));
        /* first the marks: a model without them would take every line, as letters */
        if (!album || an_voice_marks(one_mark, m, &st, err, sizeof(err)) != 0 ||
            an_pairs_read(lines.buf, lines.len, INT_MAX, an_album_chat, album, &pairs, err, sizeof(err)) != 0) {
            fprintf(stderr, "mediatoros: %s\n", err);
            goto done;
        }
        for (int i = 0; i < pairs.n; i++)
            if (pairs.start[i + 1] - pairs.start[i] > longest) longest = pairs.start[i + 1] - pairs.start[i];
    }
    if (out && an_write_whole(out, lines.buf, lines.len) != 0) {
        fprintf(stderr, "mediatoros: %s could not be written\n", out);
        goto done;
    }
    if (recordings)
        printf("%d speaker profile%s made of the recordings in %s, in %.0f s: %d words, %.1f seconds of sound\n", st.profiles, st.profiles == 1 ? "" : "s", recordings,
               an_now_s() - t0, st.words, seconds);
    else printf("%d speaker profile%s in %s: %d words, %.1f seconds of speech\n", st.profiles, st.profiles == 1 ? "" : "s", folder, st.words, st.seconds);
    if (keep) printf("%s holds the profiles, each under the name of its recording\n", keep);
    if (!out) {
        if (gguf) printf("the model has every mark they use; the longest of them makes a line of %d tokens\n", longest);
        rc = 0;
        goto done;
    }
    printf("%s holds %s to train on, one for each profile\n", out, st.profiles == 1 ? "the line" : "the lines");
    if (st.profiles < AN_TUNE_LEAST_PAIRS)
        printf("these are too few to train on: finetune takes at least %d lines, to learn from and to check with\n", AN_TUNE_LEAST_PAIRS);
    if (gguf) {
        int ctx = (longest + 255) / 256 * 256;
        printf("the model has every mark they use; the longest line is %d tokens, so train with --ctx %d or more:\n", longest, ctx);
        printf("  mediatoros finetune --llama %s --gguf %s --pairs %s --ctx %d --out ADAPTER\n", library, gguf, out, ctx);
    } else
        printf("not looked at with a model: with --llama LIBRARY --gguf FILE it is said whether the model has the marks, and how long the lines are\n");
    rc = 0;
done:
    made_end(&made, rc != 0); /* the profiles of a run that failed */
    an_names_free(names, n_names);
    an_pairs_free(&pairs);
    an_album_free(album);
    an_llama_close(m);
    an_dac_free(codec);
    an_sb_free(&lines);
    return rc;
}

/* ---------- speak ------------------------------------------------------ */

typedef struct {
    an_dac *codec;
    an_llama_model *m;
    const char *profile; /* the JSON of a speaker profile, or NULL */
    size_t profile_len;
    int seed, longest;
    int32_t *in;
    char *buf;
    size_t max;
    made_files made; /* what this run has written */
    /* of the text said last */
    int words, wanted, steps, left_out, cut_off;
    double model_s, codec_s;
} speaker;

static int words_of(const char *text, size_t len)
{
    int n = 0;
    for (size_t i = 0; i < len; i++) n += text[i] != ' ' && (i == 0 || text[i - 1] == ' ');
    return n;
}

/* A file of text, with a zero after it. NULL and a message if it cannot be read. */
static char *read_text(const char *path, size_t most, char *err, size_t errlen)
{
    size_t len = 0;
    unsigned char *b = an_read_whole(path, most, &len, err, errlen), *t = b ? (unsigned char *)realloc(b, len + 1) : NULL;
    if (b && !t) {
        free(b);
        snprintf(err, errlen, "out of memory");
    }
    if (t) t[len] = '\0';
    return (char *)t;
}

/* Adds to *sound the sound of the tokens in what a model wrote. Returns 0, or -1 after a message. */
static int add_sound(speaker *sp, const char *written, float **sound, size_t *n)
{
    char err[300] = "";
    int steps = 0, out = 0, *codes = an_voice_codes(written, an_dac_book_size(sp->codec), &steps, &out);
    size_t made = 0;
    double t0 = an_now_s();
    float *y = codes ? an_dac_decode(sp->codec, codes, steps, 1, &made, err, sizeof(err)) : NULL, *all;
    free(codes);
    sp->codec_s += an_now_s() - t0;
    sp->steps += steps, sp->left_out += out;
    all = y ? (float *)realloc(*sound, (*n + made + 1) * sizeof(float)) : NULL;
    if (!all) {
        fprintf(stderr, "mediatoros: %s\n", err[0] ? err : "out of memory");
        free(y);
        return -1;
    }
    memcpy(all + *n, y, made * sizeof(float));
    *sound = all, *n += made;
    free(y);
    return 0;
}

/* Has the model say a text, a sentence at a time, and writes the sound to
 * `out`; with `notes`, what the model wrote goes there. Returns 0, or -1 after a message. */
static int say(speaker *sp, const char *text, const char *out, const char *notes)
{
    an_sb even, wrote;
    float *sound = NULL;
    size_t n = 0, len = 0;
    char err[1500] = "";
    int rc = -1;
    an_sb_init(&even), an_sb_init(&wrote);
    sp->words = sp->wanted = sp->steps = sp->left_out = sp->cut_off = 0;
    sp->model_s = sp->codec_s = 0;
    an_voice_text(text, &even);
    if (even.oom || !even.len) {
        fprintf(stderr, "mediatoros: %s\n", even.oom ? "out of memory" : "there is nothing to say: the text is empty");
        goto done;
    }
    for (size_t at = an_voice_piece(even.buf, 0, &len); len; at = an_voice_piece(even.buf, at + len, &len)) {
        an_sb given;
        an_turn turn[1];
        an_gen_timing tm;
        an_pick_opts pick;
        char keep = even.buf[at + len];
        int tokens, room, written_words = 0, ok;
        an_sb_init(&given);
        memset(&tm, 0, sizeof(tm));
        even.buf[at + len] = '\0';
        sp->wanted += words_of(even.buf + at, len);
        ok = an_voice_prompt(even.buf + at, sp->profile, sp->profile_len, &given, err, sizeof(err)) == 0 && given.buf && !given.oom;
        an_voice_choice(&pick, (uint64_t)sp->seed);
        ok = ok && an_llama_pick(sp->m, &pick, err, sizeof(err)) == 0;
        turn[0].role = AN_ROLE_GIVEN, turn[0].text = given.buf;
        tokens = ok ? an_llama_chat(sp->m, turn, 1, sp->in, NULL, sp->longest, err, sizeof(err)) : -1;
        /* a word is some tens of sound tokens: three hundred tokens for each is far more than it takes */
        room = 200 + 300 * words_of(even.buf + at, len);
        if (tokens > 0 && room > sp->longest - tokens) room = sp->longest - tokens;
        if (ok && tokens > 0 && room < 100) snprintf(err, sizeof(err), "the text%s and its sound do not fit in the %d tokens the model was opened for: --ctx N makes room",
                                                    sp->profile ? ", the voice before it" : "", sp->longest);
        else if (ok && tokens > 0 && (size_t)room * 24 + 64 > sp->max) snprintf(err, sizeof(err), "out of memory");
        else if (ok && tokens > 0 && make_text(sp->m, sp->in, tokens, NULL, 0, 0, room, NULL, sp->buf, sp->max, &tm, 1) != 0) snprintf(err, sizeof(err), "the model could not go on from the text");
        else if (ok && tokens > 0) err[0] = '\0';
        else if (!err[0]) snprintf(err, sizeof(err), "the text could not be given to the model");
        even.buf[at + len] = keep;
        an_sb_free(&given);
        if (err[0]) {
            fprintf(stderr, "mediatoros: %s\n", err);
            goto done;
        }
        sp->model_s += tm.prefill_s + tm.decode_s;
        if (!strstr(sp->buf, "<|audio_end|>")) sp->cut_off++;
        for (const char *p = sp->buf; (p = strstr(p, "<|word_start|>")) != NULL; p += 14) written_words++;
        sp->words += written_words + (sp->profile != NULL); /* after a voice, the first word's start is in what was given */
        an_sb_printf(&wrote, "%s\n", sp->buf);
        if (add_sound(sp, sp->buf, &sound, &n) != 0) goto done;
    }
    if (sp->steps == 0 && sp->left_out) fprintf(stderr, "mediatoros: the model wrote sound tokens, but none that this codec has a sound for: it is the codec of another model\n");
    else if (sp->steps == 0) fprintf(stderr, "mediatoros: the model wrote no sound tokens: it is not a speech model of the kind this speaks with (OuteTTS 1.0 is)\n");
    else if (made_add(&sp->made, out) != 0) fprintf(stderr, "mediatoros: out of memory\n");
    else if (an_wav_write(out, sound, n, an_dac_rate(sp->codec)) != 0) {
        made_not(&sp->made);
        fprintf(stderr, "mediatoros: %s could not be written\n", out);
    } else if (notes && (wrote.oom || !wrote.buf || made_add(&sp->made, notes) != 0)) fprintf(stderr, "mediatoros: out of memory\n");
    else if (notes && an_write_whole(notes, wrote.buf, wrote.len) != 0) {
        made_not(&sp->made);
        fprintf(stderr, "mediatoros: %s could not be written\n", notes);
    } else {
        printf("%s: %.1f s of sound, %d of %d words, in %.1f s (the model %.1f s, the codec %.1f s)", out, (double)n / (double)an_dac_rate(sp->codec), sp->words,
               sp->wanted, sp->model_s + sp->codec_s, sp->model_s, sp->codec_s);
        if (sp->cut_off) printf("; the model did not come to an end, so the sound stops short");
        if (sp->left_out) printf("; %d steps left out, for a token the codec has no sound for", sp->left_out);
        printf("\n");
        fflush(stdout);
        rc = 0;
    }
done:
    free(sound);
    an_sb_free(&even), an_sb_free(&wrote);
    return rc;
}

/* How many lines of a file of texts have a text in them. */
static int texts_in(const char *lines)
{
    int n = 0;
    for (const char *line = lines; *line;) {
        size_t len = strcspn(line, "\n");
        n += strspn(line, " \t") < strcspn(line, "\r\n"); /* as the lines are cut where they are said */
        line += len + (line[len] != '\0');
    }
    return n;
}

/* A text to sound with a speech model and its sound codec; or, with
 * --written, the sound of tokens that a model wrote before. */
static int cmd_speak(int argc, char **argv)
{
    const char *codec_file = opt(argc, argv, "--codec", NULL), *written = opt(argc, argv, "--written", NULL);
    const char *text = opt(argc, argv, "--text", NULL), *texts = opt(argc, argv, "--texts", NULL), *voice = opt(argc, argv, "--voice", NULL);
    const char *out = opt(argc, argv, "--out", NULL), *folder = opt(argc, argv, "--folder", NULL);
    int with_model = opt(argc, argv, "--llama", NULL) || opt(argc, argv, "--gguf", NULL);
    int threads = count_opt(argc, argv, "--threads", 0), seed = count_opt(argc, argv, "--seed", 1), rc = 1;
    char err[1500] = "", *lines = NULL, *profile = NULL;
    speaker sp;
    if (threads < 0 || seed < 0) return 1;
    memset(&sp, 0, sizeof(sp));
    if (!codec_file || (written != NULL) + (text != NULL) + (texts != NULL) != 1 || (texts ? !folder || out != NULL : !out || folder != NULL) ||
        (written ? with_model || voice || opt(argc, argv, "--seed", NULL) || opt(argc, argv, "--ctx", NULL) || opt(argc, argv, "--adapter", NULL) ||
                       opt(argc, argv, "--device", NULL)
                 : !with_model)) {
        fprintf(stderr, "mediatoros: speak needs --codec FILE, the sound codec of the speech model, and one of:\n"
                        "            --llama LIBRARY --gguf FILE --text TEXT --out SOUND.wav     say a text\n"
                        "            --llama LIBRARY --gguf FILE --texts FILE --folder DIR       say each line of a file, into DIR/001.wav and so on\n"
                        "            --written FILE --out SOUND.wav                              the sound of tokens a model wrote before\n");
        return 1;
    }
    if (out && no_place(out)) return 1;
    sp.codec = an_dac_open(codec_file, threads, err, sizeof(err));
    if (!sp.codec) {
        fprintf(stderr, "mediatoros: %s\n", err);
        return 1;
    }
    if (an_dac_books(sp.codec) != 2) { /* what is read out of a model's text below is two rows of tokens */
        fprintf(stderr, "mediatoros: %s takes %d tokens for a step of sound, and the speech model writes two: it is the codec of another model\n", codec_file,
                an_dac_books(sp.codec));
        an_dac_free(sp.codec);
        return 1;
    }
    sp.seed = seed;
    if (written) {
        float *sound = NULL;
        size_t n = 0;
        char *all = read_text(written, (size_t)64 << 20, err, sizeof(err));
        if (!all) fprintf(stderr, "mediatoros: %s\n", err);
        else if (add_sound(&sp, all, &sound, &n) != 0) rc = 1;
        else if (sp.steps == 0 && sp.left_out) fprintf(stderr, "mediatoros: %s holds sound tokens, but none that this codec has a sound for: it is the codec of another model\n", written);
        else if (sp.steps == 0) fprintf(stderr, "mediatoros: %s holds no sound tokens: they look like <|c1_12|><|c2_345|>, as a speech model writes them\n", written);
        else if (an_wav_write(out, sound, n, an_dac_rate(sp.codec)) != 0) fprintf(stderr, "mediatoros: %s could not be written\n", out);
        else {
            printf("%s: %.1f s of sound from %d steps of tokens, made in %.1f s", out, (double)n / (double)an_dac_rate(sp.codec), sp.steps, sp.codec_s);
            if (sp.left_out) printf("; %d steps left out, for a token the codec has no sound for", sp.left_out);
            printf("\n");
            rc = 0;
        }
        free(all);
        free(sound);
        an_dac_free(sp.codec);
        return rc;
    }
    if (voice && !(profile = (char *)an_read_whole(voice, AN_JSON_MAX_BYTES, &sp.profile_len, err, sizeof(err)))) fprintf(stderr, "mediatoros: %s\n", err);
    else if (voice) { /* before a model is loaded for nothing */
        an_sb tried;
        char why[300];
        an_sb_init(&tried);
        if (an_voice_prompt("a", profile, sp.profile_len, &tried, why, sizeof(why)) != 0) snprintf(err, sizeof(err), "%s: %s", voice, why);
        an_sb_free(&tried);
        if (err[0]) fprintf(stderr, "mediatoros: %s\n", err);
    }
    if (texts && !err[0] && !(lines = read_text(texts, (size_t)16 << 20, err, sizeof(err)))) fprintf(stderr, "mediatoros: %s\n", err);
    if (folder && !err[0] && an_name_free(folder) == 1) {
        snprintf(err, sizeof(err), "%.1000s has to be a folder that is there: the sounds go in it", folder);
        fprintf(stderr, "mediatoros: %s\n", err);
    }
    /* the sound and the notes of each line get a name by its number: none takes a file's place */
    for (int i = 1, n = lines && !err[0] ? texts_in(lines) : 0; i <= n && !err[0]; i++) {
        char name[AN_FS_PATH_MAX];
        for (int k = 0; k < 2 && !err[0]; k++) {
            if (snprintf(name, sizeof(name), "%s/%03d.%s", folder, i, k ? "txt" : "wav") >= (int)sizeof(name)) snprintf(err, sizeof(err), "cannot write to %.300s: the name is too long", folder);
            else if (an_place_free(name, 0, err, sizeof(err)) == 0) continue;
            fprintf(stderr, "mediatoros: %s\n", err);
        }
    }
    if (err[0] || (voice && !profile) || load_llama(argc, argv, &sp.m) != 1) goto done;
    sp.profile = profile;
    sp.longest = AN_BACKEND_LLAMA.ctx(sp.m);
    sp.max = (size_t)sp.longest * 24 + 64;
    sp.in = (int32_t *)malloc((size_t)sp.longest * sizeof(int32_t));
    sp.buf = (char *)malloc(sp.max);
    if (!sp.in || !sp.buf) fprintf(stderr, "mediatoros: out of memory\n");
    else if (text) rc = say(&sp, text, out, NULL) == 0 ? 0 : 1;
    else {
        int said = 0, failed = 0;
        for (char *line = lines, *end; line && *line; line = end) {
            char name[AN_FS_PATH_MAX], notes[AN_FS_PATH_MAX];
            end = line + strcspn(line, "\n");
            if (*end) *end++ = '\0';
            line[strcspn(line, "\r")] = '\0';
            if (!line[strspn(line, " \t")]) continue;
            said++;
            if (snprintf(name, sizeof(name), "%s/%03d.wav", folder, said) >= (int)sizeof(name)) failed++;
            else {
                snprintf(notes, sizeof(notes), "%s/%03d.txt", folder, said);
                failed += say(&sp, line, name, notes) != 0;
            }
            if (failed) break; /* what stopped one would stop the next */
        }
        if (!said) fprintf(stderr, "mediatoros: %s has no line with a text in it\n", texts);
        rc = said && !failed ? 0 : 1;
    }
done:
    made_end(&sp.made, rc != 0); /* the sounds of the lines before the one that failed */
    free(sp.in);
    free(sp.buf);
    free(lines);
    free(profile);
    an_llama_close(sp.m);
    an_dac_free(sp.codec);
    return rc;
}

static int cmd_tell(int argc, char **argv)
{
    const char *file = opt(argc, argv, "--sorter", NULL), *picture = opt(argc, argv, "--picture", NULL);
    const char *list_file = opt(argc, argv, "--list", NULL), *folder = opt(argc, argv, "--folder", NULL);
    char err[1500] = "", *one_file[1];
    int one_kind[1] = {-1}, one_line[1] = {0}, rc = 1;
    an_picture_list list;
    lookers l;
    if (!file || (picture != NULL) + (list_file != NULL) + (folder != NULL) != 1) {
        fprintf(stderr, "mediatoros: tell needs --sorter FILE, the layer that sort made, and one of --picture FILE, --folder DIR and --list FILE\n");
        return 1;
    }
    an_sorter *s = an_sort_load(file, err, sizeof(err));
    if (!s) {
        fprintf(stderr, "mediatoros: %s\n", err);
        return 1;
    }
    memset(&list, 0, sizeof(list));
    if (picture) {
        one_file[0] = (char *)opt(argc, argv, "--picture", NULL);
        list.file = one_file, list.kind = one_kind, list.line = one_line, list.n = 1;
    } else if (read_pictures(folder, list_file, 0, &list) != 0) {
        an_sort_free(s);
        return 1;
    }
    if (open_lookers(argc, argv, &l) == 0) {
        const char *made = an_sort_rows_from(s);
        int width = an_llama_eyes_width(l.eyes), right = 0, said = 0, bad = 0;
        float *row = (float *)malloc((size_t)width * sizeof(float));
        double sure[AN_SORT_MOST];
        if (!an_eyes_fit(made, l.from, an_sort_width(s), width))
            fprintf(stderr, "mediatoros: %s was made with another model looking at the pictures (%s), and this one is %s\n", file,
                    made[0] ? made : "it does not say which", l.from);
        else if (!row) fprintf(stderr, "mediatoros: out of memory\n");
        else {
            for (int i = 0; i < list.n; i++) {
                int k = an_picture_row(l.eyes, list.file[i], row, err, sizeof(err)) == 0 ? an_sort_tell(s, row, sure) : -1, second = -1;
                if (k < 0) {
                    bad++;
                    fflush(stdout);
                    fprintf(stderr, "mediatoros: %s\n", err[0] ? err : "a picture gave something that is not a number");
                    continue;
                }
                for (int j = 0; j < an_sort_kinds(s); j++)
                    if (j != k && (second < 0 || sure[j] > sure[second])) second = j;
                printf("%s: %s, %.0f in 100", list.file[i], an_sort_name(s, k), sure[k] * 100);
                if (second >= 0 && sure[second] >= 0.005) printf(" (%s %.0f)", an_sort_name(s, second), sure[second] * 100);
                if (list.kind[i] >= 0) {
                    int same = strcmp(list.names[list.kind[i]], an_sort_name(s, k)) == 0;
                    said++, right += same;
                    if (!same) printf("; said to be %s", list.names[list.kind[i]]);
                }
                printf("\n");
                fflush(stdout);
            }
            if (said) printf("\n%d of %d are what they are said to be\n", right, said);
            rc = bad ? 1 : 0;
        }
        free(row);
        close_lookers(&l);
    }
    if (!picture) an_picture_list_free(&list);
    an_sort_free(s);
    return rc;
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
         "  mediatoros generate MODEL --question TEXT --picture FILE --eyes FILE     ask a model that reads pictures about one\n"
         "  mediatoros generate MODEL --given TEXT [--n-out N]   go on from a text as it stands: marks of the model in it, such as\n"
         "                                        <|im_end|>, are read as marks, and those it writes are written out\n"
         "  mediatoros generate ... --temp T [--top-k N] [--top-p P] [--min-p P] [--repeat R [--repeat-last N]] [--seed N]\n"
         "                                        choose each token with chance, by llama.cpp's rules of these names, in\n"
         "                                        place of the most likely every time; a speech model needs it\n"
         "  mediatoros finetune --llama LIB --gguf FILE --data TEXTFILE --out ADAPTER [--rounds N] [--rate R]\n"
         "  mediatoros finetune ... --pairs FILE ...   or from lines of {\"question\": \"...\", \"answer\": \"...\"}\n"
         "              [--rank N] [--blocks N] [--ctx N] [--threads N] [--engine own|library]\n"
         "                                        teach a model from a text or from pairs, on the CPU, while nobody is waiting for a model\n"
         "  mediatoros finetune ... --pairs FILE --eyes FILE ...   pairs whose lines also say \"picture\": \"FILE\"");
    puts("              a line of {\"prompt\": \"...\", \"completion\": \"...\"} is a text as it stands, for a model not made for chat\n"
         "  mediatoros finetune --wan FILE --clips FILE --texts FILE --out ADAPTER [--steps N] [--held K] [--from ADAPTER]\n"
         "              [--rate R] [--rank N] [--blocks N] [--threads N] [--seed N]\n"
         "                                        teach a model that makes video (Wan 2.1, or the 5B of Wan 2.2, as a safetensors\n"
         "                                        file) from clips or pictures and their texts, on the CPU; what its picture coder\n"
         "                                        and its text reader make of them comes in files as NumPy writes them (scripts/video\n"
         "                                        has another program write those); --held K holds the last K back to measure with\n"
         "  mediatoros sort EYES --folder DIR --out LAYER [--rounds N] [--seed N]\n"
         "                                        learn to tell kinds of pictures apart: DIR has a folder for each kind, named as the\n"
         "                                        kind, with at least five pictures in it; or --list FILE with lines of\n"
         "                                        {\"picture\": \"FILE\", \"kind\": \"NAME\"}. The model stays as it is, and it takes seconds\n"
         "  mediatoros tell EYES --sorter LAYER --picture FILE | --folder DIR | --list FILE   say of which kind pictures are\n"
         "  mediatoros voice --folder DIR --out FILE [--llama LIBRARY --gguf FILE]\n"
         "                                        make the lines to teach a speech model one voice (OuteTTS 1.0, which writes speech\n"
         "                                        as it writes text): DIR has the speaker profiles of recordings of that voice;\n"
         "                                        then finetune --pairs FILE\n"
         "  mediatoros voice --recordings DIR --codec FILE [--out FILE] [--profiles DIR] [--llama LIBRARY --gguf FILE]\n"
         "                                        the same out of recordings: each NAME.wav with a NAME.txt that says what is said\n"
         "                                        (its first line) and when each word starts (START WORD, a line each, in seconds).\n"
         "                                        FILE is the sound codec of the model, as its makers publish it: for OuteTTS 1.0\n"
         "                                        weights_24khz_1.5kbps_v1.0.pth of ibm-research/DAC.speech.v1.0\n"
         "  mediatoros speak MODEL --codec FILE --text TEXT --out SOUND.wav [--voice PROFILE.json] [--seed N]\n"
         "                                        a speech model says a text into a sound file; nothing is played. With --adapter,\n"
         "                                        in the voice it was trained on; with --voice, in the voice of a speaker profile,\n"
         "                                        with no training. --texts FILE --folder DIR says each line into a file of its own\n"
         "  mediatoros speak --codec FILE --written FILE --out SOUND.wav\n"
         "                                        the sound of tokens a speech model wrote before\n"
         "\n"
         "  machine is one of: --profile NAME, --system FILE, --host [--bench] [--storage DIR]\n"
         "     and --costs FILE makes it use the step times that mediatoros measure wrote\n"
         "  MODEL is: --llama LIBRARY --gguf FILE [--adapter FILE] [--device NAME] [--ctx N] [--threads N]\n"
         "  EYES is: --llama LIBRARY --gguf FILE --eyes FILE [--threads N], a model that reads pictures and, as --eyes, the part\n"
         "     of it that looks at them, which llama.cpp calls the mmproj; pictures are .jpg, .jpeg, .png, .bmp or .gif\n"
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
    static const char *const FOREGROUND[] = {"generate", "measure", "run", "calibrate", "sort", "tell", "speak"};
    const char *mark = getenv("MEDIATOROS_BUSY_NAME");
    g_busy = an_busy_open(mark && mark[0] && !strpbrk(mark, "/\\") ? mark : AN_BUSY_NAME);
    for (size_t i = 0; i < sizeof(FOREGROUND) / sizeof(FOREGROUND[0]); i++)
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
    if (strcmp(cmd, "sort") == 0) return cmd_sort(argc, argv);
    if (strcmp(cmd, "tell") == 0) return cmd_tell(argc, argv);
    if (strcmp(cmd, "voice") == 0) return cmd_voice(argc, argv);
    if (strcmp(cmd, "speak") == 0) return cmd_speak(argc, argv);
    if (strcmp(cmd, "serve") == 0) return cmd_serve(argc, argv);
    return usage();
}
